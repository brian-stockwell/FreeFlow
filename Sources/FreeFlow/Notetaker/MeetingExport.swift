import Foundation
import AVFoundation
import Accelerate
import GRDB

/// The user-facing copy of a meeting: `~/Documents/FreeFlow Meetings/<YYYY-MM-DD> <title>/` holding `audio.m4a`
/// (mic + system mixed) and `transcript.md`. Everything here is pure file work on paths it is given, so the
/// `--test-meeting-export` self-test can run it in a temp folder.
enum MeetingExport {
    static let audioName = "audio.m4a"
    static let transcriptName = "transcript.md"

    static var rootDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FreeFlow Meetings", isDirectory: true)
    }

    // MARK: - Folder

    /// Longest folder name in UTF-8 bytes, " (n)" suffix included (APFS allows 255).
    static let maxNameBytes = 200

    /// "2026-12-13 Weekly sync": `/`, `:` and control characters replaced, whitespace collapsed, title capped at
    /// 80 characters and the whole name at `maxNameBytes` minus room for " (999)", cut on a character boundary.
    static func folderName(date: Date, title: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        let cleaned = String(title.unicodeScalars.map { s -> Character in
            if s == "/" || s == ":" { return "-" }
            // Cc only: CharacterSet.controlCharacters also holds Cf, which includes the joiner inside emoji like 👨‍👩‍👧‍👦.
            if s.properties.generalCategory == .control || CharacterSet.newlines.contains(s) { return " " }
            return Character(s)
        })
        var t = cleaned.split(whereSeparator: { $0 == " " }).joined(separator: " ")
        while t.hasPrefix(".") { t.removeFirst() }        // no hidden folders
        t = String(t.prefix(80))
        let prefix = f.string(from: date) + " "
        while prefix.utf8.count + t.utf8.count > maxNameBytes - 6 { t.removeLast() }
        t = t.trimmingCharacters(in: .whitespaces)
        return prefix + (t.isEmpty ? "Meeting" : t)
    }

    /// Creates a new folder under `root`; a name already taken gets " (2)", " (3)", …
    static func createFolder(in root: URL, date: Date, title: String) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let base = folderName(date: date, title: title)
        for n in 1...999 {
            let url = root.appendingPathComponent(n == 1 ? base : "\(base) (\(n))", isDirectory: true)
            if fm.fileExists(atPath: url.path) { continue }
            do {
                try fm.createDirectory(at: url, withIntermediateDirectories: false)
                return url
            } catch CocoaError.fileWriteFileExists { continue }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// The folder to export into: the stored one if it exists; if it went missing (renamed, moved, deleted), the same
    /// path made again; failing that, a fresh folder under `root`. Throws when nothing can be created (e.g. no
    /// Documents permission), so the caller keeps the WAVs and retries later.
    static func usableFolder(stored: String?, root: URL, date: Date, title: String) throws -> URL {
        let fm = FileManager.default
        if let stored, !stored.isEmpty {
            let url = URL(fileURLWithPath: stored, isDirectory: true)
            if fm.fileExists(atPath: stored) { return url }
            if (try? fm.createDirectory(at: url, withIntermediateDirectories: true)) != nil { return url }
        }
        return try createFolder(in: root, date: date, title: title)
    }

    // MARK: - transcript.md

    static func markdown(meeting m: Meeting, segments: [MeetingSegment], todos: [Todo]) -> String {
        var out = "# \(m.title)\n\n"
        out += "- **Date:** \(m.createdAt.formatted(date: .long, time: .shortened))\n"
        out += "- **Duration:** \(durationText(m.durationMs))\n"
        out += "- **Kind:** \(m.kind.label)\n"
        out += "- **Participants:** \((m.participants ?? "").isEmpty ? "Not identified" : m.participants!)\n"
        out += "\n## \(m.kind == .lecture ? "Study notes" : "Summary")\n\n"
        if let s = m.summary, !s.isEmpty {
            // Nest Claude's headings under "## Summary".
            out += s.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.hasPrefix("#") ? "#" + $0 : String($0) }.joined(separator: "\n") + "\n"
        } else if m.status == .failed {
            out += "_No summary: \(m.errorMessage ?? "the summary failed"). The transcript is below; click Regenerate in FreeFlow to try again._\n"
        } else {
            out += "_No summary yet. The transcript is below._\n"
        }
        out += "\n## Action items\n\n"
        let open = todos.filter { !$0.isDeleted }.sorted { $0.sortOrder < $1.sortOrder }
        out += open.isEmpty ? "_None._\n" : open.map { "- [\($0.status == .done ? "x" : " ")] \($0.title)" }.joined(separator: "\n") + "\n"
        out += "\n## Transcript\n\n"
        out += segments.isEmpty ? "_No speech was captured._\n"
                                : MeetingRecorder.transcriptText(segments, kind: m.kind).replacingOccurrences(of: "\n", with: "  \n") + "\n"
        return out
    }

    // MARK: - audio.m4a

    enum AudioOutcome: Equatable {
        case exported, alreadyExported, nothingToExport
        case failed(String)
        /// The internal WAVs may only be deleted once their audio is safe (or there was none).
        var wavsMayBeDeleted: Bool { if case .failed = self { return false }; return true }
    }

    /// Writes `folder/audio.m4a` from whichever WAVs exist. Never touches the WAVs; the caller deletes them only
    /// when `wavsMayBeDeleted`. Blocking: call it off the main actor.
    static func saveAudio(mic: URL?, system: URL?, folder: URL) -> AudioOutcome {
        let out = folder.appendingPathComponent(audioName)
        if FileManager.default.fileExists(atPath: out.path) { return .alreadyExported }
        do {
            try mixAudio(mic: mic, system: system, to: out)
            return .exported
        } catch ExportError.noAudio {
            return .nothingToExport
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    enum ExportError: LocalizedError {
        case noAudio
        case unreadable(String)
        var errorDescription: String? {
            switch self {
            case .noAudio: return "No audio was recorded."
            case .unreadable(let name): return "Couldn't read \(name)."
            }
        }
    }

    private static let mixRate = 48_000.0
    fileprivate static let chunk: AVAudioFrameCount = 48_000   // 1 s per pass: memory stays flat for any length

    /// Mixes mic and system audio into one mono AAC file, streaming 1 s at a time.
    /// Alignment: each WAV is created when its first audio arrives, so the later file is delayed by the difference
    /// in creation times. Levels: each source is brought to about -23 dBFS RMS (speech parts only), then the sum is
    /// clamped to ±1.
    static func mixAudio(mic: URL?, system: URL?, to out: URL) throws {
        let fm = FileManager.default
        let mixFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: mixRate, channels: 1, interleaved: false)!
        var sources: [Source] = []
        var created: [Date?] = []
        for url in [mic, system].compactMap({ $0 }) where fm.fileExists(atPath: url.path) {
            guard let wav = try openWAV(url) else { continue }
            created.append(wav.created)
            sources.append(try Source(file: wav.file, mixFormat: mixFormat))
        }
        guard !sources.isEmpty else { throw ExportError.noAudio }
        let delays = startDelays(created: created, durations: sources.map { seconds($0.file) })
        for (s, d) in zip(sources, delays) { s.delay = AVAudioFramePosition(d * mixRate) }

        let partial = out.deletingLastPathComponent().appendingPathComponent("audio.partial.m4a")
        try? fm.removeItem(at: partial)
        do {
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: mixRate,
                                           AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000]
            let file = try AVAudioFile(forWriting: partial, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let mix = AVAudioPCMBuffer(pcmFormat: mixFormat, frameCapacity: chunk)!
            let m = mix.floatChannelData![0]
            var lo: Float = -1, hi: Float = 1
            while true {
                vDSP_vclr(m, 1, vDSP_Length(chunk))
                var produced = 0
                for s in sources { produced = max(produced, try s.add(into: m, frames: Int(chunk))) }
                guard produced > 0 else { break }
                vDSP_vclip(m, 1, &lo, &hi, m, 1, vDSP_Length(produced))
                mix.frameLength = AVAudioFrameCount(produced)
                try file.write(from: mix)
            }
            file.close()
            try fm.moveItem(at: partial, to: out)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
    }

    /// Under this size a WAV holds a header and at most a few ms of audio (AVAudioFile puts the data at 4 KB).
    static let trivialWAVBytes = 8_192

    /// Opens a WAV for reading. One that was never closed (crash, kill) reads as 0 frames because its header still
    /// says 0 bytes of data: the header is repaired from the file size and it is opened again. Returns nil only for a
    /// trivial file (no audio to save); a non-trivial file that still can't be read throws, so the WAVs are kept.
    /// Also returns the file's creation date (its start time, for alignment).
    static func openWAV(_ url: URL) throws -> (file: AVAudioFile, created: Date?)? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let created = attrs?[.creationDate] as? Date
        if let f = try? AVAudioFile(forReading: url), f.length > 0 { return (f, created) }
        guard (attrs?[.size] as? Int ?? 0) > trivialWAVBytes else { return nil }
        if repairWAVHeader(url), let f = try? AVAudioFile(forReading: url), f.length > 0 { return (f, created) }
        throw ExportError.unreadable(url.lastPathComponent)
    }

    static func seconds(_ f: AVAudioFile) -> Double { Double(f.length) / f.fileFormat.sampleRate }

    /// Rewrites the RIFF and data chunk sizes of an unfinalised WAV from the file size (whole frames only).
    /// Touches only those 8 header bytes. Returns false when the file isn't a RIFF/WAVE with fmt and data chunks.
    static func repairWAVHeader(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forUpdating: url) else { return false }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd(), size < UInt64(UInt32.max), size > 12 else { return false }
        try? h.seek(toOffset: 0)
        guard let head = try? h.read(upToCount: 65_536), head.count >= 12,
              head.prefix(4) == Data("RIFF".utf8), head[8..<12] == Data("WAVE".utf8) else { return false }
        func u32(_ at: Int) -> UInt32 { head[at..<at + 4].enumerated().reduce(0) { $0 | UInt32($1.element) << (8 * $1.offset) } }
        var at = 12, blockAlign: UInt32 = 0
        while at + 8 <= head.count {
            let id = String(decoding: head[at..<at + 4], as: UTF8.self), len = u32(at + 4)
            if id == "fmt ", at + 22 <= head.count { blockAlign = UInt32(head[at + 20]) | UInt32(head[at + 21]) << 8 }
            if id == "data" {
                guard blockAlign > 0, size > UInt64(at + 8) else { return false }
                let available = UInt32(size) - UInt32(at + 8)
                let dataBytes = available - available % blockAlign
                guard dataBytes > 0 else { return false }
                func le(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
                do {
                    try h.seek(toOffset: 4); try h.write(contentsOf: le(UInt32(size) - 8))
                    try h.seek(toOffset: UInt64(at + 4)); try h.write(contentsOf: le(dataBytes))
                } catch { return false }
                return true
            }
            at += 8 + Int(len) + Int(len & 1)
        }
        return false
    }

    /// Seconds of leading silence per source so they line up by start time. Falls back to no offset when a creation
    /// date is missing or the offset is longer than the earlier file (a wrong date, not a late start).
    static func startDelays(created: [Date?], durations: [Double]) -> [Double] {
        let none = Array(repeating: 0.0, count: created.count)
        let dates = created.compactMap { $0 }
        guard dates.count == created.count, let first = dates.min() else { return none }
        let delays = dates.map { $0.timeIntervalSince(first) }
        for (i, d) in delays.enumerated() where d > 0 {
            let others = durations.enumerated().filter { $0.offset != i }.map(\.element)
            if d > (others.max() ?? 0) { return none }
        }
        return delays
    }

    /// One input WAV, converted to the mix format on the fly.
    private final class Source {
        let file: AVAudioFile
        let converter: AVAudioConverter
        var delay: AVAudioFramePosition = 0
        var gain: Float = 1
        private var ended = false
        private let input: AVAudioPCMBuffer
        /// Converted audio, reused for every chunk; `pending` frames from `pendingStart` are not handed out yet.
        private let converted: AVAudioPCMBuffer
        private var pending = 0, pendingStart = 0

        init(file: AVAudioFile, mixFormat: AVAudioFormat) throws {
            self.file = file
            guard let c = AVAudioConverter(from: file.processingFormat, to: mixFormat),
                  let b = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_384),
                  let o = AVAudioPCMBuffer(pcmFormat: mixFormat, frameCapacity: MeetingExport.chunk) else {
                throw ExportError.unreadable(file.url.lastPathComponent)
            }
            c.downmix = true
            converter = c
            input = b
            converted = o
            gain = try Self.levelGain(file, buffer: b)
            file.framePosition = 0
        }

        /// Gain that brings the speech parts (100 ms blocks above -50 dBFS) to about -23 dBFS RMS, within -12…+18 dB.
        private static func levelGain(_ file: AVAudioFile, buffer: AVAudioPCMBuffer) throws -> Float {
            var sum = 0.0, count = 0
            let block = max(1, Int(file.processingFormat.sampleRate / 10))
            while file.framePosition < file.length {
                try file.read(into: buffer)
                guard buffer.frameLength > 0, let ch = buffer.floatChannelData else { break }
                let channels = Int(buffer.format.channelCount), n = Int(buffer.frameLength)
                var start = 0
                while start < n {
                    let end = min(n, start + block)
                    var ms = 0.0
                    for c in 0..<channels {
                        var channelMS: Float = 0
                        vDSP_measqv(ch[c] + start, 1, &channelMS, vDSP_Length(end - start))
                        ms += Double(channelMS) / Double(channels)
                    }
                    if ms > 1e-5 { sum += ms; count += 1 }      // -50 dBFS gate
                    start = end
                }
            }
            guard count > 0 else { return 1 }
            let rms = (sum / Double(count)).squareRoot()
            return Float(min(8, max(0.25, 0.0708 / rms)))          // 0.0708 ≈ -23 dBFS
        }

        /// Adds up to `frames` frames, times `gain`, into `mix` (leading silence just skips ahead); returns how many
        /// frames this source covered, 0 when done.
        func add(into mix: UnsafeMutablePointer<Float>, frames: Int) throws -> Int {
            var filled = 0
            if delay > 0 {
                filled = Int(min(AVAudioFramePosition(frames), delay))
                delay -= AVAudioFramePosition(filled)
            }
            while filled < frames {
                if pending == 0 {
                    guard !ended else { break }
                    try convertNext()
                    pending = Int(converted.frameLength); pendingStart = 0
                    if pending == 0 { break }
                }
                let n = min(pending, frames - filled)
                var g = gain
                let p = converted.floatChannelData![0] + pendingStart
                vDSP_vsma(p, 1, &g, mix + filled, 1, mix + filled, 1, vDSP_Length(n))
                filled += n; pendingStart += n; pending -= n
            }
            return filled
        }

        private func convertNext() throws {
            var readError: Error?
            var convertError: NSError?
            let status = converter.convert(to: converted, error: &convertError) { [self] _, st in
                do {
                    if file.framePosition >= file.length { st.pointee = .endOfStream; return nil }
                    try file.read(into: input)
                    if input.frameLength == 0 { st.pointee = .endOfStream; return nil }
                    st.pointee = .haveData
                    return input
                } catch {
                    readError = error
                    st.pointee = .endOfStream
                    return nil
                }
            }
            if let e = readError ?? convertError { throw e }
            if status == .endOfStream || status == .error { ended = true }
        }
    }

    // MARK: - Unfinished meetings (quit or crash)

    /// What the launch pass finishes: meetings that still have WAV paths, or never got past recording/processing.
    static func unfinishedMeetings(_ db: GRDB.Database) throws -> [Meeting] {
        let open = [MeetingStatus.recording.rawValue, MeetingStatus.processing.rawValue]
        return try Meeting.filter(Column("micAudioPath") != nil || Column("systemAudioPath") != nil
                                  || open.contains(Column("status"))).fetchAll(db)
    }

    /// Ends a recording a crash cut off (status still `.recording`): its length is the longer of its WAVs (repaired
    /// if unclosed) and its last segment, and it moves to `.processing` so it gets a summary.
    static func finishCutOff(_ m: inout Meeting, lastSegmentEndMs: Int) {
        guard m.status == .recording else { return }
        let wavMs = [m.micAudioPath, m.systemAudioPath].compactMap { $0 }.compactMap { p -> Int? in
            guard let wav = try? openWAV(URL(fileURLWithPath: p)) else { return nil }
            return Int(seconds(wav.file) * 1000)
        }.max() ?? 0
        m.durationMs = max(wavMs, lastSegmentEndMs)
        m.endedAt = m.createdAt.addingTimeInterval(Double(m.durationMs) / 1000)
        m.status = .processing
    }

    // MARK: - Retention

    /// The `audio.m4a` files that "Keep meeting audio" removes: only inside folders recorded on Meeting rows, only that
    /// one file name, only when it exists, and only for meetings more than `keepDays` days old (by the meeting's start).
    /// `keepDays <= 0` means Forever and returns nothing.
    static func expiredAudio(_ meetings: [(createdAt: Date, exportPath: String)], keepDays: Int, now: Date = Date()) -> [URL] {
        guard keepDays > 0 else { return [] }
        let maxAge = Double(keepDays) * 86_400
        return meetings.compactMap { m in
            guard !m.exportPath.isEmpty, now.timeIntervalSince(m.createdAt) > maxAge else { return nil }
            let url = URL(fileURLWithPath: m.exportPath, isDirectory: true).appendingPathComponent(audioName)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
    }
}
