import CoreGraphics
import Foundation
import Vision

struct OCRLine: Identifiable, Sendable, Equatable {
    let id: Int
    let text: String
    /// Normalized `[0, 1]` bounding box in Vision's bottom-left coordinate space.
    let normalizedRect: CGRect
}

struct OCRVisualRow: Identifiable, Sendable, Equatable {
    let id: Int
    let lines: [OCRLine]
    let fullText: String
    let badgeLabel: String?
    let bodyText: String
    /// Normalized `[0, 1]` bounding box in Vision's bottom-left origin.
    let visionRect: CGRect
    /// Normalized `[0, 1]` bounding box in SwiftUI's top-left origin.
    let topLeftRect: CGRect
    let sharesRowWithSiblingColumn: Bool
}

enum VisionOCRService {
    enum OCRError: LocalizedError, Sendable {
        case emptyImage
        case recognitionFailed(String)

        var errorDescription: String? {
            switch self {
            case .emptyImage:
                return "Captured image is empty"
            case .recognitionFailed(let message):
                return "Vision OCR failed: \(message)"
            }
        }
    }

    static func recognizeLines(
        in image: CGImage,
        recognitionLevel: VNRequestTextRecognitionLevel = .accurate,
        usesLanguageCorrection: Bool = true
    ) async throws -> [OCRLine] {
        guard image.width > 0, image.height > 0 else {
            throw OCRError.emptyImage
        }

        return try await Task.detached(priority: .userInitiated) {
            // Accurate passes adapt to dark themes and small text; normalized coordinates stay the same.
            let image = recognitionLevel == .accurate ? OCRPreprocessor.prepared(image) : image
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = recognitionLevel
            request.usesLanguageCorrection = usesLanguageCorrection
            request.automaticallyDetectsLanguage = usesLanguageCorrection

            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            do {
                try handler.perform([request])
            } catch {
                throw OCRError.recognitionFailed(error.localizedDescription)
            }

            let observations = request.results ?? []
            let rawItems: [(text: String, rect: CGRect)] = observations.compactMap { observation in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                let trimmed = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return (trimmed, clampUnitRect(observation.boundingBox))
            }

            let sorted = sortTopToBottomLeftToRight(rawItems)
            return sorted.enumerated().map { index, item in
                OCRLine(id: index, text: item.text, normalizedRect: item.rect)
            }
        }.value
    }

    static func formatPromptLines(_ lines: [OCRLine]) -> String {
        lines.map { "[\($0.id)] \($0.text)" }.joined(separator: "\n")
    }

    static func formatPromptRows(_ rows: [OCRVisualRow]) -> String {
        rows.map { row in
            if let badge = row.badgeLabel, !badge.isEmpty {
                return "[\(row.id)] (label: \(badge)) \(row.bodyText)"
            }
            return "[\(row.id)] \(row.fullText)"
        }.joined(separator: "\n")
    }

