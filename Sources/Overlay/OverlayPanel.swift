import AppKit
import Combine
import SwiftUI

final class OverlayHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        window?.ignoresMouseEvents == false
    }
}

final class AccessoryFloatingPanel: NSPanel {
    var allowsInteraction: Bool = true {
        didSet {
            ignoresMouseEvents = !allowsInteraction
        }
    }

    init(contentRect: NSRect = NSRect(x: 0, y: 0, width: 220, height: 32)) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.level = .floating
        self.backgroundColor = .clear
        self.isOpaque = false
        self.hasShadow = false
        self.hidesOnDeactivate = false
        self.isFloatingPanel = true
        self.becomesKeyOnlyIfNeeded = true
        self.isMovableByWindowBackground = false
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    override var canBecomeKey: Bool {
        allowsInteraction
    }

    override var canBecomeMain: Bool {
        false
    }
}

class DraggableOverlayPanel: NSPanel {
    private struct DragSession {
        let startMouse: NSPoint
        let startFrame: NSRect
    }

    private var moveSession: DragSession?
    private var resizeSession: DragSession?
    private let frameDefaultsKey: String
    private let panelMinSize: NSSize
    var allowsDragInteraction: Bool = true

    init(
        frameDefaultsKey: String,
        minPanelSize: NSSize,
        defaultRect: NSRect
    ) {
        self.frameDefaultsKey = frameDefaultsKey
        self.panelMinSize = minPanelSize

        let initialRect = Self.restoredOrDefaultContentRect(
            defaultsKey: frameDefaultsKey,
            minPanelSize: minPanelSize,
            defaultRect: defaultRect
        )
        super.init(
            contentRect: initialRect,
            styleMask: [.borderless, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.level = .floating
        self.backgroundColor = .clear
        self.isOpaque = false
        self.hasShadow = false
        self.hidesOnDeactivate = false
        self.isFloatingPanel = true
        self.becomesKeyOnlyIfNeeded = true
        self.isMovableByWindowBackground = false
        self.minSize = minPanelSize
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    override var canBecomeKey: Bool {
        allowsDragInteraction
    }

    override var canBecomeMain: Bool {
        false
    }

    var captureTarget: ScreenCaptureService.CaptureTarget {
        ScreenCaptureService.CaptureTarget(panel: self)
    }

    func didChangeFrameGeometry() {}

    func saveFrame() {
        let currentFrame = frame
        guard currentFrame.width >= panelMinSize.width,
              currentFrame.height >= panelMinSize.height else {
            return
        }
        let dict: [String: Double] = [
            "x": Double(currentFrame.origin.x),
            "y": Double(currentFrame.origin.y),
            "width": Double(currentFrame.size.width),
            "height": Double(currentFrame.size.height)
        ]
        UserDefaults.standard.set(dict, forKey: frameDefaultsKey)
    }

    /// Moves / resizes the frame (Workspace Profiles) and remembers it like a manual drag would.
    func applyFrame(_ rect: NSRect) {
        let size = NSSize(width: max(rect.width, panelMinSize.width), height: max(rect.height, panelMinSize.height))
        setFrame(NSRect(origin: rect.origin, size: size), display: true)
        didChangeFrameGeometry()
        saveFrame()
    }

    func resetDragSessions() {
        moveSession = nil
        resizeSession = nil
    }

    func updateMoveDrag() {
        guard allowsDragInteraction else { return }
        let current = NSEvent.mouseLocation
        guard let session = moveSession else {
            moveSession = DragSession(startMouse: current, startFrame: frame)
            return
        }
        let dx = current.x - session.startMouse.x
        let dy = current.y - session.startMouse.y
        setFrameOrigin(NSPoint(x: session.startFrame.origin.x + dx, y: session.startFrame.origin.y + dy))
        didChangeFrameGeometry()
    }

    func endMoveDrag() {
        moveSession = nil
        saveFrame()
        didChangeFrameGeometry()
    }

    func updateCornerResize() {
        guard allowsDragInteraction else { return }
        let current = NSEvent.mouseLocation
        guard let session = resizeSession else {
            resizeSession = DragSession(startMouse: current, startFrame: frame)
            return
        }
        let dx = current.x - session.startMouse.x
        let dy = current.y - session.startMouse.y
        let newWidth = max(panelMinSize.width, session.startFrame.width + dx)
        let newHeight = max(panelMinSize.height, session.startFrame.height - dy)
        let newOriginY = session.startFrame.maxY - newHeight

        setFrame(
            NSRect(x: session.startFrame.origin.x, y: newOriginY, width: newWidth, height: newHeight),
            display: true
        )
        didChangeFrameGeometry()
    }

    func endCornerResize() {
        resizeSession = nil
        saveFrame()
        didChangeFrameGeometry()
    }

    func visibleScreenFrame() -> NSRect {
        let matching = screen
            ?? NSScreen.screens.first(where: { $0.frame.intersects(frame) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        return matching?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    static func restoredOrDefaultContentRect(
        defaultsKey: String,
        minPanelSize: NSSize,
        defaultRect: NSRect
    ) -> NSRect {
        if let saved = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Double],
           let x = saved["x"],
           let y = saved["y"],
           let width = saved["width"],
           let height = saved["height"],
           x.isFinite, y.isFinite, width.isFinite, height.isFinite,
           width > 0, height > 0
        {
            let savedRect = NSRect(x: x, y: y, width: width, height: height)
            let matchingScreen = NSScreen.screens.first { screen in
                let overlap = screen.visibleFrame.intersection(savedRect)
                return !overlap.isNull
                    && overlap.width >= minPanelSize.width
                    && overlap.height >= minPanelSize.height
            }
            if let visible = (matchingScreen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
                return clampRect(savedRect, to: visible, minSize: minPanelSize)
            }
            return savedRect
        }
        return defaultRect
    }

    static func clampRect(_ rect: NSRect, to visibleFrame: NSRect, minSize: NSSize) -> NSRect {
        let maxWidth = max(minSize.width, visibleFrame.width)
        let maxHeight = max(minSize.height, visibleFrame.height)
        let width = min(max(rect.width, minSize.width), maxWidth)
        let height = min(max(rect.height, minSize.height), maxHeight)

        let minX = visibleFrame.minX
        let maxX = max(minX, visibleFrame.maxX - width)
        let minY = visibleFrame.minY
        let maxY = max(minY, visibleFrame.maxY - height)

        let x = min(max(rect.origin.x, minX), maxX)
        let y = min(max(rect.origin.y, minY), maxY)
        return NSRect(x: x, y: y, width: width, height: height)
    }
}

final class OverlayPanel: DraggableOverlayPanel {
    private let appState: AppState
    private let onStartArmed: (() -> Void)?
    private let onTogglePause: (() -> Void)?
    private let onStepOnce: (() -> Void)?
    private let onStopAutomation: (() -> Void)?
    private let onHideFrames: (() -> Void)?
    private var cancellables: Set<AnyCancellable> = []
    private var lastAppliedMode: AppState.Mode?

    private let headerChromePanel: AccessoryFloatingPanel
    private let runHUDPanel: AccessoryFloatingPanel
    private let runHUDHostingView: OverlayHostingView<RunHUDView>

    private static let frameDefaultsKey = "opticcue.panelFrame"
    private static let minPanelSize = NSSize(width: 180, height: 120)

    init(
        appState: AppState,
        contentRect: NSRect? = nil,
        onStartArmed: (() -> Void)? = nil,
        onTogglePause: (() -> Void)? = nil,
        onStepOnce: (() -> Void)? = nil,
        onStopAutomation: (() -> Void)? = nil,
        onHideFrames: (() -> Void)? = nil
    ) {
        self.onHideFrames = onHideFrames
        self.appState = appState
        self.onStartArmed = onStartArmed
        self.onTogglePause = onTogglePause
        self.onStepOnce = onStepOnce
        self.onStopAutomation = onStopAutomation
        self.headerChromePanel = AccessoryFloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 260, height: 32))
        self.runHUDPanel = AccessoryFloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 48))

        let togglePauseAction: () -> Void = { [weak appState] in
            if let onTogglePause {
                onTogglePause()
            } else if let appState {
                appState.isAutomationPaused.toggle()
            }
        }
        let stepOnceAction: () -> Void = {
            onStepOnce?()
        }
        let stopAction: () -> Void = { [weak appState] in
            if let onStopAutomation {
                onStopAutomation()
            } else if let appState {
                appState.isAutomationRunning = false
                appState.isAutomationPaused = false
            }
        }
        self.runHUDHostingView = OverlayHostingView(
            rootView: RunHUDView(
                appState: appState,
                onTogglePause: togglePauseAction,
                onStepOnce: stepOnceAction,
                onStopAutomation: stopAction
            )
        )
        self.runHUDHostingView.sizingOptions = [.intrinsicContentSize]
        self.runHUDPanel.contentView = runHUDHostingView
        self.runHUDPanel.allowsInteraction = true

        let fallbackRect = contentRect ?? Self.defaultContentRect()
        super.init(
            frameDefaultsKey: Self.frameDefaultsKey,
            minPanelSize: Self.minPanelSize,
            defaultRect: fallbackRect
        )

        if let contentRect {
            setFrame(contentRect, display: false)
        }

        let headerView = QuestionHeaderChromeView(
            onStartArmed: { [weak self] in
                if let onStartArmed = self?.onStartArmed {
                    onStartArmed()
                } else {
                    self?.setMode(.armed)
                }
            },
            onMoveChanged: { [weak self] in
                self?.updateMoveDrag()
            },
            onMoveEnded: { [weak self] in
                self?.endMoveDrag()
            },
            onHide: { [weak self] in
                if let onHideFrames = self?.onHideFrames {
                    onHideFrames()
                } else {
                    self?.hideFrames()
                }
            }
        )
        let headerHosting = OverlayHostingView(rootView: headerView)
        headerHosting.sizingOptions = []
        headerChromePanel.contentView = headerHosting
        headerChromePanel.allowsInteraction = true

        let rootView = OverlayView(
            appState: appState,
            onMoveChanged: { [weak self] in
                self?.updateMoveDrag()
            },
            onMoveEnded: { [weak self] in
                self?.endMoveDrag()
            },
            onResizeChanged: { [weak self] in
                self?.updateCornerResize()
            },
            onResizeEnded: { [weak self] in
                self?.endCornerResize()
            }
        )

        let hostingView = OverlayHostingView(rootView: rootView)
        hostingView.sizingOptions = []
        self.contentView = hostingView

        applyMode(appState.mode, orderFront: false)
        appState.$mode
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] newMode in
                self?.applyMode(newMode, orderFront: false)
            }
            .store(in: &cancellables)

