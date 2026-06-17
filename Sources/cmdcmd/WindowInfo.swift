import AppKit
import CoreGraphics

/// Plain snapshot of the per-window facts we used to lean on `SCWindow` for.
/// Populated from `CGWindowListCopyWindowInfo` + `NSRunningApplication` so the
/// app never needs to spin up ScreenCaptureKit just to enumerate windows
/// (which would light the screen-recording indicator).
struct WindowInfo {
    let windowID: CGWindowID
    let frame: CGRect
    let title: String?
    let applicationName: String
    let bundleIdentifier: String?
    let processID: pid_t
    let layer: Int
    let isOnScreen: Bool
    let spaceID: CGSSpaceID?
    let isOnActiveSpace: Bool
    let spaceLabel: String?

    /// Window snapshots in WindowServer Z-order (front-most first).
    /// `.currentSpace` uses the old on-screen-only path; `.allSpaces` asks
    /// WindowServer for every known window and annotates each one with a Space
    /// when CGS exposes that relationship.
    static func enumerate(scope: WindowScope = .currentSpace, tracker: SpaceTracker? = nil) -> [WindowInfo] {
        let raw: [[String: Any]]
        let spaceMap: [CGWindowID: CGSSpaceID]
        if scope == .allSpaces, let tracker {
            let pairs = tracker.windowIDsBySpace()
            raw = pairs.compactMap { pair in
                (CGWindowListCopyWindowInfo([.optionIncludingWindow, .excludeDesktopElements], pair.windowID) as? [[String: Any]])?.first
            }
            spaceMap = Dictionary(uniqueKeysWithValues: pairs.map { ($0.windowID, $0.spaceID) })
        } else {
            let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
            guard let listed = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
                return []
            }
            raw = listed
            let ids = raw.compactMap { entry -> CGWindowID? in
                guard let id = entry[kCGWindowNumber as String] as? UInt32 else { return nil }
                return CGWindowID(id)
            }
            spaceMap = tracker?.spacesForWindows(ids) ?? [:]
        }
        let activeSpace = tracker?.activeSpace()
        let spaceLabels = tracker?.spaceLabels() ?? [:]
        var bundleCache: [pid_t: String?] = [:]
        return raw.compactMap { entry in
            guard let id = entry[kCGWindowNumber as String] as? UInt32,
                  let pidNum = entry[kCGWindowOwnerPID as String] as? Int32,
                  let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
            else { return nil }
            let pid = pid_t(pidNum)
            let owner = (entry[kCGWindowOwnerName as String] as? String) ?? ""
            let title = entry[kCGWindowName as String] as? String
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            let windowID = CGWindowID(id)
            let onScreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? false
            let spaceID = spaceMap[windowID]
            let isOnActiveSpace: Bool
            if let activeSpace, let spaceID {
                isOnActiveSpace = onScreen || activeSpace == spaceID
            } else {
                isOnActiveSpace = onScreen
            }
            let bundleID: String?
            if let cached = bundleCache[pid] {
                bundleID = cached
            } else {
                let resolved = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
                bundleCache[pid] = resolved
                bundleID = resolved
            }
            return WindowInfo(
                windowID: windowID,
                frame: frame,
                title: title,
                applicationName: owner,
                bundleIdentifier: bundleID,
                processID: pid,
                layer: layer,
                isOnScreen: onScreen,
                spaceID: spaceID,
                isOnActiveSpace: isOnActiveSpace,
                spaceLabel: spaceID.flatMap { spaceLabels[$0] }
            )
        }
    }

    func replacing(windowID: CGWindowID? = nil, frame: CGRect, isOnScreen: Bool? = nil, isOnActiveSpace: Bool? = nil) -> WindowInfo {
        WindowInfo(
            windowID: windowID ?? self.windowID,
            frame: frame,
            title: title,
            applicationName: applicationName,
            bundleIdentifier: bundleIdentifier,
            processID: processID,
            layer: layer,
            isOnScreen: isOnScreen ?? self.isOnScreen,
            spaceID: spaceID,
            isOnActiveSpace: isOnActiveSpace ?? self.isOnActiveSpace,
            spaceLabel: spaceLabel
        )
    }
}