    /// Clusters `OCRLine` observations into top-to-bottom visual option/question rows,
    /// splitting side-by-side multi-column cards separated by wide horizontal gaps.
    nonisolated static func extractVisualRows(from lines: [OCRLine]) -> [OCRVisualRow] {
        guard !lines.isEmpty else { return [] }

        let sortedLines = sortOCRLinesTopToBottomLeftToRight(lines)
        var yBands: [[OCRLine]] = []

        for line in sortedLines {
            if var currentBand = yBands.last, let anchor = currentBand.first {
                let tolerance = max(0.008, min(anchor.normalizedRect.height, line.normalizedRect.height) * 0.45)
                if abs(anchor.normalizedRect.midY - line.normalizedRect.midY) <= tolerance {
                    currentBand.append(line)
                    yBands[yBands.count - 1] = currentBand
                    continue
                }
            }
            yBands.append([line])
        }

        var rows: [OCRVisualRow] = []
        for band in yBands {
            let leftToRight = band.sorted { lhs, rhs in
                if lhs.normalizedRect.minX != rhs.normalizedRect.minX {
                    return lhs.normalizedRect.minX < rhs.normalizedRect.minX
                }
                return lhs.normalizedRect.minY > rhs.normalizedRect.minY
            }

            // Split horizontally separated columns on the same Y band.
            var cells: [[OCRLine]] = []
            for item in leftToRight {
                if var currentCell = cells.last, let prev = currentCell.last {
                    let gap = item.normalizedRect.minX - prev.normalizedRect.maxX
                    let prevIsShortBadge = currentCell.count == 1 && isStandaloneBadgeOrRadio(prev.text)
                    let splitThreshold: CGFloat = prevIsShortBadge ? 0.16 : 0.11
                    if gap >= splitThreshold {
                        cells.append([item])
                        continue
                    }
                    currentCell.append(item)
                    cells[cells.count - 1] = currentCell
                } else {
                    cells.append([item])
                }
            }

            let isMultiColumn = cells.count > 1
            for cell in cells {
                guard let unionVision = unionRect(of: cell.map(\.normalizedRect)) else { continue }
                let topLeft = visionToTopLeft(unionVision)
                let parsed = parseBadgeAndBody(from: cell)
                let fullText = cell.map(\.text).joined(separator: " ")
                    .split(whereSeparator: \.isWhitespace)
                    .joined(separator: " ")

                let row = OCRVisualRow(
                    id: rows.count,
                    lines: cell,
                    fullText: fullText,
                    badgeLabel: parsed.badge,
                    bodyText: parsed.body,
                    visionRect: unionVision,
                    topLeftRect: topLeft,
                    sharesRowWithSiblingColumn: isMultiColumn
                )
                rows.append(row)
            }
        }

        return rows
    }

    private nonisolated static func parseBadgeAndBody(from cell: [OCRLine]) -> (badge: String?, body: String) {
        var workingLines = cell

        // Strip tiny radio-button / checkbox symbols captured as an isolated leading OCR token.
        let radioGlyphs: Set<String> = ["o", "()", "[]", "•", "○", "◯", "□", "☐", "◉", "◦", "●"]
        if workingLines.count >= 2 {
            let firstText = workingLines[0].text.trimmingCharacters(in: .whitespacesAndNewlines)
            if workingLines[0].normalizedRect.width < 0.055 && radioGlyphs.contains(firstText.lowercased()) {
                workingLines.removeFirst()
            }
        }

        // Handle an isolated pill/circle badge box ("A" / "B" / "1") followed by separate option text box.
        if workingLines.count >= 2 {
            let firstToken = workingLines[0].text.trimmingCharacters(in: .whitespacesAndNewlines)
            let stripped = firstToken.trimmingCharacters(in: CharacterSet(charactersIn: "()[]{}.:"))
            if workingLines[0].normalizedRect.width <= 0.08,
               isSingleBadgeToken(stripped) {
                let body = workingLines.dropFirst().map(\.text).joined(separator: " ")
                    .split(whereSeparator: \.isWhitespace)
                    .joined(separator: " ")
                return (stripped.uppercased(), body)
            }
        }

        let joined = workingLines.map(\.text).joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")

        let patterns = [
            #"^\(?([A-Ha-h]|[1-8])\)\s+(.+)$"#,
            #"^\[([A-Ha-h]|[1-8])\]\s+(.+)$"#,
            #"^([A-Ha-h]|[1-8])[.):]\s+(.+)$"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               let match = regex.firstMatch(in: joined, range: NSRange(joined.startIndex..<joined.endIndex, in: joined)),
               match.numberOfRanges == 3,
               let badgeRange = Range(match.range(at: 1), in: joined),
               let bodyRange = Range(match.range(at: 2), in: joined) {
                let badge = String(joined[badgeRange]).uppercased()
                let body = String(joined[bodyRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !body.isEmpty {
                    return (badge, body)
                }
            }
        }

        if isSingleBadgeToken(joined.trimmingCharacters(in: CharacterSet(charactersIn: "()[]{}.:"))) {
            let clean = joined.trimmingCharacters(in: CharacterSet(charactersIn: "()[]{}.:"))
            return (clean.uppercased(), "")
        }

        return (nil, joined)
    }

    private nonisolated static func isSingleBadgeToken(_ token: String) -> Bool {
        guard token.count == 1, let scalar = token.unicodeScalars.first else { return false }
        let value = scalar.value
        let isLetter = (value >= 65 && value <= 72) || (value >= 97 && value <= 104) // A-H / a-h
        let isDigit = (value >= 49 && value <= 56) // 1-8
        return isLetter || isDigit
    }

    private nonisolated static func isStandaloneBadgeOrRadio(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let radioGlyphs: Set<String> = ["o", "()", "[]", "•", "○", "◯", "□", "☐", "◉", "◦", "●"]
        if radioGlyphs.contains(trimmed.lowercased()) {
            return true
        }
        let cleaned = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "()[]{}.:"))
        return isSingleBadgeToken(cleaned)
    }

