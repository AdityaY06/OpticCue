import CoreGraphics
import Foundation

/// Finds the question buttons in a NavFrame by shape, not by text: circular (or pill-round) badges of the same
/// size in one row — outlined, filled, any colour — whether they show a digit or a tick ✓ for an answered
/// question. OCR alone misses ticked buttons because they carry no number.
enum NavCircleDetector {
    struct Circle: Sendable, Equatable {
        /// Top-left normalized rect inside the NavFrame image.
        let rect: CGRect
        var center: CGPoint { CGPoint(x: rect.midX, y: rect.midY) }
    }

    /// RGB distance from the background that counts as "drawn".
    nonisolated static let foregroundThreshold = 48
    /// Width / height range for a round badge.
    nonisolated static let aspectRange: ClosedRange<Double> = 0.72...1.38
    /// Share of the bounding box a ring or disc covers (excludes solid squares and thin lines).
    nonisolated static let fillRange: ClosedRange<Double> = 0.12...0.9
    /// Smallest badge, in pixels of the analysed image.
    nonisolated static let minimumDiameter = 10
    /// Buttons in one bar have diameters within this ratio of each other.
    nonisolated static let sizeTolerance = 0.22
    nonisolated static let maxAnalysisWidth = 900

    // MARK: Image entry point

