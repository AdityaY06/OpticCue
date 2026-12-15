import CoreGraphics
import CryptoKit
import Foundation

// MARK: - Question fingerprint

/// What identifies one multiple-choice question on screen: its "Question X of N" number (when shown) and the
/// text of the question stem (the lines above the first option row), without timers or option text.
struct QuestionFingerprint: Sendable, Equatable {
    let headerNumber: Int?
    let normalizedStem: String
    let stemHash: String

    nonisolated static let empty = QuestionFingerprint(headerNumber: nil, normalizedStem: "", stemHash: "")

    nonisolated init(headerNumber: Int?, normalizedStem: String, stemHash: String) {
        self.headerNumber = headerNumber
        self.normalizedStem = normalizedStem
        self.stemHash = stemHash
    }

    nonisolated init(lines: [ScreenLine]) {
        let fullText = lines.map(\.text).joined(separator: " ")
        let stemLines = OptionRowGrounding.stemLines(in: lines)
        let stemText = AutomationEngine.stripTimers(from: stemLines.map(\.text).joined(separator: " "))
        let normalized = ScreenTaskClassifier.normalize(stemText)
        self.init(
            headerNumber: AutomationEngine.questionHeaderNumber(in: fullText),
            normalizedStem: normalized,
            stemHash: normalized.isEmpty ? "" : Self.hash(normalized)
        )
    }

    nonisolated static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// Token Jaccard between two stems (1 = same question).
    nonisolated func stemSimilarity(to other: QuestionFingerprint) -> Double {
        if !stemHash.isEmpty && stemHash == other.stemHash { return 1 }
        return AutomationEngine.ocrJaccardSimilarity(between: normalizedStem, and: other.normalizedStem)
    }
}

// MARK: - Atomic page-transition lock

/// Tracks exactly one "advance from question N" at a time, so a slow page can never be advanced twice.
///
/// A page counts as turned as soon as the visible question number goes up, or the stem text changes
/// (Jaccard below `stemChangeThreshold`). A visual change alone (selected option, hover) never counts.
struct PageTransitionLock: Sendable, Equatable {
    enum Verdict: Sendable, Equatable {
        /// Same question still on screen.
        case unchanged
        /// Moved to the next question (`verifiedNumber` is the visible number, when shown).
        case advanced(verifiedNumber: Int?)
        /// The visible number jumped by more than one — a question was skipped.
        case skippedAhead(from: Int, to: Int)
        /// The visible number went down (a back button or a different section).
        case wentBack(to: Int)
    }

    nonisolated static let stemChangeThreshold = 0.72
    nonisolated static let pollInterval: Duration = .milliseconds(150)
    nonisolated static let timeout: Duration = .milliseconds(2500)

    let advancingFromIndex: Int
    let before: QuestionFingerprint

    nonisolated init(advancingFromIndex: Int, before: QuestionFingerprint) {
        self.advancingFromIndex = advancingFromIndex
        self.before = before
    }

    nonisolated func evaluate(_ after: QuestionFingerprint) -> Verdict {
        if let pre = before.headerNumber, let post = after.headerNumber {
            if post == pre + 1 { return .advanced(verifiedNumber: post) }
            if post > pre + 1 { return .skippedAhead(from: pre, to: post) }
            if post < pre { return .wentBack(to: post) }
            // Same number: the stem decides (some sites reuse the header while loading).
            return after.normalizedStem.isEmpty || before.stemSimilarity(to: after) >= Self.stemChangeThreshold
                ? .unchanged
                : .advanced(verifiedNumber: post)
        }
        guard !after.normalizedStem.isEmpty, !before.normalizedStem.isEmpty else {
            // No readable stem yet (loading): only a fresh header number can prove a turn.
            if before.headerNumber == nil, let post = after.headerNumber, post == advancingFromIndex + 1 {
                return .advanced(verifiedNumber: post)
            }
            return .unchanged
        }
        if before.stemSimilarity(to: after) < Self.stemChangeThreshold {
            return .advanced(verifiedNumber: after.headerNumber)
        }
        return .unchanged
    }

    /// The question number the next advance should target: one past the number actually on screen.
    nonisolated static func nextTargetIndex(visibleNumber: Int?, trackedIndex: Int) -> Int {
        (visibleNumber ?? trackedIndex) + 1
    }
}

// MARK: - Option-row grounding

