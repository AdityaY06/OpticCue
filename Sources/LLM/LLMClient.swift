import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum LLMClient {
    enum ResolvedGroundingMode: Sendable {
        case hybridVisionOCR
        case visionBox
        case localOCR
    }

    typealias StatusHandler = @Sendable (String) async -> Void

    enum SolvedQuestionMode: String, Codable, Sendable {
        case mcqSingle = "mcq_single"
        case mcqMulti = "mcq_multi"
        case textInput = "text_input"
    }

    struct AnswerChoice: Codable, Sendable, Equatable {
        let label: String
        let text: String
        let rowID: Int?
        let box2D: [Int]?

        init(label: String, text: String, rowID: Int? = nil, box2D: [Int]? = nil) {
            self.label = label
            self.text = text
            self.rowID = rowID
            self.box2D = box2D
        }
    }

    struct GroundingResult: Sendable {
        let solvedMode: SolvedQuestionMode
        let selectedOptions: [String]
        let highlightRects: [CGRect]
        let inputText: String?
        let inputBoxRect: CGRect?
        let reasoning: String?
        let servedProviderName: String?
        let servedModelName: String?
        let latencyMs: Int?
        let questionSnippet: String?
        let ocrNormalizedText: String?
        let failoverNotice: String?
        let confidence: Double
        let mode: ResolvedGroundingMode
        let wasCacheHit: Bool
        /// Knowledge Base sources the answer relied on, e.g. "notes.pdf › p.12 › Enzymes" (v2.2.0).
        var citations: [String] = []

        init(
            solvedMode: SolvedQuestionMode = .mcqSingle,
            selectedOptions: [String],
            highlightRects: [CGRect],
            inputText: String? = nil,
            inputBoxRect: CGRect? = nil,
            reasoning: String? = nil,
            servedProviderName: String? = nil,
            servedModelName: String? = nil,
            latencyMs: Int? = nil,
            questionSnippet: String? = nil,
            ocrNormalizedText: String? = nil,
            failoverNotice: String? = nil,
            confidence: Double,
            mode: ResolvedGroundingMode,
            wasCacheHit: Bool = false
        ) {
            self.solvedMode = solvedMode
            self.selectedOptions = selectedOptions
            self.highlightRects = highlightRects
            self.inputText = inputText
            self.inputBoxRect = inputBoxRect
            self.reasoning = reasoning
            self.servedProviderName = servedProviderName
            self.servedModelName = servedModelName
            self.latencyMs = latencyMs
            self.questionSnippet = questionSnippet
            self.ocrNormalizedText = ocrNormalizedText
            self.failoverNotice = failoverNotice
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

    private static let verticalRowPadding: CGFloat = 0.012
    private static let columnHorizontalPadding: CGFloat = 0.015
    private static let fullRowMinX: CGFloat = 0.02
    private static let fullRowMaxX: CGFloat = 0.98

    // MARK: - Dual Label + Fuzzy Text Option Grounding

    static func groundAnswers(
        _ answers: [AnswerChoice],
        isMultiSelect: Bool,
        against rows: [OCRVisualRow],
        fullRowHighlight: Bool,
        fallbackBoxes2D: [[Int]] = []
    ) -> (rects: [CGRect], displayOptions: [String]) {
        let effectiveAnswers: [AnswerChoice]
        if isMultiSelect || answers.count <= 1 {
            effectiveAnswers = answers
        } else {
            effectiveAnswers = Array(answers.prefix(1))
        }

        var rects: [CGRect] = []
        var displayOptions: [String] = []
        var usedRowIDs: Set<Int> = []

        for answer in effectiveAnswers {
            let cleanLabel = answer.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanText = answer.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let display = formatDisplayChoice(label: cleanLabel, text: cleanText)
            if !display.isEmpty {
                displayOptions.append(display)
            }

            let boxRect = answer.box2D.flatMap(normalizedTopLeftRect(fromBox2D:))

            if let matchedRow = bestMatchingRow(
                for: answer,
                visionBoxRect: boxRect,
                in: rows,
                excluding: usedRowIDs
            ) {
                usedRowIDs.insert(matchedRow.id)
                if let rect = highlightRect(for: matchedRow, fullRowHighlight: fullRowHighlight) {
                    rects.append(rect)
                }
            } else if let boxRect {
                rects.append(boxRect)
            }
        }

        if rects.isEmpty && !fallbackBoxes2D.isEmpty {
            rects = fallbackBoxes2D.compactMap(normalizedTopLeftRect(fromBox2D:))
        }

        return (rects, displayOptions)
    }

    private static func bestMatchingRow(
        for answer: AnswerChoice,
        visionBoxRect: CGRect?,
        in rows: [OCRVisualRow],
        excluding usedRowIDs: Set<Int>
    ) -> OCRVisualRow? {
        guard !rows.isEmpty else { return nil }

        let targetText = normalizeOptionText(answer.text)
        let targetLabel = normalizeOptionLabel(answer.label)

        var bestRow: OCRVisualRow?
        var bestScore: Double = -Double.infinity

        for row in rows where !usedRowIDs.contains(row.id) {
            let rowBody = normalizeOptionText(row.bodyText)
            let rowFull = normalizeOptionText(row.fullText)
            let rowBadge = normalizeOptionLabel(row.badgeLabel ?? "")

            var textSim = 0.0
            if !targetText.isEmpty {
                textSim = max(
                    fuzzyTextSimilarity(targetText, rowBody),
                    fuzzyTextSimilarity(targetText, rowFull)
                )
            }

            var labelBonus = 0.0
            if !targetLabel.isEmpty && !rowBadge.isEmpty {
                labelBonus = (targetLabel == rowBadge) ? 0.45 : -0.25
            }

            var rowIDBonus = 0.0
            if let desiredID = answer.rowID, desiredID == row.id {
                rowIDBonus = 0.15
            }

            var boxBonus = 0.0
            if let visionBoxRect {
                let iou = intersectionOverUnion(visionBoxRect, row.topLeftRect)
                let yContains = visionBoxRect.minY <= row.topLeftRect.midY && row.topLeftRect.midY <= visionBoxRect.maxY
                if iou > 0.08 || yContains {
                    boxBonus = max(0.15, iou * 0.4)
                }
            }

            // Discourage matching question headers / prompt questions unless text match is overwhelming.
            var stemPenalty = 0.0
            let trimmedFull = row.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedFull.hasSuffix("?") && row.badgeLabel == nil && textSim < 0.90 {
                stemPenalty -= 0.35
            }
            if row.id == 0 && rows.count >= 3 && row.badgeLabel == nil && textSim < 0.85 {
                stemPenalty -= 0.25
            }

            let totalScore = textSim + labelBonus + rowIDBonus + boxBonus + stemPenalty

            let hasStrongText = textSim >= 0.50
            let hasExactBadge = !targetLabel.isEmpty && targetLabel == rowBadge
                && (textSim >= 0.25 || row.bodyText.count <= 6 || targetText.isEmpty)
            let hasBoxAlignedText = boxBonus > 0 && textSim >= 0.30

            guard hasStrongText || hasExactBadge || hasBoxAlignedText else {
                continue
            }

            if totalScore > bestScore {
                bestScore = totalScore
                bestRow = row
            }
        }

        return bestRow
    }

    private static func highlightRect(for row: OCRVisualRow, fullRowHighlight: Bool) -> CGRect? {
        let base = row.topLeftRect
        guard base.width > 0, base.height > 0 else { return nil }

        let minY = max(0.0, base.minY - verticalRowPadding)
        let maxY = min(1.0, base.maxY + verticalRowPadding)
        let height = max(0.0, maxY - minY)
        guard height > 0 else { return nil }

        if fullRowHighlight && !row.sharesRowWithSiblingColumn {
            return CGRect(
                x: fullRowMinX,
                y: minY,
                width: fullRowMaxX - fullRowMinX,
                height: height
            )
        }

        let minX = max(0.0, base.minX - columnHorizontalPadding)
        let maxX = min(1.0, base.maxX + columnHorizontalPadding)
        let width = max(0.0, maxX - minX)
        guard width > 0 else { return nil }
        return CGRect(x: minX, y: minY, width: width, height: height)
    }

    private static func formatDisplayChoice(label: String, text: String) -> String {
        if !label.isEmpty && label.count <= 4 {
            return label.uppercased()
        }
        if !text.isEmpty {
            if text.count <= 26 {
                return text
            }
            return String(text.prefix(23)) + "..."
        }
        return label
    }

    // MARK: - Normalization & Fuzzy String Similarity

    nonisolated static func normalizeOptionLabel(_ raw: String) -> String {
        raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "()[]{}.:"))
            .uppercased()
    }

    nonisolated static func normalizeOptionText(_ raw: String) -> String {
        var text = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        // Strip leading option badge if caller passed e.g. "B) Runtime error".
        let badgePrefixPattern = #"^(?:\(?[a-h1-8]\)|\[[a-h1-8]\]|[a-h1-8][.):])\s+"#
        if let regex = try? NSRegularExpression(pattern: badgePrefixPattern),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
           let range = Range(match.range, in: text) {
            text.removeSubrange(range)
        }

        return text
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,;:\"'"))
    }

    nonisolated static func fuzzyTextSimilarity(_ lhs: String, _ rhs: String) -> Double {
        let a = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty, !b.isEmpty else { return 0.0 }
        if a == b { return 1.0 }

        var score = 0.0

        // Substring containment (useful for multi-line wrapped options or truncated snippets).
        if min(a.count, b.count) >= 4 && (a.contains(b) || b.contains(a)) {
            let ratio = Double(min(a.count, b.count)) / Double(max(a.count, b.count))
            score = max(score, 0.78 + 0.20 * ratio)
        }

        // Token Jaccard similarity.
        let tokensA = Set(a.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        let tokensB = Set(b.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        if !tokensA.isEmpty && !tokensB.isEmpty {
            let inter = tokensA.intersection(tokensB).count
            let union = tokensA.union(tokensB).count
            if union > 0 {
                score = max(score, Double(inter) / Double(union))
            }
        }

        // Character bigram Dice coefficient (handles OCR typos like 0/O, l/1, rn/m).
        score = max(score, diceBigramSimilarity(a, b))

        // Levenshtein edit similarity for short strings (e.g. numbers, "True", "O(n)").
        if max(a.count, b.count) <= 64 {
            score = max(score, levenshteinSimilarity(a, b))
        }

        return min(max(score, 0.0), 1.0)
    }

    private nonisolated static func diceBigramSimilarity(_ a: String, _ b: String) -> Double {
        let charsA = Array(a)
        let charsB = Array(b)
        guard charsA.count >= 2, charsB.count >= 2 else { return 0.0 }

        var countsA: [String: Int] = [:]
        for i in 0..<(charsA.count - 1) {
            let bigram = String([charsA[i], charsA[i + 1]])
            countsA[bigram, default: 0] += 1
        }

        var intersection = 0
        for i in 0..<(charsB.count - 1) {
            let bigram = String([charsB[i], charsB[i + 1]])
            if let c = countsA[bigram], c > 0 {
                countsA[bigram] = c - 1
                intersection += 1
            }
        }
        let total = (charsA.count - 1) + (charsB.count - 1)
        return total > 0 ? (2.0 * Double(intersection) / Double(total)) : 0.0
    }

    private nonisolated static func levenshteinSimilarity(_ a: String, _ b: String) -> Double {
        let s = Array(a)
        let t = Array(b)
        let m = s.count
        let n = t.count
        guard m > 0, n > 0 else { return 0.0 }

        var prev = Array(0...n)
        var curr = Array(repeating: 0, count: n + 1)

        for i in 1...m {
            curr[0] = i
            for j in 1...n {
                let cost = (s[i - 1] == t[j - 1]) ? 0 : 1
                curr[j] = min(
                    prev[j] + 1,
                    curr[j - 1] + 1,
                    prev[j - 1] + cost
                )
            }
            swap(&prev, &curr)
        }
        let dist = prev[n]
        return max(0.0, 1.0 - Double(dist) / Double(max(m, n)))
    }

    private nonisolated static func intersectionOverUnion(_ a: CGRect, _ b: CGRect) -> Double {
        let inter = a.intersection(b)
        guard !inter.isNull else { return 0.0 }
        let interArea = Double(inter.width * inter.height)
        let unionArea = Double(a.width * a.height + b.width * b.height) - interArea
        guard unionArea > 0 else { return 0.0 }
        return interArea / unionArea
    }

    nonisolated static func normalizedTopLeftRect(fromBox2D box: [Int]) -> CGRect? {
        guard box.count == 4 else { return nil }
        let y0 = clampUnit(Double(min(box[0], box[2])) / 1000.0)
        let x0 = clampUnit(Double(min(box[1], box[3])) / 1000.0)
        let y1 = clampUnit(Double(max(box[0], box[2])) / 1000.0)
        let x1 = clampUnit(Double(max(box[1], box[3])) / 1000.0)
        let width = x1 - x0
        let height = y1 - y0
        guard width > 0.002, height > 0.002 else { return nil }
        return CGRect(x: x0, y: y0, width: width, height: height)
    }

    // MARK: - Legacy OCR Grouping & Coordinate Conversion (Fallback)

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

        while groups.count < targetGroups {
            guard let splitCandidate = widestVerticalGapSplit(in: groups) else { break }
            let group = groups[splitCandidate.groupIndex]
            let left = Array(group[..<splitCandidate.splitIndex])
            let right = Array(group[splitCandidate.splitIndex...])
            groups.replaceSubrange(splitCandidate.groupIndex...splitCandidate.groupIndex, with: [left, right])
        }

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
            // Providers that ignore JSON mode often leave trailing commas: repair once and retry.
            let repaired = removingTrailingCommas(cleaned)
            if repaired != cleaned, let repairedData = repaired.data(using: .utf8),
               let value = try? JSONDecoder().decode(T.self, from: repairedData) {
                return value
            }
            throw LLMError.invalidResponse("JSON parse failed: \(error.localizedDescription)")
        }
    }

    /// Removes commas directly before `}` or `]` outside string literals.
    nonisolated static func removingTrailingCommas(_ json: String) -> String {
        var output = ""
        var pendingComma = ""
        var inString = false
        var escaped = false
        for ch in json {
            if inString {
                output.append(ch)
                if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inString = false }
                continue
            }
            if !pendingComma.isEmpty {
                if ch.isWhitespace { pendingComma.append(ch); continue }
                if ch == "}" || ch == "]" {
                    output.append(contentsOf: pendingComma.dropFirst())
                } else {
                    output.append(contentsOf: pendingComma)
                }
                pendingComma = ""
            }
            if ch == "," { pendingComma = ","; continue }
            if ch == "\"" { inString = true }
            output.append(ch)
        }
        output.append(contentsOf: pendingComma)
        return output
    }

    /// True when the text holds a JSON object, after stripping fences / preamble and trailing commas.
    nonisolated static func isRepairableJSON(_ text: String) -> Bool {
        let cleaned = extractJSONObjectString(from: text)
        for candidate in [cleaned, removingTrailingCommas(cleaned)] {
            if let data = candidate.data(using: .utf8), (try? JSONSerialization.jsonObject(with: data)) is [String: Any] {
                return true
            }
        }
        return false
    }

    nonisolated static func extractJSONObjectString(from text: String) -> String {
        var working = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip markdown code block fences even if preceded by conversational preamble.
        if let fenceStart = working.range(of: "```") {
            let afterFence = working[fenceStart.upperBound...]
            if let newlineIdx = afterFence.firstIndex(of: "\n") {
                let bodyStart = afterFence.index(after: newlineIdx)
                if let fenceEnd = working.range(of: "```", range: bodyStart..<working.endIndex) {
                    working = String(working[bodyStart..<fenceEnd.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    working = String(working[bodyStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        // Scan for the first balanced JSON object `{ ... }`, ignoring braces inside string literals.
        if let start = working.firstIndex(of: "{") {
            var depth = 0
            var inString = false
            var escaped = false
            var idx = start
            while idx < working.endIndex {
                let ch = working[idx]
                if escaped {
                    escaped = false
                } else if ch == "\\" && inString {
                    escaped = true
                } else if ch == "\"" {
                    inString.toggle()
                } else if !inString {
                    if ch == "{" {
                        depth += 1
                    } else if ch == "}" {
                        depth -= 1
                        if depth == 0 {
                            return String(working[start...idx])
                        }
                    }
                }
                idx = working.index(after: idx)
            }

            if let end = working.lastIndex(of: "}"), start <= end {
                return String(working[start...end])
            }
        }
        return working
    }

    // MARK: - Image Resizing & Encoding

    /// A crisper copy for the vision model: a mild contrast + sharpness boost so thin fonts, subscripts and
    /// grey option text survive JPEG compression. Returns the original if Core Image is unavailable.
    nonisolated static func enhancedForReading(_ image: CGImage) -> CGImage {
        let input = CIImage(cgImage: image)
        guard let controls = CIFilter(name: "CIColorControls") else { return image }
        controls.setValue(input, forKey: kCIInputImageKey)
        controls.setValue(1.12, forKey: kCIInputContrastKey)
        var output = controls.outputImage ?? input
        if let sharpen = CIFilter(name: "CISharpenLuminance") {
            sharpen.setValue(output, forKey: kCIInputImageKey)
            sharpen.setValue(0.35, forKey: kCIInputSharpnessKey)
            output = sharpen.outputImage ?? output
        }
        let context = CIContext(options: [.useSoftwareRenderer: false])
        return context.createCGImage(output, from: input.extent) ?? image
    }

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
