import CoreGraphics
import Foundation

final class InputInertiaShield {
    static let shared = InputInertiaShield()

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var suppressUntil: CFAbsoluteTime = 0

    private static func mask(_ rawType: Int) -> CGEventMask {
        CGEventMask(1) << CGEventMask(rawType)
    }

    private static let swallowedEventMask: CGEventMask =
        mask(Int(CGEventType.scrollWheel.rawValue)) |
        mask(18) | // rotate
        mask(19) | // begin gesture
        mask(20) | // end gesture
        mask(29) | // gesture
        mask(30) | // magnify
        mask(31)   // swipe

    private init() {}

    func suppress(for duration: TimeInterval) {
        suppressUntil = max(suppressUntil, CFAbsoluteTimeGetCurrent() + duration)
        installIfNeeded()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    private func installIfNeeded() {
        guard tap == nil else { return }
        guard let newTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: Self.swallowedEventMask,
            callback: Self.callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            Log.write("input inertia shield unavailable")
            return
        }

        tap = newTap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0)
        if let runLoopSource {
            CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        Log.write("input inertia shield installed")
    }

    private static let callback: CGEventTapCallBack = { _, type, event, refcon in
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let refcon {
                let shield = Unmanaged<InputInertiaShield>.fromOpaque(refcon).takeUnretainedValue()
                if let tap = shield.tap {
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
            }
            return Unmanaged.passUnretained(event)
        }

        guard let refcon else { return Unmanaged.passUnretained(event) }
        let shield = Unmanaged<InputInertiaShield>.fromOpaque(refcon).takeUnretainedValue()
        if CFAbsoluteTimeGetCurrent() < shield.suppressUntil {
            return nil
        }
        return Unmanaged.passUnretained(event)
    }
}
