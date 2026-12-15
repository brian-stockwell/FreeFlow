import Foundation
import AppKit
import AVFoundation
import Observation

/// The state machine behind the hotkeys: record → transcribe → (Claude) → paste.
@MainActor
@Observable
final class DictationController {
    static let shared = DictationController()

    enum State: Equatable {
        case idle
        case recording
        case processing
    }

    /// What the controller is really doing. `state` is what the user sees.
    private var phase: State = .idle
    /// What the menu bar, Flow Bar and status show: idle until a recording is announced, about 0.2 s after Fn goes down,
    /// so Fn+F-key (Excel's Fn+F4) never shows a recording.
    var state: State { phase == .recording && announceWork != nil ? .idle : phase }
    /// Recording or processing, announced or not (for features that must not start on top of a dictation).
    var isBusy: Bool { phase != .idle }
    private(set) var mode: DictationMode = .clean
    private(set) var handsFree = false
    private(set) var level: Float = 0
    private(set) var liveText = ""
    private(set) var recordingStart: Date?
    private(set) var lastPastedText: String?
    private(set) var lastError: String?
    var hotkeysPaused = false { didSet { HotkeyManager.shared.swallowFn = !hotkeysPaused } }

    private var recorder: AudioRecorder?
    private var session: SpeechSession?
    private var contextTask: Task<InsertionContext, Never>?
    private var pendingFinish: DispatchWorkItem?
    private var fnDownAt: Date?
    private var handsFreeSince: Date?
    private var maxDurationTimer: Timer?
    private var warnTimer: Timer?
    private var currentAudioURL: URL?
    private var keyPressesSinceStart = 0
    /// Incremented every time a recording is finalized; a processing task whose generation is stale drops its result.
    private var generation = 0
    private var lastShortTapEndedAt: Date?
    /// What the current Fn press is doing, so an F-key pressed during it (Excel's Fn+F4) can step aside. Set on Fn down,
    /// back to `.normal` on Fn up.
    private enum FnPress {
        case normal
        case passThrough       // an F-key came: the press belongs to the front app; its Fn up is ignored
        case stopOnRelease     // pressed during hands-free: stop on Fn up, unless an F-key comes first
        case startedHandsFree  // this press started or locked in hands-free (double-tap, Fn+Space): an F-key discards it
    }
    private var fnPress = FnPress.normal
    /// The start sound and the Flow Bar's recording look wait this long after Fn goes down, so Fn+F-key stays invisible.
    /// The mic starts at once (holding it back would clip the first word).
    private static let announceDelay: TimeInterval = 0.2
    /// Pending while a new recording hasn't been announced yet.
    private var announceWork: DispatchWorkItem?
    private var processingSince: Date?
    /// How long to wait for the on-device transcriber to wrap up before using the live text instead.
    private static let transcriberTimeout: Duration = .seconds(10)
    /// After this long in `.processing`, an Fn press means "stop waiting".
    private static let abandonProcessingAfter: TimeInterval = 8

    private init() {}

    // MARK: - Lifecycle

    func setLastPasted(_ text: String) { lastPastedText = text }

    func start() {
        HotkeyManager.shared.handler = { [weak self] e in self?.handle(e) }
        TransformController.shared.reloadShortcuts()
        if !HotkeyManager.shared.start() {
            lastError = "Could not install the global hotkey listener. Grant Accessibility permission and relaunch."
            Log.write("hotkeys: tap creation FAILED (accessibility trusted: \(Permissions.accessibilityGranted))")
        }
        Task { await SpeechEngine.warmUp() }
    }

    func restartHotkeys() {
        HotkeyManager.shared.stop()
        _ = HotkeyManager.shared.start()
    }

    // MARK: - Hotkey events

