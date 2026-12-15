import CoreGraphics
import Foundation

/// Every coordinate conversion OpticCue uses, in one place:
///
/// - **AppKit** global points: bottom-left origin at the primary display; secondary displays can have negative
///   x / y and sit above or below it.
/// - **Quartz** (CGEvent, CGDisplayBounds) global points: top-left origin at the primary display; y grows down.
/// - **Vision** normalized rects: 0…1, bottom-left origin, relative to the captured image.
/// - **Top-left normalized** rects: 0…1, top-left origin, relative to the QuestionFrame (what OCR lines use).
/// - **Pixels**: the captured image; `backingScaleFactor` (1× or 2×) pixels per point.
///
/// Everything is relative (fractions of the frame), so browser zoom or a narrow split pane only changes
/// the numbers fed in, never a hard-coded offset.
enum CoordinateMapper {
    // MARK: AppKit ⇄ Quartz

    /// AppKit rect → Quartz rect. Only the primary display's height matters: both spaces share the
    /// primary display's origin, so negative secondary-display origins convert correctly.
    nonisolated static func quartzRect(fromAppKitRect rect: CGRect, primaryDisplayHeight: CGFloat) -> CGRect {
        CGRect(x: rect.origin.x, y: primaryDisplayHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    nonisolated static func appKitRect(fromQuartzRect rect: CGRect, primaryDisplayHeight: CGFloat) -> CGRect {
        CGRect(x: rect.origin.x, y: primaryDisplayHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    nonisolated static func quartzPoint(fromAppKitPoint point: CGPoint, primaryDisplayHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryDisplayHeight - point.y)
    }

    nonisolated static func appKitPoint(fromQuartzPoint point: CGPoint, primaryDisplayHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryDisplayHeight - point.y)
    }

    // MARK: Vision ⇄ top-left normalized

    /// Vision bounding box (bottom-left, 0…1) → top-left normalized rect, clamped to the unit square.
    nonisolated static func topLeftNormalizedRect(fromVisionNormalizedRect visionRect: CGRect) -> CGRect {
        let minX = min(max(visionRect.minX, 0), 1)
        let minY = min(max(visionRect.minY, 0), 1)
        let maxX = min(max(visionRect.maxX, minX), 1)
        let maxY = min(max(visionRect.maxY, minY), 1)
        return CGRect(x: minX, y: min(max(1 - maxY, 0), 1), width: maxX - minX, height: maxY - minY)
    }

    // MARK: Frame-relative ⇄ global

    /// A top-left normalized point inside the frame → global Quartz point.
    nonisolated static func quartzPoint(normalized point: CGPoint, inQuartzFrame frame: CGRect) -> CGPoint {
        CGPoint(x: frame.minX + point.x * frame.width, y: frame.minY + point.y * frame.height)
    }

    /// A frame-local point in points (top-left origin) → global Quartz point.
    nonisolated static func quartzPoint(framePoint point: CGPoint, inQuartzFrame frame: CGRect) -> CGPoint {
        CGPoint(x: frame.minX + point.x, y: frame.minY + point.y)
    }

    /// Global Quartz point → top-left normalized point inside the frame (nil when outside it).
    nonisolated static func normalizedPoint(quartz point: CGPoint, inQuartzFrame frame: CGRect) -> CGPoint? {
        guard frame.width > 0, frame.height > 0, frame.insetBy(dx: -0.5, dy: -0.5).contains(point) else { return nil }
        return CGPoint(x: (point.x - frame.minX) / frame.width, y: (point.y - frame.minY) / frame.height)
    }

    // MARK: Points ⇄ pixels

    /// Image pixel → frame point for a capture taken at `scale` pixels per point (1× / 2× / 3×).
    nonisolated static func framePoint(fromPixel pixel: CGPoint, scale: CGFloat) -> CGPoint {
        let s = scale > 0 ? scale : 1
        return CGPoint(x: pixel.x / s, y: pixel.y / s)
    }

    nonisolated static func pixel(fromFramePoint point: CGPoint, scale: CGFloat) -> CGPoint {
        let s = scale > 0 ? scale : 1
        return CGPoint(x: point.x * s, y: point.y * s)
    }

    /// Pixels per point implied by a capture (robust when the reported scale is missing).
    nonisolated static func effectiveScale(pixelSize: CGSize, pointSize: CGSize) -> CGFloat {
        guard pointSize.width > 0 else { return 1 }
        let ratio = pixelSize.width / pointSize.width
        return ratio > 0.5 ? (ratio * 2).rounded() / 2 : 1
    }

    // MARK: Displays

    /// The display (Quartz bounds) containing `point`, else the nearest one — so a click is never sent
    /// into the gap between two differently sized monitors.
    nonisolated static func display(containing point: CGPoint, displays: [CGRect]) -> CGRect? {
        if let hit = displays.first(where: { $0.contains(point) }) { return hit }
        return displays.min { distance(point, $0) < distance(point, $1) }
    }

    /// Clamps a global Quartz point onto the nearest display, inset from its edges (menu bar / hot corners).
    nonisolated static func clampToDisplays(_ point: CGPoint, displays: [CGRect], inset: CGFloat = 2) -> CGPoint {
        guard let display = display(containing: point, displays: displays) else { return point }
        let safe = display.insetBy(dx: inset, dy: inset)
        return CGPoint(x: min(max(point.x, safe.minX), safe.maxX), y: min(max(point.y, safe.minY), safe.maxY))
    }

    private nonisolated static func distance(_ point: CGPoint, _ rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }
}