/// Finds the option rows below the question stem and matches the model's chosen labels / texts to them.
enum OptionRowGrounding {
    struct OptionRow: Sendable, Equatable {
        let label: String?
        let text: String
        /// Top-left normalized rect inside the QuestionFrame (all lines of the row merged).
        let rect: CGRect
    }

    struct Match: Sendable, Equatable {
        let row: OptionRow
        let score: Double
    }

    nonisolated static let minimumMatchScore = 0.55

    /// "A.", "(b)", "C)", "D:" — returns the upper-cased letter.
    nonisolated static func optionLabel(of text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let pattern = #"^\(?([A-Fa-f])[\).:\]]\s*"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let range = Range(match.range(at: 1), in: trimmed)
        else {
            // A lone badge letter ("A") on its own line.
            if trimmed.count == 1, let c = trimmed.uppercased().first, "ABCDEF".contains(c) { return String(c) }
            return nil
        }
        return trimmed[range].uppercased()
    }

    nonisolated static func stripLabel(_ text: String) -> String {
        text.replacingOccurrences(of: #"^\s*\(?[A-Fa-f][\).:\]]\s*"#, with: "", options: .regularExpression)
    }

    private nonisolated static func isChrome(_ text: String) -> Bool {
        let key = ScreenTaskClassifier.normalize(text)
        if key.isEmpty { return true }
        if AutomationEngine.questionHeaderNumber(in: text) != nil { return true }
        let chrome = ["next", "previous", "prev", "back", "submit", "save", "save & next", "save and next",
                      "mark for review", "clear response", "clear", "skip", "finish", "review"]
        return chrome.contains(key)
    }

    /// Index of the first option row in reading order, or nil when no labelled option is visible.
    nonisolated static func firstOptionIndex(in lines: [ScreenLine]) -> Int? {
        let ordered = readingOrder(lines)
        return ordered.firstIndex { optionLabel(of: $0.text) != nil || ScreenTaskClassifier.isOptionLabelLine($0.text) }
    }

    nonisolated static func readingOrder(_ lines: [ScreenLine]) -> [ScreenLine] {
        lines.sorted { abs($0.rect.minY - $1.rect.minY) > 0.012 ? $0.rect.minY < $1.rect.minY : $0.rect.minX < $1.rect.minX }
    }

    /// Lines of the question stem: everything above the first option row (minus headers, buttons, timers).
    nonisolated static func stemLines(in lines: [ScreenLine]) -> [ScreenLine] {
        let ordered = readingOrder(lines)
        let end = firstOptionIndex(in: lines) ?? ordered.count
        return ordered.prefix(end).filter { !isChrome($0.text) }
    }

    /// Normalized y where the options begin (rows are only matched below it).
    nonisolated static func stemBoundary(in lines: [ScreenLine]) -> CGFloat? {
        let ordered = readingOrder(lines)
        guard let index = firstOptionIndex(in: lines) else { return nil }
        return ordered[index].rect.minY - 0.004
    }

    /// Groups the lines below the stem into option rows. A row starts at a label line; unlabelled lines that
    /// follow (wrapped option text) are merged into it.
    nonisolated static func optionRows(in lines: [ScreenLine]) -> [OptionRow] {
        guard let boundary = stemBoundary(in: lines) else { return [] }
        let below = readingOrder(lines).filter { $0.rect.minY >= boundary && !isChrome($0.text) }
        var rows: [OptionRow] = []
        var current: (label: String?, text: String, rect: CGRect)?
        for line in below {
            if let label = optionLabel(of: line.text) {
                if let open = current { rows.append(OptionRow(label: open.label, text: open.text, rect: open.rect)) }
                current = (label, stripLabel(line.text), line.rect)
            } else if var open = current {
                // Same-row badge layouts put the text right of the letter; wrapped text sits just below.
                let gap = line.rect.minY - open.rect.maxY
                if gap < 0.035 {
                    open.text = open.text.isEmpty ? line.text : open.text + " " + line.text
                    open.rect = open.rect.union(line.rect)
                    current = open
                } else {
                    rows.append(OptionRow(label: open.label, text: open.text, rect: open.rect))
                    current = nil
                }
            }
        }
        if let open = current { rows.append(OptionRow(label: open.label, text: open.text, rect: open.rect)) }
        return rows
    }

    nonisolated static func tokens(_ text: String) -> Set<String> {
        Set(ScreenTaskClassifier.normalize(text)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty })
    }

