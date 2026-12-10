import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum LLMClient {
    enum ResolvedGroundingMode: Sendable {
        case visionBox
        case localOCR
    }

    typealias StatusHandler = @Sendable (String) async -> Void

    enum SolvedQuestionMode: String, Codable, Sendable {
        case mcqSingle = "mcq_single"
        case mcqMulti = "mcq_multi"
        case textInput = "text_input"
    }

    struct GroundingResult: Sendable {
        let solvedMode: SolvedQuestionMode
        let selectedOptions: [String]
        let highlightRects: [CGRect]
        let inputText: String?
        let inputBoxRect: CGRect?
        let confidence: Double
        let mode: ResolvedGroundingMode
        let wasCacheHit: Bool

        init(
            solvedMode: SolvedQuestionMode = .mcqSingle,
            selectedOptions: [String],
            highlightRects: [CGRect],
            inputText: String? = nil,
            inputBoxRect: CGRect? = nil,
            confidence: Double,
            mode: ResolvedGroundingMode,
            wasCacheHit: Bool = false
        ) {
            self.solvedMode = solvedMode
            self.selectedOptions = selectedOptions
            self.highlightRects = highlightRects
            self.inputText = inputText
            self.inputBoxRect = inputBoxRect
            self.confidence = confidence
            self.mode = mode
            self.wasCacheHit = wasCacheHit
        }

        var optionsSummary: String? {
            let cleaned = selectedOptions
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !cleaned.isEmpty {
                return cleaned.joined(separator: ", ")
            }
            if let input = inputText?.trimmingCharacters(in: .whitespacesAndNewlines), !input.isEmpty {
                return input
            }
            return nil
        }

        var badgeText: String? {
            guard let options = optionsSummary else { return nil }
            let pct = Int((confidence * 100).rounded())
            return "\(options) · \(pct)%"
        }
    }

    enum LLMError: LocalizedError, Sendable {
        case missingAPIKey
        case missingModelName
        case invalidURL(String)
        case imageEncodingFailed
        case noTextDetected
        case httpError(Int, String)
        case invalidResponse(String)

        var errorDescription: String? {
            switch self {
            case .missingAPIKey:
                return "API key missing — add one in Settings"
            case .missingModelName:
                return "Model name is empty — set a model in Settings"
            case .invalidURL(let urlString):
                return "Invalid Base URL: \(urlString)"
            case .imageEncodingFailed:
                return "Failed to prepare image for LLM request"
            case .noTextDetected:
                return "No readable text found inside the overlay frame"
            case .httpError(let status, let message):
                return "LLM API error (\(status)): \(message)"
            case .invalidResponse(let detail):
                return "Unexpected LLM response: \(detail)"
            }
        }
    }

    private static let verticalRowPadding: CGFloat = 0.015
    private static let fullRowMinX: CGFloat = 0.02
    private static let fullRowMaxX: CGFloat = 0.98

    // MARK: - OCR Grouping & Coordinate Conversion

    static func buildTopLeftHighlightRects(
        from allLines: [OCRLine],
        selectedLineIDs: [Int],
        selectedOptions: [String],
        fullRowHighlight: Bool
    ) -> [CGRect] {
        let wantedIDs = Set(selectedLineIDs)
        let matched = allLines.filter { wantedIDs.contains($0.id) }
        guard !matched.isEmpty else { return [] }

        let groups = groupMatchedLines(
            matched,
            allLines: allLines,
            selectedOptions: selectedOptions
        )

        return groups.compactMap { group -> CGRect? in
            guard let unionVisionRect = unionRect(of: group.map(\.normalizedRect)) else {
                return nil
            }
            // Flip Y from Vision bottom-left origin to SwiftUI top-left origin.
            let flipped = CGRect(
                x: clampUnit(unionVisionRect.minX),
                y: clampUnit(1.0 - unionVisionRect.maxY),
                width: clampUnit(unionVisionRect.width),
                height: clampUnit(unionVisionRect.height)
            )
            if fullRowHighlight {
                let paddedMinY = max(0.0, flipped.minY - verticalRowPadding)
                let paddedMaxY = min(1.0, flipped.maxY + verticalRowPadding)
                let height = max(0.0, paddedMaxY - paddedMinY)
                guard height > 0 else { return nil }
                return CGRect(
                    x: fullRowMinX,
                    y: paddedMinY,
                    width: fullRowMaxX - fullRowMinX,
                    height: height
                )
            }
            guard flipped.width > 0, flipped.height > 0 else { return nil }
            return flipped
        }
    }

    private static func groupMatchedLines(
        _ matched: [OCRLine],
        allLines: [OCRLine],
        selectedOptions: [String]
    ) -> [[OCRLine]] {
        let optionCount = selectedOptions
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .count

        guard optionCount > 1, matched.count > 1 else {
            return [matched]
        }

        let targetGroups = min(optionCount, matched.count)
        let allIDSet = Set(allLines.map(\.id))

        // Step 1: Split on unselected OCR lines between matched lines or explicit option markers on new rows.
        var groups: [[OCRLine]] = [[matched[0]]]
        for index in 1..<matched.count {
            let prev = matched[index - 1]
            let curr = matched[index]

            let hasUnselectedBetween = (prev.id + 1..<curr.id).contains { allIDSet.contains($0) }
            let isNewRow = abs(prev.normalizedRect.midY - curr.normalizedRect.midY)
                > max(0.008, min(prev.normalizedRect.height, curr.normalizedRect.height) * 0.45)
            let startsNewOption = isNewRow && looksLikeOptionMarker(curr.text)

            if hasUnselectedBetween || startsNewOption {
                groups.append([curr])
            } else {
                groups[groups.count - 1].append(curr)
            }
        }

        // Step 2: If adjacent selected cards lacked OCR option badges, split largest group at widest vertical gap.
        while groups.count < targetGroups {
            guard let splitCandidate = widestVerticalGapSplit(in: groups) else { break }
            let group = groups[splitCandidate.groupIndex]
            let left = Array(group[..<splitCandidate.splitIndex])
            let right = Array(group[splitCandidate.splitIndex...])
            groups.replaceSubrange(splitCandidate.groupIndex...splitCandidate.groupIndex, with: [left, right])
        }

        // Step 3: If over-segmented, merge adjacent groups with smallest vertical gap and no unselected lines between.
        while groups.count > targetGroups {
            var bestMergeIndex: Int?
            var smallestScore = CGFloat.greatestFiniteMagnitude

            for i in 0..<(groups.count - 1) {
                guard let prevLast = groups[i].last, let nextFirst = groups[i + 1].first else { continue }
                let hasUnselected = (prevLast.id + 1..<nextFirst.id).contains { allIDSet.contains($0) }
                let gap = max(0, prevLast.normalizedRect.minY - nextFirst.normalizedRect.maxY)
                let penalty: CGFloat = hasUnselected ? 10.0 : 0.0
                let score = gap + penalty
                if score < smallestScore {
                    smallestScore = score
                    bestMergeIndex = i
                }
            }

            guard let mergeIndex = bestMergeIndex else { break }
            let merged = groups[mergeIndex] + groups[mergeIndex + 1]
            groups.replaceSubrange(mergeIndex...(mergeIndex + 1), with: [merged])
        }

        return groups
    }

    private static func widestVerticalGapSplit(
        in groups: [[OCRLine]]
    ) -> (groupIndex: Int, splitIndex: Int)? {
        var bestGroupIndex: Int?
        var bestSplitIndex: Int?
        var widestGap: CGFloat = -CGFloat.greatestFiniteMagnitude

        for (groupIndex, group) in groups.enumerated() where group.count >= 2 {
            for splitIndex in 1..<group.count {
                let prev = group[splitIndex - 1].normalizedRect
                let curr = group[splitIndex].normalizedRect
                // In Vision bottom-left coords, vertical distance from prev bottom to curr top:
                let gap = prev.minY - curr.maxY
                if gap > widestGap {
                    widestGap = gap
                    bestGroupIndex = groupIndex
                    bestSplitIndex = splitIndex
                }
            }
        }

        guard let bestGroupIndex, let bestSplitIndex else { return nil }
        return (bestGroupIndex, bestSplitIndex)
    }

    private static func looksLikeOptionMarker(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let pattern = #"^(\(?[A-Ha-h1-9]\)|[A-Ha-h1-9][.):]|\[[A-Ha-h1-9]\]|[A-H])$"#
        if trimmed.range(of: pattern, options: .regularExpression) != nil {
            return true
        }
        let prefixPattern = #"^(\(?[A-Ha-h1-9]\)|[A-Ha-h1-9][.):])\s+"#
        return trimmed.range(of: prefixPattern, options: .regularExpression) != nil
    }

    private static func unionRect(of rects: [CGRect]) -> CGRect? {
        guard let first = rects.first else { return nil }
        return rects.dropFirst().reduce(first) { $0.union($1) }
    }

    // MARK: - JSON & Error Helpers

    static func extractAPIErrorMessage(from data: Data) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errorDict = json["error"] as? [String: Any],
               let message = errorDict["message"] as? String,
               !message.isEmpty {
                return message
            }
            if let message = json["message"] as? String, !message.isEmpty {
                return message
            }
        }
        let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? String(raw!.prefix(240)) : nil
    }

    static func decodeJSON<T: Decodable>(_ type: T.Type, from rawText: String) throws -> T {
        let cleaned = extractJSONObjectString(from: rawText)
        guard let data = cleaned.data(using: .utf8) else {
            throw LLMError.invalidResponse("Invalid UTF-8 JSON payload")
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw LLMError.invalidResponse("JSON parse failed: \(error.localizedDescription)")
        }
    }

    private static func extractJSONObjectString(from text: String) -> String {
        var stripped = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if stripped.hasPrefix("```") {
            let lines = stripped.components(separatedBy: .newlines)
            if lines.count >= 2 {
                stripped = lines.dropFirst().joined(separator: "\n")
                if let closingRange = stripped.range(of: "```", options: .backwards) {
                    stripped = String(stripped[..<closingRange.lowerBound])
                }
                stripped = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if let start = stripped.firstIndex(of: "{"),
           let end = stripped.lastIndex(of: "}"),
           start <= end {
            return String(stripped[start...end])
        }
        return stripped
    }

    // MARK: - Image Resizing & Encoding

    static func resizeAndEncodeJPEG(
        image: CGImage,
        maxEdge: CGFloat,
        quality: CGFloat
    ) throws -> Data {
        let resized = try resizeIfNeeded(image: image, maxEdge: maxEdge)
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw LLMError.imageEncodingFailed
        }
        let clampedQuality = min(max(quality, 0.0), 1.0)
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: clampedQuality
        ]
        CGImageDestinationAddImage(destination, resized, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw LLMError.imageEncodingFailed
        }
        return data as Data
    }

    private static func resizeIfNeeded(image: CGImage, maxEdge: CGFloat) throws -> CGImage {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        guard width > 0, height > 0 else {
            throw LLMError.imageEncodingFailed
        }
        let currentMaxEdge = max(width, height)
        guard currentMaxEdge > maxEdge else {
            return image
        }

        let scale = maxEdge / currentMaxEdge
        let targetWidth = max(1, Int((width * scale).rounded()))
        let targetHeight = max(1, Int((height * scale).rounded()))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        guard let context = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw LLMError.imageEncodingFailed
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        guard let scaled = context.makeImage() else {
            throw LLMError.imageEncodingFailed
        }
        return scaled
    }

    static func normalizeConfidence(_ value: Double) -> Double {
        let normalized = (value > 1.0 && value <= 100.0) ? (value / 100.0) : value
        return clampUnit(normalized)
    }

    static func clampUnit(_ value: Double) -> Double {
        min(max(value, 0.0), 1.0)
    }
}
