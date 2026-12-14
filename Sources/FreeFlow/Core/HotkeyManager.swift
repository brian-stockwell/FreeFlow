import Foundation
import AppKit
import CoreGraphics
import Carbon.HIToolbox

/// Low-level key events the dictation controller cares about.
enum HotkeyEvent: Sendable, Equatable {
    case fnDown(ctrlHeld: Bool, optionHeld: Bool)
    case fnUp
    case ctrlDown          // Control pressed while Fn is held, or a lone Control tap during hands-free
    case optionDown        // while Fn is held
    case spaceWhileFn      // Fn+Space
    case escape
    case pasteLast         // Cmd+Ctrl+V
    case copyLast          // Cmd+Ctrl+C
    case startMeeting      // Option+N
    case meetingControlTap // Control tapped on its own while a meeting records (Meeting ↔ Lecture)
    case otherKeyDown      // any other key while recording (informational)
    case fnKeyPassThrough  // an F-key pressed while Fn is held (Excel's Fn+F2, Fn+F4): the key passes through untouched
    case transform(String) // a Transform hotkey (id)
}

/// A value shared between the main thread and the event-tap thread.
@propertyWrapper
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(wrappedValue: Value) { value = wrappedValue }
    var wrappedValue: Value {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// Global CGEventTap-based hotkey listener. Needs Accessibility permission.
///
/// The tap runs on its own thread so Fn keeps working, and the keyboard keeps responding system-wide, whatever the main
/// thread is doing.
final class HotkeyManager {
    static let shared = HotkeyManager()

    /// Identifies synthetic events we post ourselves (paste) so the tap ignores them.
    static let syntheticMarker: Int64 = 0x46_4C_4F_57 // "FLOW"

    /// How long the main thread gets to pick up an Fn press before the app counts as frozen. Longer than one slow
    /// Accessibility call (macOS gives those 6 s), which can legitimately hold the main thread.
    private static let mainThreadDeadline: TimeInterval = 8

    @Locked var handler: ((HotkeyEvent) -> Void)? = nil
    /// Set by the controller: when true, Fn/Esc/Space events are swallowed so other apps never see them.
    @Locked var isCapturing = false
    /// Set by MeetingRecorder: while true, a lone Control tap emits `.meetingControlTap`.
    @Locked var isRecordingMeeting = false
    @Locked var swallowFn = true
    /// Registered Transform hotkeys (set by TransformController.reloadShortcuts).
    @Locked var transformShortcuts: [(flags: CGEventFlags, keyCode: Int, id: String)] = []

    @Locked private var tap: CFMachPort? = nil
    private var runLoopSource: CFRunLoopSource?
    private(set) var fnDown = false
    private(set) var isRunning = false
    private var lastFnUpAt: CFAbsoluteTime = 0
    /// A Control press that may become a lone tap: when it went down, and the mouse event count at that moment.
    private var controlTap: (at: CFAbsoluteTime, mouseEvents: UInt32)?
    private(set) var tapLocation: CGEventTapLocation = .cgSessionEventTap

    private init() {}

    func start() -> Bool {
        if isRunning { return true }
        let mask: CGEventMask = (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            let manager = Unmanaged<HotkeyManager>.fromOpaque(refcon!).takeUnretainedValue()
            return manager.handle(type: type, event: event)
        }
        // HID-level first: swallowing Fn there happens before the system decides to show the emoji picker.
        // Session-level taps see the event too late for that. Fall back if the HID tap is refused.
        var created: CFMachPort? = nil
        for location in [CGEventTapLocation.cghidEventTap, .cgSessionEventTap] {
            if let t = CGEvent.tapCreate(tap: location, place: .headInsertEventTap, options: .defaultTap,
                                         eventsOfInterest: mask, callback: callback,
                                         userInfo: Unmanaged.passUnretained(self).toOpaque()) {
                created = t
                tapLocation = location
                Log.write("hotkeys: event tap installed at \(location == .cghidEventTap ? "HID" : "session") level")
                break
            }
        }
        guard let tap = created else { return false }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun() // returns once stop() invalidates the source
        }
        thread.name = "freeflow.hotkeys"
        thread.qualityOfService = .userInteractive
        thread.start()
        isRunning = true
        return true
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let src = runLoopSource { CFRunLoopSourceInvalidate(src) }
        tap = nil; runLoopSource = nil; isRunning = false
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            // Fn may have been released while the tap was off; without this the next press would look like a repeat.
            if fnDown && !CGEventSource.flagsState(.hidSystemState).contains(.maskSecondaryFn) {
                fnDown = false
                lastFnUpAt = CFAbsoluteTimeGetCurrent()
                emit(.fnUp)
            }
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == HotkeyManager.syntheticMarker {
            return Unmanaged.passUnretained(event)
        }
        let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags

        switch type {
        case .flagsChanged:
            trackControlTap(keyCode: keyCode, flags: flags)
            if keyCode == kVK_Function {
                if let e = Self.fnFlagsEvent(flags: flags, fnDown: fnDown) {
                    fnDown = e != .fnUp
                    if e == .fnUp { lastFnUpAt = CFAbsoluteTimeGetCurrent() }
                    emit(e)
                }
                // Swallow Fn so the system emoji picker / dictation never fires.
                return swallowFn ? nil : Unmanaged.passUnretained(event)
            }
            // While Fn is held, Control switches to the raw transcript at once (hands-free waits for a lone tap, see
            // trackControlTap) and Option switches to Command Mode.
            if fnDown && (keyCode == kVK_Control || keyCode == kVK_RightControl) && flags.contains(.maskControl) { emit(.ctrlDown) }
            if fnDown || isCapturing {
                if (keyCode == kVK_Option || keyCode == kVK_RightOption) && flags.contains(.maskAlternate) { emit(.optionDown) }
            }
            return Unmanaged.passUnretained(event)

        case .keyDown:
            controlTap = nil // Control+key is a shortcut, not a tap
            let d = Self.keyDownDecision(keyCode: keyCode, flags: flags, fnDown: fnDown, isCapturing: isCapturing,
                                         swallowFn: swallowFn, sinceFnUp: CFAbsoluteTimeGetCurrent() - lastFnUpAt,
                                         transforms: transformShortcuts)
            if d.route == .postFnSwallow { Log.write("swallowed post-Fn keyDown: keyCode=\(keyCode) flags=\(flags.rawValue)") }
            if d.emit == .otherKeyDown { Log.write("other keyDown: keyCode=\(keyCode) flags=\(flags.rawValue)") }
            if let e = d.emit { emit(e) }
            return d.route == .pass ? Unmanaged.passUnretained(event) : nil

        case .keyUp:
            return Self.keyUpPasses(keyCode: keyCode, fnDown: fnDown, swallowFn: swallowFn,
                                    sinceFnUp: CFAbsoluteTimeGetCurrent() - lastFnUpAt) ? Unmanaged.passUnretained(event) : nil

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    // MARK: - Decisions (pure, so `--test-hotkeys` can drive them without an event tap)

    /// F1–F20. With Fn held, Apple keyboards send these keycodes for the top row (brightness and media come without Fn,
    /// as system-defined events this tap never sees).
    static let fKeys: Set<Int> = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
                                  kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]

    /// The event for an Fn flagsChanged, or nil when Fn's state didn't change.
    static func fnFlagsEvent(flags: CGEventFlags, fnDown: Bool) -> HotkeyEvent? {
        let nowDown = flags.contains(.maskSecondaryFn)
        if nowDown && !fnDown { return .fnDown(ctrlHeld: flags.contains(.maskControl), optionHeld: flags.contains(.maskAlternate)) }
        if !nowDown && fnDown { return .fnUp }
        return nil
    }

    /// The Fn key, and 179: the Globe key event macOS synthesizes when Fn is tapped alone (opens the emoji picker).
    static let fnKeyCodes: Set<Int> = [kVK_Function, 179]

    /// Whether a keyDown reaches the front app; `postFnSwallow` is a key swallowed for landing right after an Fn release.
    enum KeyRoute { case pass, swallow, postFnSwallow }

    /// What a keyDown does: the event to emit, if any, and where the key goes. Pure: no logging, no state, so
    /// `--test-hotkeys` never touches the app's files.
    static func keyDownDecision(keyCode: Int, flags: CGEventFlags, fnDown: Bool, isCapturing: Bool, swallowFn: Bool,
                                sinceFnUp: CFAbsoluteTime,
                                transforms: [(flags: CGEventFlags, keyCode: Int, id: String)]) -> (emit: HotkeyEvent?, route: KeyRoute) {
        if fnKeyCodes.contains(keyCode) { return (nil, swallowFn ? .swallow : .pass) }
        // Fn+F-key (Excel's Fn+F2, Fn+F4): the key goes through untouched and the dictation steps aside. Checked against
        // the tracked Fn state, not the event's Fn flag: macOS sets that flag on every F-key, Fn held or not.
        if fnDown && fKeys.contains(keyCode) { return (.fnKeyPassThrough, .pass) }
        // Swallow anything that lands within 40 ms of an Fn release (nobody types that fast after releasing Fn).
        if swallowFn && sinceFnUp < 0.04 { return (nil, .postFnSwallow) }
        let cmd = flags.contains(.maskCommand), ctrl = flags.contains(.maskControl), opt = flags.contains(.maskAlternate)
        if fnDown && keyCode == kVK_Space { return (.spaceWhileFn, .swallow) }
        if keyCode == kVK_Escape && isCapturing { return (.escape, .swallow) }
        // Transform hotkeys (exact modifier match on cmd/ctrl/opt/shift).
        if !transforms.isEmpty && !isCapturing {
            let mods: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
            let pressed = flags.intersection(mods)
            if let hit = transforms.first(where: { $0.keyCode == keyCode && pressed == $0.flags.intersection(mods) }) {
                return (.transform(hit.id), .swallow)
            }
        }
        if cmd && ctrl && !opt && keyCode == kVK_ANSI_V { return (.pasteLast, .swallow) }
        if cmd && ctrl && !opt && keyCode == kVK_ANSI_C { return (.copyLast, .swallow) }
        if opt && !cmd && !ctrl && keyCode == kVK_ANSI_N { return (.startMeeting, .swallow) }
        if isCapturing && !fnDown { return (.otherKeyDown, .pass) }
        return (nil, .pass)
    }

    /// Whether a keyUp reaches the front app.
    static func keyUpPasses(keyCode: Int, fnDown: Bool, swallowFn: Bool, sinceFnUp: CFAbsoluteTime) -> Bool {
        if fnKeyCodes.contains(keyCode) { return !swallowFn }
        if swallowFn && sinceFnUp < 0.08 && keyCode >= 128 { return false }
        if fnDown && keyCode == kVK_Space { return false }
        return true
    }

    /// A quick press and release of Control with nothing else in between: no other modifier, key, click or scroll (so
    /// Ctrl+A, Control-click and Control-scroll zoom don't count). During a hands-free dictation it emits `.ctrlDown`
    /// (switch to raw); otherwise, while a meeting records, `.meetingControlTap`.
    private func trackControlTap(keyCode: Int, flags: CGEventFlags) {
        guard !fnDown, isCapturing || isRecordingMeeting else { controlTap = nil; return }
        let isControl = keyCode == kVK_Control || keyCode == kVK_RightControl
        let others: CGEventFlags = [.maskCommand, .maskAlternate, .maskShift, .maskSecondaryFn]
        if isControl && flags.contains(.maskControl) {
            controlTap = flags.intersection(others).isEmpty ? (CFAbsoluteTimeGetCurrent(), Self.mouseEventCount()) : nil
        } else if isControl, let tap = controlTap {
            controlTap = nil
            if CFAbsoluteTimeGetCurrent() - tap.at < 0.5 && Self.mouseEventCount() == tap.mouseEvents {
                emit(isCapturing ? .ctrlDown : .meetingControlTap)
            }
        } else {
            controlTap = nil
        }
    }

    private static func mouseEventCount() -> UInt32 {
        [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
            .reduce(0) { $0 &+ CGEventSource.counterForEventType(.combinedSessionState, eventType: $1) }
    }

    private func emit(_ e: HotkeyEvent) {
        Log.write("hotkey: \(e)")
        let h = handler
        let pickedUp = Locked(wrappedValue: false)
        DispatchQueue.main.async {
            pickedUp.wrappedValue = true
            h?(e)
        }
        if case .fnDown = e {
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + Self.mainThreadDeadline) {
                if !pickedUp.wrappedValue { Self.recoverFromFreeze() }
            }
        }
    }

    /// Last resort: Fn was pressed and the main thread never answered, so nothing in the app can run. Quitting releases
    /// the mic and stops the recording; relaunching puts the app back without the user having to do it.
    private static func recoverFromFreeze() {
        Log.write("main thread frozen: relaunching")
        Log.flush()
        UserDefaults.standard.set(true, forKey: recoveredFromFreezeKey)
        UserDefaults.standard.synchronize()
        let path = Bundle.main.bundlePath
        if path.hasSuffix(".app") {
            let relaunch = Process()
            relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
            relaunch.arguments = ["-c", "sleep 0.5; /usr/bin/open \"$0\"", path]
            try? relaunch.run()
        }
        _exit(0)
    }

    static let recoveredFromFreezeKey = "recoveredFromFreeze"

    // MARK: - Synthetic key presses

    static func postKey(_ keyCode: CGKeyCode, flags: CGEventFlags) {
        let src = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else { return }
        down.flags = flags; up.flags = flags
        down.setIntegerValueField(.eventSourceUserData, value: syntheticMarker)
        up.setIntegerValueField(.eventSourceUserData, value: syntheticMarker)
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
    }
}
