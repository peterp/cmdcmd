import AppKit
import Foundation

struct TrackpadGestureConflict: Identifiable, Equatable {
    let id: String
    let domain: String
    let key: String
    let name: String
    let value: Int
}

enum TrackpadGestureSettings {
    private static let domains = [
        "com.apple.AppleMultitouchTrackpad",
        "com.apple.driver.AppleBluetoothMultitouch.trackpad",
    ]

    private static let gestureKeys: [(key: String, name: String)] = [
        ("TrackpadThreeFingerVertSwipeGesture", "Mission Control / App Exposé"),
        ("TrackpadThreeFingerHorizSwipeGesture", "Swipe between full-screen apps"),
    ]

    static func conflicts() -> [TrackpadGestureConflict] {
        var result: [TrackpadGestureConflict] = []
        for domain in domains {
            for gesture in gestureKeys {
                guard let value = intValue(forKey: gesture.key, domain: domain), value != 0 else { continue }
                result.append(TrackpadGestureConflict(
                    id: "\(domain).\(gesture.key)",
                    domain: domain,
                    key: gesture.key,
                    name: gesture.name,
                    value: value
                ))
            }
        }
        return result
    }

    static func disableMacOSThreeFingerSwipes() {
        for domain in domains {
            for gesture in gestureKeys {
                CFPreferencesSetAppValue(gesture.key as CFString, NSNumber(value: 0), domain as CFString)
            }
            CFPreferencesAppSynchronize(domain as CFString)
            UserDefaults(suiteName: domain)?.synchronize()
        }
    }

    static func openTrackpadSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.Trackpad-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.trackpad",
        ]
        for raw in urls {
            if let url = URL(string: raw), NSWorkspace.shared.open(url) { return }
        }
    }

    private static func intValue(forKey key: String, domain: String) -> Int? {
        guard let value = CFPreferencesCopyAppValue(key as CFString, domain as CFString) else { return nil }
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }
}
