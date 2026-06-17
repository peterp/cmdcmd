import AppKit
import SwiftUI

final class SettingsWindowController: NSWindowController {
    private let model: SettingsModel
    var onSave: ((Config) -> Void)? {
        get { model.onSave }
        set { model.onSave = newValue }
    }

    init(config: Config) {
        model = SettingsModel(config: config)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 740),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "cmdcmd Settings"
        window.isReleasedWhenClosed = false
        window.center()
        window.contentView = NSHostingView(rootView: SettingsRootView(model: model))
        super.init(window: window)
    }

    required init?(coder: NSCoder) { nil }
}

private final class SettingsModel: ObservableObject {
    @Published var animations: Bool { didSet { save() } }
    @Published var animationSpeed: Double { didSet { save() } }
    @Published var livePreviews: Bool { didSet { save() } }
    @Published var displayMode: DisplayMode { didSet { save() } }
    @Published var letterJump: Bool { didSet { save() } }
    @Published var usageOrdering: Bool { didSet { save() } }
    @Published var tilePicks: TilePicks { didSet { save() } }
    @Published var windowScope: WindowScope { didSet { save() } }
    private var base: Config
    @Published var status: String = ""
    var onSave: ((Config) -> Void)?

    init(config: Config) {
        animations = config.animations
        animationSpeed = config.animationSpeedOrDefault
        livePreviews = config.livePreviewsEnabled
        displayMode = config.displayModeOrDefault
        letterJump = config.letterJumpEnabled
        usageOrdering = config.usageOrderingEnabled
        tilePicks = config.tilePicksMode
        windowScope = config.windowScopeMode
        base = config
    }

    func save() {
        var config = base
        config.animations = animations
        config.animationSpeed = animationSpeed
        config.livePreviews = livePreviews
        config.displayMode = displayMode
        config.letterJump = letterJump
        config.usageOrdering = usageOrdering
        config.tilePicks = tilePicks
        config.windowScope = windowScope.rawValue
        do {
            try Config.patchOnDisk([
                ("animations", animations ? "true" : "false"),
                ("animationSpeed", jsonNumber(animationSpeed)),
                ("livePreviews", livePreviews ? "true" : "false"),
                ("windowScope", "\"\(windowScope.rawValue)\""),
                ("displayMode", "\"\(displayMode.rawValue)\""),
                ("letterJump", letterJump ? "true" : "false"),
                ("usageOrdering", usageOrdering ? "true" : "false"),
                ("tilePicks", "\"\(tilePicks.rawValue)\""),
            ])
            base = config
            onSave?(config)
            status = "Saved"
        } catch {
            status = "Save failed: \(error.localizedDescription)"
            Log.write("settings save failed: \(error)")
        }
    }

    private func jsonNumber(_ value: Double) -> String {
        var s = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
        while s.contains(".") && s.last == "0" { s.removeLast() }
        if s.last == "." { s.removeLast() }
        return s
    }

    func openConfig() {
        do {
            let url = try Config.ensureExists()
            NSWorkspace.shared.open(url)
        } catch {
            status = "Open failed: \(error.localizedDescription)"
            Log.write("openConfig failed: \(error)")
        }
    }
}

private struct SettingsRootView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("cmdcmd")
                .font(.system(size: 22, weight: .semibold))

            Toggle(isOn: $model.animations) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Animations").font(.system(size: 13, weight: .medium))
                    Text("Smooth open, pick, and peek transitions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Animation speed").font(.system(size: 13, weight: .medium))
                    Spacer()
                    Text(String(format: "%.2g×", model.animationSpeed))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: $model.animationSpeed, in: 0.25...4.0, step: 0.25) {
                    Text("Animation speed")
                } minimumValueLabel: {
                    Text("0.25×").font(.caption)
                } maximumValueLabel: {
                    Text("4×").font(.caption)
                }
                Text("1× is normal. Higher values make show, pick, drag-reorder, and peek animations faster.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .disabled(!model.animations)

            Toggle(isOn: $model.livePreviews) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Live previews").font(.system(size: 13, weight: .medium))
                    Text("Stream live frames per tile. Off uses static screenshots — lighter with many windows.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)

            Toggle(isOn: $model.letterJump) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("First-letter app jump").font(.system(size: 13, weight: .medium))
                    Text("Hold ⌃ (Control) + an app's first letter to select it; repeat to cycle matches.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)

            Toggle(isOn: $model.usageOrdering) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Order tiles by recent app usage").font(.system(size: 13, weight: .medium))
                    Text("Most recently used apps come first. Overrides drag-to-reorder across sessions.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)

            VStack(alignment: .leading, spacing: 6) {
                Text("Window scope").font(.system(size: 13, weight: .medium))
                Picker("", selection: $model.windowScope) {
                    Text("Current Space").tag(WindowScope.currentSpace)
                    Text("All Spaces").tag(WindowScope.allSpaces)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                Text("All Spaces includes windows from other macOS desktops when WindowServer exposes them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Tile labels").font(.system(size: 13, weight: .medium))
                Picker("", selection: $model.tilePicks) {
                    Text("Numbers (1–9)").tag(TilePicks.numbers)
                    Text("Letters (app initials)").tag(TilePicks.letters)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                Text("Letters mode types each tile's app initials (e.g. \"gc\" for Google Chrome) — type the prefix to pick. Disables 1–9 picks, ⌃+letter app jump, and the wasd movement keys.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Show app in").font(.system(size: 13, weight: .medium))
                Picker("", selection: $model.displayMode) {
                    Text("Dock").tag(DisplayMode.dock)
                    Text("Menu Bar").tag(DisplayMode.menuBar)
                    Text("Hidden").tag(DisplayMode.hidden)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                Text("Hidden mode keeps the app running with no Dock or menu bar UI. Re-launch cmdcmd.app to bring Settings back.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Button("Open Config…") { model.openConfig() }
                Spacer()
                Text(model.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(24)
        .frame(minWidth: 420, minHeight: 700)
    }
}
