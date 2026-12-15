import Foundation
import AppKit
import AVFoundation
import Observation
import GRDB

/// Wispr "Notetaker": records mic + system audio, transcribes both live, then summarizes with Claude.
@MainActor
@Observable
final class MeetingRecorder {
    static let shared = MeetingRecorder()

    private(set) var isRecording = false
    private(set) var currentMeetingID: String?
    /// Meeting or Lecture for the recording in progress; a lone Control tap switches it.
    private(set) var kind: MeetingKind = .meeting
    private(set) var startedAt: Date?
    private(set) var elapsed: TimeInterval = 0
    private(set) var micLevel: Float = 0
    private(set) var systemLevel: Float = 0
    private(set) var liveSegments: [MeetingSegment] = []
    private(set) var liveMicText = ""
    private(set) var liveSystemText = ""
    private(set) var lastError: String?
    private(set) var summarizingMeetingID: String?
    private(set) var exportingMeetingID: String?

    private var micRecorder = AudioRecorder()
    private let systemTap = SystemAudioTap()
    /// Core Audio can stall while devices change hands, so the system tap starts and stops off the main thread.
    private let systemTapQueue = DispatchQueue(label: "freeflow.systemtap", qos: .userInitiated)
    private var micSession: SpeechSession?
    private var systemSession: SpeechSession?
    private var tick: Timer?
    private var maxTimer: Timer?
    private var lastMicSegmentCount = 0
    private var lastSystemSegmentCount = 0
    private var flushTimer: Timer?
    private var retentionTimer: Timer?

    private init() {}

    var elapsedString: String {
        let s = Int(elapsed)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                         : String(format: "%02d:%02d", s / 60, s % 60)
    }

    func toggle() { isRecording ? stop() : start() }