    private func handle(_ e: HotkeyEvent) {
        if hotkeysPaused { return }
        switch e {
        case .fnDown(let ctrl, let opt):
            keyPressesSinceStart = 0
            fnPress = .normal
            // Plain Fn = cleaned (Wispr's default), Fn+Ctrl = raw, Fn+Option = Command Mode.
            let m: DictationMode = opt && Settings.shared.commandModeEnabled ? .command : (ctrl ? .raw : .clean)
            // A second tap shortly after a short tap = double-tap, even if the first tap already finalized.
            if phase != .recording, let t = lastShortTapEndedAt, Date().timeIntervalSince(t) < 0.7 {
                lastShortTapEndedAt = nil
                generation += 1            // discard the short tap's in-flight result
                phase = .idle
                fnDownAt = Date()
                beginRecording(mode: m, handsFree: true)
                handsFreeSince = Date()
                fnPress = .startedHandsFree
                Log.write("double-tap → hands-free (takeover)")
                return
            }
            switch phase {
            case .idle:
                fnDownAt = Date()
                beginRecording(mode: m, handsFree: false)
            case .recording:
                if handsFree {
                    // Hands-free: a Fn press finishes on release (Esc cancels), so Fn+F-key can pass through instead.
                    fnPress = .stopOnRelease
                } else if pendingFinish != nil {
                    // Second tap within 0.5 s → lock into hands-free.
                    lockHandsFree()
                    Log.write("double-tap → hands-free")
                } else {
                    // Still recording with no Fn release seen, so the release got lost. Fn must always be able to stop it.
                    Log.write("Fn pressed again without a release → finishing")
                    finishAndProcess()
                }
            case .processing:
                if let since = processingSince, Date().timeIntervalSince(since) > Self.abandonProcessingAfter {
                    abandonProcessing()
                }
            }
        case .fnUp:
            let press = fnPress
            fnPress = .normal
            if press == .passThrough { return }
            if press == .stopOnRelease {
                if phase == .recording && handsFree { finishAndProcess() }
                return
            }
            guard phase == .recording, !handsFree else { return }
            let held = fnDownAt.map { Date().timeIntervalSince($0) } ?? 1
            if Settings.shared.handsFreeDoubleTap && held < 0.6 { lastShortTapEndedAt = Date() }
            if Settings.shared.handsFreeDoubleTap && held < 0.6 {
                // Short tap: wait for a possible second tap (double-tap = hands-free) before finalizing.
                let work = DispatchWorkItem { [weak self] in
                    self?.pendingFinish = nil
                    self?.finishAndProcess()
                }
                pendingFinish = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
            } else {
                finishAndProcess()
            }
        case .ctrlDown:
            if phase == .recording && mode != .raw { mode = .raw; Sounds.play(.modeSwitch); Log.write("mode → raw") }
        case .optionDown:
            if phase == .recording && Settings.shared.commandModeEnabled && mode != .command { mode = .command; Sounds.play(.modeSwitch); Log.write("mode → command") }
        case .spaceWhileFn:
            if phase == .recording {
                if handsFree { finishAndProcess() }
                else { lockHandsFree() }
            }
        case .escape:
            cancel()
        case .pasteLast:
            if let t = lastPastedText {
                let ctx = ContextReader.capture(readText: false)
                _ = TextInserter.paste(t, context: ctx)
            }
        case .copyLast:
            if let t = lastPastedText { TextInserter.copyToClipboard(t); Notifier.notify("Copied last transcript") }
        case .startMeeting:
            MeetingRecorder.shared.toggle()
        case .meetingControlTap:
            if phase == .idle { MeetingRecorder.shared.switchKind() }
        case .fnKeyPassThrough:
            // Fn+F-key belongs to the front app. Every repeat while Fn stays down is a no-op; Fn up is consumed.
            if phase == .recording && (!handsFree || fnPress == .startedHandsFree) { cancel(silently: true) }
            fnPress = .passThrough
            lastShortTapEndedAt = nil   // so the next Fn press isn't read as the second half of a double-tap
        case .otherKeyDown:
            keyPressesSinceStart += 1   // informational only; other keys never cancel a dictation
        case .transform(let id):
            TransformController.shared.run(transformID: id)
        }
    }

