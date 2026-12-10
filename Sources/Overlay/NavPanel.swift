import AppKit
import Combine
import SwiftUI

final class NavPanel: DraggableOverlayPanel {
    private static let frameDefaultsKey = "opticcue.navPanelFrame"
    private static let minPanelSize = NSSize(width: 48, height: 40)

    private weak var appState: AppState?
    private var interactionCancellable: AnyCancellable?
    private var previewTextCancellable: AnyCancellable?
    private var livePreviewTask: Task<Void, Never>?
    private var periodicPreviewTask: Task<Void, Never>?

    private let topBadgePanel: AccessoryFloatingPanel
    private let topBadgeHostingView: OverlayHostingView<NavHeaderPillView>
    private let feedbackBadgePanel: AccessoryFloatingPanel
    private let feedbackHostingView: OverlayHostingView<NavFeedbackBadgeView>?

    init(appState: AppState? = nil, contentRect: NSRect? = nil) {
        self.appState = appState
        self.topBadgePanel = AccessoryFloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 26))
        self.feedbackBadgePanel = AccessoryFloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 28))

        // Placeholder views replaced after super.init
        self.topBadgeHostingView = OverlayHostingView(rootView: NavHeaderPillView())
        if let appState {
            self.feedbackHostingView = OverlayHostingView(rootView: NavFeedbackBadgeView(appState: appState))
        } else {
            self.feedbackHostingView = nil
        }

        let fallbackRect = contentRect ?? Self.defaultContentRect()
        super.init(
            frameDefaultsKey: Self.frameDefaultsKey,
            minPanelSize: Self.minPanelSize,
            defaultRect: fallbackRect
        )

        if let contentRect {
            setFrame(contentRect, display: false)
        }

        let pillView = NavHeaderPillView(
            onMoveChanged: { [weak self] in
                self?.updateMoveDrag()
            },
            onMoveEnded: { [weak self] in
                self?.endMoveDrag()
            }
        )
        topBadgeHostingView.rootView = pillView
        topBadgeHostingView.sizingOptions = [.intrinsicContentSize]
        topBadgePanel.contentView = topBadgeHostingView
        topBadgePanel.allowsInteraction = true

        if let feedbackHostingView {
            feedbackHostingView.sizingOptions = [.intrinsicContentSize]
            feedbackBadgePanel.contentView = feedbackHostingView
        }
        feedbackBadgePanel.allowsInteraction = false

        let rootView = NavFrameView(
            appState: appState ?? AppState(),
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

        if let appState {
            applyInteractionState(mode: appState.mode, isAutomationRunning: appState.isAutomationRunning)
            interactionCancellable = Publishers.CombineLatest(
                appState.$mode,
                appState.$isAutomationRunning
            )
            .dropFirst()
            .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 }
            .sink { [weak self] mode, isAutomationRunning in
                self?.applyInteractionState(mode: mode, isAutomationRunning: isAutomationRunning)
            }

            previewTextCancellable = appState.$navPreviewBadgeText
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    self?.syncAccessoryBadges()
                }
        } else {
            allowsDragInteraction = false
            ignoresMouseEvents = true
        }
    }

    override func didChangeFrameGeometry() {
        syncAccessoryBadges()
    }

    override func endMoveDrag() {
        super.endMoveDrag()
        triggerLiveFramingPreview(immediate: true)
    }

    override func endCornerResize() {
        super.endCornerResize()
        triggerLiveFramingPreview(immediate: true)
    }

    func showForSetup() {
        let mode = appState?.mode ?? .setup
        let isRunning = appState?.isAutomationRunning ?? false
        applyInteractionState(mode: mode, isAutomationRunning: isRunning)
        orderFrontRegardless()
        syncAccessoryBadges()
        triggerLiveFramingPreview(immediate: true)
        startPeriodicPreviewLoop()
    }

    func hideForArmedMode() {
        livePreviewTask?.cancel()
        livePreviewTask = nil
        periodicPreviewTask?.cancel()
        periodicPreviewTask = nil

        if isVisible {
            saveFrame()
        }
        resetDragSessions()
        allowsDragInteraction = false
        ignoresMouseEvents = true

        detachAccessoryPanels()
        orderOut(nil)
    }

    private func applyInteractionState(mode: AppState.Mode, isAutomationRunning: Bool) {
        resetDragSessions()
        let allowSetupInteraction = (mode == .setup && !isAutomationRunning)
        allowsDragInteraction = allowSetupInteraction
        ignoresMouseEvents = !allowSetupInteraction
        if !allowSetupInteraction {
            livePreviewTask?.cancel()
            livePreviewTask = nil
            periodicPreviewTask?.cancel()
            periodicPreviewTask = nil
            detachAccessoryPanels()
        } else if isVisible {
            syncAccessoryBadges()
        }
    }

    private func detachAccessoryPanels() {
        if topBadgePanel.parent === self {
            removeChildWindow(topBadgePanel)
        }
        topBadgePanel.orderOut(nil)

        if feedbackBadgePanel.parent === self {
            removeChildWindow(feedbackBadgePanel)
        }
        feedbackBadgePanel.orderOut(nil)
    }

    private func syncAccessoryBadges() {
        guard isVisible,
              let appState,
              appState.mode == .setup,
              !appState.isAutomationRunning
        else {
            detachAccessoryPanels()
            return
        }

        let visible = visibleScreenFrame()

        // 1) Top exterior "NavFrame" pill above the top border.
        topBadgeHostingView.layoutSubtreeIfNeeded()
        let topFit = topBadgeHostingView.fittingSize
        let topWidth = max(84, topFit.width)
        let topHeight = max(24, topFit.height)
        let topX = min(max(frame.minX, visible.minX + 4), max(visible.minX + 4, visible.maxX - topWidth - 4))
        let topY = min(frame.maxY + 4, visible.maxY - topHeight - 2)
        topBadgePanel.setFrame(
            NSRect(x: topX, y: topY, width: topWidth, height: topHeight),
            display: true
        )
        if topBadgePanel.parent !== self {
            addChildWindow(topBadgePanel, ordered: .above)
        }
        topBadgePanel.orderFrontRegardless()

        // 2) Bottom exterior live framing feedback pill below the bottom border.
        if let feedbackHostingView {
            feedbackHostingView.layoutSubtreeIfNeeded()
            let fbFit = feedbackHostingView.fittingSize
            let fbWidth = max(160, min(fbFit.width, visible.width - 16))
            let fbHeight = max(24, fbFit.height)
            let preferredX = frame.minX
            let fbX = min(max(preferredX, visible.minX + 4), max(visible.minX + 4, visible.maxX - fbWidth - 4))
            let belowY = frame.minY - fbHeight - 4
            let fbY = (belowY >= visible.minY + 2) ? belowY : min(topY + topHeight + 4, visible.maxY - fbHeight - 2)
            feedbackBadgePanel.setFrame(
                NSRect(x: fbX, y: fbY, width: fbWidth, height: fbHeight),
                display: true
            )
            if feedbackBadgePanel.parent !== self {
                addChildWindow(feedbackBadgePanel, ordered: .above)
            }
            feedbackBadgePanel.orderFrontRegardless()
        }
    }

    private func startPeriodicPreviewLoop() {
        periodicPreviewTask?.cancel()
        periodicPreviewTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(1200))
                } catch {
                    return
                }
                guard let self, self.isVisible, self.appState?.mode == .setup else {
                    return
                }
                self.triggerLiveFramingPreview(immediate: true)
            }
        }
    }

    private func triggerLiveFramingPreview(immediate: Bool) {
        livePreviewTask?.cancel()
        livePreviewTask = Task { @MainActor [weak self] in
            guard let self, let appState = self.appState else { return }
            if !immediate {
                do {
                    try await Task.sleep(for: .milliseconds(180))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled, self.isVisible, appState.mode == .setup else { return }

            guard ScreenCaptureService.hasPermission() else {
                let isCompact = self.frame.width <= NavCalibrator.compactNavFrameMaxWidth
                appState.navPreviewBadgeText = isCompact
                    ? "✓ Next button mode (will click center)"
                    : "Tip: Shrink tightly around numbers 1..15 OR only around the '>' button"
                appState.navPreviewIsReady = isCompact
                appState.navPreviewPlan = nil
                return
            }

            let target = self.captureTarget
            let hint = appState.totalQuestionsOverride
            do {
                let plan = try await NavCalibrator.previewFraming(
                    target: target,
                    manualTotalQuestions: hint
                )
                guard !Task.isCancelled, self.isVisible, appState.mode == .setup else { return }
                appState.navPreviewPlan = plan
                appState.navPreviewBadgeText = plan.setupHelperText
                appState.navPreviewIsReady = plan.isValidSetupFraming
            } catch {
                // Keep previous helper text on transient capture error
            }
        }
    }

    static func restoredOrDefaultContentRect() -> NSRect {
        DraggableOverlayPanel.restoredOrDefaultContentRect(
            defaultsKey: frameDefaultsKey,
            minPanelSize: minPanelSize,
            defaultRect: defaultContentRect()
        )
    }

    private static func defaultContentRect() -> NSRect {
        let size = NSSize(width: 340, height: 84)
        let questionFrame = OverlayPanel.restoredOrDefaultContentRect()
        if let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            let x = questionFrame.midX - size.width / 2
            let y = max(visible.minY + 12, questionFrame.minY - size.height - 14)
            let candidate = NSRect(origin: NSPoint(x: x, y: y), size: size)
            return clampRect(candidate, to: visible, minSize: minPanelSize)
        }
        return NSRect(origin: NSPoint(x: 240, y: 110), size: size)
    }
}