    func start() {
        guard !isRecording else { return }
        lastError = nil
        var meeting = Meeting()
        kind = .meeting
        meeting.platform = detectPlatform()
        meeting.title = Self.defaultTitle(.meeting, meeting.createdAt)
        let dir = Database.shared.meetingsDirectory.appendingPathComponent(meeting.id, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let micURL = dir.appendingPathComponent("mic.wav")
        let sysURL = dir.appendingPathComponent("system.wav")
        meeting.micAudioPath = micURL.path
        meeting.systemAudioPath = sysURL.path
        try? Database.shared.write { db in try meeting.insert(db) }
        currentMeetingID = meeting.id
        liveSegments = []
        liveMicText = ""; liveSystemText = ""
        lastMicSegmentCount = 0; lastSystemSegmentCount = 0
        isRecording = true
        HotkeyManager.shared.isRecordingMeeting = true
        startedAt = Date()
        elapsed = 0
        Navigation.shared.selectedMeetingID = meeting.id

        let mic = SpeechSession(contextualStrings: contextualStrings(), timeIndexed: true)
        let sys = SpeechSession(contextualStrings: contextualStrings(), timeIndexed: true)
        micSession = mic; systemSession = sys
        let micRecorder = AudioRecorder()
        self.micRecorder = micRecorder

        Task { [weak self] in
            guard let self else { return }
            let format = await mic.bestFormat()
            await mic.setUpdateHandler { [weak self] final, volatile in
                Task { @MainActor in self?.setLiveMicText(volatile); self?.pullSegments() }
            }
            await sys.setUpdateHandler { [weak self] final, volatile in
                Task { @MainActor in self?.liveSystemText = volatile; self?.pullSegments() }
            }
            micRecorder.onBuffer = { buf in mic.feed(buf) }
            micRecorder.onLevel = { [weak self] l in DispatchQueue.main.async { self?.micLevel = l } }
            systemTap.onBuffer = { buf in sys.feed(buf) }
            systemTap.onLevel = { [weak self] l in DispatchQueue.main.async { self?.systemLevel = l } }
            micRecorder.onFailure = { [weak self] message in
                DispatchQueue.main.async { self?.lastError = "Microphone: \(message)" }
            }
            micRecorder.start(targetFormat: format, fileURL: micURL, deviceUID: Settings.shared.microphoneUID)
            do {
                try await mic.start()
            } catch {
                self.lastError = "Microphone: \(error.localizedDescription)"
            }
            do {
                let tap = systemTap, tapQueue = systemTapQueue
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    tapQueue.async {
                        do { try tap.start(targetFormat: format, fileURL: sysURL); c.resume() } catch { c.resume(throwing: error) }
                    }
                }
                try await sys.start()
            } catch {
                self.lastError = error.localizedDescription
                Notifier.notify("System audio not captured", error.localizedDescription)
            }
        }

        tick = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let s = self.startedAt else { return }
                self.elapsed = Date().timeIntervalSince(s)
            }
        }
        flushTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.persistSegments() }
        }
        let maxMin = Double(Settings.shared.meetingMaxMinutes)
        maxTimer = Timer.scheduledTimer(withTimeInterval: maxMin * 60, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.stop() }
        }
        Sounds.play(.ready)
        // Stay out of the way: the Flow Bar pill shows the recording; the live transcript is in Meetings if opened.
        FlowBarController.shared.show()
    }

    /// `quitting`: the app is about to exit. The row is ended (status .processing, which the next launch summarizes)
    /// and both WAVs are closed before this returns; closing the tap waits at most 2 s so a stalled Core Audio
    /// can't hang quit (the next launch repairs an unclosed WAV).
    func stop(quitting: Bool = false) {
        guard isRecording, let meetingID = currentMeetingID else { return }
        isRecording = false
        HotkeyManager.shared.isRecordingMeeting = false
        tick?.invalidate(); tick = nil
        flushTimer?.invalidate(); flushTimer = nil
        maxTimer?.invalidate(); maxTimer = nil
        let duration = startedAt.map { Date().timeIntervalSince($0) } ?? 0
        micRecorder.stop()
        let tap = systemTap
        let tapStopped = DispatchSemaphore(value: 0)
        systemTapQueue.async { tap.stop(); tapStopped.signal() }
        if quitting {
            persistSegments()
            endRow(meetingID, duration: duration)
            currentMeetingID = nil
            micRecorder.closeFile()
            if tapStopped.wait(timeout: .now() + 2) == .timedOut {
                Log.write("meeting quit: system tap didn't stop within 2 s; system.wav is repaired at next launch")
            }
            Log.write("meeting quit: \(meetingID) ended, summary and export at next launch")
            Log.flush()
            return
        }
        let mic = micSession, sys = systemSession
        micSession = nil; systemSession = nil
        Sounds.play(.stop)

        Task { [weak self] in
            guard let self else { return }
            _ = await mic?.finish()
            _ = await sys?.finish()
            // Await directly: pullSegments() bails once the sessions are cleared and would race persistSegments().
            if let mic, let sys { await self.refreshSegments(mic: mic, sys: sys) }
            self.persistSegments()
            self.endRow(meetingID, duration: duration)
            self.currentMeetingID = nil
            await self.runSummary(meetingID)
            // The folder is named after the summary's title; the WAVs go only once audio.m4a is safe.
            await self.exportAudio(meetingID)
            self.writeTranscriptFile(meetingID, create: true)
        }
    }

    /// Ends the row; `.processing` means "needs its summary" (the next launch picks it up if the app quits first).
    private func endRow(_ id: String, duration: TimeInterval) {
        Meeting.modify(id) { $0.endedAt = Date(); $0.durationMs = Int(duration * 1000); $0.status = .processing }
    }

    /// Lone Control tap while recording: Meeting ↔ Lecture.
    func switchKind() { setKind(kind.toggled) }

    func setKind(_ k: MeetingKind) {
        guard isRecording, let id = currentMeetingID, k != kind else { return }
        let old = kind
        kind = k
        Meeting.modify(id) { m in
            m.kind = k
            if m.title == Self.defaultTitle(old, m.createdAt) { m.title = Self.defaultTitle(k, m.createdAt) }
        }
        Sounds.play(.modeSwitch)
        FlowBarController.shared.flash(message: "\(k.label) mode")
        Log.write("meeting kind → \(k.rawValue)")
    }

    // MARK: - Segments

    private func pullSegments() {
        guard let mic = micSession, let sys = systemSession else { return }
        Task { [weak self] in await self?.refreshSegments(mic: mic, sys: sys) }
    }

    private func refreshSegments(mic: SpeechSession, sys: SpeechSession) async {
        guard let meetingID = currentMeetingID else { return }
        let m = await mic.segments
        let s = await sys.segments
        // Volatile updates fire many times a second; only rebuild when a segment was finalized.
        guard m.count != lastMicSegmentCount || s.count != lastSystemSegmentCount else { return }
        lastMicSegmentCount = m.count; lastSystemSegmentCount = s.count
        let all = await Task.detached {
            var all = m.map { MeetingSegment(meetingId: meetingID, speaker: "me", text: $0.text, startMs: $0.startMs, endMs: $0.endMs) }
            all += s.map { MeetingSegment(meetingId: meetingID, speaker: "them", text: $0.text, startMs: $0.startMs, endMs: $0.endMs) }
            return Self.removingEcho(all)
        }.value
        guard m.count == lastMicSegmentCount, s.count == lastSystemSegmentCount else { return } // a newer refresh landed first
        // Keep ids stable across refreshes so SwiftUI lists don't flicker.
        var keyed: [String: String] = [:]
        for seg in liveSegments { keyed["\(seg.speaker)-\(seg.startMs)"] = seg.id }
        liveSegments = all.map { var s = $0; if let id = keyed["\($0.speaker)-\($0.startMs)"] { s.id = id }; return s }
    }

    /// Drops mic segments that are just the other side playing through the speakers, sorted by start time.
    nonisolated static func removingEcho(_ segments: [MeetingSegment]) -> [MeetingSegment] {
        let mic = segments.filter { $0.speaker == "me" }
        let system = segments.filter { $0.speaker != "me" }
        let span = { (s: MeetingSegment) in EchoFilter.Span(text: s.text, startMs: s.startMs, endMs: s.endMs) }
        let echoes = EchoFilter.echoIndices(mic: mic.map(span), system: system.map(span))
        let kept = mic.enumerated().filter { !echoes.contains($0.offset) }.map(\.element)
        return (kept + system).sorted { $0.startMs < $1.startMs }
    }

    /// Hides the in-progress "Me" line while it is only repeating what the other side is saying.
    private func setLiveMicText(_ volatile: String) {
        let lastThem = liveSegments.last { $0.speaker != "me" }?.text ?? ""
        liveMicText = EchoFilter.repeats(volatile, of: lastThem + " " + liveSystemText) ? "" : volatile
    }

    private func persistSegments() {
        guard let meetingID = currentMeetingID ?? liveSegments.first?.meetingId else { return }
        let segs = liveSegments
        try? Database.shared.write { db in
            try MeetingSegment.filter(Column("meetingId") == meetingID).deleteAll(db)
            for s in segs { try s.insert(db) }
        }
    }

    // MARK: - Summary

    /// Regenerate / Retry: a new summary, then transcript.md rewritten.
    func summarize(meetingID: String) async {
        await runSummary(meetingID)
        writeTranscriptFile(meetingID)
    }

    private func runSummary(_ meetingID: String) async {
        summarizingMeetingID = meetingID
        defer { summarizingMeetingID = nil }
        guard let meeting = meeting(meetingID) else { return }
        let stored = self.segments(meetingID)
        // Meetings recorded before echo filtering (or via Regenerate) still hold the duplicated lines; clean them up.
        let segments = Self.removingEcho(stored)
        if segments.count < stored.count {
            let keep = Set(segments.map(\.id))
            try? Database.shared.write { db in
                for s in stored where !keep.contains(s.id) { try s.delete(db) }
            }
        }
        guard !segments.isEmpty else {
            Meeting.modify(meetingID) { $0.status = .done; $0.summary = "_No speech was captured in this meeting._" }
            return
        }
        let transcript = Self.transcriptText(segments, kind: meeting.kind)
        var user = "USER NAME: \(Settings.shared.userFirstName) \(Settings.shared.userLastName)\n"
        user += "DATE: \(meeting.createdAt.formatted(date: .long, time: .shortened))\n"
        if let p = meeting.platform { user += "PLATFORM: \(p)\n" }
        if !meeting.myThoughts.isEmpty { user += "\n<my_thoughts>\n\(meeting.myThoughts)\n</my_thoughts>\n" }
        user += "\n<transcript>\n\(transcript)\n</transcript>"
        let model = Settings.shared.summaryModel
        let system = meeting.kind == .lecture ? Prompts.lectureSummarySystem() : Prompts.summarySystem()
        let req = ClaudeClient.Request(model: model, system: system, userContent: user,
                                       maxTokens: 8192, effort: "medium", disableThinking: false,
                                       jsonSchema: Prompts.summarySchema, timeout: 180)
        do {
            let resp = try await ClaudeClient.shared.send(req, feature: "summary")
            var title: String?, summary: String?, participants: String?
            if let data = resp.text.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let t = obj["title"] as? String, !t.isEmpty { title = t }
                summary = obj["summary_markdown"] as? String
                let names = obj["participants"] as? [String] ?? []
                participants = names.isEmpty ? nil : names.joined(separator: ", ")
                let items = obj["action_items"] as? [String] ?? []
                try? Database.shared.write { db in
                    try Todo.filter(Column("meetingId") == meetingID).deleteAll(db)
                    for (i, item) in items.enumerated() {
                        try Todo(meetingId: meetingID, title: item, sortOrder: Double(i)).insert(db)
                    }
                }
            } else {
                summary = resp.text
            }
            // modify re-reads the row: exportPath, kind or notes may have changed during the Claude call.
            let saved = Meeting.modify(meetingID) { m in
                if let title { m.title = title }
                m.summary = summary
                m.participants = participants
                m.model = model
                m.inputTokens = resp.usage.inputTokens
                m.outputTokens = resp.usage.outputTokens
                m.status = .done
            }
            Notifier.notify("Meeting summary ready", saved?.title ?? meeting.title)
        } catch {
            Meeting.modify(meetingID) { $0.status = .failed; $0.errorMessage = error.localizedDescription }
            Notifier.notify("Summary failed", error.localizedDescription)
        }
    }

    /// Ask a question about a meeting (cheap: Haiku).
    func ask(meetingID: String, question: String) async throws -> String {
        guard let meeting = meeting(meetingID) else { return "" }
        let segments = self.segments(meetingID)
        let user = "<summary>\n\(meeting.summary ?? "")\n</summary>\n<transcript>\n\(Self.transcriptText(segments, kind: meeting.kind))\n</transcript>\n\n<question>\(question)</question>"
        let req = ClaudeClient.Request(model: Settings.shared.commandModel, system: Prompts.askMeetingSystem(meeting.kind),
                                       userContent: user, maxTokens: 2048, effort: "low", disableThinking: true, timeout: 60)
        return try await ClaudeClient.shared.send(req, feature: "ask").text
    }

    nonisolated static func transcriptText(_ segments: [MeetingSegment], kind: MeetingKind) -> String {
        segments.map { s in
            let t = s.startMs / 1000
            let stamp = String(format: "%02d:%02d", t / 60, t % 60)
            return "[\(stamp)] \(kind.speakerLabel(s.speaker)): \(s.text)"
        }.joined(separator: "\n")
    }

    // MARK: - Helpers

    private func contextualStrings() -> [String] {
        var c = SpeechSession.builtInHints + Database.shared.activeDictionary().filter { !$0.isSnippet }.map { $0.replacement ?? $0.phrase }
        c.append(contentsOf: [Settings.shared.userFirstName, Settings.shared.userLastName].filter { !$0.isEmpty })
        return c
    }

    private func detectPlatform() -> String? {
        let running = NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier?.lowercased() }
        if running.contains(where: { $0.contains("zoom.us") }) { return "zoom" }
        if running.contains(where: { $0.contains("microsoft.teams") }) { return "teams" }
        if running.contains(where: { $0.contains("webex") }) { return "webex" }
        if let front = NSWorkspace.shared.frontmostApplication, ContextReader.browserBundleIDs.contains(front.bundleIdentifier ?? "") {
            let ctx = ContextReader.capture(readText: false)
            let t = (ctx.windowTitle ?? "").lowercased() + " " + (ctx.url ?? "").lowercased()
            if t.contains("meet.google") || t.contains("google meet") { return "meet" }
            if t.contains("teams") { return "teams" }
            if t.contains("zoom") { return "zoom" }
        }
        return nil
    }

    nonisolated private static func defaultTitle(_ kind: MeetingKind, _ date: Date) -> String {
        kind.label + " " + date.formatted(date: .abbreviated, time: .shortened)
    }

    // MARK: - Export folder (~/Documents/FreeFlow Meetings)

    private func meeting(_ id: String) -> Meeting? {
        (try? Database.shared.read { db in try Meeting.fetchOne(db, key: id) }) ?? nil
    }

    private func segments(_ id: String) -> [MeetingSegment] {
        (try? Database.shared.read { db in try MeetingSegment.of(id).fetchAll(db) }) ?? []
    }

    /// Deletes the meeting's working WAVs and clears their paths.
    private func clearAudio(_ id: String) {
        Meeting.modify(id) { Self.deleteAudio(&$0) }
    }

    /// The meeting's export folder. With `create` a missing one is made (again at its old path if it went missing,
    /// else a fresh one) and its path stored; without it only an existing folder is returned.
    private func exportFolder(_ m: Meeting, create: Bool) -> URL? {
        if let p = m.exportPath, FileManager.default.fileExists(atPath: p) { return URL(fileURLWithPath: p, isDirectory: true) }
        guard create else { return nil }
        let folder: URL
        do {
            folder = try MeetingExport.usableFolder(stored: m.exportPath, root: MeetingExport.rootDirectory,
                                                    date: m.createdAt, title: m.title)
        } catch {
            return exportFailed(m, "Couldn't create the meeting folder: \(error.localizedDescription)")
        }
        if folder.path != m.exportPath { Meeting.modify(m.id) { $0.exportPath = folder.path } }
        Log.write("meeting export: folder \(folder.path)")
        return folder
    }

    /// Writes transcript.md, once per event: after a recording's summary and audio, after Regenerate, on a
    /// Meeting/Lecture switch, and from the folder button. `create` as in `exportFolder`. Returns the folder.
    @discardableResult
    func writeTranscriptFile(_ meetingID: String, create: Bool = false) -> URL? {
        guard meetingID != currentMeetingID, let m = meeting(meetingID),
              let folder = exportFolder(m, create: create) else { return nil }
        let todos = (try? Database.shared.read { db in try Todo.filter(Column("meetingId") == meetingID).fetchAll(db) }) ?? []
        do {
            try MeetingExport.markdown(meeting: m, segments: segments(meetingID), todos: todos)
                .write(to: folder.appendingPathComponent(MeetingExport.transcriptName), atomically: true, encoding: .utf8)
        } catch {
            return exportFailed(m, "Couldn't write transcript.md: \(error.localizedDescription)")
        }
        return folder
    }

    /// Mixes the meeting's WAVs into audio.m4a in its export folder, off the main actor, then deletes the WAVs.
    /// On failure the WAVs stay (and their paths stay on the row), so the next launch tries again.
    func exportAudio(_ meetingID: String) async {
        guard let m = meeting(meetingID), m.micAudioPath != nil || m.systemAudioPath != nil,
              // A missing folder (never made, renamed, moved, deleted) is made again; if that fails the WAVs stay.
              let folder = exportFolder(m, create: true) else { return }
        exportingMeetingID = meetingID
        defer { exportingMeetingID = nil }
        // The tap closes system.wav on its own queue; wait for that before reading it.
        let tapQueue = systemTapQueue
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in tapQueue.async { c.resume() } }
        let mic = m.micAudioPath.map { URL(fileURLWithPath: $0) }
        let sys = m.systemAudioPath.map { URL(fileURLWithPath: $0) }
        let t0 = Date()
        let outcome = await Task.detached(priority: .utility) {
            MeetingExport.saveAudio(mic: mic, system: sys, folder: folder)
        }.value
        Log.write("meeting export: audio \(outcome) in \(String(format: "%.1f", Date().timeIntervalSince(t0)))s")
        if case .failed(let reason) = outcome {
            exportFailed(m, "Couldn't save the meeting audio: \(reason). The recording is kept and FreeFlow tries again at next launch.")
            return
        }
        clearAudio(meetingID)
    }

    /// One notification per meeting: a later failure for the same meeting replaces the earlier one.
    @discardableResult
    private func exportFailed(_ m: Meeting, _ message: String) -> URL? {
        Log.write("meeting export: \(m.id): \(message)")
        lastError = message
        Notifier.notify("Meeting not saved to Documents", message, identifier: "meeting-export-\(m.id)")
        return nil
    }

    /// At launch: finishes what a quit or crash cut short. A meeting still marked recording (crash) is ended at the
    /// longer of its WAVs and its last segment; any meeting with WAVs gets its folder and audio.m4a before the WAVs
    /// go; a meeting that never got its summary gets it now (or a "no API key" note); then transcript.md is written.
    /// Then applies "Keep meeting audio", now and once a day.
    func deleteLeftoverAudio() {
        let rows = (try? Database.shared.read { db in try MeetingExport.unfinishedMeetings(db) }) ?? []
        Task {
            for var m in rows where m.id != currentMeetingID {
                let needsSummary = m.status == .recording || m.status == .processing
                if m.status == .recording {
                    let lastEnd = segments(m.id).map(\.endMs).max() ?? 0
                    MeetingExport.finishCutOff(&m, lastSegmentEndMs: lastEnd)
                    let ended = m
                    Meeting.modify(m.id) { $0.endedAt = ended.endedAt; $0.durationMs = ended.durationMs; $0.status = ended.status }
                    Log.write("meeting \(m.id) was cut off; ended at \(m.durationMs / 1000) s")
                }
                let hasAudio = [m.micAudioPath, m.systemAudioPath].contains { $0.map(FileManager.default.fileExists) ?? false }
                if hasAudio {
                    await exportAudio(m.id)
                } else if m.micAudioPath != nil || m.systemAudioPath != nil {
                    clearAudio(m.id)          // stale paths only: nothing to save
                }
                if needsSummary {
                    if Settings.shared.apiKey.isEmpty {
                        Meeting.modify(m.id) {
                            $0.status = .failed
                            $0.errorMessage = "No Anthropic API key. Add one in Settings, then click Regenerate."
                        }
                    } else {
                        await runSummary(m.id)
                    }
                }
                if hasAudio || needsSummary { writeTranscriptFile(m.id, create: hasAudio || m.exportPath != nil) }
            }
            pruneExportedAudio()
        }
        retentionTimer?.invalidate()
        retentionTimer = Timer.scheduledTimer(withTimeInterval: 86_400, repeats: true) { _ in
            Task { @MainActor in MeetingRecorder.shared.pruneExportedAudio() }
        }
        retentionTimer?.tolerance = 3_600
    }

    /// "Keep meeting audio": deletes only audio.m4a, only in folders recorded on Meeting rows. Forever deletes nothing.
    func pruneExportedAudio() {
        let keep = Settings.shared.meetingAudioKeepDays
        guard keep > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(keep) * 86_400)
        let rows = (try? Database.shared.read { db in
            try Row.fetchAll(db, Meeting.select(Column("createdAt"), Column("exportPath"))
                .filter(Column("exportPath") != nil && Column("createdAt") < cutoff))
        }) ?? []
        let expired = MeetingExport.expiredAudio(rows.map { ($0["createdAt"], $0["exportPath"]) }, keepDays: keep)
        for url in expired {
            do { try FileManager.default.removeItem(at: url); Log.write("meeting audio retention: removed \(url.path)") }
            catch { Log.write("meeting audio retention: \(url.path): \(error.localizedDescription)") }
        }
    }

    nonisolated private static func deleteAudio(_ m: inout Meeting) {
        let fm = FileManager.default
        for p in [m.micAudioPath, m.systemAudioPath].compactMap({ $0 }) { try? fm.removeItem(atPath: p) }
        try? fm.removeItem(at: Database.shared.meetingsDirectory.appendingPathComponent(m.id, isDirectory: true))
        m.micAudioPath = nil; m.systemAudioPath = nil
    }
}