    // MARK: - Recording

    func beginHandsFree(mode: DictationMode = .clean) {
        guard phase == .idle else { return }
        beginRecording(mode: mode, handsFree: true)
        handsFreeSince = Date()
        announceRecording()   // a click, not Fn: nothing to wait for
    }

    private func beginRecording(mode: DictationMode, handsFree: Bool) {
        guard phase == .idle else { return }
        self.mode = mode
        self.handsFree = handsFree
        self.liveText = ""
        self.lastError = nil
        self.level = 0
        phase = .recording
        recordingStart = Date()
        HotkeyManager.shared.isCapturing = true
        announceWork?.cancel()
        let announce = DispatchWorkItem { [weak self] in self?.announceRecording() }
        announceWork = announce
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.announceDelay, execute: announce)

        // Capture context off the main thread while the mic spins up.
        let readText = Settings.shared.contextAwareness || mode == .command
        contextTask = Task.detached(priority: .userInitiated) {
            await MainActor.run { ContextReader.capture(readText: readText) }
        }

        let dictionary = Database.shared.activeDictionary()
        var contextual = SpeechSession.builtInHints + dictionary.filter { !$0.isSnippet }.map { $0.replacement ?? $0.phrase }
        contextual.append(contentsOf: [Settings.shared.userFirstName, Settings.shared.userLastName].filter { !$0.isEmpty })

        let session = SpeechSession(contextualStrings: contextual, timeIndexed: false)
        self.session = session
        let audioURL = Database.shared.audioDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        currentAudioURL = audioURL

        let recorder = AudioRecorder()
        self.recorder = recorder
        recorder.onBuffer = { buf in session.feed(buf) }
        recorder.onLevel = { [weak self] l in
            DispatchQueue.main.async { self?.level = l }
        }
        recorder.onFailure = { [weak self, weak recorder] message in
            Task { @MainActor in
                guard let self, self.recorder === recorder, self.phase == .recording else { return }
                self.fail("Microphone error: \(message)")
            }
        }

        Task { [weak self] in
            guard let self else { return }
            let format = await session.bestFormat()
            await session.setUpdateHandler { [weak self] final, volatile in
                Task { @MainActor in
                    self?.liveText = volatile.isEmpty ? final : (final.isEmpty ? volatile : final + " " + volatile)
                }
            }
            recorder.start(targetFormat: format, fileURL: audioURL, deviceUID: Settings.shared.microphoneUID)
            do {
                try await session.start()
            } catch {
                guard self.session === session else { return }
                self.fail("Speech recognition error: \(error.localizedDescription)")
            }
        }

