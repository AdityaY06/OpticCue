import CoreGraphics
import Foundation

/// Finds safe click targets inside a coding IDE (editor focus point, file tabs, Run / Submit, the Description tab)
/// from QuestionFrame OCR. All rects are top-left normalized; points are returned in frame points (top-left origin).
enum CodeIDECalibrator {
    /// Fraction of the frame treated as the host's top navigation bar (Finish / Exit / X/N live here).
    nonisolated static let topBarFraction: CGFloat = 0.10

    // MARK: Editor focus

    /// Where to click so the caret lands inside the code editor, never on the Testcase pane or the description.
    nonisolated static func editorFocusPoint(for classification: ScreenClassification, frameSize: CGSize) -> CGPoint? {
        guard frameSize.width > 40, frameSize.height > 40 else { return nil }
        let editor = editorRegion(for: classification)
        let anchor: CGRect
        if let firstTab = classification.fileTabs.first {
            anchor = classification.fileTabs.reduce(firstTab.rect) { $0.union($1.rect) }
        } else if let toolbar = classification.toolbarRect {
            anchor = toolbar
        } else {
            return nil
        }
        let raw = CGPoint(
            x: anchor.minX * frameSize.width + 80,
            y: anchor.maxY * frameSize.height + 60
        )
        let inset: CGFloat = 12
        let minX = editor.minX * frameSize.width + inset
        let maxX = editor.maxX * frameSize.width - inset
        let minY = editor.minY * frameSize.height + inset
        let maxY = editor.maxY * frameSize.height - inset
        guard maxX > minX, maxY > minY else { return nil }
        return CGPoint(x: min(max(raw.x, minX), maxX), y: min(max(raw.y, minY), maxY))
    }

    /// The upper-right editor pane: right of the description split, below the toolbar / tab strip and above
    /// the Testcase / CONSOLE pane.
    nonisolated static func editorRegion(for classification: ScreenClassification) -> CGRect {
        let top: CGFloat
        if let tabs = classification.fileTabs.first {
            top = classification.fileTabs.map(\.rect.maxY).max() ?? tabs.rect.maxY
        } else {
            top = classification.toolbarRect?.maxY ?? topBarFraction
        }
        let bottom = classification.lowerPaneTop ?? 0.97
        let minX = classification.splitX
        return CGRect(x: minX, y: top, width: max(0.05, 1 - minX), height: max(0.05, bottom - top))
    }

    /// A click spot inside the editor that is unlikely to sit on a symbol: just right of the line-number
    /// gutter, near the bottom of the editor, moved to blank space if an OCR line covers it. Clicking a symbol
    /// (especially with a stray modifier) is what opens Monaco's References / Go to Definition peek.
    nonisolated static func neutralEditorPoint(for classification: ScreenClassification, lines: [ScreenLine], frameSize: CGSize) -> CGPoint? {
        guard frameSize.width > 40, frameSize.height > 40 else { return nil }
        let editor = editorRegion(for: classification)
        let x = min(editor.minX + 56 / frameSize.width, editor.maxX - 0.02)
        let editorLines = lines.filter { editor.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }
        func covered(_ y: CGFloat) -> Bool {
            editorLines.contains { $0.rect.insetBy(dx: -0.004, dy: -0.006).contains(CGPoint(x: x, y: y)) }
        }
        let bottom = editor.maxY - 18 / frameSize.height
        var y = bottom
        let step = 14 / frameSize.height
        while y > editor.minY + 0.02, covered(y) { y -= step }
        if covered(y) { y = bottom }
        return CGPoint(x: x * frameSize.width, y: y * frameSize.height)
    }

    /// True when a Monaco / VS Code-style peek or references widget is open inside the editor.
    nonisolated static func peekWidgetVisible(in lines: [ScreenLine], classification: ScreenClassification) -> Bool {
        let editor = editorRegion(for: classification).insetBy(dx: -0.01, dy: -0.01)
        let pattern = #"(?i)\breferences?\s*[-–—:]\s*references?\b|\bpeek\b|\bdefinitions?\s*[-–—]\s*|\b\d+\s+references?\b|go to definition"#
        return lines.contains { line in
            editor.contains(CGPoint(x: line.rect.midX, y: line.rect.midY))
                && line.text.range(of: pattern, options: .regularExpression) != nil
        }
    }

    nonisolated static func center(of rect: CGRect, frameSize: CGSize) -> CGPoint {
        CGPoint(x: rect.midX * frameSize.width, y: rect.midY * frameSize.height)
    }

    // MARK: Reading the screen

