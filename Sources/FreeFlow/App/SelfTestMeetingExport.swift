import Foundation
import AVFoundation
import GRDB

/// `FreeFlow --test-meeting-export [minutes]`: offline, works only in a temp folder (never ~/Documents or Application
/// Support). Checks folder names, the real mix-and-export on synthetic WAVs, the failure path, transcript.md and
/// "Keep meeting audio". With `minutes`, also times a mix of that length.
extension SelfTest {
    static func testMeetingExport(benchMinutes: Int) {
        var failures = 0
        func check(_ ok: Bool, _ what: String) {
            print(ok ? "PASS" : "FAIL", what)
            if !ok { failures += 1 }
        }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("freeflow-meeting-export-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        print("temp dir:", tmp.path)
        let day = DateComponents(calendar: Calendar.current, year: 2026, month: 12, day: 13, hour: 15).date!

        // Folder names
        print("\n== Folder names")
        check(MeetingExport.folderName(date: day, title: "Q4: Plan/Review\n\tdraft") == "2026-12-13 Q4- Plan-Review draft",
              "'/', ':' and control characters replaced → \(MeetingExport.folderName(date: day, title: "Q4: Plan/Review\n\tdraft"))")
        check(MeetingExport.folderName(date: day, title: "   ") == "2026-12-13 Meeting", "empty title → 2026-12-13 Meeting")
        check(MeetingExport.folderName(date: day, title: "..hidden") == "2026-12-13 hidden", "leading dots dropped")
        let long = MeetingExport.folderName(date: day, title: String(repeating: "word ", count: 60))
        check(long.count <= 11 + 80, "long title trimmed (\(long.count) chars)")
        let root = tmp.appendingPathComponent("FreeFlow Meetings", isDirectory: true)
        let f1 = try? MeetingExport.createFolder(in: root, date: day, title: "Standup")
        let f2 = try? MeetingExport.createFolder(in: root, date: day, title: "Standup")
        check(f1?.lastPathComponent == "2026-12-13 Standup" && f2?.lastPathComponent == "2026-12-13 Standup (2)",
              "same date and title → \(f1?.lastPathComponent ?? "nil") / \(f2?.lastPathComponent ?? "nil")")

        // Mix and export
        print("\n== Audio export")
        let wavs = tmp.appendingPathComponent("wavs", isDirectory: true)
        try? fm.createDirectory(at: wavs, withIntermediateDirectories: true)
        let mic = wavs.appendingPathComponent("mic.wav"), sys = wavs.appendingPathComponent("system.wav")
        let t0 = Date()
        // Mic like AudioRecorder's file (16 kHz mono, quiet); system like the tap's (48 kHz interleaved stereo, loud).
        writeSine(mic, rate: 16_000, channels: 1, interleaved: false, seconds: 3.0, hz: 440, amplitude: 0.05)
        writeSine(sys, rate: 48_000, channels: 2, interleaved: true, seconds: 2.0, hz: 660, amplitude: 0.5)
        // The system tap started 1.5 s after the mic.
        try? fm.setAttributes([.creationDate: t0], ofItemAtPath: mic.path)
        try? fm.setAttributes([.creationDate: t0.addingTimeInterval(1.5)], ofItemAtPath: sys.path)
        let out1 = tmp.appendingPathComponent("both", isDirectory: true)
        try? fm.createDirectory(at: out1, withIntermediateDirectories: true)
        let r1 = MeetingExport.saveAudio(mic: mic, system: sys, folder: out1)
        check(r1 == .exported, "mic + system → \(r1)")
        let m4a = out1.appendingPathComponent(MeetingExport.audioName)
        if let a = try? AVAudioFile(forReading: m4a) {
            let fmt = a.fileFormat.settings[AVFormatIDKey] as? UInt32
            let dur = MeetingExport.seconds(a)
            check(fmt == kAudioFormatMPEG4AAC, "audio.m4a is AAC (\(a.fileFormat.sampleRate) Hz, \(a.fileFormat.channelCount) ch)")
            check(abs(dur - 3.5) < 0.1, String(format: "duration %.2f s ≈ 3.5 s (system delayed 1.5 s, ends after the mic)", dur))
            let rms = windowRMS(a)
            let micOnly = rms(0.2, 1.3), both = rms(1.7, 2.8), sysOnly = rms(3.1, 3.4)
            print(String(format: "  RMS mic-only %.3f, both %.3f, system-only %.3f (target ≈ 0.071 each)", micOnly, both, sysOnly))
            check(micOnly > 0.05 && micOnly < 0.1, "quiet mic brought up to the target level")
            check(sysOnly > 0.05 && sysOnly < 0.1, "loud system brought down to the target level")
            check(both > micOnly * 1.2, "system audio starts 1.5 s in (aligned by start time)")
            if let s = try? fm.attributesOfItem(atPath: m4a.path)[.size] as? Int { print("  size \(s) bytes") }
        } else {
            check(false, "audio.m4a readable")
        }
        check(!fm.fileExists(atPath: out1.appendingPathComponent("audio.partial.m4a").path), "no partial file left")
        check(fm.fileExists(atPath: mic.path) && fm.fileExists(atPath: sys.path), "saveAudio never deletes the WAVs itself")
        check(MeetingExport.saveAudio(mic: mic, system: sys, folder: out1) == .alreadyExported, "second run → alreadyExported (no re-encode)")

        let out2 = tmp.appendingPathComponent("mic-only", isDirectory: true)
        try? fm.createDirectory(at: out2, withIntermediateDirectories: true)
        let r2 = MeetingExport.saveAudio(mic: mic, system: wavs.appendingPathComponent("missing.wav"), folder: out2)
        let d2 = (try? AVAudioFile(forReading: out2.appendingPathComponent(MeetingExport.audioName))).map { MeetingExport.seconds($0) } ?? 0
        check(r2 == .exported && abs(d2 - 3.0) < 0.1, String(format: "system tap failed → mic alone, %.2f s", d2))

        // Failure path: an unreadable WAV must leave everything in place.
        let bad = wavs.appendingPathComponent("corrupt.wav")
        try? Data((0..<20_000).map { UInt8($0 % 251) }).write(to: bad)
        let out3 = tmp.appendingPathComponent("failure", isDirectory: true)
        try? fm.createDirectory(at: out3, withIntermediateDirectories: true)
        let r3 = MeetingExport.saveAudio(mic: bad, system: sys, folder: out3)
        if case .failed(let why) = r3 { check(true, "corrupt mic.wav → failed (\(why))") } else { check(false, "corrupt mic.wav → \(r3)") }
        check(!r3.wavsMayBeDeleted, "failure keeps the WAVs (wavsMayBeDeleted = false)")
        check(fm.fileExists(atPath: bad.path) && fm.fileExists(atPath: sys.path), "both WAVs still on disk")
        check((try? fm.contentsOfDirectory(atPath: out3.path))?.isEmpty == true, "no audio.m4a or partial file written")
        let r4 = MeetingExport.saveAudio(mic: nil, system: wavs.appendingPathComponent("missing.wav"), folder: out3)
        check(r4 == .nothingToExport && r4.wavsMayBeDeleted, "no audio at all → nothingToExport, WAV paths may be cleared")

        // transcript.md
        print("\n== transcript.md")
        var meeting = Meeting()
        meeting.title = "Launch sync"
        meeting.createdAt = day
        meeting.durationMs = 42 * 60_000
        meeting.status = .done
        meeting.participants = "Alex Rivera, Sam Lee"
        meeting.summary = "## Overview\n- Launch moves to **Jan 12**.\n- Pricing stays as is."
        let segs = [MeetingSegment(meetingId: meeting.id, speaker: "me", text: "Can we ship on the 12th?", startMs: 1_000, endMs: 3_000),
                    MeetingSegment(meetingId: meeting.id, speaker: "them", text: "Yes, if QA signs off Friday.", startMs: 3_500, endMs: 6_000),
                    MeetingSegment(meetingId: meeting.id, speaker: "me", text: "Great, I'll tell marketing.", startMs: 3_725_000, endMs: 3_727_000)]
        var done = Todo(meetingId: meeting.id, title: "Tell marketing", sortOrder: 1); done.status = .done
        var gone = Todo(meetingId: meeting.id, title: "Deleted task", sortOrder: 2); gone.isDeleted = true
        let todos = [Todo(meetingId: meeting.id, title: "QA sign-off by Friday", sortOrder: 0), done, gone]
        let md = MeetingExport.markdown(meeting: meeting, segments: segs, todos: todos)
        print("----\n" + md + "----")
        check(md.contains("# Launch sync") && md.contains("**Kind:** Meeting") && md.contains("Alex Rivera, Sam Lee"), "header fields")
        check(md.contains("- [ ] QA sign-off by Friday") && md.contains("- [x] Tell marketing") && !md.contains("Deleted task"), "action items")
        check(md.contains("[00:01] Me: Can we ship") && md.contains("[00:03] Them: Yes"), "timestamped transcript with Me / Them")
        meeting.summary = nil; meeting.status = .failed; meeting.errorMessage = "No API key"; meeting.kind = .lecture
        let failedMD = MeetingExport.markdown(meeting: meeting, segments: segs, todos: [])
        check(failedMD.contains("## Study notes") && failedMD.contains("_No summary: No API key.") && failedMD.contains("Room: Can we ship"),
              "no summary (no API key) → transcript plus a note; lecture labels")

        // Retention
        print("\n== Keep meeting audio")
        let now = day
        let ret = tmp.appendingPathComponent("retention", isDirectory: true)
        func folder(_ name: String, ageDays: Double, audio: Bool = true, extra: String? = nil) -> (createdAt: Date, exportPath: String) {
            let f = ret.appendingPathComponent(name, isDirectory: true)
            try? fm.createDirectory(at: f, withIntermediateDirectories: true)
            if audio { try? Data("aac".utf8).write(to: f.appendingPathComponent(MeetingExport.audioName)) }
            try? Data("md".utf8).write(to: f.appendingPathComponent(MeetingExport.transcriptName))
            if let extra { try? Data("mine".utf8).write(to: f.appendingPathComponent(extra)) }
            return (now.addingTimeInterval(-ageDays * 86_400), f.path)
        }
        let rows = [folder("today", ageDays: 0),
                    folder("exactly-7", ageDays: 7),
                    folder("7-and-a-bit", ageDays: 7 + 1.0 / 86_400),
                    folder("exactly-30", ageDays: 30),
                    folder("31-with-user-file", ageDays: 31, extra: "my notes.txt"),
                    folder("40-audio-missing", ageDays: 40, audio: false),
                    (now.addingTimeInterval(-90 * 86_400), "")]
        // A user-made folder that no Meeting row points at, with an old audio.m4a of its own.
        let stray = folder("not-a-meeting", ageDays: 0).exportPath
        try? fm.setAttributes([.creationDate: now.addingTimeInterval(-400 * 86_400)], ofItemAtPath: stray + "/audio.m4a")
        func names(_ urls: [URL]) -> [String] { urls.map { $0.deletingLastPathComponent().lastPathComponent } }
        let forever = MeetingExport.expiredAudio(rows, keepDays: 0, now: now)
        let thirty = MeetingExport.expiredAudio(rows, keepDays: 30, now: now)
        let seven = MeetingExport.expiredAudio(rows, keepDays: 7, now: now)
        print("  Forever →", names(forever)); print("  30 days →", names(thirty)); print("  7 days  →", names(seven))
        check(forever.isEmpty, "Forever deletes nothing")
        check(names(thirty) == ["31-with-user-file"], "30 days: only the 31-day-old audio (exactly 30 days is kept)")
        check(names(seven) == ["7-and-a-bit", "exactly-30", "31-with-user-file"], "7 days: today and exactly 7 days kept; missing file skipped")
        check((forever + thirty + seven).allSatisfy { $0.lastPathComponent == MeetingExport.audioName }, "only audio.m4a is ever listed")
        check(!names(seven).contains("not-a-meeting"), "folders not on a Meeting row are never looked at")
        for url in seven { try? fm.removeItem(at: url) }
        let kept = ret.appendingPathComponent("31-with-user-file")
        check(fm.fileExists(atPath: kept.appendingPathComponent("my notes.txt").path)
              && fm.fileExists(atPath: kept.appendingPathComponent(MeetingExport.transcriptName).path)
              && !fm.fileExists(atPath: kept.appendingPathComponent(MeetingExport.audioName).path),
              "after deleting: transcript.md, the user's file and the folder remain")

        // Round 1 audit regressions
        print("\n== Unfinalised WAVs (quit or crash while recording)")
        let cut = tmp.appendingPathComponent("cutoff", isDirectory: true)
        try? fm.createDirectory(at: cut, withIntermediateDirectories: true)
        let crashed = cut.appendingPathComponent("mic.wav"), emptyCrashed = cut.appendingPathComponent("system.wav")
        makeUnfinalisedWAV(at: crashed, seconds: 2)
        makeUnfinalisedWAV(at: emptyCrashed, seconds: 0)
        let before = (try? AVAudioFile(forReading: crashed))?.length ?? -1
        print("  unfinalised mic.wav: \((try? fm.attributesOfItem(atPath: crashed.path))?[.size] as? Int ?? 0) bytes, reads as \(before) frames")
        let r5 = MeetingExport.saveAudio(mic: crashed, system: emptyCrashed, folder: cut)
        let d5 = (try? AVAudioFile(forReading: cut.appendingPathComponent(MeetingExport.audioName))).map { MeetingExport.seconds($0) } ?? 0
        check(before <= 0 && r5 == .exported && abs(d5 - 2.0) < 0.1,
              String(format: "header repaired from the file size and exported (%.2f s of 2.00)", d5))
        check(fm.fileExists(atPath: crashed.path) && fm.fileExists(atPath: emptyCrashed.path), "WAVs left for the caller")
        let trivialOnly = MeetingExport.saveAudio(mic: emptyCrashed, system: nil, folder: tmp.appendingPathComponent("wavs"))
        check(trivialOnly == .nothingToExport, "header-only unfinalised WAV (no audio) → nothingToExport")
        // A large unfinalised file whose header can't be repaired: failed, never nothingToExport.
        let broken = cut.appendingPathComponent("broken.wav")
        makeUnfinalisedWAV(at: broken, seconds: 2)
        if var data = try? Data(contentsOf: broken) {
            if let r = data.range(of: Data("data".utf8)) { data.replaceSubrange(r, with: Data("dat?".utf8)) }
            try? data.write(to: broken)
        }
        let out6 = cut.appendingPathComponent("broken-out", isDirectory: true)
        try? fm.createDirectory(at: out6, withIntermediateDirectories: true)
        let r6 = MeetingExport.saveAudio(mic: broken, system: nil, folder: out6)
        check(!r6.wavsMayBeDeleted && fm.fileExists(atPath: broken.path), "unrepairable non-trivial WAV → \(r6), file kept")

        print("\n== Missing export folder")
        let froot = tmp.appendingPathComponent("folders", isDirectory: true)
        let movedAway = froot.appendingPathComponent("2026-12-13 Renamed away", isDirectory: true).path
        let again = try? MeetingExport.usableFolder(stored: movedAway, root: froot, date: day, title: "Renamed away")
        check(again?.path == movedAway && fm.fileExists(atPath: movedAway), "folder renamed/deleted → made again at its old path")
        let locked = tmp.appendingPathComponent("locked", isDirectory: true)
        try? fm.createDirectory(at: locked, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        let fresh = try? MeetingExport.usableFolder(stored: locked.path + "/old", root: froot, date: day, title: "Standup")
        check(fresh?.deletingLastPathComponent().path == froot.path, "old path not writable → fresh folder \(fresh?.lastPathComponent ?? "nil")")
        let noAccess = try? MeetingExport.usableFolder(stored: locked.path + "/old", root: locked.appendingPathComponent("root"), date: day, title: "x")
        check(noAccess == nil, "nothing writable → throws, so the caller keeps the WAVs")
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)

        print("\n== Start offsets")
        let base = Date()
        check(MeetingExport.startDelays(created: [base, base.addingTimeInterval(1.5)], durations: [3, 2]) == [0, 1.5], "normal: system 1.5 s late")
        check(MeetingExport.startDelays(created: [base, nil], durations: [3, 2]) == [0, 0], "missing creation date → no offset")
        check(MeetingExport.startDelays(created: [Date.distantPast, base], durations: [3, 2]) == [0, 0], "offset longer than the other file → no offset")
        check(MeetingExport.startDelays(created: [base], durations: [3]) == [0], "one source → no offset")

        print("\n== Summary save doesn't clobber exportPath")
        do {
            let q = try DatabaseQueue()   // in memory
            try Database.migrator.migrate(q)
            var row = Meeting(); row.title = "Stale"
            try q.write { db in try row.insert(db) }
            let stale = try q.read { db in try Meeting.fetchOne(db, key: row.id)! }   // read before the "Claude call"
            try q.write { db in try db.execute(sql: "UPDATE meetings SET exportPath = ? WHERE id = ?", arguments: ["/tmp/x", row.id]) }
            try q.write { db in _ = try Meeting.modify(stale.id, in: db) { $0.summary = "new summary"; $0.status = .done } }
            let after = try q.read { db in try Meeting.fetchOne(db, key: row.id)! }
            check(after.exportPath == "/tmp/x" && after.summary == "new summary" && after.status == .done,
                  "summary saved through Meeting.modify keeps the newer exportPath (migration v4 applied)")
        } catch { check(false, "in-memory database: \(error)") }

        print("\n== Quit or crash mid-meeting")
        do {
            let q = try DatabaseQueue()
            try Database.migrator.migrate(q)
            func make(_ title: String, _ status: MeetingStatus, wav: String? = nil) throws -> Meeting {
                var m = Meeting(); m.title = title; m.status = status; m.micAudioPath = wav
                try q.write { db in try m.insert(db) }
                return m
            }
            _ = try make("finished", .done)
            _ = try make("failed summary", .failed)
            let withWav = try make("done, WAV left", .done, wav: "/tmp/x.wav")
            let crashed = try make("crashed", .recording)
            let quit = try make("quit", .recording)
            // What stop(quitting: true) writes (endRow).
            try q.write { db in _ = try Meeting.modify(quit.id, in: db) { $0.endedAt = Date(); $0.durationMs = 90_000; $0.status = .processing } }
            let picked = Set(try q.read { db in try MeetingExport.unfinishedMeetings(db) }.map(\.title))
            check(picked == [withWav.title, crashed.title, quit.title], "launch pass picks WAV leftovers, recording and processing rows → \(picked.sorted())")
        } catch { check(false, "in-memory database: \(error)") }
        // A crash: no quit hook ran, so the row is still .recording and mic.wav was never closed.
        let crashDir = tmp.appendingPathComponent("crash", isDirectory: true)
        try? fm.createDirectory(at: crashDir, withIntermediateDirectories: true)
        let crashWav = crashDir.appendingPathComponent("mic.wav")
        makeUnfinalisedWAV(at: crashWav, seconds: 3)
        var cutoff = Meeting(); cutoff.status = .recording; cutoff.createdAt = day; cutoff.micAudioPath = crashWav.path
        MeetingExport.finishCutOff(&cutoff, lastSegmentEndMs: 1_500)
        check(cutoff.status == .processing && cutoff.durationMs == 3_000 && cutoff.endedAt == day.addingTimeInterval(3),
              "crash: duration from the unclosed WAV (\(cutoff.durationMs) ms), ended, marked for summary")
        var noWav = Meeting(); noWav.status = .recording; noWav.createdAt = day
        MeetingExport.finishCutOff(&noWav, lastSegmentEndMs: 61_000)
        check(noWav.durationMs == 61_000 && noWav.status == .processing, "crash without WAVs: duration from the last segment")
        var finished = Meeting(); finished.status = .done; finished.durationMs = 5_000
        MeetingExport.finishCutOff(&finished, lastSegmentEndMs: 99_000)
        check(finished.durationMs == 5_000 && finished.status == .done, "a finished meeting is left alone")

        print("\n== Folder names in bytes")
        let cjk = MeetingExport.folderName(date: day, title: String(repeating: "会議の議事録", count: 20))
        let family = "👨‍👩‍👧‍👦"
        let emoji = MeetingExport.folderName(date: day, title: String(repeating: family, count: 30))
        print("  CJK \(cjk.utf8.count) bytes, emoji \(emoji.utf8.count) bytes")
        check(cjk.utf8.count <= MeetingExport.maxNameBytes - 6 && String(repeating: "会議の議事録", count: 20).hasPrefix(cjk.dropFirst(11)),
              "CJK title capped by bytes on a character boundary")
        check(emoji.utf8.count <= MeetingExport.maxNameBytes - 6 && emoji.dropFirst(11).allSatisfy { $0 == Character(family) },
              "emoji title cut between whole emoji")
        let e1 = try? MeetingExport.createFolder(in: froot, date: day, title: String(repeating: family, count: 30))
        let e2 = try? MeetingExport.createFolder(in: froot, date: day, title: String(repeating: family, count: 30))
        check(e1 != nil && (e2?.lastPathComponent.hasSuffix(" (2)") ?? false) && (e2?.lastPathComponent.utf8.count ?? 999) <= MeetingExport.maxNameBytes,
              "duplicate with \" (2)\" still ≤ \(MeetingExport.maxNameBytes) bytes and created on disk")

        if benchMinutes > 0 { benchMix(minutes: benchMinutes, in: tmp) }
        print("\n\(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")")
    }

    /// A WAV as a crash leaves it: 16 kHz mono, `seconds` of tone written, copied while its writer is still open
    /// (so the header still says 0 bytes of data).
    private static func makeUnfinalisedWAV(at url: URL, seconds: Int) {
        let open = url.deletingPathExtension().appendingPathExtension("open.wav")
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        do {
            let w = try AVAudioFile(forWriting: open, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let b = AVAudioPCMBuffer(pcmFormat: w.processingFormat, frameCapacity: 16_000)!
            b.frameLength = 16_000
            for i in 0..<16_000 { b.floatChannelData![0][i] = 0.1 * sin(Float(i) * 0.17) }
            for _ in 0..<seconds { try w.write(from: b) }
            try FileManager.default.copyItem(at: open, to: url)
        } catch { print("FAIL make unfinalised WAV: \(error)") }
        try? FileManager.default.removeItem(at: open)
    }

    private static func writeSine(_ url: URL, rate: Double, channels: AVAudioChannelCount, interleaved: Bool,
                                  seconds: Double, hz: Double, amplitude: Float) {
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: channels, interleaved: interleaved)!
        guard let file = try? AVAudioFile(forWriting: url, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: interleaved) else { return }
        let total = Int(seconds * rate), block = Int(rate)
        var pos = 0
        while pos < total {
            let n = min(block, total - pos)
            let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(n))!
            buf.frameLength = AVAudioFrameCount(n)
            let ch = Int(channels)
            for i in 0..<n {
                let v = amplitude * Float(sin(2 * Double.pi * hz * Double(pos + i) / rate))
                for c in 0..<ch {
                    if interleaved { buf.floatChannelData![0][i * ch + c] = v } else { buf.floatChannelData![c][i] = v }
                }
            }
            try? file.write(from: buf)
            pos += n
        }
    }