    nonisolated static func levenshtein(_ a: String, _ b: String) -> Int {
        let x = Array(a), y = Array(b)
        if x.isEmpty { return y.count }
        if y.isEmpty { return x.count }
        var previous = Array(0...y.count)
        var current = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            current[0] = i
            for j in 1...y.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            swap(&previous, &current)
        }
        return previous[y.count]
    }

    /// 0…1 text similarity: the better of token overlap and normalized edit similarity.
    nonisolated static func textSimilarity(_ a: String, _ b: String) -> Double {
        let na = ScreenTaskClassifier.normalize(stripLabel(a)), nb = ScreenTaskClassifier.normalize(stripLabel(b))
        guard !na.isEmpty, !nb.isEmpty else { return 0 }
        if na == nb { return 1 }
        let ta = tokens(na), tb = tokens(nb)
        let overlap = ta.isEmpty || tb.isEmpty ? 0 : Double(ta.intersection(tb).count) / Double(max(ta.count, tb.count))
        let longest = max(na.count, nb.count)
        let edit = longest > 400 ? 0 : 1 - Double(levenshtein(na, nb)) / Double(longest)
        return max(overlap, edit)
    }

    /// Picks one row per selected answer. A label and text that agree win; when they disagree the text wins
    /// (OCR letters are cheap to misread, option text is not). Never returns anything above the stem.
    nonisolated static func match(labels: [String], texts: [String], rows: [OptionRow]) -> [Match] {
        guard !rows.isEmpty else { return [] }
        let count = max(labels.count, texts.count)
        var matches: [Match] = []
        var used = Set<Int>()
        for i in 0..<count {
            let label = i < labels.count ? labels[i].trimmingCharacters(in: CharacterSet.alphanumerics.inverted).uppercased() : ""
            let text = i < texts.count ? texts[i] : ""
            var best: (index: Int, score: Double)?
            for (index, row) in rows.enumerated() where !used.contains(index) {
                let textScore = text.isEmpty ? 0 : textSimilarity(text, row.text)
                let labelScore = (!label.isEmpty && row.label == label) ? 1.0 : 0
                let score: Double
                if text.isEmpty {
                    score = labelScore
                } else if labelScore > 0 {
                    score = max(textScore, 0.6) * 0.6 + 0.4
                } else {
                    score = textScore * 0.9
                }
                if score > (best?.score ?? 0) { best = (index, score) }
            }
            if let best, best.score >= minimumMatchScore {
                used.insert(best.index)
                matches.append(Match(row: rows[best.index], score: best.score))
            }
        }
        return matches
    }

    /// A point well inside the row: left part of the text (where radio buttons / cards react), away from the
    /// frame edges and scrollbars.
    nonisolated static func safeClickPoint(for row: OptionRow) -> CGPoint {
        let x = min(max(row.rect.minX + min(row.rect.width * 0.35, 0.18), 0.06), 0.85)
        let y = min(max(row.rect.midY, 0.02), 0.98)
        return CGPoint(x: x, y: y)
    }

    /// Highlight rect for the matched row: full row width, slightly padded.
    nonisolated static func highlightRect(for row: OptionRow) -> CGRect {
        let padded = row.rect.insetBy(dx: -0.01, dy: -0.006)
        return CGRect(x: max(0, padded.minX), y: max(0, padded.minY),
                      width: min(1, padded.maxX) - max(0, padded.minX),
                      height: min(1, padded.maxY) - max(0, padded.minY))
    }
}

// MARK: - Selection verification

enum OptionSelectionCheck {
    /// dHash bits that must differ in the option's own region before a click counts as registered.
    nonisolated static let minimumRegionChange = 3
    nonisolated static let verifyDelay: Duration = .milliseconds(250)

    nonisolated static func regionChanged(beforeHash: UInt64, afterHash: UInt64) -> Bool {
        AutomationEngine.hammingDistance(beforeHash, afterHash) >= minimumRegionChange
    }

    /// dHash of one normalized (top-left) region of an image.
    nonisolated static func regionHash(of image: CGImage, normalizedRect: CGRect) -> UInt64? {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let rect = CGRect(x: normalizedRect.minX * width, y: normalizedRect.minY * height,
                          width: normalizedRect.width * width, height: normalizedRect.height * height).integral
        guard rect.width >= 9, rect.height >= 8, let crop = image.cropping(to: rect) else { return nil }
        return AutomationEngine.computeDHash(of: crop)
    }
}