    /// Description-pane text (left of the split), top to bottom, minus pane tab labels.
    nonisolated static func descriptionText(from lines: [ScreenLine], splitX: CGFloat) -> String {
        lines
            .filter { $0.rect.maxX <= splitX + 0.03 && $0.rect.minY > topBarFraction * 0.5 }
            .filter { !ScreenTaskClassifier.nonCodeTabs.contains($0.key) }
            .sorted(by: readingOrder)
            .map(\.text)
            .joined(separator: "\n")
    }

    /// Code visible in the editor, with gutter line numbers removed (OCR fallback when copying fails).
    nonisolated static func visibleEditorCode(from lines: [ScreenLine], classification: ScreenClassification) -> String {
        let region = editorRegion(for: classification).insetBy(dx: -0.005, dy: -0.005)
        return lines
            .filter { region.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }
            .sorted(by: readingOrder)
            .map { $0.text.replacingOccurrences(of: #"^\s*\d{1,4}\s+"#, with: "", options: .regularExpression) }
            .joined(separator: "\n")
    }

    /// Visible `Testcase` pane text (Input / Expected pairs), capped for the prompt.
    nonisolated static func visibleTestcases(from lines: [ScreenLine], classification: ScreenClassification) -> String? {
        guard let top = classification.lowerPaneTop else { return nil }
        let text = lines
            .filter { $0.rect.minY >= top - 0.005 && $0.rect.minX >= classification.splitX - 0.02 }
            .sorted(by: readingOrder)
            .map(\.text)
            .joined(separator: "\n")
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(1500))
    }

    /// The `Description` tab to click when the left pane shows Results / Submits / Solutions instead.
    nonisolated static func descriptionTabToRestore(in lines: [ScreenLine], splitX: CGFloat) -> ScreenLine? {
        guard let descriptionTab = lines.first(where: { $0.key == "description" && $0.rect.maxX <= splitX + 0.05 }) else {
            return nil
        }
        let siblingTabs: Set<String> = ["results", "result", "submits", "submissions", "solutions", "editorial"]
        let hasSiblings = lines.contains {
            siblingTabs.contains($0.key) && abs($0.rect.midY - descriptionTab.rect.midY) < 0.03
        }
        guard hasSiblings else { return nil }
        let pane = lines.filter { $0.rect.maxX <= splitX + 0.03 && $0.rect.minY > descriptionTab.rect.maxY }
        let paneText = pane.map(\.text).joined(separator: "\n").lowercased()
        let descriptionMarkers = ["example", "constraint", "input", "output", "requirement", "return", "given", "write a", "implement", "create"]
        let resultMarkers = ["score", "passed", "accepted", "wrong answer", "runtime", "submitted", "submission", "solution", "memory", "status"]
        let descriptionHits = descriptionMarkers.filter { paneText.contains($0) }.count
        let resultHits = resultMarkers.filter { paneText.contains($0) }.count
        return resultHits > descriptionHits ? descriptionTab : nil
    }

    /// The pane tab that shows evaluation output: `Results` in the left column, or `Test Result` under the
    /// editor in DSA layouts. Never a top-bar item.
    nonisolated static func resultsTab(in lines: [ScreenLine], splitX: CGFloat) -> ScreenLine? {
        let keys: Set<String> = ["results", "result", "test result", "test results", "test cases result"]
        let candidates = lines.filter { keys.contains($0.key) && $0.rect.minY > topBarFraction * 0.5 && $0.text.count <= 24 }
        // Prefer the left-pane tab next to Description; otherwise the lower Test Result tab.
        if let description = lines.first(where: { $0.key == "description" && $0.rect.maxX <= splitX + 0.05 }),
           let sibling = candidates.first(where: { abs($0.rect.midY - description.rect.midY) < 0.03 }) {
            return sibling
        }
        return candidates.min { $0.rect.minY < $1.rect.minY }
    }

    /// True when the visible text already is an evaluation (score, pass / fail, check rows).
    nonisolated static func showsEvaluation(_ text: String) -> Bool {
        let evaluation = ResultEvaluator.evaluate(text)
        if evaluation.isPerfect || evaluation.percent != nil || evaluation.report.failureKind != nil { return true }
        let lower = text.lowercased()
        if lower.range(of: #"\b(not passed|passed|accepted|wrong answer|score)\b"#, options: .regularExpression) != nil { return true }
        return lower.range(of: #"(?:^|\s)[01]\s*/\s*1(?:\s|$)"#, options: .regularExpression) != nil
    }

    enum PostSubmitStep: Equatable, Sendable {
        /// The result is on screen: read and score it.
        case readResults
        /// The left pane still shows Description / Submits: open the Results tab first.
        case openResultsTab
        /// No result and no Results tab yet: keep polling.
        case keepWaiting
    }

    /// What to do 1.5 s after clicking Submit.
    nonisolated static func postSubmitStep(visibleText: String, resultsTabVisible: Bool) -> PostSubmitStep {
        if showsEvaluation(visibleText) { return .readResults }
        return resultsTabVisible ? .openResultsTab : .keepWaiting
    }

    /// Per-question action button (`Run` / `Submit`) inside the coding area, below the top navigation bar.
    nonisolated static func actionButton(_ kind: ActionButton, in lines: [ScreenLine], classification: ScreenClassification) -> ScreenLine? {
        lines
            .filter { kind.matches($0.key) }
            .filter { $0.rect.minY > topBarFraction && $0.rect.midX >= classification.splitX - 0.05 }
            .max { $0.rect.minY < $1.rect.minY } // the lowest instance is the per-question one
    }

    enum ActionButton: Sendable {
        case run
        case submit

        func matches(_ key: String) -> Bool {
            switch self {
            case .run: return key == "run" || key == "run code" || key == "run tests"
            case .submit:
                return ["submit", "submit code", "submit solution", "check", "check answer", "check code", "verify", "verify answer"].contains(key)
            }
        }
    }

    nonisolated static func readingOrder(_ lhs: ScreenLine, _ rhs: ScreenLine) -> Bool {
        if abs(lhs.rect.minY - rhs.rect.minY) > 0.008 { return lhs.rect.minY < rhs.rect.minY }
        return lhs.rect.minX < rhs.rect.minX
    }
}

// MARK: - Two-Tier Button Safety Guard

enum ButtonSafetyGuard {
    /// Never clicked, whatever the settings.
    nonisolated static let hardBlocked: [String] = [
        "finish session", "end session", "end exam", "end test", "finish", "exit", "reset",
        "sign out", "log out", "clear", "leave", "quit"
    ]
    /// Blocked when they sit in the top navigation bar (session controls, not per-exercise actions).
    nonisolated static let topBarBlocked: [String] = ["end", "back", "finish", "exit", "reset", "sign out", "clear", "submit test", "submit all"]
    /// Repeatable per-question actions, allowed only with Auto-Run & Self-Heal on.
    nonisolated static let repeatable: Set<String> = [
        "run", "run code", "run tests", "submit", "submit code", "submit solution",
        "check", "check answer", "check code", "verify", "verify answer"
    ]

    enum Decision: Equatable, Sendable {
        case allowed
        case blocked(String)
    }

    /// - Parameters:
    ///   - buttonText: OCR text of the button under the click point.
    ///   - buttonTopY: top of the button, normalized to the QuestionFrame (0 = top).
    ///   - allowRepeatable: the "Auto-Run & Self-Heal" setting.
    nonisolated static func decision(forButtonText buttonText: String, buttonTopY: CGFloat, allowRepeatable: Bool) -> Decision {
        let key = ScreenTaskClassifier.normalize(buttonText)
        guard !key.isEmpty else { return .allowed }
        for keyword in hardBlocked where containsWord(keyword, in: key) {
            return .blocked(keyword)
        }
        // Session-level buttons in the top navigation bar are never clicked.
        if buttonTopY <= CodeIDECalibrator.topBarFraction {
            for keyword in topBarBlocked where containsWord(keyword, in: key) {
                return .blocked("\(keyword) (top bar)")
            }
        }
        if repeatable.contains(key) {
            guard allowRepeatable else { return .blocked(key) }
            // Same words in the top bar are session-level buttons, not the per-question ones.
            guard buttonTopY > CodeIDECalibrator.topBarFraction else { return .blocked("\(key) (top bar)") }
            return .allowed
        }
        if containsWord("submit", in: key) {
            return .blocked("submit") // e.g. "Submit test", "Submit all"
        }
        return .allowed
    }

    nonisolated static func containsWord(_ word: String, in text: String) -> Bool {
        let pattern = #"(?:^|\b)"# + NSRegularExpression.escapedPattern(for: word) + #"(?:\b|$)"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }
}

// MARK: - Results / Test Result Parser

struct TestReport: Sendable, Equatable {
    enum Status: String, Sendable {
        case passed
        case failed
        case pending
        case unknown
    }

    var status: Status
    var score: Int?
    var maxScore: Int?
    var passedCount: Int?
    var totalCount: Int?
    var failureKind: String?
    var failures: [String]

    var fraction: Double? {
        if let score, let maxScore, maxScore > 0 { return Double(score) / Double(maxScore) }
        if let passedCount, let totalCount, totalCount > 0 { return Double(passedCount) / Double(totalCount) }
        return status == .passed ? 1 : nil
    }

    var summary: String {
        if let score, let maxScore { return "\(score)/\(maxScore)" }
        if let passedCount, let totalCount { return "\(passedCount)/\(totalCount) tests" }
        return failureKind ?? status.rawValue
    }

    /// Failing checks, ready for a repair prompt.
    var failureReport: String {
        var parts: [String] = []
        if let failureKind { parts.append("Verdict: \(failureKind)") }
        if score != nil || passedCount != nil { parts.append("Result: \(summary)") }
        parts.append(contentsOf: failures)
        return parts.joined(separator: "\n")
    }
}

enum TestResultParser {
    nonisolated static func parse(_ text: String) -> TestReport {
        let lower = text.lowercased()
        var report = TestReport(status: .unknown, failures: [])

        if lower.contains("running") || lower.contains("pending") || lower.contains("judging") || lower.contains("evaluating") {
            report.status = .pending
        }

        if let match = firstMatch(#"(?:score|best|total)\s*:?\s*(\d{1,3})\s*/\s*(\d{1,3})"#, in: lower) ?? firstMatch(#"(\d{1,3})\s*/\s*(100)\b"#, in: lower) {
            report.score = match.0
            report.maxScore = match.1
        } else if let percent = firstPercent(in: lower) {
            report.score = percent
            report.maxScore = 100
        }
        if let match = firstMatch(#"(\d{1,4})\s*/\s*(\d{1,4})\s*(?:test\s*cases?|tests?|checks?)\s*passed"#, in: lower)
            ?? firstMatch(#"passed\s*:?\s*(\d{1,4})\s*(?:/|of)\s*(\d{1,4})"#, in: lower) {
            report.passedCount = match.0
            report.totalCount = match.1
        }

        let verdicts: [(String, String)] = [
            ("wrong answer", "Wrong Answer"), ("runtime error", "Runtime Error"), ("time limit exceeded", "Time Limit Exceeded"),
            ("tle", "Time Limit Exceeded"), ("compile error", "Compile Error"), ("compilation error", "Compile Error"),
            ("syntaxerror", "Syntax Error"), ("memory limit exceeded", "Memory Limit Exceeded"), ("not passed", "Not passed"),
            ("failed", "Failed")
        ]
        // "0 failed" / "0 errors" summaries are good news, not verdicts.
        let verdictText = ScreenTaskClassifier.normalize(lower)
            .replacingOccurrences(of: #"\b0\s+(failed|failures?|errors?)\b"#, with: " ", options: .regularExpression)
        for (needle, name) in verdicts where verdictText.range(of: #"(?:^|\b)"# + NSRegularExpression.escapedPattern(for: needle) + #"(?:\b|$)"#, options: .regularExpression) != nil {
            report.failureKind = name
            break
        }

        let allPassedByScore = report.fraction.map { $0 >= 0.999 } ?? false
        let saysPassed = lower.range(of: #"(?:^|\b)(accepted|all (?:test ?cases|tests|checks) passed|passed)(?:\b|$)"#, options: .regularExpression) != nil
            && !lower.contains("not passed")

        if report.failureKind != nil || (report.fraction.map { $0 < 0.999 } ?? false) {
            report.status = .failed
        } else if allPassedByScore || saysPassed {
            report.status = .passed
        }

        if report.status == .failed {
            report.failures = failureLines(in: text)
        }
        return report
    }

    /// Lines that describe what broke: missing selectors, expected vs actual, tracebacks, assertions.
    nonisolated static func failureLines(in text: String) -> [String] {
        let markers = ["not found", "expected", "actual", "your output", "output", "error", "traceback", "assert",
                       "exception", "line ", "failed", "✗", "×", "mismatch", "should", "missing", "undefined", "cannot"]
        var kept: [String] = []
        var seen = Set<String>()
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.count >= 3 else { continue }
            let lower = line.lowercased()
            guard markers.contains(where: { lower.contains($0) }) else { continue }
            if seen.insert(lower).inserted {
                kept.append(String(line.prefix(240)))
            }
            if kept.count >= 25 { break }
        }
        return kept
    }

    private nonisolated static func firstMatch(_ pattern: String, in text: String) -> (Int, Int)? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r1 = Range(match.range(at: 1), in: text), let r2 = Range(match.range(at: 2), in: text),
              let a = Int(text[r1]), let b = Int(text[r2]), b > 0, a <= b else { return nil }
        return (a, b)
    }

    private nonisolated static func firstPercent(in text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: #"(?:score|passed|result)[^\n%]{0,20}?(\d{1,3})\s*%"#),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text), let value = Int(text[range]), value <= 100 else { return nil }
        return value
    }
}
