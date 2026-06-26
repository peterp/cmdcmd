import CoreGraphics
import Foundation

final class MouseClickInterceptor {
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private let handler: (CGEventType, CGPoint) -> Void
    private var enabled = false

    private static let eventMask: CGEventMask =
        (CGEventMask(1) << CGEventMask(CGEventType.leftMouseDown.rawValue)) |
        (CGEventMask(1) << CGEventMask(CGEventType.leftMouseDragged.rawValue)) |
        (CGEventMask(1) << CGEventMask(CGEventType.leftMouseUp.rawValue))

    init(handler: @escaping (CGEventType, CGPoint) -> Void) {
        self.handler = handler
        install()
    }

    func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    private func install() {
        guard tap == nil else { return }
        guard let newTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: Self.eventMask,
            callback: Self.callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            Log.write("mouse click interceptor unavailable")
            return
        }

        tap = newTap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0)
        if let runLoopSource {
            CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        Log.write("mouse click interceptor installed")
    }

    private static let callback: CGEventTapCallBack = { _, type, event, refcon in
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let refcon {
                let interceptor = Unmanaged<MouseClickInterceptor>.fromOpaque(refcon).takeUnretainedValue()
                if let tap = interceptor.tap {
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
            }
            return Unmanaged.passUnretained(event)
        }

        guard let refcon else { return Unmanaged.passUnretained(event) }
        let interceptor = Unmanaged<MouseClickInterceptor>.fromOpaque(refcon).takeUnretainedValue()
        guard interceptor.enabled else { return Unmanaged.passUnretained(event) }

        let location = event.location
        DispatchQueue.main.async {
            interceptor.handler(type, location)
        }
        return nil
    }
}
