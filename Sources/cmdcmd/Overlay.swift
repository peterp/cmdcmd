import AppKit

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ axEl: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>) -> AXError

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

final class Overlay {
    private var window: NSWindow?
    private var view: OverlayView?
    private var backgroundLayer: CALayer?
    private var windowsByDisplay: [String: NSWindow] = [:]
    private var backgroundLayersByDisplay: [String: CALayer] = [:]
    private var visible = false
    private var ignoreResignUntil: CFAbsoluteTime = 0
    private var allTiles: [Tile] = []
    private var tiles: [Tile] = []
    private var gridCols: Int = 1
    private var selectedIndex: Int = 0
    private var spaceHeaderLayers: [CALayer] = []
    private var isZoomed = false
    private var savedFrames: [CGRect] = []
    private var prevFrontPID: pid_t = 0
    private var prevFrontWindowID: CGWindowID?
    private var prevFrontTitle: String = ""
    private var prevPickedWindowID: CGWindowID?
    private var preferredSelection: PreferredSelection?
    private var returnFocus: PreferredSelection?
    private var dragState: DragState?
    private var firstTapFallbackArmed = false
    private var pendingTapPick: DispatchWorkItem?
    private var backgroundTapPickArmed = false
    private var backgroundTapStartPoint: CGPoint?
    private var swipeGesture: SwipeGestureState?
    private var interactiveFrames: [InteractiveFrame] = []
    private var interactiveProgress: CGFloat = 1
    private var interactiveFinishTargetVisible: Bool?
    private var interactiveFinishShouldPick = false
    private var isInteractiveTransition = false
    private var interactivePickFrames: [InteractivePickFrame] = []
    private var interactivePickProgress: CGFloat = 0
    private var interactivePickIndex: Int?
    private var isInteractivePickTransition = false
    private var lastLetterJump: String?
    private let tracker: SpaceTracker
    private var config: Config

    func updateConfig(_ config: Config) {
        self.config = config
        view?.letterPickActive = config.tilePicksMode == .letters
        if config.tilePicksMode != .letters {
            pickBuffer = ""
        }
        applyPreviewQuality()
    }

    private var displayKey: String = "main"
    private var activeScreen: NSScreen?

    private enum InputMode {
        // Keyboard is binary: key presses immediately show/pick/dismiss the
        // highlighted tile. No fractional thresholds apply in this mode.
        case keyboard
        // Gesture is analog: three-finger swipes scrub the animation and use
        // thresholds before committing. Mouse/tap input also uses this mode.
        case gesture
    }

    private var paneColors: [CGWindowID: String] = [:]
    private var inputMode: InputMode = .keyboard

    private struct DragState {
        var index: Int
        var offset: CGPoint
        var startPoint: CGPoint
        var moved: Bool
    }

    private struct InteractiveFrame {
        let tile: Tile
        let source: CGRect
        let grid: CGRect
    }

    private struct InteractivePickFrame {
        let tile: Tile
        let start: CGRect
        let end: CGRect
        let startOpacity: Float
        let endOpacity: Float
        let selected: Bool
    }

    private struct SwipeGestureState {
        let startedVisible: Bool
        var progress: CGFloat
        var interactiveStarted: Bool
        var rejected: Bool
        var pickIndex: Int?
        var preactivatedPick: Bool
    }

    private struct PreferredSelection {
        var windowID: CGWindowID?
        let processID: pid_t
        let bundleIdentifier: String?
        let title: String?
        let targetFrame: CGRect?
        let targetDisplayKey: String?
        let moveDX: Int
        let moveDY: Int
    }

    private struct WindowMoveResult {
        let windowID: CGWindowID?
    }

    private struct FocusedWindow {
        let windowID: CGWindowID?
        let title: String?
    }

    private var savedOrder: [CGWindowID] {
        get {
            (UserDefaults.standard.array(forKey: "tileOrder.\(displayKey)") as? [NSNumber] ?? [])
                .map { $0.uint32Value }
        }
        set {
            UserDefaults.standard.set(newValue.map { NSNumber(value: $0) }, forKey: "tileOrder.\(displayKey)")
        }
    }

    private var workspaceObserver: NSObjectProtocol?
    private var appActivationObserver: NSObjectProtocol?
    private var activeSpaceObserver: NSObjectProtocol?
    private var clickInterceptor: MouseClickInterceptor?
    private var activityTimer: Timer?
    private let search = SearchField()
    private var searchQuery: String = ""
    private var searching: Bool = false

    private var refreshGeneration: Int = 0

    private let labelAssigner = LabelAssigner()
    private var tileLabels: [CGWindowID: String] = [:]
    private var pickBuffer: String = ""

    private static var usageOrder: [String] {
        get { (UserDefaults.standard.array(forKey: "appUsageOrder") as? [String]) ?? [] }
        set { UserDefaults.standard.set(Array(newValue.prefix(128)), forKey: "appUsageOrder") }
    }

    private static func usageKey(pid: pid_t, bundleIdentifier: String?) -> String {
        if let id = bundleIdentifier, !id.isEmpty { return id }
        return "pid:\(pid)"
    }

    private static func usageKey(for tile: Tile) -> String {
        usageKey(pid: tile.ownerPID, bundleIdentifier: tile.window.bundleIdentifier)
    }

    private static func recordUse(of app: NSRunningApplication) {
        guard app.processIdentifier != getpid(), app.activationPolicy == .regular else { return }
        let key = usageKey(pid: app.processIdentifier, bundleIdentifier: app.bundleIdentifier)
        var order = usageOrder.filter { $0 != key }
        order.insert(key, at: 0)
        usageOrder = order
    }

