import Foundation
import CMultitouch

struct TrackpadSwipeEvent {
    enum Phase {
        case began
        case changed
        case ended
        case cancelled
        case tap
    }

    let phase: Phase
    let deltaX: CGFloat
    let deltaY: CGFloat
}

final class TrackpadSwipeMonitor {
    private let handler: (TrackpadSwipeEvent) -> Void
    private var running = false

    init?(handler: @escaping (TrackpadSwipeEvent) -> Void) {
        self.handler = handler
        let context = Unmanaged.passUnretained(self).toOpaque()
        running = CMDSwipeMonitorStart({ phase, dx, dy, context in
            guard let context else { return }
            let monitor = Unmanaged<TrackpadSwipeMonitor>.fromOpaque(context).takeUnretainedValue()
            let mappedPhase: TrackpadSwipeEvent.Phase
            switch phase {
            case CMDSwipePhaseBegin:
                mappedPhase = .began
            case CMDSwipePhaseUpdate:
                mappedPhase = .changed
            case CMDSwipePhaseEnd:
                mappedPhase = .ended
            case CMDSwipePhaseTap:
                mappedPhase = .tap
            default:
                mappedPhase = .cancelled
            }
            let event = TrackpadSwipeEvent(phase: mappedPhase, deltaX: CGFloat(dx), deltaY: CGFloat(dy))
            DispatchQueue.main.async {
                monitor.handler(event)
            }
        }, context)

        if !running {
            Log.write("trackpad swipe monitor unavailable")
            return nil
        }
        Log.write("trackpad swipe monitor started")
    }

    deinit {
        if running {
            CMDSwipeMonitorStop()
        }
    }
}
