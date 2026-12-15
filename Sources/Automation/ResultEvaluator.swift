import Foundation

/// Decides whether an exercise is really done: only a 100% score (or an explicit pass with zero failed
/// checks) lets AutoPilot move on. Everything else is repaired, or paused with the remaining failures.
enum ResultEvaluator {
    struct Evaluation: Sendable, Equatable {
        var report: TestReport
        /// 0…100 when a score was read.
        var percent: Int?
        var isPerfect: Bool
        var passedChecks: [String]
    }

    enum GateDecision: Sendable, Equatable {
        /// 100%: go to the next exercise.
        case advance
        /// Not 100% yet: run repair attempt `attempt`.
        case repair(attempt: Int)
        /// Stop on this exercise and show the reason (and remaining failures) to the user.
        case pause(reason: String)
        /// No score yet: wait / read again.
        case waitForResult
    }

    nonisolated static func evaluate(_ text: String) -> Evaluation {
        var report = TestResultParser.parse(text)
        let lower = text.lowercased()

        // "Score: 13 / 18 (72%)": the explicit percentage wins over anything else on screen.
        var percent: Int?
        if let explicit = firstInt(#"score\s*:?\s*\d{1,4}\s*/\s*\d{1,4}\s*\(\s*(\d{1,3})\s*%\s*\)"#, in: lower) {
            percent = explicit
        } else if let fraction = report.fraction {
            percent = Int((fraction * 100).rounded())
        } else if let plain = firstInt(#"(?:^|\s)(\d{1,3})\s*%"#, in: lower) {
            percent = plain
        }
        if let percent, percent < 100, report.status != .failed {
            report.status = .failed
            if report.failures.isEmpty { report.failures = TestResultParser.failureLines(in: text) }
        }

        let failedCount = firstInt(#"(\d{1,4})\s*(?:test\s*cases?|tests?|checks?)?\s*failed"#, in: lower)
        let zeroFailed = failedCount == nil || failedCount == 0
        let explicitPass = lower.range(of: #"(?:^|\b)(accepted|all (?:test ?cases|tests|checks) passed|passed)(?:\b|$)"#, options: .regularExpression) != nil
            && !lower.contains("not passed")
        let perfectScore = percent.map { $0 >= 100 } ?? false

        // Any "0/1" (or "0 / 3") check row is a failing check, whatever the headline says.
        let zeroScoreCheck = lower.range(of: #"(?:^|[\s(\[])0\s*/\s*[1-9]\d?(?:$|[\s)\]])"#, options: .regularExpression) != nil
        if zeroScoreCheck, report.status != .failed {
            report.status = .failed
            if report.failures.isEmpty { report.failures = TestResultParser.failureLines(in: text) }
        }

        let isPerfect = report.failureKind == nil
            && !zeroScoreCheck
            && zeroFailed
            && (perfectScore || (percent == nil && explicitPass && report.status == .passed))
        if isPerfect { report.status = .passed }

        return Evaluation(report: report, percent: percent, isPerfect: isPerfect, passedChecks: passedCheckLines(in: text))
    }

    /// Compact score for logs and the HUD: "13/18", "12/12", "72%", or the verdict.
    nonisolated static func scoreLabel(_ evaluation: Evaluation) -> String {
        let report = evaluation.report
        if let score = report.score, let maxScore = report.maxScore { return "\(score)/\(maxScore)" }
        if let passed = report.passedCount, let total = report.totalCount { return "\(passed)/\(total)" }
        if let percent = evaluation.percent { return "\(percent)%" }
        return report.failureKind ?? (evaluation.isPerfect ? "Passed" : "Not passed")
    }

    /// Lines naming checks that already pass (✓, "passed", "correct"), so a repair keeps them.
    nonisolated static func passedCheckLines(in text: String) -> [String] {
        var seen = Set<String>()
        return text.components(separatedBy: .newlines).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            let lower = line.lowercased()
            guard line.count >= 4, line.count <= 240 else { return nil }
            let passes = line.contains("✓") || line.contains("✔")
                || lower.range(of: #"\b(passed|correct|ok)\b"#, options: .regularExpression) != nil
            guard passes, !lower.contains("not passed"), !lower.contains("failed"), !lower.contains("incorrect") else { return nil }
            return seen.insert(lower).inserted ? line : nil
        }
    }

    /// Merges the failing checks read from every scrolled viewport of the Results pane, without duplicates.
    nonisolated static func aggregateFailures(pages: [String]) -> [String] {
        var seen = Set<String>()
        var all: [String] = []
        for page in pages {
            for line in TestResultParser.failureLines(in: page) {
                let key = ScrollStitchCapture.normalizeLine(line)
                guard !key.isEmpty, seen.insert(key).inserted else { continue }
                all.append(line)
            }
        }
        return all
    }

    /// Error lines from a Console / Output pane (uncaught exceptions, tracebacks), to add to a repair.
    nonisolated static func consoleErrors(in text: String) -> [String] {
        let pattern = #"(?i)\b(uncaught|exception|traceback|syntaxerror|referenceerror|typeerror|rangeerror|nameerror|indentationerror|segmentation fault|error:|failed to load|is not defined|cannot read propert)"#
        var seen = Set<String>()
        return text.components(separatedBy: .newlines).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.count >= 6, line.count <= 300, line.range(of: pattern, options: .regularExpression) != nil else { return nil }
            return seen.insert(line.lowercased()).inserted ? "Console: " + line : nil
        }
    }

    /// A stable identity for a set of failures, to notice the same failures coming back after a repair.
    nonisolated static func failureSignature(_ failures: [String]) -> String {
        failures.map(ScrollStitchCapture.normalizeLine).filter { !$0.isEmpty }.sorted().joined(separator: "|")
    }

    /// The 100% gate.
    /// - Parameters:
    ///   - repairsDone: repair attempts already made for this exercise.
    ///   - maxRepairs: the user's limit (Settings › Smart AutoPilot).
    ///   - previousSignatures: failure signatures seen after earlier submissions of this exercise.
    nonisolated static func gate(
        _ evaluation: Evaluation,
        failures: [String],
        repairsDone: Int,
        maxRepairs: Int,
        previousSignatures: [String]
    ) -> GateDecision {
        if evaluation.isPerfect { return .advance }
        guard evaluation.report.status == .failed || evaluation.percent != nil else { return .waitForResult }
        let signature = failureSignature(failures)
        let score = evaluation.percent.map { "\($0)%" } ?? evaluation.report.summary
        if !signature.isEmpty, previousSignatures.filter({ $0 == signature }).count >= 1 {
            return .pause(reason: "Same failing checks came back after a fix (\(score))")
        }
        if repairsDone >= maxRepairs {
            return .pause(reason: "Still \(score) after \(repairsDone) fix\(repairsDone == 1 ? "" : "es")")
        }
        return .repair(attempt: repairsDone + 1)
    }

    private nonisolated static func firstInt(_ pattern: String, in text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return Int(text[range])
    }
}
