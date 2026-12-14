import Foundation
import AVFoundation
import os
import CoreGraphics
import Carbon.HIToolbox

/// Developer self-tests: `FreeFlow --test-speech file.wav`, `FreeFlow --test-claude "text"`, `FreeFlow --test-context`.
enum SelfTest {
    static var isRequested: Bool {
        let args = CommandLine.arguments
        return args.count >= 2 && args[1].hasPrefix("--test-")
    }

    static func runIfRequested() -> Bool {
        guard isRequested else { return false }
        let args = CommandLine.arguments
        // Offline tests keep their files (log, and the database if anything opens it) out of the real support folder.
        if ["--test-hotkeys", "--test-fallback", "--test-local-cleanup"].contains(args[1]) {
            AppPaths.support = FileManager.default.temporaryDirectory.appendingPathComponent("FreeFlow-selftest", isDirectory: true)
        }
        let sem = DispatchSemaphore(value: 0)
        setvbuf(stdout, nil, _IONBF, 0)
        Task.detached {
            switch args[1] {
            case "--test-speech":
                await testSpeech(path: args.count > 2 ? args[2] : "")
            case "--test-claude":
                await testClaude(text: args.count > 2 ? args[2] : "um so I I think we should uh meet at two actually three tomorrow and bring the the report")
            case "--test-cleanup":
                await testCleanup(path: args.count > 2 ? args[2] : "", thinking: args.count > 3 ? args[3] : "off",
                                  effort: args.count > 4 ? args[4] : "low", style: args.count > 5 ? args[5] : "casual",
                                  model: args.count > 6 ? args[6] : Settings.shared.cleanupModel)
            case "--test-local-cleanup":
                testLocalCleanup(path: args.count > 2 ? args[2] : "")
            case "--test-fallback":
                await testFallback()
            case "--test-command":
                await testCommand(instruction: args.count > 2 ? args[2] : "make this into an email",
                                  selected: args.count > 3 ? args[3] : "So you did it all during a class period as well? It was really cool.",
                                  model: args.count > 4 ? args[4] : Settings.shared.commandModel)
            case "--test-transform":
                let key = args.count > 2 ? args[2] : "polish"
                let text = args.count > 3 ? args[3] : "so basically what i'm thinking is we should probably just like go ahead and build the thing and see what happens, and then if it doesn't work we can always, you know, go back and change it, i mean it's not like we have a ton of time anyway so"
                guard let t = Database.shared.transforms().first(where: { $0.builtInKey == key || $0.name.lowercased() == key.lowercased() }) else { print("no transform", key); break }
                let t0 = Date()
                do {
                    let out = try await TransformController.applyTransform(t, to: text, ctx: nil)
                    print("TRANSFORM \(t.name) (\(String(format: "%.2f", Date().timeIntervalSince(t0)))s)\nIN:  \(text)\nOUT: \(out)")
                } catch { print("ERROR:", error) }
            case "--test-import":
                print("available:", WisprImport.isAvailable)
                let r = WisprImport.run()
                print(r)
                print("dictionary now:", Database.shared.activeDictionary().map { "\($0.phrase)\($0.replacement.map { " → " + $0 } ?? "")" })
            case "--test-hotkeys":
                testHotkeys()
            case "--test-meeting-export":
                testMeetingExport(benchMinutes: args.count > 2 ? Int(args[2]) ?? 0 : 0)
            case "--test-context":
                // Main thread is blocked by the semaphore; AX calls are fine from this thread.
                let ctx = ContextReader.capture(readText: true)
                print("app:", ctx.appName ?? "?", "(\(ctx.appBundleID ?? "?"))")
                print("url:", ctx.url ?? "-")
                print("title:", ctx.windowTitle ?? "-")
                print("category:", ctx.category.rawValue, " style:", Settings.shared.style(for: ctx.category).rawValue)
                print("focused:", ctx.hasFocusedElement, " role:", ctx.elementRole ?? "-", " editable:", ctx.isEditable, " secure:", ctx.isSecureField)
                print("field empty:", ctx.fieldIsEmpty, " selection:", ctx.selectionRange.map { "\($0)" } ?? "-")
                print("textBefore(tail):", (ctx.textBefore ?? "").suffix(100).replacingOccurrences(of: "\n", with: "⏎"))
                print("textAfter(head):", (ctx.textAfter ?? "").prefix(60).replacingOccurrences(of: "\n", with: "⏎"))
                print("screenNames:", ctx.screenNames.prefix(25))
            default:
                print("unknown test")
            }
            sem.signal()
        }
        sem.wait()
        return true
    }