    init(tracker: SpaceTracker, config: Config) {
        self.tracker = tracker
        self.config = config
        clickInterceptor = MouseClickInterceptor { [weak self] type, location in
            self?.handleInterceptedMouseEvent(type: type, cgLocation: location)
        }
        workspaceObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.visible, !self.isPicking else { return }
            guard CFAbsoluteTimeGetCurrent() >= self.ignoreResignUntil else { return }
            // In all-spaces mode the overlay intentionally follows Space
            // switches, so don't dismiss just because macOS briefly changes
            // focus while moving between desktops.
            guard self.config.windowScopeMode != .allSpaces else { return }
            self.hide(activatePrevious: false)
        }
        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Self.recordUse(of: app)
            self?.frontmostApplicationChanged(app)
        }
        activeSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.activeSpaceDidChange()
        }
    }

    private var isPicking = false

    deinit {
        if let o = workspaceObserver {
            NotificationCenter.default.removeObserver(o)
        }
        if let o = appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(o)
        }
        if let o = activeSpaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(o)
        }
    }

    func enterKeyboardMode() {
        inputMode = .keyboard
    }

    func toggle() {
        inputMode = .keyboard
        if visible {
            if NSApp.isActive {
                dismiss()
            } else {
                focusOverlayWindow()
            }
        } else {
            show()
        }
    }

    func showFromExternalTrigger() {
        inputMode = .keyboard
        ignoreResignBriefly()
        if visible {
            focusOverlayWindow()
        } else {
            show()
        }
    }

    func hideFromExternalTrigger() {
        inputMode = .keyboard
        guard visible, !isPicking else { return }
        InputInertiaShield.shared.suppress(for: 0.75)
        hide()
    }

    func performExternalAction(_ action: Action) {
        inputMode = .keyboard
        ignoreResignBriefly()
        if visible {
            focusOverlayWindow()
            dispatch(action)
        } else {
            show()
        }
    }

    func handleTrackpadSwipe(_ event: TrackpadSwipeEvent) {
        guard !isPicking else { return }
        let fullTravel: CGFloat = 0.34
        let deadZone: CGFloat = 0.025
        let swipeCommitFraction: CGFloat = 0.33
        let swipeUpActivationFraction: CGFloat = 0.08

        switch event.phase {
        case .began:
            inputMode = .gesture
            swipeGesture = SwipeGestureState(
                startedVisible: visible,
                progress: visible ? 1 : 0,
                interactiveStarted: false,
                rejected: false,
                pickIndex: nil,
                preactivatedPick: false
            )
        case .changed:
            guard var gesture = swipeGesture else { return }
            if !gesture.interactiveStarted,
               abs(event.deltaX) > max(0.08, abs(event.deltaY) * 1.35) {
                gesture.rejected = true
                swipeGesture = gesture
                return
            }
            guard !gesture.rejected else { return }

            if gesture.startedVisible {
                let progress = Self.clamp01(1 + (event.deltaY / fullTravel))
                gesture.progress = progress
                if progress < 1 - deadZone {
                    InputInertiaShield.shared.suppress(for: 0.35)
                }

                if !gesture.interactiveStarted, progress < 1 - deadZone {
                    gesture.interactiveStarted = beginInteractiveVisibilityTransition(progress: progress)
                }
                if gesture.interactiveStarted {
                    updateInteractiveVisibilityTransition(progress: progress)
                }
            } else {
                let progress = Self.clamp01(event.deltaY / fullTravel)
                gesture.progress = progress

                if !gesture.interactiveStarted, progress >= swipeUpActivationFraction {
                    gesture.interactiveStarted = beginInteractiveVisibilityTransition(progress: progress)
                }
                if gesture.interactiveStarted {
                    updateInteractiveVisibilityTransition(progress: progress)
                }
            }
            swipeGesture = gesture
        case .ended, .cancelled:
            guard let gesture = swipeGesture else { return }
            swipeGesture = nil
            if gesture.interactiveStarted {
                // Swipe gestures commit once they cross 33% of the full
                // travel: swipe up opens, swipe down returns to the original
                // focused window. Reversing back across that line before
                // lifting cancels the commit.
                if gesture.startedVisible {
                    let swipeDownFraction = 1 - gesture.progress
                    let shouldHide = event.phase == .ended && swipeDownFraction >= swipeCommitFraction
                    finishInteractiveVisibilityTransition(visible: !shouldHide)
                } else {
                    let shouldShow = event.phase == .ended && gesture.progress >= swipeCommitFraction
                    finishInteractiveVisibilityTransition(visible: shouldShow)
                }
            } else if !gesture.rejected, event.phase == .ended {
                if gesture.startedVisible, (-event.deltaY / fullTravel) >= swipeCommitFraction {
                    hideFromExternalTrigger()
                } else if !gesture.startedVisible, (event.deltaY / fullTravel) >= swipeCommitFraction {
                    showFromExternalTrigger()
                }
            }
        case .tap:
            pickFromTrackpadTap()
        }
    }

    private func pickFromTrackpadTap() {
        guard visible, !isPicking else { return }
        inputMode = .gesture
        cancelPendingTapPick()
        backgroundTapPickArmed = false
        backgroundTapStartPoint = nil

        if selectTileUnderCursorIfPresent() {
            firstTapFallbackArmed = false
            pick()
            return
        }

        if firstTapFallbackArmed, tiles.indices.contains(selectedIndex) {
            firstTapFallbackArmed = false
            pick()
        }
    }

    @discardableResult
    private func selectTileUnderCursorIfPresent() -> Bool {
        guard let idx = tileIndexUnderCursor() else { return false }
        selectedIndex = idx
        updateSelection()
        return true
    }

    private func tileIndexUnderCursor() -> Int? {
        let screenPoint = NSEvent.mouseLocation
        let candidates = windowsByDisplay.isEmpty
            ? window.map { [$0] } ?? []
            : Array(windowsByDisplay.values)
        guard let targetWindow = candidates.first(where: { $0.frame.contains(screenPoint) }) ?? window else { return nil }
        let point = CGPoint(
            x: screenPoint.x - targetWindow.frame.minX,
            y: screenPoint.y - targetWindow.frame.minY
        )
        return tiles.firstIndex(where: { tileContainsPoint($0, point: point) })
    }

    private func preactivateInteractiveSwipePick(index: Int?) {
        guard visible, !isPicking else { return }
        let resolvedIndex = index.flatMap { tiles.indices.contains($0) ? $0 : nil }
            ?? (tiles.indices.contains(selectedIndex) ? selectedIndex : nil)
        guard let resolvedIndex else { return }
        selectedIndex = resolvedIndex
        updateSelection()
        let tile = tiles[resolvedIndex]
        let windowID = CGWindowID(tile.window.windowID)
        Log.debug("swipe-down preactivating index=\(resolvedIndex) wid=\(windowID)")
        ignoreResignBriefly()
        activateSpaceIfNeeded(for: tile.window)
        activateWindow(pid: tile.ownerPID, windowID: windowID, title: tile.window.title, reassert: false)
    }

    private func pickFromSwipeDown(index: Int? = nil, selectUnderCursor: Bool = true) {
        guard visible, !isPicking else { return }
        InputInertiaShield.shared.suppress(for: 0.75)
        cancelPendingTapPick()
        backgroundTapPickArmed = false
        backgroundTapStartPoint = nil

        if let index, tiles.indices.contains(index) {
            selectedIndex = index
            updateSelection()
            Log.debug("swipe-down picking armed tile index=\(index) wid=\(tiles[index].window.windowID)")
        } else if selectUnderCursor, inputMode != .keyboard {
            selectTileUnderCursorIfPresent()
        }

        guard tiles.indices.contains(selectedIndex) else {
            window?.alphaValue = 0
            hide(activatePrevious: false)
            return
        }

        firstTapFallbackArmed = false
        pick()
    }

    private func completeInteractiveSwipePick(index: Int?) {
        guard visible, !isPicking else { return }
        InputInertiaShield.shared.suppress(for: 0.75)
        cancelPendingTapPick()
        backgroundTapPickArmed = false
        backgroundTapStartPoint = nil

        if let index, tiles.indices.contains(index) {
            selectedIndex = index
            updateSelection()
            Log.debug("swipe-down completing interactive pick index=\(index) wid=\(tiles[index].window.windowID)")
        }

        guard tiles.indices.contains(selectedIndex) else {
            window?.alphaValue = 0
            hide(activatePrevious: false)
            return
        }

        let tile = tiles[selectedIndex]
        promoteFocusedPreview(tile)
        let pid = tile.ownerPID
        let windowID = CGWindowID(tile.window.windowID)
        let title = tile.window.title
        prevFrontPID = 0
        prevPickedWindowID = windowID
        firstTapFallbackArmed = false
        isPicking = true

        // The swipe gesture already scrubbed/finished the zoom-in animation.
        // Activate directly here instead of starting pick()'s second animation,
        // so the gesture's animation is the full end-to-end pick transition.
        activateSpaceIfNeeded(for: tile.window)
        activateWindow(pid: pid, windowID: windowID, title: title)
        window?.alphaValue = 0
        hide(activatePrevious: false)
        isPicking = false
    }

    private func ignoreResignBriefly() {
        ignoreResignUntil = CFAbsoluteTimeGetCurrent() + 1.0
    }

    private func focusOverlayWindow() {
        NSApp.activate(ignoringOtherApps: true)
        window?.orderFrontRegardless()
        window?.makeKeyAndOrderFront(nil)
        if let v = view { window?.makeFirstResponder(v) }
    }

    private func handleInterceptedMouseEvent(type: CGEventType, cgLocation: CGPoint) {
        guard visible, !isPicking else { return }
        let screenPoint = Self.nsScreenPoint(fromCGEventLocation: cgLocation)
        let candidates = windowsByDisplay.isEmpty
            ? window.map { [$0] } ?? []
            : Array(windowsByDisplay.values)
        guard let targetWindow = candidates.first(where: { $0.frame.contains(screenPoint) }) ?? window else { return }
        let point = CGPoint(
            x: screenPoint.x - targetWindow.frame.minX,
            y: screenPoint.y - targetWindow.frame.minY
        )
        switch type {
        case .leftMouseDown:
            mouseDownAt(point)
        case .leftMouseDragged:
            mouseDraggedAt(point)
        case .leftMouseUp:
            mouseUpAt(point)
        default:
            break
        }
    }

    private func armFirstTapFallback() {
        firstTapFallbackArmed = true
        backgroundTapPickArmed = false
        backgroundTapStartPoint = nil
        cancelPendingTapPick()
    }

    private func cancelPendingTapPick() {
        pendingTapPick?.cancel()
        pendingTapPick = nil
    }

    private func scheduleTapPickFallback(index: Int, requireMouseDownState: Bool) {
        cancelPendingTapPick()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.visible,
                  !self.isPicking,
                  self.tiles.indices.contains(index) else { return }
            if requireMouseDownState {
                guard let state = self.dragState,
                      state.index == index,
                      !state.moved else { return }
            } else {
                guard self.backgroundTapPickArmed else { return }
            }
            self.selectedIndex = index
            self.updateSelection()
            self.dragState = nil
            self.backgroundTapPickArmed = false
            self.backgroundTapStartPoint = nil
            self.pick()
        }
        pendingTapPick = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
    }

    private func beginInteractiveVisibilityTransition(progress: CGFloat) -> Bool {
        guard config.animations, config.windowScopeMode == .currentSpace else { return false }
        ignoreResignBriefly()
        isInteractiveTransition = true
        interactiveProgress = Self.clamp01(progress)
        interactiveFinishTargetVisible = nil
        interactiveFinishShouldPick = false

        if visible {
            guard !tiles.isEmpty else {
                isInteractiveTransition = false
                return false
            }
            prepareInteractiveFramesFromCurrentTiles()
            applyInteractiveVisibilityProgress(interactiveProgress)
        } else {
            show(interactive: true, initialProgress: interactiveProgress)
        }
        return true
    }

    private func updateInteractiveVisibilityTransition(progress: CGFloat) {
        interactiveProgress = Self.clamp01(progress)
        guard isInteractiveTransition, !interactiveFrames.isEmpty else { return }
        applyInteractiveVisibilityProgress(interactiveProgress)
    }

    private func beginInteractivePickTransition(index requestedIndex: Int?) -> Bool {
        guard visible,
              config.animations,
              config.windowScopeMode == .currentSpace else { return false }
        let index = requestedIndex.flatMap { tiles.indices.contains($0) ? $0 : nil }
            ?? tileIndexUnderCursor()
            ?? (tiles.indices.contains(selectedIndex) ? selectedIndex : nil)
        guard let index, tiles.indices.contains(index) else { return false }

        ignoreResignBriefly()
        selectedIndex = index
        updateSelection()
        promoteFocusedPreview(tiles[index])
        guard let overlayWindow = overlayWindow(for: tiles[index].window) ?? window else { return false }
        interactivePickFrames = tiles.enumerated().map { i, tile in
            let start = tile.layer.presentation()?.frame ?? tile.layer.frame
            let end = Self.contentLocalRect(forSourceCGFrame: tile.window.frame, overlayWindow: overlayWindow)
            return InteractivePickFrame(
                tile: tile,
                start: start,
                end: end,
                startOpacity: Float(tile.layer.presentation()?.opacity ?? tile.layer.opacity),
                endOpacity: 1,
                selected: i == index
            )
        }
        interactivePickProgress = 0
        interactivePickIndex = index
        isInteractivePickTransition = true
        isInteractiveTransition = false
        interactiveFrames = []
        suspendFrames()
        applyInteractivePickProgress(0)
        return true
    }

    private func updateInteractivePickTransition(progress: CGFloat) {
        interactivePickProgress = Self.clamp01(progress)
        guard isInteractivePickTransition, !interactivePickFrames.isEmpty else { return }
        applyInteractivePickProgress(interactivePickProgress)
    }

    private func finishInteractivePickTransition(commit: Bool, index requestedIndex: Int?) {
        guard isInteractivePickTransition, !interactivePickFrames.isEmpty else {
            if commit { pickFromSwipeDown(index: requestedIndex, selectUnderCursor: requestedIndex == nil) }
            return
        }
        if let requestedIndex, tiles.indices.contains(requestedIndex) {
            selectedIndex = requestedIndex
            interactivePickIndex = requestedIndex
            updateSelection()
        }
        if commit {
            InputInertiaShield.shared.suppress(for: 0.75)
        }

        let targetProgress: CGFloat = commit ? 1 : 0
        let distance = abs(targetProgress - interactivePickProgress)
        let duration = max(0.06, animationDuration(Self.baseShowDuration) * TimeInterval(distance))
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(Self.smoothEasing)
        CATransaction.setCompletionBlock { [weak self] in
            guard let self else { return }
            let finalIndex = self.interactivePickIndex ?? self.selectedIndex
            self.isInteractivePickTransition = false
            self.interactivePickFrames = []
            self.interactivePickProgress = targetProgress
            self.interactivePickIndex = nil
            if commit {
                self.completeInteractiveSwipePick(index: finalIndex)
            } else {
                self.backgroundLayer?.opacity = 1
                for t in self.tiles {
                    t.layer.zPosition = 0
                    t.layer.opacity = 1
                }
                self.resumeFrames(after: 0)
                self.updateSelection()
                self.focusOverlayWindow()
            }
        }
        for frame in interactivePickFrames {
            frame.tile.setFrame(commit ? frame.end : frame.start)
            frame.tile.layer.opacity = commit ? frame.endOpacity : frame.startOpacity
        }
        backgroundLayer?.opacity = Float(commit ? 0 : 1)
        CATransaction.commit()
    }

    private func applyInteractivePickProgress(_ rawProgress: CGFloat) {
        let progress = Self.clamp01(rawProgress)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for frame in interactivePickFrames {
            frame.tile.setFrame(Self.interpolate(from: frame.start, to: frame.end, progress: progress))
            frame.tile.layer.opacity = frame.startOpacity + (frame.endOpacity - frame.startOpacity) * Float(progress)
            if frame.selected {
                frame.tile.layer.zPosition = 1_000_000
                frame.tile.layer.borderWidth = 3 * (1 - progress)
                frame.tile.layer.shadowOpacity = Float(0.6 * (1 - progress) + 0.35 * progress)
            } else {
                frame.tile.layer.zPosition = 0
            }
        }
        backgroundLayer?.opacity = Float(1 - progress)
        CATransaction.commit()
    }

    private func finishInteractiveVisibilityTransition(visible targetVisible: Bool, pickSelected: Bool = false, pickIndex: Int? = nil) {
        guard isInteractiveTransition else {
            if targetVisible { showFromExternalTrigger() }
            else if pickSelected { pickFromSwipeDown(index: pickIndex, selectUnderCursor: pickIndex == nil) }
            else { hideFromExternalTrigger() }
            return
        }
        guard !interactiveFrames.isEmpty else {
            interactiveFinishTargetVisible = targetVisible
            interactiveFinishShouldPick = pickSelected
            return
        }

        if pickSelected {
            if let pickIndex, tiles.indices.contains(pickIndex) {
                selectedIndex = pickIndex
                updateSelection()
            } else {
                selectTileUnderCursorIfPresent()
            }
        }
        if !targetVisible {
            InputInertiaShield.shared.suppress(for: 0.75)
            if !pickSelected {
                promoteFocusedPreview(returnFocusTile())
            }
        }

        let targetProgress: CGFloat = targetVisible ? 1 : 0
        let distance = abs(targetProgress - interactiveProgress)
        let duration = max(0.06, animationDuration(Self.baseShowDuration) * TimeInterval(distance))

        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(Self.smoothEasing)
        CATransaction.setCompletionBlock { [weak self] in
            guard let self else { return }
            self.interactiveFinishTargetVisible = nil
            self.interactiveFinishShouldPick = false
            self.interactiveProgress = targetProgress
            self.isInteractiveTransition = false
            self.interactiveFrames = []
            if targetVisible {
                self.resumeFrames(after: 0)
                self.updateSelection()
            } else if pickSelected {
                self.completeInteractiveSwipePick(index: pickIndex)
            } else {
                self.window?.alphaValue = 0
                self.hide(activatePrevious: true)
            }
        }
        for frame in interactiveFrames {
            frame.tile.setFrame(targetVisible ? frame.grid : frame.source)
        }
        backgroundLayer?.opacity = Float(targetProgress)
        CATransaction.commit()
    }

    private func prepareInteractiveFramesFromCurrentTiles() {
        guard let w = window else { return }
        interactiveFrames = tiles.map { tile in
            let grid = tile.layer.presentation()?.frame ?? tile.layer.frame
            let source = Self.contentLocalRect(forSourceCGFrame: tile.window.frame, overlayWindow: w)
            return InteractiveFrame(tile: tile, source: source, grid: grid)
        }
        suspendFrames()
    }

    private func applyInteractiveVisibilityProgress(_ rawProgress: CGFloat) {
        let progress = Self.clamp01(rawProgress)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for frame in interactiveFrames {
            frame.tile.highlight = .none
            frame.tile.setFrame(Self.interpolate(from: frame.source, to: frame.grid, progress: progress))
            frame.tile.layer.opacity = 1
        }
        backgroundLayer?.opacity = Float(progress)
        CATransaction.commit()
    }

    private func dismiss() {
        guard visible, !isPicking else { return }
        if tiles.indices.contains(selectedIndex) {
            pick()
        } else {
            hide()
        }
    }

    private func show(interactive: Bool = false, initialProgress: CGFloat = 1) {
        interactivePickFrames = []
        interactivePickIndex = nil
        isInteractivePickTransition = false
        if interactive {
            isInteractiveTransition = true
            interactiveProgress = Self.clamp01(initialProgress)
            interactiveFrames = []
            interactiveFinishTargetVisible = nil
            interactiveFinishShouldPick = false
        } else {
            isInteractiveTransition = false
            interactiveFrames = []
            interactiveFinishTargetVisible = nil
            interactiveFinishShouldPick = false
            interactiveProgress = 1
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        let prevApp = NSWorkspace.shared.frontmostApplication
        prevFrontPID = prevApp?.processIdentifier ?? 0
        if let prevApp { Self.recordUse(of: prevApp) }
        let focused = focusedWindow(pid: prevFrontPID)
        prevFrontWindowID = focused?.windowID
        prevFrontTitle = focused?.title ?? ""
        returnFocus = nil
        let screen = Self.cursorScreen()
        activeScreen = screen
        let baseDisplayKey = Self.displayKeyString(for: screen)
        displayKey = config.windowScopeMode == .allSpaces ? "all-displays" : baseDisplayKey
        visible = true
        clickInterceptor?.setEnabled(true)
        armFirstTapFallback()
        refreshGeneration &+= 1
        let gen = refreshGeneration
        startActivityTimer()
        Log.debug(String(format: "show: setup=%.1fms prevFrontPID=%d wid=%@ title=\"%@\"",
                         (CFAbsoluteTimeGetCurrent() - t0) * 1000,
                         prevFrontPID, prevFrontWindowID.map(String.init) ?? "nil", prevFrontTitle as NSString))

        Task { await prepareAndShow(gen: gen, screen: screen) }
    }

    private func renderOverlay(windows: [WindowInfo], screen: NSScreen) {
        guard visible else { return }
        let t0 = CFAbsoluteTimeGetCurrent()
        let scope = config.windowScopeMode
        let screens = scope == .allSpaces ? NSScreen.screens : [screen]
        let visibleFrame = screen.visibleFrame
        let displayBounds = CGDisplayBounds(Self.displayID(for: screen))
        let candidates = windows
            .filter(Self.isCapturable)
            .filter { w in
                switch scope {
                case .currentSpace:
                    return Self.windowMostlyOn(displayBounds: displayBounds, window: w)
                case .allSpaces:
                    return Self.screenForWindow(w, in: screens) != nil
                }
            }
        if scope == .allSpaces {
            let summary = Dictionary(grouping: candidates) { w in
                Self.screenForWindow(w, in: screens).map(Self.displayKeyString(for:)) ?? "unknown"
            }
            .map { "\($0.key)=\($0.value.count)" }
            .sorted()
            .joined(separator: ", ")
            Log.write("all-displays candidates n=\(candidates.count) screens=[\(summary)]")
        }
        let tFilter = CFAbsoluteTimeGetCurrent()
        let createdWindow = window == nil
        let primaryWindow: NSWindow
        if scope == .allSpaces {
            primaryWindow = ensureWindows(for: screens, primary: screen)
        } else {
            let w = window ?? makeWindow(frame: visibleFrame)
            window = w
            w.setFrame(visibleFrame, display: false)
            w.alphaValue = 1
            primaryWindow = w
        }
        let tWindow = CFAbsoluteTimeGetCurrent()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clearTilesForRerender()
        installTiles(candidates: candidates)
        // Match each tile's z-order to its source window's WindowServer
        // z-order (candidates[0] is front-most) so tiles overlap correctly
        // at the start of show / end of dismiss instead of shuffling past
        // each other mid-flight.
        for (i, c) in candidates.enumerated() {
            let z = CGFloat(candidates.count - i)
            if let t = allTiles.first(where: { $0.window.windowID == c.windowID }) {
                t.layer.zPosition = z
            }
        }
        // Capture each tile's final grid frame, then teleport to its source
        // window frame so animateShow (or an interactive swipe) can fly all
        // tiles in Exposé-style.
        let gridFrames = tiles.map { $0.layer.frame }
        let sourceFrames = tiles.map { Self.contentLocalRect(forSourceCGFrame: $0.window.frame, overlayWindow: primaryWindow) }
        let canAnimateVisibility = config.animations && scope == .currentSpace
        if canAnimateVisibility {
            backgroundLayer?.opacity = Float(isInteractiveTransition ? interactiveProgress : 0)
            for (i, t) in tiles.enumerated() {
                t.setFrame(sourceFrames[i])
            }
        }
        CATransaction.commit()
        let tTiles = CFAbsoluteTimeGetCurrent()
        if scope == .allSpaces {
            for w in windowsByDisplay.values { w.orderFrontRegardless() }
        }
        primaryWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let v = view { primaryWindow.makeFirstResponder(v) }
        let tFront = CFAbsoluteTimeGetCurrent()
        if isInteractiveTransition, canAnimateVisibility {
            interactiveFrames = zip(zip(tiles, sourceFrames), gridFrames).map { pair, grid in
                InteractiveFrame(tile: pair.0, source: pair.1, grid: grid)
            }
            suspendFrames()
            applyInteractiveVisibilityProgress(interactiveProgress)
            if let targetVisible = interactiveFinishTargetVisible {
                finishInteractiveVisibilityTransition(visible: targetVisible, pickSelected: interactiveFinishShouldPick)
            }
        } else if scope == .allSpaces { updateSelection() }
        else { animateShow(gridFrames: gridFrames) }
        let tEnd = CFAbsoluteTimeGetCurrent()
        Log.debug(String(format: "render: filter=%.1f window=%.1f(new=%@) installTiles=%.1f orderFront+activate=%.1f animate=%.1f total=%.1f n=%d",
                         (tFilter - t0) * 1000,
                         (tWindow - tFilter) * 1000, createdWindow ? "yes" : "no",
                         (tTiles - tWindow) * 1000,
                         (tFront - tTiles) * 1000,
                         (tEnd - tFront) * 1000,
                         (tEnd - t0) * 1000,
                         candidates.count))
    }

    private static func cursorScreen() -> NSScreen {
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(p) }) ?? NSScreen.main ?? NSScreen.screens.first!
    }

    private static func clamp01(_ value: CGFloat) -> CGFloat {
        min(1, max(0, value))
    }

    private static func nsScreenPoint(fromCGEventLocation point: CGPoint) -> CGPoint {
        guard let primary = NSScreen.screens.first else { return point }
        return CGPoint(x: point.x, y: primary.frame.maxY - point.y)
    }

    private static func interpolate(from a: CGRect, to b: CGRect, progress rawProgress: CGFloat) -> CGRect {
        let p = clamp01(rawProgress)
        return CGRect(
            x: a.origin.x + (b.origin.x - a.origin.x) * p,
            y: a.origin.y + (b.origin.y - a.origin.y) * p,
            width: a.width + (b.width - a.width) * p,
            height: a.height + (b.height - a.height) * p
        )
    }

    private static func displayID(for screen: NSScreen) -> CGDirectDisplayID {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return (screen.deviceDescription[key] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
    }

    private static func displayKeyString(for screen: NSScreen) -> String {
        let id = displayID(for: screen)
        if let uuidRef = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
           let cf = CFUUIDCreateString(nil, uuidRef) as String? {
            return cf
        }
        return "id-\(id)"
    }

    private static func allScreensVisibleFrame() -> CGRect {
        NSScreen.screens.map(\.visibleFrame).reduce(CGRect.null) { $0.union($1) }
    }

    private func ensureWindows(for screens: [NSScreen], primary: NSScreen) -> NSWindow {
        let validKeys = Set(screens.map(Self.displayKeyString(for:)))
        for (key, win) in windowsByDisplay where !validKeys.contains(key) {
            win.orderOut(nil)
            windowsByDisplay.removeValue(forKey: key)
            backgroundLayersByDisplay.removeValue(forKey: key)
        }

        var primaryWindow: NSWindow?
        for screen in screens {
            let key = Self.displayKeyString(for: screen)
            let w: NSWindow
            if let existing = windowsByDisplay[key] {
                w = existing
                w.setFrame(screen.visibleFrame, display: false)
            } else {
                w = makeWindow(frame: screen.visibleFrame)
                windowsByDisplay[key] = w
                if let bg = backgroundLayer { backgroundLayersByDisplay[key] = bg }
            }
            w.alphaValue = 1
            if key == Self.displayKeyString(for: primary) {
                primaryWindow = w
                window = w
            }
        }
        if primaryWindow == nil {
            primaryWindow = windowsByDisplay[Self.displayKeyString(for: primary)] ?? windowsByDisplay.values.first
        }
        if let primaryWindow, let primaryView = primaryWindow.contentView as? OverlayView {
            view = primaryView
        }
        return primaryWindow ?? makeWindow(frame: primary.visibleFrame)
    }

    private func startActivityTimer() {
        activityTimer?.invalidate()
        guard config.livePreviewsEnabled else { return }
        activityTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            for t in self.allTiles { t.updateActivity(now: now) }
        }
    }

    private func stopActivityTimer() {
        activityTimer?.invalidate()
        activityTimer = nil
    }

    private func activeSpaceDidChange() {
        guard visible, config.windowScopeMode == .allSpaces, !isPicking else { return }
        let screen = Self.cursorScreen()
        activeScreen = screen
        displayKey = "all-displays"
        refreshGeneration &+= 1
        let gen = refreshGeneration
        Log.write("active space changed; refreshing overlay for space=\(tracker.activeSpace())")
        Task { await prepareAndShow(gen: gen, screen: screen) }
    }

    private func focusedWindow(pid: pid_t) -> FocusedWindow? {
        guard pid > 0 else { return nil }
        let app = AXUIElementCreateApplication(pid)
        var win: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &win) == .success,
              CFGetTypeID(win) == AXUIElementGetTypeID() else { return nil }
        let axWin = win as! AXUIElement
        return FocusedWindow(windowID: axWindowID(axWin), title: axTitle(axWin))
    }

    private func frontmostApplicationChanged(_ app: NSRunningApplication) {
        guard app.processIdentifier != getpid(), app.activationPolicy == .regular else { return }
        guard !(visible && (isInteractivePickTransition || isInteractiveTransition)) else { return }
        prevFrontPID = app.processIdentifier
        let focused = focusedWindow(pid: prevFrontPID)
        prevFrontWindowID = focused?.windowID
        prevFrontTitle = focused?.title ?? ""
        if visible, !isPicking {
            preferredSelection = nil
            returnFocus = nil
            selectActualFocusedWindow()
        }
    }

    private func selectActualFocusedWindow() {
        let idMatch = prevFrontWindowID.flatMap { wid in
            tiles.firstIndex(where: { CGWindowID($0.window.windowID) == wid })
        }
        let titleMatch = tiles.firstIndex(where: { $0.ownerPID == prevFrontPID && ($0.window.title ?? "") == prevFrontTitle })
        let pidMatch = tiles.firstIndex(where: { $0.ownerPID == prevFrontPID })
        guard let idx = idMatch ?? titleMatch ?? pidMatch else { return }
        selectedIndex = idx
        updateSelection()
        Log.write("focus changed selected wid=\(tiles[idx].window.windowID) pid=\(prevFrontPID) title=\(prevFrontTitle)")
    }

    private func prepareAndShow(gen: Int, screen: NSScreen) async {
        let windows = WindowInfo.enumerate(scope: config.windowScopeMode, tracker: tracker)
        await MainActor.run {
            guard self.visible, gen == self.refreshGeneration else { return }
            self.renderOverlay(windows: windows, screen: screen)
        }
    }

    private static let smoothEasing = CAMediaTimingFunction(controlPoints: 0.42, 0, 0.58, 1)
    private static let baseShowDuration: TimeInterval = 0.2
    private static let baseDismissDuration: TimeInterval = 0.2
    private static let baseHideDuration: TimeInterval = 0.10
    private static let baseLayoutDuration: TimeInterval = 0.18
    private static let basePeekDuration: TimeInterval = 0.12

    private func animationDuration(_ base: TimeInterval) -> TimeInterval {
        base / config.animationSpeedOrDefault
    }

    private func suspendFrames() {
        for t in allTiles { t.suppressFrames = true }
    }

    private func resumeFrames(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            for t in self.allTiles { t.suppressFrames = false }
        }
    }

    private func animateShow(gridFrames: [CGRect]) {
        guard config.animations, !tiles.isEmpty, gridFrames.count == tiles.count else {
            updateSelection()
            return
        }
        suspendFrames()
        // Make sure the teleport-to-source state from renderOverlay is on
        // screen before we kick off the fly-in animation.
        CATransaction.flush()

        let duration = animationDuration(Self.baseShowDuration)
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(Self.smoothEasing)
        for (i, t) in tiles.enumerated() {
            t.highlight = .none
            t.setFrame(gridFrames[i])
        }
        backgroundLayer?.opacity = 1
        CATransaction.commit()

        resumeFrames(after: duration)

        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            self?.updateSelection()
        }
    }

    /// Convert a CGWindowList-style frame (top-left origin, anchored at the
    /// primary display) into the overlay content view's local coordinate
    /// space (bottom-left origin, relative to the overlay window).
    private static func contentLocalRect(forSourceCGFrame cg: CGRect, overlayWindow w: NSWindow) -> CGRect {
        guard let primary = NSScreen.screens.first else { return cg }
        let primaryMaxY = primary.frame.maxY
        let nsX = cg.origin.x
        let nsY = primaryMaxY - cg.origin.y - cg.height
        let winFrame = w.frame
        return CGRect(
            x: nsX - winFrame.origin.x,
            y: nsY - winFrame.origin.y,
            width: cg.width,
            height: cg.height
        )
    }

    private static func visibleCGBounds(for screen: NSScreen) -> CGRect {
        nsFrameToCG(screen.visibleFrame)
    }

    private static func nsFrameToCG(_ ns: CGRect) -> CGRect {
        guard let primary = NSScreen.screens.first else { return ns }
        let primaryMaxY = primary.frame.maxY
        return CGRect(x: ns.minX, y: primaryMaxY - ns.maxY, width: ns.width, height: ns.height)
    }

    private static func frame(_ a: CGRect, matches b: CGRect, tolerance: CGFloat = 8) -> Bool {
        abs(a.minX - b.minX) <= tolerance &&
        abs(a.minY - b.minY) <= tolerance &&
        abs(a.width - b.width) <= tolerance &&
        abs(a.height - b.height) <= tolerance
    }

    private static func roundedFrame(_ frame: CGRect) -> CGRect {
        CGRect(
            x: frame.origin.x.rounded(),
            y: frame.origin.y.rounded(),
            width: frame.width.rounded(),
            height: frame.height.rounded()
        )
    }

    private static func windowMostlyOn(displayBounds: CGRect, window: WindowInfo) -> Bool {
        let inter = window.frame.intersection(displayBounds)
        guard !inter.isNull else { return false }
        let interArea = inter.width * inter.height
        let total = window.frame.width * window.frame.height
        return total > 0 && interArea / total >= 0.5
    }

    private static func screenForWindow(_ window: WindowInfo, in screens: [NSScreen]) -> NSScreen? {
        var best: (screen: NSScreen, area: CGFloat)?
        for screen in screens {
            let inter = window.frame.intersection(CGDisplayBounds(displayID(for: screen)))
            guard !inter.isNull else { continue }
            let area = inter.width * inter.height
            if area > (best?.area ?? 0) {
                best = (screen, area)
            }
        }
        return best?.area ?? 0 > 0 ? best?.screen : nil
    }

    private func orderTiles(_ tiles: [Tile]) -> [Tile] {
        let saved = savedOrder
        if config.usageOrderingEnabled {
            let usage = Self.usageOrder
            let usageRanks = Dictionary(uniqueKeysWithValues: usage.enumerated().map { ($1, $0) })
            let savedRanks = Dictionary(uniqueKeysWithValues: saved.enumerated().map { ($1, $0) })
            return tiles.sorted { a, b in
                let ar = usageRanks[Self.usageKey(for: a)] ?? Int.max
                let br = usageRanks[Self.usageKey(for: b)] ?? Int.max
                if ar != br { return ar < br }
                let asr = savedRanks[CGWindowID(a.window.windowID)] ?? Int.max
                let bsr = savedRanks[CGWindowID(b.window.windowID)] ?? Int.max
                if asr != bsr { return asr < bsr }
                return a.window.windowID < b.window.windowID
            }
        } else if saved.isEmpty {
            return tiles
        } else {
            let presentIDs = Set(tiles.map { CGWindowID($0.window.windowID) })
            let knownInOrder = saved.filter { presentIDs.contains($0) }
            let knownIDs = Set(knownInOrder)
            let known = knownInOrder.compactMap { wid in tiles.first(where: { CGWindowID($0.window.windowID) == wid }) }
            let unknown = tiles.filter { !knownIDs.contains(CGWindowID($0.window.windowID)) }
            return known + unknown
        }
    }

    private func clearTilesForRerender() {
        clearSpaceHeaders()
        let oldTiles = allTiles
        allTiles = []
        tiles = []
        selectedIndex = 0
        for t in oldTiles { t.layer.removeFromSuperlayer() }
        if !oldTiles.isEmpty {
            Task(priority: .utility) {
                await withTaskGroup(of: Void.self) { group in
                    for t in oldTiles {
                        group.addTask(priority: .utility) { await t.stop() }
                    }
                }
            }
        }
    }

    private func installTiles(candidates: [WindowInfo]) {
        let mcTiles: [Tile] = candidates.map { w in
            Tile(window: w, ownerPID: w.processID)
        }

        let ordered = orderTiles(mcTiles)
        savedOrder = ordered.map { CGWindowID($0.window.windowID) }

        allTiles = ordered
        for t in ordered {
            overlayWindow(for: t.window)?.contentView?.layer?.addSublayer(t.layer)
        }
        rebuildDisplayed()
        let preferredMatch = preferredSelection.flatMap { preferredSelectionIndex(in: tiles, for: $0) }
        if let preferred = preferredSelection, let i = preferredMatch {
            let tile = tiles[i]
            var updatedPreferred = preferred
            updatedPreferred.windowID = CGWindowID(tile.window.windowID)
            preferredSelection = updatedPreferred
            returnFocus = updatedPreferred
            rememberFocus(on: tile)
            if let targetScreen = screen(forDisplayKey: updatedPreferred.targetDisplayKey) ?? Self.screenForWindow(tile.window, in: NSScreen.screens),
               let movedIndex = placeMovedTile(tile, targetScreen: targetScreen, dx: updatedPreferred.moveDX, dy: updatedPreferred.moveDY) {
                selectedIndex = movedIndex
                renumberTiles()
                Log.write("move selection matched wid=\(tile.window.windowID) display=\(Self.displayKeyString(for: targetScreen)) index=\(movedIndex) screenPos=\(screenPosition(of: tile) ?? -1)")
            }
        }
        let fallbackMatch: Int?
        if preferredSelection == nil {
            let focusIDMatch = prevFrontWindowID.flatMap { wid in tiles.firstIndex(where: { CGWindowID($0.window.windowID) == wid }) }
            let titleMatch = tiles.firstIndex(where: { $0.ownerPID == prevFrontPID && ($0.window.title ?? "") == prevFrontTitle })
            let pidMatch = tiles.firstIndex(where: { $0.ownerPID == prevFrontPID })
            let pickedMatch = prevPickedWindowID.flatMap { wid in tiles.firstIndex(where: { CGWindowID($0.window.windowID) == wid }) }
            fallbackMatch = focusIDMatch ?? titleMatch ?? pidMatch ?? pickedMatch
        } else {
            fallbackMatch = nil
        }
        if preferredMatch == nil, let i = fallbackMatch {
            selectedIndex = i
            updateSelection()
        } else if preferredMatch != nil {
            updateSelection()
        }
        if preferredMatch != nil {
            preferredSelection = nil
        }
        applyPreviewQuality(captureIfNeeded: false)
        let live = config.livePreviewsEnabled
        Task {
            await withTaskGroup(of: Void.self) { group in
                for t in ordered {
                    group.addTask {
                        await t.snapshot()
                        if live { await t.start() }
                    }
                }
            }
        }
    }

    private func preferredSelectionIndex(in tiles: [Tile], for preferred: PreferredSelection) -> Int? {
        let candidates = tiles.indices.filter { tiles[$0].ownerPID == preferred.processID }
        guard !candidates.isEmpty else { return nil }

        if let id = preferred.windowID,
           let exact = candidates.first(where: { CGWindowID(tiles[$0].window.windowID) == id }),
           preferred.targetFrame.map({ Self.framesAreClose(tiles[exact].window.frame, to: $0) }) ?? true {
            return exact
        }

        let scored = candidates.map { idx in
            (idx, preferredSelectionScore(tile: tiles[idx], preferred: preferred))
        }
        guard let best = scored.min(by: { $0.1 < $1.1 }) else { return nil }
        if let target = preferred.targetFrame {
            let distance = Self.centerDistance(tiles[best.0].window.frame, target)
            let maxDistance = max(CGFloat(300), hypot(target.width, target.height) * 0.75)
            guard distance <= maxDistance else { return nil }
        }
        return best.0
    }

    private func preferredSelectionScore(tile: Tile, preferred: PreferredSelection) -> CGFloat {
        var score: CGFloat = 0
        if let target = preferred.targetFrame {
            score += Self.frameDistanceScore(tile.window.frame, target)
        }
        if let bundle = preferred.bundleIdentifier,
           let tileBundle = tile.window.bundleIdentifier,
           bundle != tileBundle {
            score += 5_000
        }
        let wantedTitle = Self.normalizedTitle(preferred.title)
        if !wantedTitle.isEmpty, Self.normalizedTitle(tile.window.title) != wantedTitle {
            score += 3_000
        }
        return score
    }

    private static func normalizedTitle(_ title: String?) -> String {
        (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func framesAreClose(_ a: CGRect, to b: CGRect) -> Bool {
        centerDistance(a, b) <= max(CGFloat(120), hypot(b.width, b.height) * 0.25)
    }

    private static func frameDistanceScore(_ a: CGRect, _ b: CGRect) -> CGFloat {
        centerDistance(a, b) + abs(a.width - b.width) * 0.25 + abs(a.height - b.height) * 0.25
    }

    private static func centerDistance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        hypot(a.midX - b.midX, a.midY - b.midY)
    }

    private func screen(forDisplayKey key: String?) -> NSScreen? {
        guard let key else { return nil }
        return NSScreen.screens.first { Self.displayKeyString(for: $0) == key }
    }

    @discardableResult
    private func placeMovedTile(_ tile: Tile, targetScreen: NSScreen, dx: Int, dy: Int) -> Int? {
        let allResult = reorderedTiles(allTiles, moving: tile, targetScreen: targetScreen, dx: dx, dy: dy)
        allTiles = allResult.tiles

        let visibleResult = reorderedTiles(tiles, moving: tile, targetScreen: targetScreen, dx: dx, dy: dy)
        tiles = visibleResult.tiles

        savedOrder = allTiles.map { CGWindowID($0.window.windowID) }
        return visibleResult.index ?? tiles.firstIndex(where: { $0 === tile })
    }

    private func reorderedTiles(_ source: [Tile], moving tile: Tile, targetScreen: NSScreen, dx: Int, dy: Int) -> (tiles: [Tile], index: Int?) {
        var list = source
        guard let oldIndex = list.firstIndex(where: { $0 === tile }) else { return (source, nil) }
        list.remove(at: oldIndex)

        let targetIndexes = list.indices.filter { idx in
            Self.screenForWindow(list[idx].window, in: [targetScreen]) != nil
        }
        let slot = targetInsertionSlot(
            countAfterInsert: targetIndexes.count + 1,
            targetScreen: targetScreen,
            targetFrame: tile.window.frame,
            dx: dx,
            dy: dy
        )
        let insertIndex = insertionIndex(in: list, targetIndexes: Array(targetIndexes), localSlot: slot, targetScreen: targetScreen)
        list.insert(tile, at: insertIndex)
        return (list, insertIndex)
    }

    private func insertionIndex(in list: [Tile], targetIndexes: [Int], localSlot: Int, targetScreen: NSScreen) -> Int {
        guard !targetIndexes.isEmpty else { return emptyDisplayInsertionIndex(in: list, targetScreen: targetScreen) }
        if localSlot <= 0 { return targetIndexes[0] }
        if localSlot >= targetIndexes.count { return targetIndexes[targetIndexes.count - 1] + 1 }
        return targetIndexes[localSlot]
    }

    private func emptyDisplayInsertionIndex(in list: [Tile], targetScreen: NSScreen) -> Int {
        let orderedScreens = Self.orderedScreens()
        guard let targetOrder = orderedScreens.firstIndex(of: targetScreen) else { return list.count }
        for (idx, tile) in list.enumerated() {
            guard let screen = Self.screenForWindow(tile.window, in: NSScreen.screens),
                  let order = orderedScreens.firstIndex(of: screen) else { continue }
            if order > targetOrder { return idx }
        }
        return list.count
    }

    private func targetInsertionSlot(countAfterInsert count: Int, targetScreen: NSScreen, targetFrame: CGRect, dx: Int, dy: Int) -> Int {
        guard count > 0 else { return 0 }
        let bounds = layoutBounds(for: targetScreen)
        let ar = targetScreen.visibleFrame.width / max(1, targetScreen.visibleFrame.height)
        let rects = GridLayout.frames(count: count, bounds: bounds, aspectRatio: ar).frames
        guard !rects.isEmpty else { return 0 }

        let desired = desiredLocalPoint(forTargetFrame: targetFrame, on: targetScreen, bounds: bounds)
        let edgeIndexes: [Int]
        if dx < 0 {
            let edge = rects.map(\.midX).max() ?? desired.x
            edgeIndexes = rects.indices.filter { abs(rects[$0].midX - edge) < 1 }
        } else if dx > 0 {
            let edge = rects.map(\.midX).min() ?? desired.x
            edgeIndexes = rects.indices.filter { abs(rects[$0].midX - edge) < 1 }
        } else if dy > 0 {
            let edge = rects.map(\.midY).min() ?? desired.y
            edgeIndexes = rects.indices.filter { abs(rects[$0].midY - edge) < 1 }
        } else if dy < 0 {
            let edge = rects.map(\.midY).max() ?? desired.y
            edgeIndexes = rects.indices.filter { abs(rects[$0].midY - edge) < 1 }
        } else {
            edgeIndexes = Array(rects.indices)
        }

        return (edgeIndexes.isEmpty ? Array(rects.indices) : edgeIndexes).min { a, b in
            hypot(rects[a].midX - desired.x, rects[a].midY - desired.y) <
            hypot(rects[b].midX - desired.x, rects[b].midY - desired.y)
        } ?? 0
    }

    private func layoutBounds(for screen: NSScreen) -> CGRect {
        if let root = windowsByDisplay[Self.displayKeyString(for: screen)]?.contentView?.layer {
            return root.bounds
        }
        return CGRect(origin: .zero, size: screen.visibleFrame.size)
    }

    private func desiredLocalPoint(forTargetFrame frame: CGRect, on screen: NSScreen, bounds: CGRect) -> CGPoint {
        let displayBounds = CGDisplayBounds(Self.displayID(for: screen))
        let xFrac = Self.clamped((frame.midX - displayBounds.minX) / max(1, displayBounds.width), 0, 1)
        let yFracFromTop = Self.clamped((frame.midY - displayBounds.minY) / max(1, displayBounds.height), 0, 1)
        return CGPoint(
            x: bounds.minX + bounds.width * xFrac,
            y: bounds.minY + bounds.height * (1 - yFracFromTop)
        )
    }

    private static func clamped(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
        min(high, max(low, value))
    }

    private static func orderedScreens() -> [NSScreen] {
        NSScreen.screens.sorted { a, b in
            if abs(a.frame.minX - b.frame.minX) > 1 { return a.frame.minX < b.frame.minX }
            return a.frame.minY < b.frame.minY
        }
    }

    private func screenPosition(of tile: Tile) -> Int? {
        guard let screen = Self.screenForWindow(tile.window, in: NSScreen.screens) else { return nil }
        let screenTiles = tiles.filter { Self.screenForWindow($0.window, in: [screen]) != nil }
        guard let idx = screenTiles.firstIndex(where: { $0 === tile }) else { return nil }
        return idx + 1
    }

    private func rememberFocus(on tile: Tile) {
        let id = CGWindowID(tile.window.windowID)
        prevPickedWindowID = id
        prevFrontWindowID = id
        prevFrontPID = tile.ownerPID
        prevFrontTitle = tile.window.title ?? ""
    }

    private func overlayWindow(for source: WindowInfo) -> NSWindow? {
        guard config.windowScopeMode == .allSpaces,
              let screen = Self.screenForWindow(source, in: NSScreen.screens) else {
            return window
        }
        return windowsByDisplay[Self.displayKeyString(for: screen)] ?? window
    }

    private func rebuildDisplayed() {
        clearSpaceHeaders()
        let displayed = allTiles.filter { Self.matches(tile: $0, query: searchQuery) }
        let visibleSet = Set(displayed.map { ObjectIdentifier($0) })
        for t in allTiles {
            t.layer.isHidden = !visibleSet.contains(ObjectIdentifier(t))
            t.layer.opacity = 1.0
            t.setLabel(nil)
            t.tintColorName = paneColors[CGWindowID(t.window.windowID)]
        }
        tiles = displayed
        applyTileLabels()
        let bounds = window?.contentView?.bounds ?? .zero
        layoutTiles(in: bounds)
        if !tiles.indices.contains(selectedIndex) {
            selectedIndex = max(0, tiles.count - 1)
        }
        updateSelection()
    }

    private func applyTileLabels() {
        switch config.tilePicksMode {
        case .numbers:
            for (i, t) in tiles.enumerated() {
                t.setLabel(i < 9 ? "\(i + 1)" : nil)
            }
        case .letters:
            tileLabels = labelAssigner.assign(allTiles)
            let buffer = pickBuffer
            for t in allTiles {
                let id = CGWindowID(t.window.windowID)
                let label = tileLabels[id]
                let matched: Int
                if !buffer.isEmpty, let label, label.hasPrefix(buffer) {
                    matched = buffer.count
                } else {
                    matched = 0
                }
                t.setLabel(label, matchPrefix: matched)
                if !buffer.isEmpty {
                    let dims = !(label?.hasPrefix(buffer) ?? false)
                    t.layer.opacity = dims ? 0.3 : 1.0
                }
            }
        }
    }

    private static func matches(tile: Tile, query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        if q.isEmpty { return true }
        let app = tile.window.applicationName
        let title = tile.window.title ?? ""
        let haystack = app + " " + title
        return haystack.localizedCaseInsensitiveContains(q)
    }

    private func enterSearch() {
        guard let win = window, let host = win.contentView else { return }
        searching = true
        search.onChange = { [weak self] q in self?.searchQueryChanged(q) }
        search.onCommit = { [weak self] in self?.dispatch(.pick) }
        search.onCancel = { [weak self] in self?.commitSearch() }
        search.onArrow = { [weak self] d in self?.dispatchSearchArrow(d) }
        search.show(in: host, query: searchQuery)
        findSearchTextField(in: host)?.onCmdF = { [weak self] in self?.commitSearch() }
    }

    private func dispatchSearchArrow(_ d: SearchField.ArrowDirection) {
        switch d {
        case .left:  dispatch(.moveLeft)
        case .right: dispatch(.moveRight)
        case .up:    dispatch(.moveUp)
        case .down:  dispatch(.moveDown)
        }
    }

    private func findSearchTextField(in view: NSView) -> SearchTextField? {
        for sub in view.subviews {
            if let f = sub as? SearchTextField { return f }
            if let nested = findSearchTextField(in: sub) { return nested }
        }
        return nil
    }

    private func commitSearch() {
        searching = false
        search.hide()
        if let v = view { window?.makeFirstResponder(v) }
    }

    private func cancelSearch() {
        searching = false
        searchQuery = ""
        search.hide()
        rebuildDisplayed()
        layoutTilesAnimated()
        if let v = view { window?.makeFirstResponder(v) }
    }

    private func searchQueryChanged(_ q: String) {
        searchQuery = q
        rebuildDisplayed()
        layoutTilesAnimated()
    }

    private func tagSelectedColor(_ name: String?) {
        guard tiles.indices.contains(selectedIndex) else { return }
        let id = CGWindowID(tiles[selectedIndex].window.windowID)
        if let name { paneColors[id] = name } else { paneColors.removeValue(forKey: id) }
        tiles[selectedIndex].tintColorName = name
    }

    private func selectApp(startingWith letter: String) {
        inputMode = .keyboard
        guard config.tilePicksMode != .letters,
              config.letterJumpEnabled, !tiles.isEmpty else { return }
        let needle = letter.lowercased()
        let start = lastLetterJump == needle ? selectedIndex + 1 : 0
        let order = Array(start..<tiles.count) + Array(0..<min(start, tiles.count))
        guard let match = order.first(where: { idx in
            tiles[idx].window.applicationName
                .lowercased()
                .hasPrefix(needle)
        }) else { return }
        lastLetterJump = needle
        selectedIndex = match
        updateSelection()
    }

    private func dispatch(_ action: Action) {
        inputMode = .keyboard
        switch action {
        case .pick: pick()
        case .dismiss:
            if !pickBuffer.isEmpty {
                pickBuffer = ""
                applyTileLabels()
            }
            else if !searchQuery.isEmpty { cancelSearch() }
            else { dismiss() }
        case .search: enterSearch()
        case .moveLeft:  move(dx: -1, dy: 0)
        case .moveRight: move(dx: 1, dy: 0)
        case .moveUp:    move(dx: 0, dy: -1)
        case .moveDown:  move(dx: 0, dy: 1)
        case .swapLeft:
            if config.windowScopeMode == .allSpaces { swapWithinDisplayOrMoveToDisplay(dx: -1, dy: 0, screenDx: -1, screenDy: 0) }
            else { swapSelected(dx: -1, dy: 0) }
        case .swapRight:
            if config.windowScopeMode == .allSpaces { swapWithinDisplayOrMoveToDisplay(dx: 1, dy: 0, screenDx: 1, screenDy: 0) }
            else { swapSelected(dx: 1, dy: 0) }
        case .swapUp:
            if config.windowScopeMode == .allSpaces { swapWithinDisplayOrMoveToDisplay(dx: 0, dy: -1, screenDx: 0, screenDy: 1) }
            else { swapSelected(dx: 0, dy: -1) }
        case .swapDown:
            if config.windowScopeMode == .allSpaces { swapWithinDisplayOrMoveToDisplay(dx: 0, dy: 1, screenDx: 0, screenDy: -1) }
            else { swapSelected(dx: 0, dy: 1) }
        case .close: closeSelected()
        case .tagGreen:  tagSelectedColor("green")
        case .tagBlue:   tagSelectedColor("blue")
        case .tagRed:    tagSelectedColor("red")
        case .tagYellow: tagSelectedColor("yellow")
        case .tagOrange: tagSelectedColor("orange")
        case .tagPurple: tagSelectedColor("purple")
        case .tagClear:  tagSelectedColor(nil)
        case .pick1: pickIndex(0)
        case .pick2: pickIndex(1)
        case .pick3: pickIndex(2)
        case .pick4: pickIndex(3)
        case .pick5: pickIndex(4)
        case .pick6: pickIndex(5)
        case .pick7: pickIndex(6)
        case .pick8: pickIndex(7)
        case .pick9: pickIndex(8)
        }
    }

    private func closeSelected() {
        guard tiles.indices.contains(selectedIndex) else { return }
        let tile = tiles[selectedIndex]
        let pid = tile.ownerPID
        let windowID = CGWindowID(tile.window.windowID)
        pressCloseButton(pid: pid, windowID: windowID)

        let removed = tile
        tiles.remove(at: selectedIndex)
        allTiles.removeAll { $0 === removed }
        removed.layer.removeFromSuperlayer()
        Task { await removed.stop() }

        savedOrder = allTiles.map { CGWindowID($0.window.windowID) }
        if !tiles.indices.contains(selectedIndex) {
            selectedIndex = max(0, tiles.count - 1)
        }
        renumberTiles()
        layoutTilesAnimated()
        updateSelection()
    }

    private func swapWithinDisplayOrMoveToDisplay(dx: Int, dy: Int, screenDx: Int, screenDy: Int) {
        if swapSelectedWithinDisplay(dx: dx, dy: dy) { return }
        moveSelectedWindowToAdjacentDisplay(dx: screenDx, dy: screenDy)
    }

    private func swapSelectedWithinDisplay(dx: Int, dy: Int) -> Bool {
        guard tiles.indices.contains(selectedIndex),
              let selectedScreen = Self.screenForWindow(tiles[selectedIndex].window, in: NSScreen.screens) else { return false }
        let source = tiles[selectedIndex].layer.frame.center
        let candidates = tiles.indices.filter { idx in
            guard idx != selectedIndex,
                  Self.screenForWindow(tiles[idx].window, in: [selectedScreen]) != nil else { return false }
            let c = tiles[idx].layer.frame.center
            if dx < 0 { return c.x < source.x - 4 }
            if dx > 0 { return c.x > source.x + 4 }
            if dy < 0 { return c.y > source.y + 4 }
            if dy > 0 { return c.y < source.y - 4 }
            return false
        }
        guard let target = bestSpatialCandidate(from: source, candidates: candidates, dx: dx, dy: dy) else { return false }
        let a = tiles[selectedIndex]
        let b = tiles[target]
        tiles.swapAt(selectedIndex, target)
        if let ai = allTiles.firstIndex(where: { $0 === a }),
           let bi = allTiles.firstIndex(where: { $0 === b }) {
            allTiles.swapAt(ai, bi)
        }
        savedOrder = allTiles.map { CGWindowID($0.window.windowID) }
        selectedIndex = target
        renumberTiles()
        layoutTilesAnimated()
        updateSelection()
        return true
    }

    private func moveSelectedWindowToAdjacentDisplay(dx: Int, dy: Int) {
        guard tiles.indices.contains(selectedIndex) else { return }
        let tile = tiles[selectedIndex]
        guard let sourceScreen = Self.screenForWindow(tile.window, in: NSScreen.screens),
              let targetScreen = adjacentScreen(from: sourceScreen, dx: dx, dy: dy) else { return }
        let newFrame = frameForMoving(tile.window.frame, from: sourceScreen, to: targetScreen, dx: dx, dy: dy)
        applyWindowMove(tile: tile, frame: newFrame, targetScreen: targetScreen, dx: dx, dy: dy, note: "to display=\(Self.displayKeyString(for: targetScreen))")
    }

    private func frameForMoving(_ oldFrame: CGRect, from sourceScreen: NSScreen, to targetScreen: NSScreen, dx: Int, dy: Int) -> CGRect {
        let sourceBounds = Self.visibleCGBounds(for: sourceScreen)
        let targetBounds = Self.visibleCGBounds(for: targetScreen)

        // A maximized/"full-screen within the desktop" window should stay
        // maximized. The old 95% clamp made these land a few pixels inset.
        if Self.frame(oldFrame, matches: sourceBounds) {
            return Self.roundedFrame(targetBounds)
        }

        let relativeCenterX = sourceBounds.width > 0 ? (oldFrame.midX - sourceBounds.minX) / sourceBounds.width : 0.5
        let relativeCenterY = sourceBounds.height > 0 ? (oldFrame.midY - sourceBounds.minY) / sourceBounds.height : 0.5
        let scale = min(targetBounds.width / max(1, sourceBounds.width), targetBounds.height / max(1, sourceBounds.height))
        let minWidth = min(CGFloat(240), targetBounds.width)
        let minHeight = min(CGFloat(180), targetBounds.height)
        let newSize = CGSize(
            width: min(targetBounds.width, max(minWidth, oldFrame.width * scale)),
            height: min(targetBounds.height, max(minHeight, oldFrame.height * scale))
        )
        var newFrame = CGRect(
            x: targetBounds.minX + Self.clamped(relativeCenterX, 0, 1) * targetBounds.width - newSize.width / 2,
            y: targetBounds.minY + Self.clamped(relativeCenterY, 0, 1) * targetBounds.height - newSize.height / 2,
            width: newSize.width,
            height: newSize.height
        )
        newFrame.origin.x = min(max(targetBounds.minX, newFrame.origin.x), targetBounds.maxX - newFrame.width)
        newFrame.origin.y = min(max(targetBounds.minY, newFrame.origin.y), targetBounds.maxY - newFrame.height)
        return Self.roundedFrame(newFrame)
    }

    private func applyWindowMove(tile: Tile, frame: CGRect, targetScreen: NSScreen, dx: Int, dy: Int, note: String) {
        let oldWindowID = CGWindowID(tile.window.windowID)
        if let result = setAXWindowFrame(pid: tile.ownerPID, windowID: tile.window.windowID, title: tile.window.title, frame: frame) {
            let selection = PreferredSelection(
                windowID: result.windowID ?? oldWindowID,
                processID: tile.ownerPID,
                bundleIdentifier: tile.window.bundleIdentifier,
                title: tile.window.title,
                targetFrame: frame,
                targetDisplayKey: Self.displayKeyString(for: targetScreen),
                moveDX: dx,
                moveDY: dy
            )
            preferredSelection = selection
            returnFocus = selection
            optimisticallyMove(tile: tile, to: frame, targetScreen: targetScreen, windowID: selection.windowID, dx: dx, dy: dy)
            focusOverlay(on: targetScreen)
            Log.write("moved window wid=\(oldWindowID) newWid=\(selection.windowID.map(String.init) ?? "unknown") \(note) frame=\(frame)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, self.visible else { return }
                var refreshedSelection = selection
                if let resolvedID = self.resolveMovedWindowID(for: refreshedSelection) {
                    refreshedSelection.windowID = resolvedID
                }
                self.preferredSelection = refreshedSelection
                self.returnFocus = refreshedSelection
                self.refreshGeneration &+= 1
                let gen = self.refreshGeneration
                Task { await self.prepareAndShow(gen: gen, screen: targetScreen) }
            }
        } else {
            Log.write("move window failed wid=\(tile.window.windowID)")
        }
    }

    private func optimisticallyMove(tile: Tile, to frame: CGRect, targetScreen: NSScreen, windowID: CGWindowID?, dx: Int, dy: Int) {
        tile.window = tile.window.replacing(windowID: windowID, frame: frame, isOnScreen: true, isOnActiveSpace: true)
        rememberFocus(on: tile)
        if config.windowScopeMode == .allSpaces,
           let root = windowsByDisplay[Self.displayKeyString(for: targetScreen)]?.contentView?.layer,
           tile.layer.superlayer !== root {
            root.addSublayer(tile.layer)
        }
        if let idx = placeMovedTile(tile, targetScreen: targetScreen, dx: dx, dy: dy) {
            selectedIndex = idx
        }
        renumberTiles()
        layoutTilesAnimated()
        updateSelection()
        Log.write("move optimistic wid=\(tile.window.windowID) display=\(Self.displayKeyString(for: targetScreen)) index=\(selectedIndex) screenPos=\(screenPosition(of: tile) ?? -1)")
    }

    private func focusOverlay(on screen: NSScreen) {
        activeScreen = screen
        guard config.windowScopeMode == .allSpaces else { return }
        let key = Self.displayKeyString(for: screen)
        guard let targetWindow = windowsByDisplay[key] else { return }
        window = targetWindow
        if let targetView = targetWindow.contentView as? OverlayView {
            view = targetView
            targetWindow.makeKeyAndOrderFront(nil)
            targetWindow.makeFirstResponder(targetView)
        } else {
            targetWindow.makeKeyAndOrderFront(nil)
        }
    }

    private func adjacentScreen(from source: NSScreen, dx: Int, dy: Int) -> NSScreen? {
        let sourceCenter = source.frame.center
        let candidates = NSScreen.screens.filter { $0 != source }.filter { screen in
            let c = screen.frame.center
            if dx < 0 { return c.x < sourceCenter.x - 1 }
            if dx > 0 { return c.x > sourceCenter.x + 1 }
            if dy < 0 { return c.y < sourceCenter.y - 1 }
            if dy > 0 { return c.y > sourceCenter.y + 1 }
            return false
        }
        return candidates.min { a, b in
            let ca = a.frame.center
            let cb = b.frame.center
            let primaryA = dx == 0 ? abs(ca.y - sourceCenter.y) : abs(ca.x - sourceCenter.x)
            let primaryB = dx == 0 ? abs(cb.y - sourceCenter.y) : abs(cb.x - sourceCenter.x)
            if abs(primaryA - primaryB) > 1 { return primaryA < primaryB }
            let crossA = dx == 0 ? abs(ca.x - sourceCenter.x) : abs(ca.y - sourceCenter.y)
            let crossB = dx == 0 ? abs(cb.x - sourceCenter.x) : abs(cb.y - sourceCenter.y)
            return crossA < crossB
        }
    }

    private func activatePreferredWindow(_ selection: PreferredSelection) {
        let resolvedID = resolveMovedWindowID(for: selection) ?? selection.windowID ?? 0
        activateWindow(pid: selection.processID, windowID: resolvedID, title: selection.title)
        Log.write("return focus wid=\(resolvedID) pid=\(selection.processID) title=\(selection.title ?? "")")
    }

    private func activateWindow(pid: pid_t, windowID: CGWindowID, title: String?, reassert: Bool = true) {
        raiseAXWindow(pid: pid, windowID: windowID, title: title)
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.unhide()
            app.activate(options: [.activateAllWindows])
        }
        raiseAXWindow(pid: pid, windowID: windowID, title: title)

        guard reassert else { return }
        // WindowServer/AppKit can occasionally settle focus after the overlay
        // orders out. Re-assert both AX focus and WindowServer z-order once
        // more after the overlay is gone so the chosen document is frontmost,
        // not only focused/main inside its app.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            if let app = NSRunningApplication(processIdentifier: pid) {
                app.unhide()
                app.activate(options: [.activateAllWindows])
            }
            self.raiseAXWindow(pid: pid, windowID: windowID, title: title)
        }
    }

    private func resolveMovedWindowID(for selection: PreferredSelection) -> CGWindowID? {
        let app = AXUIElementCreateApplication(selection.processID)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else { return nil }

        let wantedTitle = Self.normalizedTitle(selection.title)
        let scored: [(id: CGWindowID, score: CGFloat)] = windows.compactMap { win in
            guard let id = axWindowID(win) else { return nil }
            var score: CGFloat = 0
            if let targetFrame = selection.targetFrame {
                guard let frame = axFrame(win) else { return nil }
                let distance = Self.centerDistance(frame, targetFrame)
                let maxDistance = max(CGFloat(300), hypot(targetFrame.width, targetFrame.height) * 0.75)
                guard distance <= maxDistance else { return nil }
                score += Self.frameDistanceScore(frame, targetFrame)
            }
            if !wantedTitle.isEmpty, Self.normalizedTitle(axTitle(win)) != wantedTitle {
                score += 3_000
            }
            return (id, score)
        }
        return scored.min(by: { $0.score < $1.score })?.id
    }

    private func axWindowID(_ win: AXUIElement) -> CGWindowID? {
        var wid: CGWindowID = 0
        guard _AXUIElementGetWindow(win, &wid) == .success, wid != 0 else { return nil }
        return wid
    }

    private func axTitle(_ win: AXUIElement) -> String? {
        var titleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success else { return nil }
        return titleRef as? String
    }

    private func axFrame(_ win: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let positionValue = positionRef,
              let sizeValue = sizeRef,
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    private func setAXWindowFrame(pid: pid_t, windowID: CGWindowID, title: String?, frame: CGRect) -> WindowMoveResult? {
        let app = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else { return nil }
        let target = axWindow(in: windows, windowID: windowID, title: title)
        guard let target else { return nil }
        var position = CGPoint(x: frame.minX, y: frame.minY)
        var size = CGSize(width: frame.width, height: frame.height)
        guard let positionValue = AXValueCreate(.cgPoint, &position),
              let sizeValue = AXValueCreate(.cgSize, &size) else { return nil }
        let sizeResult = AXUIElementSetAttributeValue(target, kAXSizeAttribute as CFString, sizeValue)
        let posResult = AXUIElementSetAttributeValue(target, kAXPositionAttribute as CFString, positionValue)
        guard posResult == .success && sizeResult == .success else { return nil }

        var newWindowID: CGWindowID = 0
        let resolvedID = (_AXUIElementGetWindow(target, &newWindowID) == .success && newWindowID != 0) ? newWindowID : nil
        return WindowMoveResult(windowID: resolvedID)
    }

    private func axWindow(in windows: [AXUIElement], windowID: CGWindowID, title: String?) -> AXUIElement? {
        for win in windows {
            var wid: CGWindowID = 0
            if _AXUIElementGetWindow(win, &wid) == .success, wid == windowID {
                return win
            }
        }
        guard let title, !title.isEmpty else { return nil }
        for win in windows {
            var titleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef)
            if let t = titleRef as? String, t == title { return win }
        }
        return nil
    }

    private func pressCloseButton(pid: pid_t, windowID: CGWindowID) {
        let app = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else { return }
        for win in windows {
            var wid: CGWindowID = 0
            if _AXUIElementGetWindow(win, &wid) == .success, wid == windowID {
                var btnRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(win, kAXCloseButtonAttribute as CFString, &btnRef) == .success,
                   let btn = btnRef, CFGetTypeID(btn) == AXUIElementGetTypeID() {
                    AXUIElementPerformAction(btn as! AXUIElement, kAXPressAction as CFString)
                }
                return
            }
        }
    }

    func shutdown() {
        let toStop = allTiles
        allTiles = []
        tiles = []
        guard !toStop.isEmpty else { return }
        let group = DispatchGroup()
        for t in toStop { t.stopSync(group: group) }
        _ = group.wait(timeout: .now() + 1.0)
    }

    private func hide(activatePrevious: Bool = true) {
        refreshGeneration &+= 1
        clickInterceptor?.setEnabled(false)
        cancelPendingTapPick()
        firstTapFallbackArmed = false
        backgroundTapPickArmed = false
        backgroundTapStartPoint = nil
        swipeGesture = nil
        interactiveFrames = []
        interactiveFinishTargetVisible = nil
        interactiveFinishShouldPick = false
        isInteractiveTransition = false
        interactivePickFrames = []
        interactivePickIndex = nil
        isInteractivePickTransition = false
        let toStop = allTiles
        for t in toStop { t.suppressFrames = true }
        stopActivityTimer()
        let w = window
        let animate = config.windowScopeMode != .allSpaces && config.animations && w != nil && w!.alphaValue > 0
        visible = false
        if activatePrevious {
            if let focus = returnFocus {
                activatePreferredWindow(focus)
            } else if prevFrontPID != 0,
                      let app = NSRunningApplication(processIdentifier: prevFrontPID) {
                app.activate()
            }
        }
        prevFrontPID = 0
        prevFrontWindowID = nil
        tiles = []
        allTiles = []
        selectedIndex = 0
        lastLetterJump = nil
        preferredSelection = nil
        returnFocus = nil
        searching = false
        searchQuery = ""
        pickBuffer = ""
        search.hide()
        view?.resetMomentaryPeek()
        Task(priority: .utility) {
            await withTaskGroup(of: Void.self) { group in
                for t in toStop {
                    group.addTask(priority: .utility) { await t.stop() }
                }
            }
        }
        isZoomed = false
        savedFrames = []
        let clearLayers = { [weak self] in
            guard let self else { return }
            let windows = self.windowsByDisplay.isEmpty ? self.window.map { [$0] } ?? [] : Array(self.windowsByDisplay.values)
            let backgrounds = Set(self.backgroundLayersByDisplay.values.map { ObjectIdentifier($0) })
            for win in windows {
                if let root = win.contentView?.layer {
                    root.sublayers?.forEach { layer in
                        if !backgrounds.contains(ObjectIdentifier(layer)), layer !== self.backgroundLayer {
                            layer.removeFromSuperlayer()
                        }
                    }
                }
            }
            self.spaceHeaderLayers = []
            // Reset the backdrop so the next show starts opaque again.
            // pick() animates this to 0 and we never animate it back up.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.backgroundLayer?.opacity = 1
            for bg in self.backgroundLayersByDisplay.values { bg.opacity = 1 }
            CATransaction.commit()
        }
        if animate, let w {
            w.fadeOutAndDown(distance: 0, duration: animationDuration(Self.baseHideDuration)) { [weak self] in
                guard let self else { return }
                if !self.visible {
                    w.orderOut(nil)
                    clearLayers()
                }
            }
        } else {
            if self.config.windowScopeMode == .allSpaces {
                for win in windowsByDisplay.values { win.orderOut(nil) }
            } else {
                w?.orderOut(nil)
            }
            clearLayers()
        }
    }


    private func pickIndex(_ n: Int) {
        guard tiles.indices.contains(n) else { return }
        selectedIndex = n
        updateSelection()
        pick()
    }

    private func layoutTiles(in bounds: NSRect) {
        if config.windowScopeMode == .allSpaces {
            layoutTilesAcrossDisplays()
            return
        }

        let screenSize = activeScreen?.frame.size ?? NSScreen.main?.frame.size ?? bounds.size
        let ar = screenSize.width / max(1, screenSize.height)
        let (rects, cols) = GridLayout.frames(count: tiles.count, bounds: bounds, aspectRatio: ar)
        gridCols = cols
        for (tile, cell) in zip(tiles, rects) {
            tile.setFrame(fittedFrame(for: tile, in: cell))
        }
    }

    private func fittedFrame(for tile: Tile, in cell: CGRect) -> CGRect {
        let src = tile.window.frame
        let srcAR = src.width / max(1, src.height)
        let cellAR = cell.width / max(1, cell.height)
        if srcAR > cellAR {
            let h = cell.width / srcAR
            return CGRect(x: cell.minX, y: cell.midY - h / 2, width: cell.width, height: h)
        } else {
            let w = cell.height * srcAR
            return CGRect(x: cell.midX - w / 2, y: cell.minY, width: w, height: cell.height)
        }
    }

    private func clearSpaceHeaders() {
        for layer in spaceHeaderLayers { layer.removeFromSuperlayer() }
        spaceHeaderLayers = []
    }

    private func layoutTilesAcrossDisplays() {
        clearSpaceHeaders()
        gridCols = 1
        for screen in NSScreen.screens {
            let screenTiles = tiles.filter { tile in
                Self.screenForWindow(tile.window, in: [screen]) != nil
            }
            guard !screenTiles.isEmpty,
                  let w = windowsByDisplay[Self.displayKeyString(for: screen)],
                  let root = w.contentView?.layer else { continue }
            let screenRect = root.bounds
            let layoutBounds = screenRect
            let ar = screen.visibleFrame.width / max(1, screen.visibleFrame.height)
            let (rects, cols) = GridLayout.frames(count: screenTiles.count, bounds: layoutBounds, aspectRatio: ar)
            gridCols = max(gridCols, cols)
            for (tile, cell) in zip(screenTiles, rects) {
                tile.setFrame(fittedFrame(for: tile, in: cell))
            }
        }
    }

    private func orderedBySpace(_ source: [Tile]) -> [(spaceID: CGSSpaceID?, title: String, tiles: [Tile])] {
        guard !source.isEmpty else { return [] }
        let grouped = Dictionary(grouping: source) { $0.window.spaceID }
        let spaces = tracker.spaces()
        let present = Set(source.compactMap { $0.window.spaceID })
        var orderedIDs: [CGSSpaceID?] = []
        orderedIDs.append(contentsOf: spaces.filter { $0.isActive && present.contains($0.id) }.map { Optional($0.id) })
        orderedIDs.append(contentsOf: spaces.filter { !$0.isActive && present.contains($0.id) }.map { Optional($0.id) })
        for id in present where !orderedIDs.contains(Optional(id)) { orderedIDs.append(Optional(id)) }
        if grouped[nil] != nil { orderedIDs.append(nil) }

        return orderedIDs.compactMap { id in
            guard let groupTiles = grouped[id], !groupTiles.isEmpty else { return nil }
            let sample = groupTiles[0].window
            let base = sample.spaceLabel ?? sample.spaceID.map { "Space \($0)" } ?? "Unknown Space"
            let current = sample.isOnActiveSpace ? "\(base) (current)" : base
            let title = groupTiles.count == 1 ? current : "\(current) · \(groupTiles.count) windows"
            return (spaceID: id, title: title, tiles: groupTiles)
        }
    }

    private func updateSelection() {
        for (i, t) in tiles.enumerated() {
            t.highlight = (i == selectedIndex) ? .subtle : .none
        }
    }

    private func applyPreviewQuality(captureIfNeeded: Bool = true) {
        let live = config.livePreviewsEnabled
        switch config.previewQualityMode {
        case .efficient:
            for t in allTiles { t.setBestResolution(false, live: live, captureIfNeeded: captureIfNeeded) }
        case .balanced:
            // Balanced mode keeps selection movement cheap. It does not follow
            // the highlighted tile; explicit actions promote a tile via
            // promoteFocusedPreview(_:): enter/click pick, peek, or pop.
            for t in allTiles { t.setBestResolution(false, live: live, captureIfNeeded: captureIfNeeded) }
        case .sharp:
            for t in allTiles { t.setBestResolution(true, live: live, captureIfNeeded: captureIfNeeded) }
        }
    }

    private func promoteFocusedPreview(_ tile: Tile?) {
        guard config.previewQualityMode == .balanced, let tile else { return }
        // Don't show an old high-resolution cache during peek/pick/pop. Keep
        // the current nominal frame visible, then replace it with a fresh
        // Retina capture as soon as WindowServer returns one.
        tile.setBestResolution(
            true,
            live: config.livePreviewsEnabled,
            useCachedImage: false,
            forceRefresh: true
        )
    }

    private func returnFocusTile() -> Tile? {
        if let focus = returnFocus,
           let idx = preferredSelectionIndex(in: tiles, for: focus) {
            return tiles[idx]
        }
        if let id = prevFrontWindowID,
           let tile = tiles.first(where: { CGWindowID($0.window.windowID) == id }) {
            return tile
        }
        if let tile = tiles.first(where: { $0.ownerPID == prevFrontPID && ($0.window.title ?? "") == prevFrontTitle }) {
            return tile
        }
        return tiles.first(where: { $0.ownerPID == prevFrontPID })
    }

    private func move(dx: Int, dy: Int) {
        guard !tiles.isEmpty, !isZoomed else { return }
        if config.windowScopeMode == .allSpaces {
            moveWithinSelectedDisplay(dx: dx, dy: dy)
            return
        }
        let cols = max(1, gridCols)
        let row = selectedIndex / cols
        let col = selectedIndex % cols
        let newCol = max(0, min(cols - 1, col + dx))
        let newRow = max(0, row + dy)
        let candidate = newRow * cols + newCol
        if candidate >= 0 && candidate < tiles.count {
            selectedIndex = candidate
        } else if dy > 0 {
            selectedIndex = tiles.count - 1
        }
        updateSelection()
    }

    private func moveWithinSelectedDisplay(dx: Int, dy: Int) {
        guard tiles.indices.contains(selectedIndex),
              let selectedScreen = Self.screenForWindow(tiles[selectedIndex].window, in: NSScreen.screens) else { return }
        let source = tiles[selectedIndex].layer.frame.center
        let sameScreenIndexes = tiles.indices.filter { idx in
            Self.screenForWindow(tiles[idx].window, in: [selectedScreen]) != nil
        }
        let candidateIndexes = sameScreenIndexes.filter { idx in
            guard idx != selectedIndex else { return false }
            let c = tiles[idx].layer.frame.center
            if dx < 0 { return c.x < source.x - 4 }
            if dx > 0 { return c.x > source.x + 4 }
            if dy < 0 { return c.y > source.y + 4 }
            if dy > 0 { return c.y < source.y - 4 }
            return false
        }
        if let best = bestSpatialCandidate(from: source, candidates: candidateIndexes, dx: dx, dy: dy) {
            selectedIndex = best
            updateSelection()
            return
        }

        if dx < 0, sameScreenIndexes.min() == selectedIndex {
            moveToAdjacentDisplay(from: selectedScreen, direction: -1)
        } else if dx > 0, sameScreenIndexes.max() == selectedIndex {
            moveToAdjacentDisplay(from: selectedScreen, direction: 1)
        }
    }

    private func bestSpatialCandidate(from source: CGPoint, candidates: [Int], dx: Int, dy: Int) -> Int? {
        candidates.min(by: { a, b in
            let ca = tiles[a].layer.frame.center
            let cb = tiles[b].layer.frame.center
            let primaryA = dx == 0 ? abs(ca.y - source.y) : abs(ca.x - source.x)
            let primaryB = dx == 0 ? abs(cb.y - source.y) : abs(cb.x - source.x)
            if abs(primaryA - primaryB) > 1 { return primaryA < primaryB }
            let crossA = dx == 0 ? abs(ca.x - source.x) : abs(ca.y - source.y)
            let crossB = dx == 0 ? abs(cb.x - source.x) : abs(cb.y - source.y)
            return crossA < crossB
        })
    }

    private func moveToAdjacentDisplay(from screen: NSScreen, direction: Int) {
        let orderedScreens = NSScreen.screens.sorted { a, b in
            if abs(a.frame.minX - b.frame.minX) > 1 { return a.frame.minX < b.frame.minX }
            return a.frame.minY < b.frame.minY
        }
        guard let pos = orderedScreens.firstIndex(of: screen) else { return }
        var targetIndexes: [Int] = []
        var steps = 0
        var nextPos = pos
        while steps < orderedScreens.count {
            nextPos = (nextPos + direction + orderedScreens.count) % orderedScreens.count
            let targetScreen = orderedScreens[nextPos]
            targetIndexes = tiles.indices.filter { idx in
                Self.screenForWindow(tiles[idx].window, in: [targetScreen]) != nil
            }
            if !targetIndexes.isEmpty { break }
            steps += 1
        }
        guard !targetIndexes.isEmpty else { return }
        let targetScreen = orderedScreens[nextPos]
        selectedIndex = direction < 0 ? (targetIndexes.max() ?? selectedIndex) : (targetIndexes.min() ?? selectedIndex)
        focusOverlay(on: targetScreen)
        updateSelection()
    }

    private func pick() {
        guard tiles.indices.contains(selectedIndex), !isPicking else { return }
        let tile = tiles[selectedIndex]
        promoteFocusedPreview(tile)
        let pid = tile.ownerPID
        let windowID = CGWindowID(tile.window.windowID)
        let title = tile.window.title
        prevFrontPID = 0
        prevPickedWindowID = windowID
        isPicking = true

        guard let w = overlayWindow(for: tile.window) ?? window,
              config.animations,
              config.windowScopeMode != .allSpaces else {
            activateSpaceIfNeeded(for: tile.window)
            activateWindow(pid: pid, windowID: windowID, title: title)
            hide(activatePrevious: false)
            isPicking = false
            return
        }
        let targetFrame = Self.contentLocalRect(forSourceCGFrame: tile.window.frame, overlayWindow: w)

        suspendFrames()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tile.highlight = .none
        // Float above all other tiles during the flight regardless of
        // their assigned z-order so the picked tile reads as "the one
        // being activated."
        tile.layer.zPosition = 1_000_000
        // Letter-mode dims non-matching tiles to 0.3 while the user types a
        // prefix. Snap everyone back to full opacity before the dismiss so
        // the fly-home animation matches the click path.
        for t in allTiles { t.layer.opacity = 1.0 }
        CATransaction.commit()
        CATransaction.flush()

        // Every tile flies back to where its window actually lives, so no
        // fades are needed — each one settles onto its own window. Only the
        // backdrop fades out.
        let bg = backgroundLayer
        CATransaction.begin()
        CATransaction.setAnimationDuration(animationDuration(Self.baseDismissDuration))
        CATransaction.setAnimationTimingFunction(Self.smoothEasing)
        // setCompletionBlock fires after the real final frame renders,
        // not just `duration` ms after we kick the animation off, so we
        // don't activate while the slide is still moving.
        CATransaction.setCompletionBlock { [weak self] in
            guard let self else { return }
            // Settle: tiles are at their landing spots and the backdrop is
            // invisible. Hold for a beat so the animation reads as "done"
            // before any real-window reorder happens.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self else { return }
                self.activateSpaceIfNeeded(for: tile.window)
                self.activateWindow(pid: pid, windowID: windowID, title: title)
                // Give WindowServer time to actually reorder before we drop
                // the overlay; without this the pre-activation window order
                // flashes through between hide() and activation taking
                // effect.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                    guard let self else { return }
                    // Skip hide()'s fadeOutAndDown — backdrop is already gone.
                    self.window?.alphaValue = 0
                    self.hide(activatePrevious: false)
                    self.isPicking = false
                }
            }
        }
        for (i, t) in tiles.enumerated() {
            let dest = (i == selectedIndex)
                ? targetFrame
                : Self.contentLocalRect(forSourceCGFrame: t.window.frame, overlayWindow: w)
            t.setFrame(dest)
            if i == selectedIndex {
                // Animate a macOS-style window shadow onto the picked tile
                // so the system's real drop shadow (which appears the moment
                // activation runs) blends with what's already painted instead
                // of popping in around the tile's edges.
                t.layer.shadowColor = NSColor.black.cgColor
                t.layer.shadowOpacity = 0.45
                t.layer.shadowRadius = 22
                t.layer.shadowOffset = CGSize(width: 0, height: -10)
            }
        }
        bg?.opacity = 0
        CATransaction.commit()
    }

    private func activateSpaceIfNeeded(for window: WindowInfo) {
        guard config.windowScopeMode == .allSpaces,
              !window.isOnActiveSpace,
              let spaceID = window.spaceID else { return }
        _ = tracker.activateSpace(spaceID)
    }

    private func raiseAXWindow(pid: pid_t, windowID: CGWindowID, title: String?) {
        let app = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else { return }
        for win in windows {
            var wid: CGWindowID = 0
            if _AXUIElementGetWindow(win, &wid) == .success, wid == windowID {
                selectAXWindow(win, in: app)
                return
            }
        }
        guard let title, !title.isEmpty else { return }
        for win in windows {
            var titleRef: CFTypeRef?
            AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef)
            if let t = titleRef as? String, t == title {
                selectAXWindow(win, in: app)
                return
            }
        }
    }

    private func selectAXWindow(_ win: AXUIElement, in app: AXUIElement) {
        // Focus is not always enough for AppKit apps: a window can be raised
        // while a different document window is still considered the app's
        // selected/main window. Set every writable AX hint we can, then raise.
        AXUIElementSetAttributeValue(app, kAXMainWindowAttribute as CFString, win)
        AXUIElementSetAttributeValue(app, kAXFocusedWindowAttribute as CFString, win)
        AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(win, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(win, kAXSelectedAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(win, kAXRaiseAction as CFString)
    }

    private func mouseDownAt(_ point: NSPoint) {
        inputMode = .gesture
        if isZoomed {
            dragState = nil
            pick()
            return
        }
        guard let i = tiles.firstIndex(where: { tileContainsPoint($0, point: point) }) else {
            dragState = nil
            if firstTapFallbackArmed, tiles.indices.contains(selectedIndex) {
                firstTapFallbackArmed = false
                backgroundTapPickArmed = true
                backgroundTapStartPoint = point
                scheduleTapPickFallback(index: selectedIndex, requireMouseDownState: false)
            }
            return
        }
        let tile = tiles[i]
        dragState = DragState(
            index: i,
            offset: CGPoint(x: tile.layer.frame.origin.x - point.x,
                            y: tile.layer.frame.origin.y - point.y),
            startPoint: point,
            moved: false
        )
        tile.layer.zPosition = 1
        selectedIndex = i
        updateSelection()
        if firstTapFallbackArmed {
            firstTapFallbackArmed = false
            scheduleTapPickFallback(index: i, requireMouseDownState: true)
        }
    }

    private func tileContainsPoint(_ tile: Tile, point: CGPoint) -> Bool {
        if tile.layer.frame.contains(point) { return true }
        if let frame = tile.layer.presentation()?.frame, frame.contains(point) { return true }
        return false
    }

    private func mouseDraggedAt(_ point: NSPoint) {
        if backgroundTapPickArmed,
           let start = backgroundTapStartPoint,
           hypot(point.x - start.x, point.y - start.y) > 5 {
            backgroundTapPickArmed = false
            backgroundTapStartPoint = nil
            cancelPendingTapPick()
        }
        guard var state = dragState, tiles.indices.contains(state.index) else { return }
        if !state.moved {
            let dist = hypot(point.x - state.startPoint.x, point.y - state.startPoint.y)
            if dist > 5 {
                state.moved = true
                cancelPendingTapPick()
            }
        }
        if state.moved {
            let tile = tiles[state.index]
            let f = tile.layer.frame
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            tile.setFrame(CGRect(
                x: point.x + state.offset.x,
                y: point.y + state.offset.y,
                width: f.width,
                height: f.height
            ))
            CATransaction.commit()
        }
        dragState = state
    }

    private func mouseUpAt(_ point: NSPoint) {
        guard let state = dragState, tiles.indices.contains(state.index) else {
            dragState = nil
            if backgroundTapPickArmed, tiles.indices.contains(selectedIndex) {
                cancelPendingTapPick()
                backgroundTapPickArmed = false
                backgroundTapStartPoint = nil
                pick()
            }
            return
        }
        cancelPendingTapPick()
        backgroundTapPickArmed = false
        backgroundTapStartPoint = nil
        let tile = tiles[state.index]
        tile.layer.zPosition = 0
        if state.moved {
            if let target = tiles.firstIndex(where: { $0 !== tile && $0.layer.frame.contains(point) }) {
                let other = tiles[target]
                tiles.swapAt(state.index, target)
                if let ai = allTiles.firstIndex(where: { $0 === tile }),
                   let bi = allTiles.firstIndex(where: { $0 === other }) {
                    allTiles.swapAt(ai, bi)
                }
                savedOrder = allTiles.map { CGWindowID($0.window.windowID) }
                selectedIndex = target
                renumberTiles()
            }
            layoutTilesAnimated()
            updateSelection()
        } else {
            pick()
        }
        dragState = nil
    }

    private func swapSelected(dx: Int, dy: Int) {
        guard !tiles.isEmpty, !isZoomed else { return }
        let cols = max(1, gridCols)
        let row = selectedIndex / cols
        let col = selectedIndex % cols
        let newCol = col + dx
        let newRow = row + dy
        guard newCol >= 0, newCol < cols, newRow >= 0 else { return }
        let target = newRow * cols + newCol
        guard target >= 0, target < tiles.count, target != selectedIndex else { return }
        let a = tiles[selectedIndex]
        let b = tiles[target]
        tiles.swapAt(selectedIndex, target)
        if let ai = allTiles.firstIndex(where: { $0 === a }),
           let bi = allTiles.firstIndex(where: { $0 === b }) {
            allTiles.swapAt(ai, bi)
        }
        savedOrder = allTiles.map { CGWindowID($0.window.windowID) }
        selectedIndex = target
        renumberTiles()
        layoutTilesAnimated()
        updateSelection()
    }

    private func renumberTiles() {
        applyTileLabels()
    }

    private func layoutTilesAnimated() {
        let bounds = window?.contentView?.bounds ?? .zero
        let duration = animationDuration(Self.baseLayoutDuration)
        suspendFrames()
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        layoutTiles(in: bounds)
        CATransaction.commit()
        resumeFrames(after: duration)
    }

    private func beginZoom() {
        guard !isZoomed, tiles.indices.contains(selectedIndex) else { return }
        let bounds = window?.contentView?.bounds ?? .zero
        let pad: CGFloat = 4
        let avail = bounds.insetBy(dx: pad, dy: pad)
        let src = tiles[selectedIndex].window.frame
        let srcAR = src.width / max(1, src.height)
        let availAR = avail.width / max(1, avail.height)
        let target: CGRect
        if srcAR > availAR {
            let h = avail.width / srcAR
            target = CGRect(x: avail.minX, y: avail.midY - h / 2, width: avail.width, height: h)
        } else {
            let w = avail.height * srcAR
            target = CGRect(x: avail.midX - w / 2, y: avail.minY, width: w, height: avail.height)
        }
        promoteFocusedPreview(tiles[selectedIndex])
        savedFrames = tiles.map { $0.layer.frame }
        isZoomed = true
        let duration = animationDuration(Self.basePeekDuration)
        suspendFrames()
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        for (i, t) in tiles.enumerated() {
            if i == selectedIndex {
                t.layer.zPosition = 1
                t.setFrame(target)
                // Fade the accent border + blue glow during the zoom: at full
                // size they dominate the screen and read as a flash of color.
                t.layer.borderWidth = 0
                t.layer.shadowOpacity = 0
            } else {
                t.layer.opacity = 0
            }
        }
        CATransaction.commit()
        resumeFrames(after: duration)
    }

    private func endZoom() {
        guard isZoomed else { return }
        isZoomed = false
        let duration = animationDuration(Self.basePeekDuration)
        suspendFrames()
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        for (i, t) in tiles.enumerated() {
            if i < savedFrames.count { t.setFrame(savedFrames[i]) }
            t.layer.zPosition = 0
            t.layer.opacity = 1
            if i == selectedIndex, t.highlight == .subtle {
                t.layer.borderWidth = 3
                t.layer.shadowOpacity = 0.6
            }
        }
        CATransaction.commit()
        resumeFrames(after: duration)
        savedFrames = []
    }

    private static let systemOwners: Set<String> = [
        "Window Server", "Dock", "WindowManager", "Control Center",
        "Spotlight", "NotificationCenter", "SystemUIServer",
        "TextInputMenuAgent", "Wallpaper",
    ]

    private static func isCapturable(_ w: WindowInfo) -> Bool {
        if w.processID == getpid() { return false }
        if w.applicationName.isEmpty { return false }
        if systemOwners.contains(w.applicationName) { return false }
        if w.frame.width < 200 || w.frame.height < 200 { return false }
        if !w.isOnScreen && w.layer != 0 { return false }
        // CGWindowListCopyWindowInfo returns every layer including menus,
        // tooltips, and floating panels. Only the normal window layer (0) is
        // user-facing app content.
        if w.layer != 0 { return false }
        return true
    }

    private func makeWindow(frame: NSRect) -> NSWindow {
        let w = OverlayWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        w.level = .floating
        w.isOpaque = false
        // Backdrop lives on a dedicated CALayer (see backgroundLayer below)
        // so dismiss can fade it independently of the selected tile.
        w.backgroundColor = .clear
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let v = OverlayView(frame: frame)
        v.wantsLayer = true
        v.layer?.backgroundColor = .clear

        let bg = CALayer()
        bg.backgroundColor = NSColor.black.withAlphaComponent(0.85).cgColor
        bg.frame = v.bounds
        bg.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        v.layer?.addSublayer(bg)
        backgroundLayer = bg
        v.keymap = Keymap(overrides: config.bindings)
        v.onAction = { [weak self] action in self?.dispatch(action) }
        v.onSpaceDown = { [weak self] in self?.beginZoom() }
        v.onSpaceUp = { [weak self] in self?.endZoom() }
        v.onMouseDown = { [weak self] p in self?.mouseDownAt(p) }
        v.onMouseDragged = { [weak self] p in self?.mouseDraggedAt(p) }
        v.onMouseUp = { [weak self] p in self?.mouseUpAt(p) }
        v.onLetter = { [weak self] letter in self?.selectApp(startingWith: letter) }
        v.onTypeahead = { [weak self] ch in self?.appendPickBuffer(ch) }
        v.onTypeaheadBackspace = { [weak self] in self?.popPickBuffer() }
        v.letterPickActive = config.tilePicksMode == .letters
        w.contentView = v
        view = v
        return w
    }

    private func appendPickBuffer(_ ch: String) {
        inputMode = .keyboard
        guard config.tilePicksMode == .letters else { return }
        let candidate = pickBuffer + ch
        let matches = tiles.filter { tile in
            guard let label = tileLabels[CGWindowID(tile.window.windowID)] else { return false }
            return label.hasPrefix(candidate)
        }
        guard !matches.isEmpty else { return }
        pickBuffer = candidate
        if matches.count == 1, matches[0].layer.isHidden == false,
           let label = tileLabels[CGWindowID(matches[0].window.windowID)],
           label == candidate {
            if let idx = tiles.firstIndex(where: { $0 === matches[0] }) {
                selectedIndex = idx
                updateSelection()
                pick()
                return
            }
        }
        applyTileLabels()
    }

    private func popPickBuffer() {
        inputMode = .keyboard
        guard config.tilePicksMode == .letters else { return }
        guard !pickBuffer.isEmpty else { return }
        pickBuffer.removeLast()
        applyTileLabels()
    }
}
