import CoreGraphics
import Foundation

/// Reads a problem statement that overflows the description pane: scrolls only the left column in small
/// steps, captures up to `maxFrames` viewports until the pane stops moving, merges the overlapping OCR
/// lines, then scrolls back to the top.
enum ScrollStitchCapture {
    nonisolated static let maxFrames = 6
    /// Results / Test Result pane: up to 5 scroll steps until the pane stops moving.
    nonisolated static let maxResultScrollSteps = 5
    nonisolated static let scrollLinesPerStep: Int32 = -6
    nonisolated static let stepsPerViewport = 3

    /// True when description text reaches the bottom edge of the frame, so more is likely hidden below.
    nonisolated static func descriptionOverflows(_ lines: [ScreenLine], splitX: CGFloat) -> Bool {
        let pane = lines.filter { $0.rect.maxX <= splitX + 0.03 }
        guard let lowest = pane.map(\.rect.maxY).max() else { return false }
        return lowest > 0.9
    }

    /// Appends `next` to `base`, skipping the run of lines that both viewports share.
    nonisolated static func stitch(_ base: [String], _ next: [String]) -> [String] {
        let normalizedBase = base.map(normalizeLine)
        let normalizedNext = next.map(normalizeLine)
        let maxOverlap = min(normalizedBase.count, normalizedNext.count)
        var overlap = 0
        if maxOverlap > 0 {
            for length in stride(from: maxOverlap, through: 1, by: -1)
            where Array(normalizedBase.suffix(length)) == Array(normalizedNext.prefix(length)) {
                overlap = length
                break
            }
        }
        if overlap == 0 {
            // Partial overlaps (first new line cut in half by the viewport edge): drop lines already seen.
            let seen = Set(normalizedBase)
            return base + zip(next, normalizedNext).filter { !seen.contains($0.1) || $0.1.count < 4 }.map(\.0)
        }
        return base + next.dropFirst(overlap)
    }

    nonisolated static func normalizeLine(_ line: String) -> String {
        line.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Captures the full description of the left pane. `capture` returns OCR lines and a dHash of the frame.
    @MainActor
    static func captureFullDescription(
        initialLines: [ScreenLine],
        splitX: CGFloat,
        frameQuartzRect: CGRect,
        capture: @MainActor () async throws -> (lines: [ScreenLine], hash: UInt64)
    ) async throws -> String {
        var collected = CodeIDECalibrator.descriptionText(from: initialLines, splitX: splitX)
            .components(separatedBy: "\n")
        guard descriptionOverflows(initialLines, splitX: splitX) else {
            return collected.joined(separator: "\n")
        }

        // Hover strictly inside the left 30% of the frame so only the description column scrolls.
        let hoverX = frameQuartzRect.minX + frameQuartzRect.width * min(0.3, splitX) * 0.5
        let hoverY = frameQuartzRect.minY + frameQuartzRect.height * 0.6
        let hover = CGPoint(x: hoverX, y: hoverY)
        var lastHash: UInt64?
        var scrolledLines: Int32 = 0

        func scrollBack() async {
            guard scrolledLines != 0 else { return }
            try? await AccessibilityHelper.postScroll(at: hover, lines: -scrolledLines)
            scrolledLines = 0
            try? await Task.sleep(for: .milliseconds(150))
        }

        do {
            for _ in 1..<maxFrames {
                try Task.checkCancellation()
                let delta = scrollLinesPerStep * Int32(stepsPerViewport)
                try await AccessibilityHelper.postScroll(at: hover, lines: delta)
                scrolledLines += delta
                try await Task.sleep(for: .milliseconds(220))
                let frame = try await capture()
                if let lastHash, AutomationEngine.hammingDistance(lastHash, frame.hash) <= 2 {
                    break // the pane stopped moving: we reached the end
                }
                lastHash = frame.hash
                let text = CodeIDECalibrator.descriptionText(from: frame.lines, splitX: splitX)
                collected = stitch(collected, text.components(separatedBy: "\n"))
            }
        } catch {
            await scrollBack()
            throw error
        }
        await scrollBack()
        return collected.joined(separator: "\n")
    }

    /// Where to hover to scroll the results: the lower Test Result pane when there is one, otherwise the left
    /// column (where Results / Submits tabs show their output). Normalized top-left frame coordinates.
    nonisolated static func resultsHoverPoint(classification: ScreenClassification) -> CGPoint {
        if let lower = classification.lowerPaneTop, lower < 0.95 {
            return CGPoint(x: min(0.9, classification.splitX + (1 - classification.splitX) * 0.5), y: min(0.97, lower + (1 - lower) * 0.5))
        }
        return CGPoint(x: max(0.04, min(0.3, classification.splitX) * 0.5), y: 0.6)
    }

    /// Scrolls the Results pane from top to bottom and returns the text of every viewport (first = current).
    /// Always scrolls back to the top afterwards. `capture` returns the results text and a frame dHash.
    @MainActor
    static func captureFullResults(
        initialText: String,
        hover: CGPoint,
        capture: @MainActor () async throws -> (text: String, hash: UInt64)
    ) async throws -> [String] {
        var pages = [initialText]
        var lastHash: UInt64?
        var scrolledLines: Int32 = 0
        func scrollBack() async {
            guard scrolledLines != 0 else { return }
            try? await AccessibilityHelper.postScroll(at: hover, lines: -scrolledLines)
            scrolledLines = 0
            try? await Task.sleep(for: .milliseconds(150))
        }
        do {
            for _ in 0..<maxResultScrollSteps {
                try Task.checkCancellation()
                let delta = scrollLinesPerStep * Int32(stepsPerViewport)
                try await AccessibilityHelper.postScroll(at: hover, lines: delta)
                scrolledLines += delta
                try await Task.sleep(for: .milliseconds(220))
                let frame = try await capture()
                if let lastHash, AutomationEngine.hammingDistance(lastHash, frame.hash) <= 2 { break }
                lastHash = frame.hash
                if frame.text != pages.last { pages.append(frame.text) }
            }
        } catch {
            await scrollBack()
            throw error
        }
        await scrollBack()
        return pages
    }
}
