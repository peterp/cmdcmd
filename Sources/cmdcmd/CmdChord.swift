import AppKit
import Carbon.HIToolbox

private struct CmdChordStateMachine {
    private var leftDown = false
    private var rightDown = false
    private var contaminated = false
    private var fired = false

    mutating func markContaminated() {
        if leftDown || rightDown { contaminated = true }
    }

    mutating func handleFlags(keyCode: Int, flags: CGEventFlags) -> Bool {
        let wasBothDown = leftDown && rightDown
        let raw = flags.rawValue
        switch keyCode {
        case kVK_Command:
            leftDown = raw & CGEventFlags.maskCommand.rawValue != 0 && raw & 0x8 != 0
        case kVK_RightCommand:
            rightDown = raw & CGEventFlags.maskCommand.rawValue != 0 && raw & 0x10 != 0
        default:
            return false
        }

        if !leftDown && !rightDown {
            contaminated = false
            fired = false
            return false
        }

        // A clean chord may be repeated while one Command key stays held:
        // both down -> exactly one down resets `fired`, so pressing the other
        // Command again can toggle. If any normal key contaminated the chord,
        // keep blocking until both Command keys are released.
        let isExactlyOneDown = leftDown != rightDown
        if wasBothDown && isExactlyOneDown && !contaminated {
            fired = false
        }

        if leftDown && rightDown && !contaminated && !fired {
            fired = true
            return true
        }
        return false
    }
}

/// Fires when both the left and right Command keys are held simultaneously,
/// with no other key pressed during the chord.
final class CmdChord {
    private var monitors: [Any] = []
    private var eventTap: CFMachPort?
    private var eventTapRunLoopSource: CFRunLoopSource?
    private var state = CmdChordStateMachine()
    private let handler: () -> Void

    init(handler: @escaping () -> Void) {
        self.handler = handler

        let global = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] e in
            self?.handleFlags(e)
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] e in
            self?.handleFlags(e)
            return e
        }
        let globalKey = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] _ in
            self?.markContaminated()
        }
        let localKey = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] e in
            self?.markContaminated()
            return e
        }
        monitors = [global, local, globalKey, localKey].compactMap { $0 }
        installEventTap()
    }

    deinit {
        for m in monitors { NSEvent.removeMonitor(m) }
        if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: false) }
        if let eventTapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), eventTapRunLoopSource, .commonModes)
        }
    }

    private func installEventTap() {
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let chord = Unmanaged<CmdChord>.fromOpaque(userInfo).takeUnretainedValue()
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            DispatchQueue.main.async {
                if type == .keyDown {
                    chord.markContaminated()
                } else if type == .flagsChanged {
                    chord.handleFlags(keyCode: keyCode, flags: flags)
                }
            }
            return Unmanaged.passUnretained(event)
        }
        let ref = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: ref
        ) else {
            Log.write("cmd-cmd event tap unavailable")
            return
        }
        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        eventTapRunLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func markContaminated() {
        state.markContaminated()
    }

    private func handleFlags(_ event: NSEvent) {
        let raw = event.cgEvent?.flags ?? CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
        handleFlags(keyCode: Int(event.keyCode), flags: raw)
    }

    private func handleFlags(keyCode: Int, flags: CGEventFlags) {
        if state.handleFlags(keyCode: keyCode, flags: flags) {
            DispatchQueue.main.async { self.handler() }
        }
    }

    static func selfTestFailures() -> [String] {
        let left = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x8)
        let right = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x10)
        let both = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 0x8 | 0x10)
        let none = CGEventFlags(rawValue: 0)
        var failures: [String] = []

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            if !condition() { failures.append(message) }
        }

        do {
            var s = CmdChordStateMachine()
            expect(!s.handleFlags(keyCode: kVK_Command, flags: left), "left down alone fired")
            expect(s.handleFlags(keyCode: kVK_RightCommand, flags: both), "left-held/right-tap did not fire")
            expect(!s.handleFlags(keyCode: kVK_RightCommand, flags: left), "right release fired")
            expect(s.handleFlags(keyCode: kVK_RightCommand, flags: both), "left-held second right-tap did not fire")
        }

        do {
            var s = CmdChordStateMachine()
            expect(!s.handleFlags(keyCode: kVK_RightCommand, flags: right), "right down alone fired")
            expect(s.handleFlags(keyCode: kVK_Command, flags: both), "right-held/left-tap did not fire")
            expect(!s.handleFlags(keyCode: kVK_Command, flags: right), "left release fired")
            expect(s.handleFlags(keyCode: kVK_Command, flags: both), "right-held second left-tap did not fire")
        }

        do {
            var s = CmdChordStateMachine()
            expect(!s.handleFlags(keyCode: kVK_Command, flags: left), "contamination setup fired")
            s.markContaminated()
            expect(!s.handleFlags(keyCode: kVK_RightCommand, flags: both), "contaminated chord fired")
            expect(!s.handleFlags(keyCode: kVK_RightCommand, flags: left), "contaminated right release fired")
            expect(!s.handleFlags(keyCode: kVK_RightCommand, flags: both), "contaminated repeat fired before full release")
            expect(!s.handleFlags(keyCode: kVK_RightCommand, flags: left), "contaminated repeat release fired")
            expect(!s.handleFlags(keyCode: kVK_Command, flags: none), "full release fired")
            expect(!s.handleFlags(keyCode: kVK_Command, flags: left), "clean restart left down fired")
            expect(s.handleFlags(keyCode: kVK_RightCommand, flags: both), "clean chord after full release did not fire")
        }

        return failures
    }
}
