import AppKit
import CoreGraphics
import Sparkle

let args = CommandLine.arguments
if args.contains("--self-test-cmd-chord") {
    let failures = CmdChord.selfTestFailures()
    if failures.isEmpty {
        print("cmd chord self-test passed")
        exit(0)
    }
    FileHandle.standardError.write(Data(("cmd chord self-test failed:\n" + failures.map { "- \($0)" }.joined(separator: "\n") + "\n").utf8))
    exit(1)
}
if let i = args.firstIndex(of: "--render-iconset"), i + 1 < args.count {
    let url = URL(fileURLWithPath: args[i + 1])
    do {
        try AppIcon.writeIconset(to: url)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("render-iconset failed: \(error)\n".utf8))
        exit(1)
    }
}

let app = NSApplication.shared

if args.contains("--stress") {
    NSApp.setActivationPolicy(.accessory)
    app.finishLaunching()
    let serialize = args.contains("--serialize")
    let iterations: Int = {
        if let i = args.firstIndex(of: "--iterations"), i + 1 < args.count, let n = Int(args[i + 1]) {
            return n
        }
        return 500
    }()
    Task.detached(priority: .userInitiated) {
        await StressTest.run(serialize: serialize, iterations: iterations)
    }
    RunLoop.main.run()
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let updaterController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )

    var settingsFactory: (() -> SettingsWindowController)?
    var urlHandler: ((URL) -> Bool)? {
        didSet { flushPendingURLs() }
    }
    private var settingsController: SettingsWindowController?
    private var statusItem: NSStatusItem?
    private var pendingURLs: [URL] = []

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        return buildAppMenu()
    }

    private func buildAppMenu() -> NSMenu {
        let menu = NSMenu()
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)
        let openItem = NSMenuItem(title: "Open Config…", action: #selector(openConfig), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
        let checkItem = NSMenuItem(title: "Check for Updates…",
                                   action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
                                   keyEquivalent: "")
        checkItem.target = updaterController
        menu.addItem(checkItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit cmdcmd", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return menu
    }

    func applyDisplayMode(_ mode: DisplayMode) {
        switch mode {
        case .dock:
            removeStatusItem()
            NSApp.setActivationPolicy(.regular)
        case .menuBar:
            NSApp.setActivationPolicy(.accessory)
            installStatusItem()
        case .hidden:
            removeStatusItem()
            NSApp.setActivationPolicy(.accessory)
        }
    }

    private func installStatusItem() {
        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            let icon = NSImage(systemSymbolName: "command", accessibilityDescription: "cmdcmd")
            icon?.isTemplate = true
            item.button?.image = icon
            item.menu = buildAppMenu()
            statusItem = item
        }
    }

    private func removeStatusItem() {
        if let s = statusItem {
            NSStatusBar.system.removeStatusItem(s)
        }
        statusItem = nil
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { openSettings() }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        pendingURLs.append(contentsOf: urls)
        flushPendingURLs()
    }

    private func flushPendingURLs() {
        guard let urlHandler else { return }
        let urls = pendingURLs
        pendingURLs.removeAll()
        for url in urls where !urlHandler(url) {
            Log.write("unhandled URL: \(url.absoluteString)")
        }
    }

    @objc func openSettings() {
        let controller = settingsController ?? settingsFactory?()
        settingsController = controller
        controller?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openConfig() {
        do {
            let url = try Config.ensureExists()
            NSWorkspace.shared.open(url)
        } catch {
            Log.write("openConfig failed: \(error)")
        }
    }
}

let appDelegate = AppDelegate()
app.delegate = appDelegate
app.finishLaunching()

_ = try? Config.ensureExists()
var appConfig = Config.load()
appDelegate.applyDisplayMode(appConfig.displayModeOrDefault)
let tracker = SpaceTracker()
let overlay = Overlay(tracker: tracker, config: appConfig)
var trigger: AnyObject?
var trackpadSwipeMonitor: TrackpadSwipeMonitor?