    /// RMS of channel 0 between two times, for checking alignment and levels.
    private static func windowRMS(_ file: AVAudioFile) -> (Double, Double) -> Double {
        let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try? file.read(into: buf)
        let rate = file.processingFormat.sampleRate
        return { from, to in
            let a = Int(from * rate), b = min(Int(to * rate), Int(buf.frameLength))
            guard b > a, let d = buf.floatChannelData?[0] else { return 0 }
            var s = 0.0
            for i in a..<b { s += Double(d[i] * d[i]) }
            return (s / Double(b - a)).squareRoot()
        }
    }

    private static func benchMix(minutes: Int, in tmp: URL) {
        print("\n== Bench: \(minutes) min")
        let dir = tmp.appendingPathComponent("bench", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mic = dir.appendingPathComponent("mic.wav"), sys = dir.appendingPathComponent("system.wav")
        writeSine(mic, rate: 16_000, channels: 1, interleaved: false, seconds: Double(minutes * 60), hz: 300, amplitude: 0.05)
        writeSine(sys, rate: 48_000, channels: 2, interleaved: true, seconds: Double(minutes * 60), hz: 500, amplitude: 0.3)
        let inBytes = [mic, sys].compactMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int }.reduce(0, +)
        let t0 = Date()
        let r = MeetingExport.saveAudio(mic: mic, system: sys, folder: dir)
        let secs = Date().timeIntervalSince(t0)
        var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
        let m4a = dir.appendingPathComponent(MeetingExport.audioName)
        let outBytes = (try? FileManager.default.attributesOfItem(atPath: m4a.path)[.size] as? Int) ?? 0
        let outSecs = (try? AVAudioFile(forReading: m4a)).map(MeetingExport.seconds) ?? 0
        print(String(format: "  %@: %.1f s for %d MB of WAV → %.1f MB, %.1f s m4a; peak RSS %.0f MB",
                     "\(r)", secs, inBytes / 1_000_000, Double(outBytes) / 1_000_000, outSecs, Double(usage.ru_maxrss) / 1_048_576))
    }
}
