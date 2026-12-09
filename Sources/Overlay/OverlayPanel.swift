import AppKit
import Combine
import SwiftUI

private final class OverlayHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        window?.ignoresMouseEvents == false
    }
}

final class OverlayPanel: NSPanel {
    private struct DragSession {
        let startMouse: NSPoint
        let startFrame: NSRect
    }

    private let appState: AppState
    private var modeCancellable: AnyCancellable?
    private var moveSession: DragSession?
    private var resizeSession: DragSession?
    private var lastAppliedMode: AppState.Mode?

    private static let frameDefaultsKey = "opticcue.panelFrame"
    private static let minPanelSize = NSSize(width: 180, height: 120)

    init(appState: AppState, contentRect: NSRect? = nil) {
        self.appState = appState
        let initialRect = contentRect ?? Self.restoredOrDefaultContentRect()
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
        self.minSize = Self.minPanelSize
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let rootView = OverlayView(
            appState: appState,
            onStartArmed: { [weak self] in
                self?.setMode(.armed)
            },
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
        modeCancellable = appState.$mode
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] newMode in
                self?.applyMode(newMode, orderFront: false)
            }
    }

    override var canBecomeKey: Bool {
        appState.mode == .setup
    }

    override var canBecomeMain: Bool {
        false
    }

    var captureTarget: ScreenCaptureService.CaptureTarget {
        ScreenCaptureService.CaptureTarget(panel: self)
    }

    func setMode(_ newMode: AppState.Mode) {
        if appState.mode != newMode {
            appState.mode = newMode
        }
        applyMode(newMode, orderFront: true)
    }

    func saveFrame() {
        let currentFrame = frame
        guard currentFrame.width >= Self.minPanelSize.width,
              currentFrame.height >= Self.minPanelSize.height else {
            return
        }
        let dict: [String: Double] = [
            "x": Double(currentFrame.origin.x),
            "y": Double(currentFrame.origin.y),
            "width": Double(currentFrame.size.width),
            "height": Double(currentFrame.size.height)
        ]
        UserDefaults.standard.set(dict, forKey: Self.frameDefaultsKey)
    }

    private func applyMode(_ newMode: AppState.Mode, orderFront: Bool) {
        let previousMode = lastAppliedMode
        lastAppliedMode = newMode

        if previousMode == .setup && newMode != .setup {
            saveFrame()
        }

        moveSession = nil
        resizeSession = nil

        switch newMode {
        case .setup:
            self.ignoresMouseEvents = false
            if orderFront {
                self.orderFrontRegardless()
            }
            appState.statusMessage = "Setup Mode — drag or resize frame"
        case .armed:
            self.ignoresMouseEvents = true
            if orderFront {
                self.orderFrontRegardless()
            }
            if !appState.refreshScreenRecordingPermission() {
                appState.screenRecordingBannerVisible = true
                appState.statusMessage = "Screen Recording permission required — open menu bar"
            } else {
                appState.statusMessage = "Armed Mode — ready to capture"
            }
        }
    }

    private func updateMoveDrag() {
        guard appState.mode == .setup else { return }
        let current = NSEvent.mouseLocation
        guard let session = moveSession else {
            moveSession = DragSession(startMouse: current, startFrame: frame)
            return
        }
        let dx = current.x - session.startMouse.x
        let dy = current.y - session.startMouse.y
        setFrameOrigin(NSPoint(x: session.startFrame.origin.x + dx, y: session.startFrame.origin.y + dy))
    }

    private func endMoveDrag() {
        moveSession = nil
        saveFrame()
    }

    private func updateCornerResize() {
        guard appState.mode == .setup else { return }
        let current = NSEvent.mouseLocation
        guard let session = resizeSession else {
            resizeSession = DragSession(startMouse: current, startFrame: frame)
            return
        }
        let dx = current.x - session.startMouse.x
        let dy = current.y - session.startMouse.y
        let newWidth = max(minSize.width, session.startFrame.width + dx)
        let newHeight = max(minSize.height, session.startFrame.height - dy)
        let newOriginY = session.startFrame.maxY - newHeight

        setFrame(
            NSRect(x: session.startFrame.origin.x, y: newOriginY, width: newWidth, height: newHeight),
            display: true
        )
    }

    private func endCornerResize() {
        resizeSession = nil
        saveFrame()
    }

    static func restoredOrDefaultContentRect() -> NSRect {
        if let saved = UserDefaults.standard.dictionary(forKey: frameDefaultsKey) as? [String: Double],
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
        return defaultContentRect()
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