    static func testSpeech(path: String) async {
        do {
            print("asset status:", await SpeechEngine.assetStatus())
            let ok = try await SpeechEngine.ensureAssets { p in print(String(format: "download %.0f%%", p * 100)) }
            print("assets ready:", ok)
            let session = SpeechSession(contextualStrings: SpeechSession.builtInHints + ["Wispr", "Alex Rivera"], timeIndexed: true)
            let format = await session.bestFormat()
            print("format:", format)
            let t0 = Date()
            try await session.start()
            print("started in", Date().timeIntervalSince(t0))
            print("step: open file")
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
            print("file format:", file.processingFormat, "frames:", file.length)
            let conv = AVAudioConverter(from: file.processingFormat, to: format)!
            print("step: converter ok")
            while true {
                guard let inBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else { break }
                if file.framePosition >= file.length { break }
                do { try file.read(into: inBuf) } catch { break }
                if inBuf.frameLength == 0 { break }
                let ratio = format.sampleRate / file.processingFormat.sampleRate
                let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(inBuf.frameLength) * ratio) + 32)!
                var consumed = false
                conv.convert(to: out, error: nil) { _, st in
                    if consumed { st.pointee = .noDataNow; return nil }
                    consumed = true; st.pointee = .haveData; return inBuf
                }
                session.feed(out)
            }
            print("step: fed all audio")
            let t1 = Date()
            let text = await session.finish()
            print("TRANSCRIPT (\(String(format: "%.2f", Date().timeIntervalSince(t1)))s finalize):", text)
            print("segments:", await session.segments)
        } catch { print("ERROR:", error) }
    }

    /// Runs every case in a JSON file through the cleanup prompt and prints output vs expected, latency and similarity.
    static func testCleanup(path: String, thinking: String, effort: String, style: String, model: String) async {
        guard let data = FileManager.default.contents(atPath: path),
              let cases = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] else { print("bad cases file"); return }
        print("config: thinking=\(thinking) effort=\(effort) model=\(model)")
        var totalSim = 0.0, totalLat = 0.0, cost = 0.0, exact = 0
        var exactByTag: [String: Int] = [:]
        // Your own dictionary, so eval cases with names and product terms behave like real dictations.
        let dictionary = Database.shared.activeDictionary().filter { !$0.isSnippet }.map { $0.phrase }.joined(separator: "; ")
        for (i, c) in cases.enumerated() {
            let raw = c["raw"] ?? "", expect = c["expect"] ?? ""
            let level = CleanupLevel(rawValue: c["level"] ?? "") ?? .light
            let user = "<context>\nAPP: Claude (com.anthropic.claudefordesktop)\nCATEGORY: \(c["category"] ?? "ai")\nSTYLE: \(style)\nCLEANUP LEVEL: \(level.rawValue)\nUSER NAME: \(Settings.shared.userFirstName) \(Settings.shared.userLastName)\nFIELD IS EMPTY: true\nUSER DICTIONARY: \(dictionary)\n</context>\n\n<transcript>\n\(raw)\n</transcript>"
            let t0 = Date()
            do {
                let r = try await ClaudeClient.shared.send(.init(model: model,
                    system: Prompts.cleanupSystem(level: level), userContent: user, maxTokens: 2048, effort: effort,
                    disableThinking: thinking == "off", timeout: 60), feature: "evaltest")
                let lat = Date().timeIntervalSince(t0)
                // Score what the app would paste: a chat-style reply falls back to the local cleaner, stray em dashes go.
                let got = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let pasted = TextProcessor.looksLikeAssistantReply(got, transcript: raw)
                    ? LocalCleaner.clean(raw) : TextProcessor.removeUnrequestedEmDashes(got, transcript: raw)
                // "listStyle": "any" scores list structure only: "- " bullets and "1. " numbers count as the same.
                let anyStyle = c["listStyle"] == "any"
                let unmark = { (s: String) in anyStyle ? s.replacingOccurrences(of: "(?m)^(- |\\d+\\. )", with: "• ", options: .regularExpression) : s }
                let sim = TextProcessor.similarity(unmark(expect), unmark(pasted))
                totalSim += sim; totalLat += lat
                if unmark(pasted) == unmark(expect.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    exact += 1
                    exactByTag[c["tag"] ?? "untagged", default: 0] += 1
                }
                cost += ClaudePricing.cost(model: model, usage: r.usage)
                print("\n#\(i) sim=\(String(format: "%.2f", sim)) \(String(format: "%.2f", lat))s  (in \(r.usage.inputTokens) cached \(r.usage.cacheReadTokens) out \(r.usage.outputTokens))")
                print("RAW:    \(raw)")
                print("EXPECT: \(expect)")
                print("GOT:    \(r.text)")
                if pasted != got { print("PASTED: \(pasted)") }
            } catch { print("#\(i) ERROR: \(error)") }
        }
        print(String(format: "\nAVG similarity %.3f  avg latency %.2fs  total cost $%.5f", totalSim / Double(cases.count), totalLat / Double(cases.count), cost))
        print("exact matches: \(exact)/\(cases.count)")
        let totals = Dictionary(grouping: cases, by: { $0["tag"] ?? "untagged" }).mapValues(\.count)
        print("exact by tag: " + totals.keys.sorted().map { "\($0) \(exactByTag[$0, default: 0])/\(totals[$0]!)" }.joined(separator: ", "))
    }

    /// Tags the on-device cleaner must always get right; the rest (lists, restatements, …) are Claude's job.
    static let requiredLocalTags: Set<String> = ["backtrack", "cancel", "filler", "stutter", "keep", "adversarial"]

    /// Offline: runs every case through `LocalCleaner` and prints pass/fail (exact match after trimming) and similarity.
    static func testLocalCleanup(path: String) {
        guard let data = FileManager.default.contents(atPath: path),
              let cases = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] else { print("bad cases file"); return }
        var passed = 0, requiredPassed = 0, requiredTotal = 0, emDashes = 0, totalSim = 0.0
        var byTag: [String: (pass: Int, total: Int)] = [:]
        for (i, c) in cases.enumerated() {
            // "expectLocal" is what the on-device cleaner should produce when it differs from the Claude target
            // (it leaves number words as spoken).
            let raw = c["raw"] ?? "", expect = (c["expectLocal"] ?? c["expect"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let tag = c["tag"] ?? "-"
            let got = LocalCleaner.clean(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            let ok = got == expect
            let sim = TextProcessor.similarity(expect, got)
            totalSim += sim
            if got.contains("—") { emDashes += 1 }
            if ok { passed += 1 }
            if requiredLocalTags.contains(tag) { requiredTotal += 1; if ok { requiredPassed += 1 } }
            byTag[tag, default: (0, 0)].total += 1
            if ok { byTag[tag]!.pass += 1 }
            print("#\(i) \(ok ? "PASS" : "FAIL") [\(tag)] sim=\(String(format: "%.2f", sim))")
            if !ok {
                print("  RAW:    \(raw.debugDescription)")
                print("  EXPECT: \(expect.debugDescription)")
                print("  GOT:    \(got.debugDescription)")
            }
        }
        print("\nby tag:", byTag.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.pass)/\($0.value.total)" }.joined(separator: ", "))
        print(String(format: "AVG similarity %.3f", totalSim / Double(max(cases.count, 1))))
        print("required (\(requiredLocalTags.sorted().joined(separator: ", "))): \(requiredPassed)/\(requiredTotal)")
        print("em dashes in output: \(emDashes)")
        print("PASSED \(passed)/\(cases.count)")
    }

    /// Offline: exercises `CleanupFallback.race` with fake Claude clients (fast, failing, no key, too slow).
    static func testFallback() async {
        struct Fake: Error {}
        for words in [10, 74, 75, 150, 300, 1000] {
            print("deadline for \(words) words: \(CleanupFallback.deadline(words: words))")
        }
        let deadline = CleanupFallback.deadline(words: 10)
        func report<T>(_ name: String, _ o: CleanupFallback.Outcome<T>, _ t0: ContinuousClock.Instant) {
            let label: String
            switch o {
            case .value(let v): label = "value(\(v))"
            case .failed(let e): label = "failed(\(e))"
            case .timedOut: label = "timedOut"
            }
            print("\(name): \(label) after \(ContinuousClock.now - t0)")
        }
        var t0 = ContinuousClock.now
        report("fast client  ", await CleanupFallback.race(deadline) { try await Task.sleep(for: .milliseconds(200)); return "claude" }, t0)
        t0 = .now
        report("network error", await CleanupFallback.race(deadline) { () async throws -> String in throw ClaudeError.network(Fake()) }, t0)
        t0 = .now
        report("no API key   ", await CleanupFallback.race(deadline) { () async throws -> String in throw ClaudeError.noAPIKey }, t0)

        // A slow client that ignores cancellation and answers after 5 s: the race must return once, at the deadline.
        let lateAnswers = OSAllocatedUnfairLock(initialState: 0)
        t0 = .now
        let slow = await CleanupFallback.race(deadline) { () async throws -> String in
            let end = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(100)) }
            lateAnswers.withLock { $0 += 1 }
            return "late claude"
        }
        report("slow client  ", slow, t0)
        if case .timedOut = slow { print("  pastes:", LocalCleaner.clean("um let's meet at two actually three").debugDescription) }
        try? await Task.sleep(for: .seconds(3))
        print("  3 s later the slow client finished \(lateAnswers.withLock { $0 }) time(s); its answer was dropped (a second resume would have trapped)")

        // A slow 600-word dictation gets the scaled budget (8 s), not 3 s.
        t0 = .now
        report("slow, 600 words", await CleanupFallback.race(CleanupFallback.deadline(words: 600)) { () async throws -> String in
            try await Task.sleep(for: .seconds(6)); return "claude"
        }, t0)

        var failures = 0
        func check(_ label: String, _ ok: Bool, _ detail: String) {
            if !ok { failures += 1 }
            print("  \(ok ? "PASS" : "FAIL") \(label) → \(detail)")
        }
        print("\nwhole-dictation cancel (paste nothing) vs everything else (paste local cleanup, or the transcript if that is empty):")
        for (raw, cancels) in [("Add the logo to the header and, scratch that.", true), ("scratch that", true), ("Hold on. Scratch that.", true),
                               ("Ask Priya for the slides. Never mind.", true), ("um", false), ("Never mind.", false),
                               ("Make it blue. Scratch that, make it green.", false), ("I told him never mind", false),
                               ("The song is called Never Mind", false), ("She said “scratch that” in the meeting", false),
                               ("I'll scratch that idea, it's bad", false)] {
            let cue = LocalCleaner.wholeCancelCue(raw)
            check(raw.debugDescription, (cue != nil) == cancels, "cue=\(cue ?? "-") local=\(LocalCleaner.clean(raw).debugDescription)")
        }
        print("\npreamble detector (output, raw transcript):")
        for (out, said, flag) in [("I'm not able to tell whether this is a request. Send the invoice for $300.", "send the invoice", true),
                                  ("Here's the cleaned text: Send it.", "send it", true),
                                  ("As an AI, I can't help with that.", "help me with that", true),
                                  ("I'm sorry, but I can't help with that.", "two things before you leave", true),
                                  ("Since the speaker gave no lead-in, here is the list.\n\n1. Update the docs.", "number one update the docs", true),
                                  ("This is an AI prompt with a list of shopping items, so I'll format it as a lead-in and list.\n\n- Bananas", "grab some bananas", true),
                                  ("Tell Sam I'll be late.\n\nWait, I need to correct that. The cleaned output is:\n\nI'll tell him myself.", "tell Sam I'll be late never mind I'll tell him myself", true),
                                  ("I need to correct that.", "I need to correct that", false),
                                  ("Send me the transcript.", "send me the um transcript", false),
                                  ("I'm sorry, I missed your call.", "I'm uh sorry I missed your call", false),
                                  ("I can't make it Friday.", "I uh can't make it Friday", false),
                                  ("Sorry I'm late.", "sorry I'm late", false),
                                  ("Can you format it as a table?", "can you format it as a table", false),
                                  ("The speaker was great.", "the speaker was great", false),
                                  ("Sure, Tuesday works.", "sure tuesday works", false), ("Certainly not.", "uh certainly not", false),
                                  ("Surely you know.", "surely you know", false),
                                  ("Send the invoice for $300.", "send the invoice for three hundred dollars", false),
                                  ("Here's the plan for tomorrow.", "okay so here's the plan for tomorrow", false),
                                  ("Sure thing, see you then.", "yeah sure thing see you then", false),
                                  ("I can't make it Friday.", "so I can't make it Friday", false),
                                  ("I can't come.", "I cannot come", false)] {
            check("\(out.debugDescription) / \(said.debugDescription)", TextProcessor.looksLikeAssistantReply(out, transcript: said) == flag, "\(flag ? "flagged" : "kept")")
        }
        print("\nem dash post-pass (output, raw transcript):")
        for (out, said, want) in [("The plan — if it works — saves a week.", "the plan if it works saves a week", "The plan, if it works, saves a week."),
                                  ("Open 9—5 on weekdays.", "open nine to five", "Open 9–5 on weekdays."),
                                  ("Open Monday—Friday.", "open monday through friday", "Open Monday–Friday."),
                                  ("Pros:\n— fast\n— cheap", "pros fast cheap", "Pros:\n- fast\n- cheap"),
                                  ("I need to — run.", "I need to dash to the store", "I need to, run."),
                                  ("A well-known 9–5 job.", "a well known nine to five job", "A well-known 9–5 job."),
                                  ("Fast — cheap.", "fast em dash cheap", "Fast — cheap."),
                                  ("Fast — cheap.", "fast m dash cheap", "Fast — cheap.")] {
            let got = TextProcessor.removeUnrequestedEmDashes(out, transcript: said)
            check(out.debugDescription, got == want, got.debugDescription)
        }
        print("\nchecks failed: \(failures)")
    }

    /// Offline: feeds synthetic key sequences through HotkeyManager's pure decisions (the same code the event tap runs)
    /// and checks what is emitted and what reaches the front app. The controller's reaction needs a mic; see CONTRIBUTING.
    static func testHotkeys() {
        // The real support folder must come out untouched: no database opened (its init runs migrations), no log line.
        let fm = FileManager.default
        let realDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("FreeFlow")
        func snapshot() -> [String: Date] {
            let names = (try? fm.contentsOfDirectory(atPath: realDir.path)) ?? []
            return Dictionary(uniqueKeysWithValues: names.filter { $0 != "freeflow.log" }.map {
                ($0, (try? fm.attributesOfItem(atPath: realDir.appendingPathComponent($0).path)[.modificationDate] as? Date) ?? .distantPast)
            })
        }
        let before = snapshot()
        struct Tap {
            var fnDown = false, isCapturing = false, lastFnUpAt: CFAbsoluteTime = 0, now: CFAbsoluteTime = 1000
            var transforms: [(flags: CGEventFlags, keyCode: Int, id: String)] = []
            var events: [HotkeyEvent] = [], passed: [String] = [], swallowed: [String] = []
            mutating func wait(_ s: Double) { now += s }
            mutating func fn(_ down: Bool, _ extra: CGEventFlags = []) {
                if let e = HotkeyManager.fnFlagsEvent(flags: down ? extra.union(.maskSecondaryFn) : extra, fnDown: fnDown) {
                    fnDown = e != .fnUp
                    if e == .fnUp { lastFnUpAt = now }
                    events.append(e)
                }
            }
            /// A key press. macOS puts the Fn flag on every F-key event, Fn held or not, so the tests do too.
            mutating func key(_ code: Int, _ name: String, _ flags: CGEventFlags = []) {
                let f = HotkeyManager.fKeys.contains(code) ? flags.union(.maskSecondaryFn) : flags
                let d = HotkeyManager.keyDownDecision(keyCode: code, flags: f, fnDown: fnDown, isCapturing: isCapturing,
                                                      swallowFn: true, sinceFnUp: now - lastFnUpAt, transforms: transforms)
                if let e = d.emit { events.append(e) }
                let up = HotkeyManager.keyUpPasses(keyCode: code, fnDown: fnDown, swallowFn: true, sinceFnUp: now - lastFnUpAt)
                if d.route == .pass { passed.append(name) } else { swallowed.append(name) }
                if d.route == .pass && !up { swallowed.append("\(name) keyUp") }   // a key that went down must come back up
                wait(0.01)
            }
            mutating func take() -> (events: [HotkeyEvent], passed: [String], swallowed: [String]) {
                defer { events = []; passed = []; swallowed = [] }
                return (events, passed, swallowed)
            }
        }
        var failures = 0
        func check(_ label: String, _ got: (events: [HotkeyEvent], passed: [String], swallowed: [String]),
                   events: [HotkeyEvent], passed: [String], swallowed: [String] = []) {
            let ok = got.events == events && got.passed == passed && got.swallowed == swallowed
            if !ok { failures += 1 }
            print("\(ok ? "PASS" : "FAIL") \(label)")
            if !ok { print("  got events=\(got.events) passed=\(got.passed) swallowed=\(got.swallowed)") }
        }
        let down = HotkeyEvent.fnDown(ctrlHeld: false, optionHeld: false)
        var t = Tap()

        t.fn(true); t.isCapturing = true; t.wait(1.5); t.fn(false); t.isCapturing = false; t.wait(1)
        check("Fn hold", t.take(), events: [down, .fnUp], passed: [])

        t.fn(true); t.isCapturing = true; t.wait(0.4); t.key(kVK_F4, "F4"); t.isCapturing = false; t.fn(false); t.wait(1)
        check("Fn+F4 passes F4 through, Fn still reported", t.take(), events: [down, .fnKeyPassThrough, .fnUp], passed: ["F4"])

        t.fn(true); t.key(kVK_F4, "F4"); t.key(kVK_F4, "F4"); t.wait(0.5); t.key(kVK_F4, "F4"); t.key(kVK_F2, "F2"); t.fn(false); t.wait(1)
        check("Fn held, F4 ×3 then F2", t.take(), events: [down] + Array(repeating: .fnKeyPassThrough, count: 4) + [.fnUp],
              passed: ["F4", "F4", "F4", "F2"])

        t.fn(true); t.key(kVK_F4, "F4"); t.fn(false); t.wait(1); t.fn(true); t.wait(2); t.key(kVK_ANSI_A, "a"); t.fn(false); t.wait(1)
        check("Fn+F4, release, then plain Fn hold", t.take(), events: [down, .fnKeyPassThrough, .fnUp, down, .fnUp], passed: ["F4", "a"])

        t.key(kVK_F4, "F4"); t.key(kVK_F12, "F12"); t.key(kVK_F20, "F20")
        check("F-keys without Fn (Fn flag set by macOS) are untouched", t.take(), events: [], passed: ["F4", "F12", "F20"])

        t.isCapturing = true   // hands-free: recording, Fn up
        t.key(kVK_F4, "F4"); t.fn(true); t.key(kVK_F4, "F4"); t.fn(false); t.wait(1); t.key(kVK_Escape, "Esc")
        t.isCapturing = false
        check("hands-free: F4, then Fn+F4, then Esc", t.take(),
              events: [.otherKeyDown, down, .fnKeyPassThrough, .fnUp, .escape], passed: ["F4", "F4"], swallowed: ["Esc"])

        t.fn(true); t.isCapturing = true; t.key(kVK_Space, "Space"); t.fn(false); t.wait(1); t.isCapturing = false
        check("Fn+Space", t.take(), events: [down, .spaceWhileFn, .fnUp], passed: [], swallowed: ["Space"])

        t.fn(true); t.isCapturing = true; t.key(kVK_Space, "Space"); t.key(kVK_F4, "F4"); t.fn(false); t.wait(1); t.isCapturing = false
        check("Fn+Space then F4 on the same hold", t.take(), events: [down, .spaceWhileFn, .fnKeyPassThrough, .fnUp],
              passed: ["F4"], swallowed: ["Space"])

        t.fn(true, .maskControl); t.fn(false); t.wait(1); t.fn(true, .maskAlternate); t.fn(false); t.wait(1)
        check("Fn+Ctrl, Fn+Option", t.take(), events: [.fnDown(ctrlHeld: true, optionHeld: false), .fnUp,
                                                          .fnDown(ctrlHeld: false, optionHeld: true), .fnUp], passed: [])

        t.transforms = [(.maskAlternate, kVK_ANSI_1, "polish"), ([], kVK_F5, "f5")]
        t.key(kVK_ANSI_V, "⌘⌃V", [.maskCommand, .maskControl]); t.key(kVK_ANSI_C, "⌘⌃C", [.maskCommand, .maskControl])
        t.key(kVK_ANSI_N, "⌥N", .maskAlternate); t.key(kVK_ANSI_1, "⌥1", .maskAlternate); t.key(kVK_F5, "F5")
        t.fn(true); t.key(kVK_F5, "F5"); t.fn(false); t.wait(1); t.key(kVK_Escape, "Esc")
        check("shortcuts; Fn+F5 beats an F5 transform; Esc passes when idle", t.take(),
              events: [.pasteLast, .copyLast, .startMeeting, .transform("polish"), .transform("f5"), down, .fnKeyPassThrough, .fnUp],
              passed: ["F5", "Esc"], swallowed: ["⌘⌃V", "⌘⌃C", "⌥N", "⌥1", "F5"])

        t.fn(true); t.fn(false); t.key(179, "Globe"); t.key(kVK_ANSI_A, "a")
        check("Globe event and a key right after Fn up are swallowed", t.take(), events: [down, .fnUp], passed: [], swallowed: ["Globe", "a"])

        // The tap's call site logs a swallowed key; under a self-test that line must land in the temp log only.
        let marker = "selftest-\(UUID().uuidString)"
        Log.write(marker); Log.flush()
        let realLog = (try? String(contentsOf: realDir.appendingPathComponent("freeflow.log"), encoding: .utf8)) ?? ""
        let tempLog = (try? String(contentsOf: Log.url, encoding: .utf8)) ?? ""
        let untouched = !Log.url.path.hasPrefix(realDir.path) && tempLog.contains(marker) && !realLog.contains(marker)
            && snapshot() == before
        if !untouched { failures += 1 }
        print("\(untouched ? "PASS" : "FAIL") real support folder untouched (log → \(Log.url.path))")

        print("\nchecks failed: \(failures)")
    }

    static func testClaude(text: String) async {
        print("key present:", Settings.shared.hasAPIKey)
        var ctx = InsertionContext()
        ctx.appName = "Mail"; ctx.appBundleID = "com.apple.mail"; ctx.category = .email; ctx.hasFocusedElement = true
        ctx.screenNames = ["Jordan Lee"]
        let dictionary = Database.shared.activeDictionary()
        let t0 = Date()
        let user = "<context>\nAPP: Mail\nCATEGORY: email\nSTYLE: formal\nCLEANUP LEVEL: light\nUSER NAME: \(Settings.shared.userFirstName) \(Settings.shared.userLastName)\nFIELD IS EMPTY: true\nNAMES VISIBLE ON SCREEN: Jordan Lee\nUSER DICTIONARY: \(dictionary.map { $0.phrase }.joined(separator: "; "))\n</context>\n\n<transcript>\n\(text)\n</transcript>"
        do {
            let r = try await ClaudeClient.shared.send(.init(model: Settings.shared.cleanupModel,
                system: Prompts.cleanupSystem(level: .light), userContent: user, maxTokens: 2048, effort: "low", disableThinking: true, timeout: 30), feature: "test")
            print("latency: \(String(format: "%.2f", Date().timeIntervalSince(t0)))s  usage: \(r.usage)  cost: $\(ClaudePricing.cost(model: Settings.shared.cleanupModel, usage: r.usage))")
            print("OUTPUT:\n\(r.text)")
        } catch { print("ERROR:", error) }
    }

    /// Same request shape as Command Mode (structured output, thinking off) against the configured command model.
    static func testCommand(instruction: String, selected: String, model: String) async {
        let user = "<context>\nAPP: Claude, CATEGORY: ai\nUSER NAME: \(Settings.shared.userFirstName) \(Settings.shared.userLastName)\nSELECTED TEXT:\n\(selected)\nFULL FIELD CONTENTS:\n\(selected)\n</context>\n\n<instruction>\n\(instruction)\n</instruction>"
        let t0 = Date()
        do {
            let r = try await ClaudeClient.shared.send(.init(model: model, system: Prompts.commandSystem(), userContent: user,
                maxTokens: 8192, effort: "low", disableThinking: true, jsonSchema: Prompts.commandSchema, timeout: 30), feature: "test")
            print("model: \(model)  latency: \(String(format: "%.2f", Date().timeIntervalSince(t0)))s  cost: $\(ClaudePricing.cost(model: model, usage: r.usage))")
            print("OUTPUT:\n\(r.text)")
        } catch { print("ERROR:", error) }
    }
}