    private nonisolated static func unionRect(of rects: [CGRect]) -> CGRect? {
        guard let first = rects.first else { return nil }
        return rects.dropFirst().reduce(first) { $0.union($1) }
    }

    private nonisolated static func visionToTopLeft(_ visionRect: CGRect) -> CGRect {
        let clamped = clampUnitRect(visionRect)
        return CGRect(
            x: clamped.minX,
            y: min(max(1.0 - clamped.maxY, 0), 1),
            width: clamped.width,
            height: clamped.height
        )
    }

    private nonisolated static func sortOCRLinesTopToBottomLeftToRight(_ lines: [OCRLine]) -> [OCRLine] {
        guard lines.count > 1 else { return lines }
        let byTopDown = lines.sorted { lhs, rhs in
            if lhs.normalizedRect.minY != rhs.normalizedRect.minY {
                return lhs.normalizedRect.minY > rhs.normalizedRect.minY
            }
            return lhs.normalizedRect.minX < rhs.normalizedRect.minX
        }

        var rows: [[OCRLine]] = []
        for item in byTopDown {
            if var currentRow = rows.last, let anchor = currentRow.first {
                let tolerance = max(0.008, min(anchor.normalizedRect.height, item.normalizedRect.height) * 0.45)
                if abs(anchor.normalizedRect.midY - item.normalizedRect.midY) <= tolerance {
                    currentRow.append(item)
                    rows[rows.count - 1] = currentRow
                    continue
                }
            }
            rows.append([item])
        }

        return rows.flatMap { row in
            row.sorted { lhs, rhs in
                if lhs.normalizedRect.minX != rhs.normalizedRect.minX {
                    return lhs.normalizedRect.minX < rhs.normalizedRect.minX
                }
                return lhs.normalizedRect.minY > rhs.normalizedRect.minY
            }
        }
    }

    /// Sorts observations top-to-bottom (descending Vision `minY`), then clusters items
    /// sharing the same visual text row and orders each row left-to-right (`minX`).
    private nonisolated static func sortTopToBottomLeftToRight(
        _ items: [(text: String, rect: CGRect)]
    ) -> [(text: String, rect: CGRect)] {
        guard items.count > 1 else { return items }

        let byTopDown = items.sorted { lhs, rhs in
            if lhs.rect.minY != rhs.rect.minY {
                return lhs.rect.minY > rhs.rect.minY
            }
            return lhs.rect.minX < rhs.rect.minX
        }

        var rows: [[(text: String, rect: CGRect)]] = []
        for item in byTopDown {
            if var currentRow = rows.last, let anchor = currentRow.first {
                let tolerance = max(0.008, min(anchor.rect.height, item.rect.height) * 0.45)
                if abs(anchor.rect.midY - item.rect.midY) <= tolerance {
                    currentRow.append(item)
                    rows[rows.count - 1] = currentRow
                    continue
                }
            }
            rows.append([item])
        }

        return rows.flatMap { row in
            row.sorted { lhs, rhs in
                if lhs.rect.minX != rhs.rect.minX {
                    return lhs.rect.minX < rhs.rect.minX
                }
                return lhs.rect.minY > rhs.rect.minY
            }
        }
    }

    private nonisolated static func clampUnitRect(_ rect: CGRect) -> CGRect {
        let minX = min(max(rect.minX, 0), 1)
        let minY = min(max(rect.minY, 0), 1)
        let maxX = min(max(rect.maxX, minX), 1)
        let maxY = min(max(rect.maxY, minY), 1)
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