        Publishers.CombineLatest4(
            appState.$isAutomationRunning,
            appState.$isAutomationPaused,
            appState.$activeQuestionNumber,
            appState.$activeTotalQuestions
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _, _, _ in
            self?.syncRunHUDVisibilityAndPosition()
        }
        .store(in: &cancellables)

        Publishers.CombineLatest4(
            appState.$activeModelDisplayName,
            appState.$lastLatencyMs,
            appState.$pausedReason,
            appState.$lastFailoverNotice
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _, _, _ in
            self?.syncRunHUDVisibilityAndPosition()
        }
        .store(in: &cancellables)
    }

    func setMode(_ newMode: AppState.Mode) {
        if appState.mode != newMode {
            appState.mode = newMode
        }
        applyMode(newMode, orderFront: true)
    }

    override func didChangeFrameGeometry() {
        syncAccessoryPanels()
    }

    /// Takes the QuestionFrame and its header / Run HUD off screen (the saved position is kept).
    func hideFrames() {
        if lastAppliedMode == .setup && isVisible {
            saveFrame()
        }
        resetDragSessions()
        allowsDragInteraction = false
        ignoresMouseEvents = true
        orderOut(nil)
        lastAppliedMode = nil
        syncAccessoryPanels()
    }

    private func applyMode(_ newMode: AppState.Mode, orderFront: Bool) {
        let previousMode = lastAppliedMode
        lastAppliedMode = newMode

        if previousMode == .setup && newMode != .setup {
            saveFrame()
        }

        resetDragSessions()
        allowsDragInteraction = (newMode == .setup)

        switch newMode {
        case .setup:
            self.ignoresMouseEvents = false
            if orderFront {
                self.orderFrontRegardless()
            }
            if isVisible {
                appState.statusMessage = "Setup Mode — drag or resize frame"
            }
        case .armed:
            self.ignoresMouseEvents = true
            if orderFront {
                self.orderFrontRegardless()
            }
            if !appState.refreshScreenRecordingPermission() {
                appState.screenRecordingBannerVisible = true
                appState.statusMessage = "Screen Recording permission required — open menu bar"
            } else if !appState.assistanceMode.isAutoMode {
                appState.statusMessage = "Armed Mode — ready to capture"
            }
        }
        syncAccessoryPanels()
    }

    private func syncAccessoryPanels() {
        syncHeaderChromePanel()
        syncRunHUDVisibilityAndPosition()
    }

    private func syncHeaderChromePanel() {
        let showHeader = isVisible && appState.mode == .setup
        guard showHeader else {
            if headerChromePanel.parent === self {
                removeChildWindow(headerChromePanel)
            }
            headerChromePanel.orderOut(nil)
            return
        }

        let visible = visibleScreenFrame()
        let chromeHeight: CGFloat = 32
        let chromeWidth = min(max(frame.width, 220), visible.width)
        let minX = visible.minX
        let maxX = max(minX, visible.maxX - chromeWidth)
        let x = min(max(frame.minX, minX), maxX)
        let desiredY = frame.maxY + 4
        let y = min(desiredY, visible.maxY - chromeHeight)
        headerChromePanel.setFrame(
            NSRect(x: x, y: y, width: chromeWidth, height: chromeHeight),
            display: true
        )
        if headerChromePanel.parent !== self {
            addChildWindow(headerChromePanel, ordered: .above)
        }
        headerChromePanel.orderFrontRegardless()
    }

    private func syncRunHUDVisibilityAndPosition() {
        guard isVisible, appState.mode == .armed, (appState.isAutomationRunning || appState.isAutomationPaused) else {
            if runHUDPanel.parent === self {
                removeChildWindow(runHUDPanel)
            }
            runHUDPanel.orderOut(nil)
            return
        }

        runHUDHostingView.layoutSubtreeIfNeeded()
        let fit = runHUDHostingView.fittingSize
        let hudWidth = max(260, min(fit.width, 640))
        let hudHeight = max(30, fit.height)
        let visible = visibleScreenFrame()

        let minX = visible.minX + 6
        let maxX = max(minX, visible.maxX - hudWidth - 6)
        let x = min(max(frame.midX - hudWidth / 2, minX), maxX)

        let aboveY = frame.maxY + 8
        let y: CGFloat
        if aboveY + hudHeight <= visible.maxY {
            y = aboveY
        } else if frame.minY - hudHeight - 8 >= visible.minY {
            y = frame.minY - hudHeight - 8
        } else {
            y = max(visible.minY + 6, visible.maxY - hudHeight - 4)
        }

        runHUDPanel.setFrame(
            NSRect(x: x, y: y, width: hudWidth, height: hudHeight),
            display: true
        )
        if runHUDPanel.parent !== self {
            addChildWindow(runHUDPanel, ordered: .above)
        }
        runHUDPanel.orderFrontRegardless()
    }

    static func restoredOrDefaultContentRect() -> NSRect {
        DraggableOverlayPanel.restoredOrDefaultContentRect(
            defaultsKey: frameDefaultsKey,
            minPanelSize: minPanelSize,
            defaultRect: defaultContentRect()
        )
    }

    private static func defaultContentRect() -> NSRect {
        let size = NSSize(width: 480, height: 320)
        if let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            let x = visible.midX - size.width / 2
            let y = visible.midY - size.height / 2
            return NSRect(origin: NSPoint(x: x, y: y), size: size)
        }
        return NSRect(origin: NSPoint(x: 200, y: 200), size: size)
    }
}