    /// - Parameter excluding: top-left normalized rects of chrome text (section labels, `3/3`, Finish,
    ///   Mark for review) — a badge mostly covered by one of these is not a question button.
    nonisolated static func detect(in image: CGImage, excluding: [CGRect] = []) -> [Circle] {
        guard image.width > 0, image.height > 0 else { return [] }
        let scale = min(1, Double(maxAnalysisWidth) / Double(image.width))
        let width = max(1, Int(Double(image.width) * scale))
        let height = max(1, Int(Double(image.height) * scale))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return [] }
        return detect(rgba: pixels, width: width, height: height, excluding: excluding)
    }

    // MARK: Pixel analysis (pure, testable)

    struct Component: Equatable {
        var minX: Int, minY: Int, maxX: Int, maxY: Int
        var count: Int
        var width: Int { maxX - minX + 1 }
        var height: Int { maxY - minY + 1 }
    }

    /// `rgba` rows run top to bottom (as drawn into a CGContext and read from its buffer).
    nonisolated static func detect(rgba: [UInt8], width: Int, height: Int, excluding: [CGRect] = []) -> [Circle] {
        guard width > 2, height > 2, rgba.count >= width * height * 4 else { return [] }
        let background = borderBackground(rgba: rgba, width: width, height: height)
        var mask = [Bool](repeating: false, count: width * height)
        for i in 0..<(width * height) {
            let r = Int(rgba[i * 4]), g = Int(rgba[i * 4 + 1]), b = Int(rgba[i * 4 + 2])
            let diff = max(abs(r - background.0), abs(g - background.1), abs(b - background.2))
            mask[i] = diff > foregroundThreshold
        }
        let components = connectedComponents(mask: mask, width: width, height: height)
        let candidates = components.filter { isRoundBadge($0) }
        let normalized = candidates.map { component in
            CGRect(
                x: Double(component.minX) / Double(width),
                y: Double(component.minY) / Double(height),
                width: Double(component.width) / Double(width),
                height: Double(component.height) / Double(height)
            )
        }
        let pixelHeights = candidates.map(\.height)
        let kept = zip(normalized, pixelHeights).filter { rect, _ in
            !excluding.contains { chrome in
                let overlap = rect.intersection(chrome)
                return !overlap.isNull && overlap.width * overlap.height > 0.3 * rect.width * rect.height
            }
        }
        return dominantRow(kept.map { (rect: $0.0, pixelHeight: $0.1) })
    }

    nonisolated static func isRoundBadge(_ component: Component) -> Bool {
        guard component.width >= minimumDiameter, component.height >= minimumDiameter else { return false }
        let aspect = Double(component.width) / Double(component.height)
        let fill = Double(component.count) / Double(component.width * component.height)
        return aspectRange.contains(aspect) && fillRange.contains(fill)
    }

    /// Keeps the largest same-size, same-row group (question buttons), dropping text glyphs such as "O" or
    /// "D" and anything nested inside a badge (a ✓ inside an outlined ring).
    nonisolated static func dominantRow(_ items: [(rect: CGRect, pixelHeight: Int)]) -> [Circle] {
        let outer = items.filter { item in
            !items.contains { other in other.rect != item.rect && other.rect.insetBy(dx: -0.001, dy: -0.001).contains(item.rect) }
        }
        guard !outer.isEmpty else { return [] }
        var best: [(rect: CGRect, pixelHeight: Int)] = []
        for reference in outer.sorted(by: { $0.pixelHeight > $1.pixelHeight }) {
            let group = outer.filter { item in
                let ratio = Double(item.pixelHeight) / Double(reference.pixelHeight)
                let sameRow = abs(item.rect.midY - reference.rect.midY) < reference.rect.height * 0.35
                return abs(1 - ratio) <= sizeTolerance && sameRow
            }
            // Prefer more buttons; on a tie, the bigger ones (text glyphs are smaller than buttons).
            if group.count > best.count {
                best = group
            }
        }
        return best.map { Circle(rect: $0.rect) }.sorted { $0.rect.minX < $1.rect.minX }
    }

    nonisolated static func borderBackground(rgba: [UInt8], width: Int, height: Int) -> (Int, Int, Int) {
        var rs: [Int] = [], gs: [Int] = [], bs: [Int] = []
        func sample(_ x: Int, _ y: Int) {
            let i = (y * width + x) * 4
            rs.append(Int(rgba[i])); gs.append(Int(rgba[i + 1])); bs.append(Int(rgba[i + 2]))
        }
        for x in stride(from: 0, to: width, by: max(1, width / 64)) { sample(x, 0); sample(x, height - 1) }
        for y in stride(from: 0, to: height, by: max(1, height / 32)) { sample(0, y); sample(width - 1, y) }
        func median(_ values: [Int]) -> Int { values.sorted()[values.count / 2] }
        return (median(rs), median(gs), median(bs))
    }

    nonisolated static func connectedComponents(mask: [Bool], width: Int, height: Int) -> [Component] {
        var visited = [Bool](repeating: false, count: mask.count)
        var components: [Component] = []
        var stack: [Int] = []
        for start in 0..<mask.count where mask[start] && !visited[start] {
            var component = Component(minX: start % width, minY: start / width, maxX: start % width, maxY: start / width, count: 0)
            visited[start] = true
            stack.append(start)
            while let index = stack.popLast() {
                let x = index % width, y = index / width
                component.count += 1
                component.minX = min(component.minX, x); component.maxX = max(component.maxX, x)
                component.minY = min(component.minY, y); component.maxY = max(component.maxY, y)
                if x > 0, mask[index - 1], !visited[index - 1] { visited[index - 1] = true; stack.append(index - 1) }
                if x < width - 1, mask[index + 1], !visited[index + 1] { visited[index + 1] = true; stack.append(index + 1) }
                if y > 0, mask[index - width], !visited[index - width] { visited[index - width] = true; stack.append(index - width) }
                if y < height - 1, mask[index + width], !visited[index + width] { visited[index + width] = true; stack.append(index + width) }
            }
            components.append(component)
        }
        return components
    }

    // MARK: Slots

    /// Numbers the buttons left to right as questions 1…N, anchored on any digits OCR read inside a button
    /// (a bar that starts at "6" keeps 6, 7, 8 …). Ticked buttons fill the gaps.
    nonisolated static func slots(for circles: [Circle], digitAnchors: [(number: Int, point: CGPoint)]) -> [Int: Circle] {
        let ordered = circles.sorted { $0.rect.minX < $1.rect.minX }
        guard !ordered.isEmpty else { return [:] }
        var votes: [Int: Int] = [:]
        for anchor in digitAnchors {
            guard let index = ordered.firstIndex(where: { $0.rect.insetBy(dx: -0.004, dy: -0.02).contains(anchor.point) }) else { continue }
            votes[anchor.number - index, default: 0] += 1
        }
        let offset = votes.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }?.key ?? 1
        var result: [Int: Circle] = [:]
        for (index, circle) in ordered.enumerated() where index + offset >= 1 {
            result[index + offset] = circle
        }
        return result
    }
}
