import AppKit
import SwiftUI

final class NavPanel: DraggableOverlayPanel {
    private static let frameDefaultsKey = "opticcue.navPanelFrame"
    private static let minPanelSize = NSSize(width: 120, height: 48)

    init(contentRect: NSRect? = nil) {
        let fallbackRect = contentRect ?? Self.defaultContentRect()
        super.init(
            frameDefaultsKey: Self.frameDefaultsKey,
            minPanelSize: Self.minPanelSize,
            defaultRect: fallbackRect
        )

        if let contentRect {
            setFrame(contentRect, display: false)
        }

        let rootView = NavFrameView(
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
    }

    func showForSetup() {
        resetDragSessions()
        allowsDragInteraction = true
        ignoresMouseEvents = false
        orderFrontRegardless()
    }

    func hideForArmedMode() {
        if isVisible {
            saveFrame()
        }
        resetDragSessions()
        allowsDragInteraction = false
        ignoresMouseEvents = true
        orderOut(nil)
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