func updateTrackpadSwipeMonitor() {
    guard appConfig.trackpadSwipeEnabled else {
        trackpadSwipeMonitor = nil
        Log.write("trackpad swipe monitor disabled")
        return
    }
    if trackpadSwipeMonitor == nil {
        trackpadSwipeMonitor = TrackpadSwipeMonitor { event in
            overlay.handleTrackpadSwipe(event)
        }
    }
    let conflicts = TrackpadGestureSettings.conflicts()
    if !conflicts.isEmpty {
        let names = Set(conflicts.map(\.name)).sorted().joined(separator: ", ")
        Log.write("macOS 3-finger swipe gestures may conflict with cmdcmd: \(names)")
    }
}

updateTrackpadSwipeMonitor()

func cmdcmdURLCommand(_ url: URL) -> String? {
    guard url.scheme?.lowercased() == "cmdcmd" else { return nil }
    var parts: [String] = []
    if let host = url.host(percentEncoded: false), !host.isEmpty {
        parts.append(host)
    }
    parts.append(contentsOf: url.pathComponents.filter { $0 != "/" })
    let raw = parts.joined(separator: "-")
    if raw.isEmpty { return "show" }
    return raw
        .lowercased()
        .replacingOccurrences(of: "_", with: "-")
        .replacingOccurrences(of: " ", with: "-")
}

@discardableResult
func handleCmdcmdURL(_ url: URL) -> Bool {
    guard let command = cmdcmdURLCommand(url) else { return false }
    switch command {
    case "show", "open", "activate":
        overlay.showFromExternalTrigger()
    case "toggle":
        overlay.toggle()
    case "hide", "dismiss", "close":
        overlay.hideFromExternalTrigger()
    case "swipe-up":
        overlay.showFromExternalTrigger()
    case "swipe-down":
        overlay.hideFromExternalTrigger()
    case "swipe-left":
        overlay.performExternalAction(.moveLeft)
    case "swipe-right":
        overlay.performExternalAction(.moveRight)
    default:
        if let action = Action(rawValue: command) {
            overlay.performExternalAction(action)
        } else {
            Log.write("unknown cmdcmd URL command '\(command)' from \(url.absoluteString)")
        }
    }
    return true
}

appDelegate.urlHandler = handleCmdcmdURL

appDelegate.settingsFactory = {
    let controller = SettingsWindowController(config: appConfig)
    controller.onSave = { newConfig in
        appConfig = newConfig
        overlay.updateConfig(newConfig)
        appDelegate.applyDisplayMode(newConfig.displayModeOrDefault)
        updateTrackpadSwipeMonitor()
    }
    return controller
}

func startApp() {
    let fire = {
        overlay.enterKeyboardMode()
        overlay.toggle()
    }
    if appConfig.triggerSpec.lowercased() == "cmd-cmd" {
        trigger = CmdChord(handler: fire)
    } else if let monitor = HotkeyMonitor(spec: appConfig.triggerSpec, handler: fire) {
        trigger = monitor
        Log.write("trigger = \(appConfig.triggerSpec)")
    } else {
        Log.write("trigger spec '\(appConfig.triggerSpec)' invalid; falling back to cmd-cmd")
        trigger = CmdChord(handler: fire)
    }
    dumpState(tracker: tracker)
}

let onboarding = Onboarding(onComplete: startApp)
if !onboarding.showIfNeeded() {
    startApp()
}

NotificationCenter.default.addObserver(
    forName: NSApplication.willTerminateNotification,
    object: nil,
    queue: .main
) { _ in
    overlay.shutdown()
}

func dumpState(tracker: SpaceTracker) {
    let spaces = tracker.spaces()
    let windows = tracker.windows()
    print("--- spaces (\(spaces.count)) ---")
    for s in spaces {
        let active = s.isActive ? " *" : ""
        print("  \(s.id) [\(s.type)] display=\(s.displayUUID.prefix(8))\(active)")
    }
    print("--- windows (\(windows.count)) ---")
    for w in windows where !w.ownerName.isEmpty {
        let space = w.spaceID.map(String.init) ?? "-"
        print("  \(w.windowID) space=\(space) \(w.ownerName) :: \(w.title)")
    }
    fflush(stdout)
}

app.run()
