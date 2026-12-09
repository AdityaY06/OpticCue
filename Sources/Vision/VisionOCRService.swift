import CoreGraphics
import Foundation
import Vision

struct OCRLine: Identifiable, Sendable, Equatable {
    let id: Int
    let text: String
    /// Normalized `[0, 1]` bounding box in Vision's bottom-left coordinate space.
    let normalizedRect: CGRect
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

    static func recognizeLines(in image: CGImage) async throws -> [OCRLine] {
        guard image.width > 0, image.height > 0 else {
            throw OCRError.emptyImage
        }

        return try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.automaticallyDetectsLanguage = true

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

    /// Sorts observations top-to-bottom (descending Vision `minY`), then clusters items
    /// sharing the same visual text row and orders each row left-to-right (`minX`).
    private static func sortTopToBottomLeftToRight(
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

    private static func clampUnitRect(_ rect: CGRect) -> CGRect {
        let minX = min(max(rect.minX, 0), 1)
        let minY = min(max(rect.minY, 0), 1)
        let maxX = min(max(rect.maxX, minX), 1)
        let maxY = min(max(rect.maxY, minY), 1)
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