        let maxMin = Double(Settings.shared.maxDictationMinutes)
        warnTimer = Timer.scheduledTimer(withTimeInterval: max(30, (maxMin - 1) * 60), repeats: false) { _ in
            Task { @MainActor in Notifier.notify("One minute left", "Dictation stops automatically at \(Int(maxMin)) minutes.") }
        }
        maxDurationTimer = Timer.scheduledTimer(withTimeInterval: maxMin * 60, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.finishAndProcess() }
        }
    }

    /// The held recording becomes hands-free (double-tap, Fn+Space). Inside the 0.2 s it is shown at once, and only the
    /// ready sound plays.
    private func lockHandsFree() {
        pendingFinish?.cancel(); pendingFinish = nil
        handsFree = true
        handsFreeSince = Date()
        fnPress = .startedHandsFree
        announceRecording(sound: nil)
        Sounds.play(.ready)
    }

    /// Flow Bar (and `sound`) for the recording in progress, once. Called early, with no sound, when hands-free starts
    /// or the recording finishes inside the 0.2 s.
    private func announceRecording(sound: Sounds.Cue? = .start) {
        guard phase == .recording, let pending = announceWork else { return }
        pending.cancel(); announceWork = nil
        FlowBarController.shared.clearMessage()   // also shows the Flow Bar
        if let sound { Sounds.play(sound) }
    }

    /// `silently`: no sound, no "Cancelled" flash (the Fn press turned out to be Fn+F-key).
    func cancel(silently: Bool = false) {
        pendingFinish?.cancel(); pendingFinish = nil
        guard phase != .idle else { return }
        // Never announced (Esc inside the 0.2 s): nothing was heard or shown, so nothing to take back.
        let silently = silently || (phase == .recording && announceWork != nil)
        announceWork?.cancel(); announceWork = nil
        Log.write("cancel (state=\(phase)\(silently ? ", silent" : ""))")
        phase = .idle
        level = 0
        HotkeyManager.shared.isCapturing = false
        stopTimers()
        recorder?.stop()
        if let s = session { Task { await s.cancel() } }
        session = nil
        if let url = currentAudioURL { try? FileManager.default.removeItem(at: url) }
        currentAudioURL = nil
        if silently { return }
        Sounds.play(.cancel)
        FlowBarController.shared.flash(message: "Cancelled")
    }

    private func stopTimers() {
        maxDurationTimer?.invalidate(); maxDurationTimer = nil
        warnTimer?.invalidate(); warnTimer = nil
    }

    func finishAndProcess() {
        pendingFinish?.cancel(); pendingFinish = nil
        guard phase == .recording, let session else { return }
        announceRecording(sound: nil)   // a tap under 0.2 s: show the Flow Bar so processing is visible (no start sound)
        Log.write("finish (mode=\(mode) handsFree=\(handsFree))")
        phase = .processing
        HotkeyManager.shared.isCapturing = false
        stopTimers()
        Sounds.play(.stop)
        let keyUpAt = Date()
        let (duration, speech) = recorder?.stop() ?? (0, 0)
        let mode = self.mode
        let audioURL = currentAudioURL
        let contextTask = self.contextTask
        self.session = nil
        generation += 1
        let myGeneration = generation

        // The mic never delivered audio (stuck on a Bluetooth handover, say): nothing to transcribe, so stop right now.
        if duration == 0 {
            Task { await session.cancel() }
            if let url = audioURL { try? FileManager.default.removeItem(at: url) }
            let attempted = recordingStart.map { keyUpAt.timeIntervalSince($0) > 1 } ?? false
            Log.write("finish: no audio arrived from the mic")
            finishUI(message: attempted ? "Microphone didn't respond" : nil, success: false, silent: !attempted)
            return
        }

        processingSince = Date()
        Task { [weak self] in
            guard let self else { return }
            let asr = await self.finalTranscript(session)
            guard myGeneration == self.generation else {
                // Superseded by a double-tap takeover: drop this short tap silently.
                if let url = audioURL { try? FileManager.default.removeItem(at: url) }
                return
            }
            let ctx = await contextTask?.value ?? ContextReader.capture(readText: false)
            await self.process(asr: asr, mode: mode, ctx: ctx, duration: duration, speech: speech,
                               audioURL: audioURL, keyUpAt: keyUpAt, generation: myGeneration)
        }
    }

    /// The transcriber's final text, or what the live view had if it doesn't wrap up in time.
    private func finalTranscript(_ session: SpeechSession) async -> String {
        await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            var delivered = false
            @MainActor func deliver(_ text: String) {
                guard !delivered else { return }
                delivered = true
                continuation.resume(returning: text)
            }
            Task { @MainActor in deliver(await session.finish()) }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.transcriberTimeout)
                guard !delivered else { return }
                Log.write("transcriber didn't finish in time; using the live text")
                Task { await session.cancel() }
                deliver(self?.liveText ?? "")
            }
        }
    }

    /// Fn pressed while a dictation has been processing for too long: release the app, keep the words on the clipboard.
    private func abandonProcessing() {
        Log.write("abandoning a stuck dictation")
        generation += 1
        phase = .idle
        level = 0
        let text = liveText.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            FlowBarController.shared.flash(message: "Stopped")
        } else {
            TextInserter.copyToClipboard(text)
            FlowBarController.shared.flash(message: "Stopped. Transcript copied to clipboard")
        }
    }

    private func fail(_ message: String) {
        lastError = message
        phase = .idle
        HotkeyManager.shared.isCapturing = false
        stopTimers()
        recorder?.stop()
        if let s = session { Task { await s.cancel() } }
        session = nil
        if let url = currentAudioURL { try? FileManager.default.removeItem(at: url) }
        currentAudioURL = nil
        Sounds.play(.error)
        Notifier.notify("FreeFlow", message)
    }

    // MARK: - Processing pipeline

    private func process(asr rawAsr: String, mode: DictationMode, ctx: InsertionContext,
                         duration: Double, speech: Double, audioURL: URL?, keyUpAt: Date, generation myGeneration: Int) async {
        // The key-down capture can miss the field in Chromium apps; by now their accessibility tree has had time to build.
        let ctx = ctx.hasFocusedElement ? ctx : await refocus(ctx, mode: mode)
        var entry = HistoryEntry()
        entry.mode = mode
        entry.appBundleID = ctx.appBundleID
        entry.appName = ctx.appName
        entry.url = ctx.url
        entry.category = ctx.category
        entry.style = Settings.shared.style(for: ctx.category)
        entry.asrText = rawAsr
        entry.duration = duration
        entry.speechDuration = speech
        entry.audioPath = audioURL?.path

        let asr = rawAsr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !asr.isEmpty else {
            if let url = audioURL { try? FileManager.default.removeItem(at: url) }
            entry.audioPath = nil
            if duration < 0.8 {
                // An accidental tap: no history row, no error flash (Wispr stays quiet here too).
                finishUI(message: nil, success: true, silent: true)
                return
            }
            entry.status = .noAudio
            save(entry)
            finishUI(message: "No speech detected", success: false)
            return
        }

        let dictionary = Database.shared.activeDictionary()
        let dict = TextProcessor.applyDictionary(asr, entries: dictionary)
        entry.numDictionaryReplacements = dict.dictionaryReplacements
        var toPaste = dict.text
        var status: DictationStatus = .rawTranscript

        switch mode {
        case .raw, .transform:
            toPaste = TextProcessor.fitToContext(dict.text, before: ctx.textBefore, after: ctx.textAfter)
            status = .rawTranscript

        case .clean:
            if Settings.shared.cleanupLevel == .none {
                toPaste = TextProcessor.fitToContext(dict.text, before: ctx.textBefore, after: ctx.textAfter)
            } else {
                let text = dict.text
                let req = cleanupRequest(text, ctx: ctx, dictionary: dictionary)
                let limit = CleanupFallback.deadline(words: TextProcessor.wordCount(text))
                let outcome = await CleanupFallback.race(limit) { try await ClaudeClient.shared.send(req, feature: "cleanup") }
                guard myGeneration == generation else { return }
                var cleaned: String?
                switch outcome {
                case .value(let resp):
                    let result = Self.stripFences(resp.text)
                    entry.model = req.model
                    entry.inputTokens = resp.usage.inputTokens; entry.outputTokens = resp.usage.outputTokens
                    entry.cacheReadTokens = resp.usage.cacheReadTokens
                    let sim = TextProcessor.similarity(text, result)
                    let allowRewrite = ctx.category == .email || Settings.shared.cleanupLevel == .medium
                    if result.isEmpty {
                        // The prompt returns "" for a dictation that ends "… scratch that"; the branch below decides.
                        entry.errorMessage = LocalCleaner.wholeCancelCue(text) == nil ? "Empty cleanup result" : nil
                    } else if TextProcessor.looksLikeAssistantReply(result, transcript: text) {
                        entry.errorMessage = "Claude answered instead of cleaning up"
                    } else if !allowRewrite && sim < 0.3 {
                        entry.errorMessage = "Cleanup diverged too much (\(Int(sim*100))%)"
                    } else {
                        cleaned = TextProcessor.removeUnrequestedEmDashes(result, transcript: text)
                    }
                case .failed(ClaudeError.noAPIKey):
                    entry.errorMessage = "No API key"
                case .failed(let error):
                    entry.errorMessage = error.localizedDescription
                    Notifier.notify("Used on-device cleanup", error.localizedDescription)
                case .timedOut:
                    entry.errorMessage = "Claude took over \(limit.components.seconds) s"
                }
                if let cleaned {
                    var finalText = cleaned
                    // Wispr "Auto Apply After Dictation": run the chosen transform before pasting, within its own
                    // deadline; on failure or timeout paste the cleaned text without it.
                    if let autoID = Settings.shared.autoApplyTransformID,
                       let t = Database.shared.transforms().first(where: { $0.id == autoID && $0.enabled }) {
                        let task = Task { try await TransformController.shared.apply(t, to: cleaned, ctx: ctx) }
                        let applied = await CleanupFallback.race(CleanupFallback.transformDeadline) { try await task.value }
                        guard myGeneration == generation else { task.cancel(); return }
                        switch applied {
                        case .value(let out) where !out.isEmpty:
                            finalText = TextProcessor.removeUnrequestedEmDashes(out, transcript: text)
                            entry.instruction = "auto: \(t.name)"
                        case .timedOut:
                            task.cancel()
                            Log.write("auto-apply transform timed out; pasting the cleanup without it")
                        default:
                            break
                        }
                    }
                    entry.formattedText = finalText
                    toPaste = spacingOnly(finalText, before: ctx.textBefore, after: ctx.textAfter)
                    status = .formatted
                    entry.numWordsCorrected = max(0, TextProcessor.wordCount(text) - TextProcessor.wordCount(cleaned))
                } else {
                    let local = LocalCleaner.clean(text)
                    if let cue = LocalCleaner.wholeCancelCue(text) {
                        // The dictation ends with "scratch that" / "never mind" and nothing survives: paste nothing.
                        entry.status = .dismissed
                        entry.errorMessage = [entry.errorMessage, "dictation cancelled by '\(cue)'"].compactMap { $0 }.joined(separator: "; ")
                        save(entry)
                        finishUI(message: "Nothing to paste", success: true)
                        return
                    }
                    if local.isEmpty {
                        // Only fillers ("um") or a cleanup that removed everything: keep the words rather than lose them.
                        toPaste = TextProcessor.fitToContext(text, before: ctx.textBefore, after: ctx.textAfter)
                        status = .rawTranscript
                        entry.errorMessage = [entry.errorMessage, "on-device cleanup left nothing; pasted the transcript"].compactMap { $0 }.joined(separator: "; ")
                    } else {
                        entry.formattedText = local
                        toPaste = TextProcessor.fitToContext(local, before: ctx.textBefore, after: ctx.textAfter)
                        status = .localCleaned
                        entry.numWordsCorrected = max(0, TextProcessor.wordCount(text) - TextProcessor.wordCount(local))
                    }
                }
            }

        case .command:
            entry.instruction = asr
            do {
                let (action, text, usage, model) = try await command(instruction: dict.text, ctx: ctx)
                guard myGeneration == generation else { return }
                entry.model = model
                entry.inputTokens = usage.inputTokens; entry.outputTokens = usage.outputTokens
                entry.cacheReadTokens = usage.cacheReadTokens
                guard !text.isEmpty else {
                    entry.status = .failed
                    entry.errorMessage = "Nothing to apply"
                    save(entry)
                    finishUI(message: "Nothing to change", success: false)
                    return
                }
                entry.formattedText = text
                if !ctx.isEditable && !ctx.hasFocusedElement {
                    TextInserter.copyToClipboard(text)
                    entry.pastedText = text
                    entry.status = .formatted
                    save(entry)
                    lastPastedText = text
                    finishUI(message: "Result copied to clipboard", success: true)
                    return
                }
                if action == "replace_all" {
                    selectAllInField(ctx)
                    try? await Task.sleep(for: .milliseconds(60))
                }
                toPaste = text
                status = .formatted
            } catch {
                guard myGeneration == generation else { return }
                entry.status = .failed
                entry.errorMessage = error.localizedDescription
                save(entry)
                finishUI(message: error.localizedDescription, success: false)
                return
            }
        }

        guard myGeneration == generation else { return } // abandoned while waiting on Claude: don't paste out of nowhere
        entry.numWords = TextProcessor.wordCount(toPaste)
        TransformController.shared.noteDictation(toPaste)
        let pasted = TextInserter.paste(toPaste, context: ctx)
        entry.pastedText = toPaste
        entry.status = pasted ? status : .failed
        entry.e2eLatency = Date().timeIntervalSince(keyUpAt)
        lastPastedText = toPaste
        if !pasted {
            entry.errorMessage = "No text field focused; transcript left on clipboard"
            Notifier.notify("No text field focused", "Your transcript is on the clipboard. Press Cmd+Ctrl+V to paste it.")
        }
        save(entry)
        if pasted, mode != .command, let box = ctx.focusedElement {
            AutoLearn.schedule(AutoLearn.Watch(historyID: entry.id, element: box.element, pasted: toPaste,
                                               before: ctx.textBefore ?? "", after: ctx.textAfter ?? ""))
        }
        finishUI(message: nil, success: pasted)
    }

    /// Looks for the focused element again, a few times. Only a capture from the same app is used, so switching apps
    /// mid-dictation doesn't change the context the cleanup was meant for.
    private func refocus(_ ctx: InsertionContext, mode: DictationMode) async -> InsertionContext {
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(80)) }
            let probe = ContextReader.capture(readText: false)
            guard probe.pid == ctx.pid else { return ctx }
            if probe.hasFocusedElement {
                Log.write("ax: found focused element on retry \(attempt + 1)")
                guard Settings.shared.contextAwareness || mode == .command else { return probe }
                let full = ContextReader.capture(readText: true)
                return full.hasFocusedElement ? full : probe
            }
        }
        return ctx
    }

    private func spacingOnly(_ text: String, before: String?, after: String?) -> String {
        var t = text
        if let last = before?.last, !last.isWhitespace, !"([\"'“‘/-".contains(last) { t = " " + t }
        if let next = after?.first, next.isLetter || next.isNumber { t += " " }
        return t
    }

    private func selectAllInField(_ ctx: InsertionContext) {
        if let box = ctx.focusedElement, let text = ctx.fieldText {
            var range = CFRange(location: 0, length: (text as NSString).length)
            if let v = AXValueCreate(.cfRange, &range),
               AXUIElementSetAttributeValue(box.element, kAXSelectedTextRangeAttribute as CFString, v) == .success {
                return
            }
        }
        TextInserter.selectAll()
    }

    private func finishUI(message: String?, success: Bool, silent: Bool = false) {
        if phase == .recording { return }   // a newer recording took over; leave its UI alone
        phase = .idle
        level = 0
        if silent { return }
        if let message {
            if success { FlowBarController.shared.flash(message: message) } else {
                FlowBarController.shared.flash(message: message, isError: true); Sounds.play(.error)
            }
        } else {
            FlowBarController.shared.flashDone()
        }
    }

    private func save(_ entry: HistoryEntry) {
        try? Database.shared.write { db in try entry.insert(db) }
    }

    // MARK: - Claude calls

    private func contextBlock(_ ctx: InsertionContext, dictionary: [DictionaryEntry]) -> String {
        let s = Settings.shared
        var lines: [String] = []
        lines.append("APP: \(ctx.appName ?? "unknown") (\(ctx.appBundleID ?? "?"))")
        if let u = ctx.url { lines.append("URL: \(u)") }
        if let t = ctx.windowTitle, !t.isEmpty { lines.append("WINDOW TITLE: \(t.prefix(120))") }
        lines.append("CATEGORY: \(ctx.category.rawValue)")
        lines.append("STYLE: \(s.style(for: ctx.category).rawValue)")
        lines.append("CLEANUP LEVEL: \(s.cleanupLevel.rawValue)")
        lines.append("USER NAME: \(s.userFirstName) \(s.userLastName)")
        lines.append("FIELD IS EMPTY: \(ctx.fieldIsEmpty)")
        if ctx.category == .email, s.emailSignatureEnabled, !s.emailSignature.isEmpty {
            lines.append("EMAIL SIGNATURE BLOCK:\n\(s.emailSignature)")
        }
        if let b = ctx.textBefore, !b.isEmpty { lines.append("TEXT BEFORE CURSOR (last 600 chars):\n\(b)") }
        if let a = ctx.textAfter, !a.isEmpty { lines.append("TEXT AFTER CURSOR:\n\(a)") }
        if let sel = ctx.selectedText, !sel.isEmpty { lines.append("SELECTED TEXT (will be replaced by the paste):\n\(sel.prefix(2000))") }
        if !ctx.screenNames.isEmpty { lines.append("NAMES VISIBLE ON SCREEN: " + ctx.screenNames.prefix(40).joined(separator: ", ")) }
        let words = dictionary.filter { !$0.isSnippet }.map { e in
            e.replacement.map { "\(e.phrase) → \($0)" } ?? e.phrase
        }
        if !words.isEmpty { lines.append("USER DICTIONARY: " + words.prefix(150).joined(separator: "; ")) }
        return lines.joined(separator: "\n")
    }

    private func cleanupRequest(_ transcript: String, ctx: InsertionContext, dictionary: [DictionaryEntry]) -> ClaudeClient.Request {
        let user = "<context>\n\(contextBlock(ctx, dictionary: dictionary))\n</context>\n\n<transcript>\n\(transcript)\n</transcript>"
        // Adaptive thinking at low effort measured faster and more robust than thinking-off on Haiku 5.5 (eval in .scratch);
        // on Sonnet 5.5 it averaged under 0.8 s.
        return ClaudeClient.Request(model: Settings.shared.cleanupModel,
                                    system: Prompts.cleanupSystem(level: Settings.shared.cleanupLevel),
                                    userContent: user,
                                    maxTokens: 8192, effort: "low", disableThinking: false,
                                    timeout: 20)
    }

    private static func stripFences(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("```") else { return text }
        return text.replacingOccurrences(of: "```", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func command(instruction: String, ctx: InsertionContext) async throws -> (String, String, ClaudeUsage, String) {
        let model = Settings.shared.commandModel
        var lines: [String] = []
        lines.append("APP: \(ctx.appName ?? "unknown"), CATEGORY: \(ctx.category.rawValue)")
        if let u = ctx.url { lines.append("URL: \(u)") }
        lines.append("USER NAME: \(Settings.shared.userFirstName) \(Settings.shared.userLastName)")
        lines.append("SELECTED TEXT:\n\(ctx.selectedText ?? "(none)")")
        lines.append("FULL FIELD CONTENTS:\n\(ctx.fieldText ?? "(empty)")")
        if !ctx.screenNames.isEmpty { lines.append("NAMES VISIBLE ON SCREEN: " + ctx.screenNames.prefix(30).joined(separator: ", ")) }
        let user = "<context>\n\(lines.joined(separator: "\n"))\n</context>\n\n<instruction>\n\(instruction)\n</instruction>"
        let req = ClaudeClient.Request(model: model, system: Prompts.commandSystem(), userContent: user,
                                       maxTokens: 8192, effort: "low", disableThinking: true,
                                       jsonSchema: Prompts.commandSchema, timeout: 30)
        let resp = try await ClaudeClient.shared.send(req, feature: "command")
        guard let data = resp.text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ("insert", resp.text, resp.usage, model)
        }
        let action = obj["action"] as? String ?? "insert"
        let text = (obj["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (action, text, resp.usage, model)
    }
}

extension SpeechSession {
    func setUpdateHandler(_ h: @escaping @Sendable (String, String) -> Void) {
        onUpdate = h
    }
}
