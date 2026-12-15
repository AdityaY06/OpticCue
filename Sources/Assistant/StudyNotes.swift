import Foundation

/// Turns a session into a Markdown review sheet: each item with its question, final answer or code, score
/// progression ("9/23 → 23/23 in 2 passes"), mistakes fixed along the way, the explanation and note citations.
enum StudyNotesExporter {
    /// "9/23 → 14/23 → 23/23 in 3 passes"; a single score is shown alone.
    nonisolated static func progressionSummary(_ scores: [String]) -> String {
        guard !scores.isEmpty else { return "" }
        guard scores.count > 1 else { return scores[0] }
        return scores.joined(separator: " → ") + " in \(scores.count) passes"
    }

    /// "$0 (free models)" in Free Mode, otherwise "paid API".
    nonisolated static func costLabel(freeModelsOnly: Bool, provider: String) -> String {
        if freeModelsOnly || provider.lowercased().contains("on-device") || provider.lowercased().contains("local") {
            return "$0 (free models)"
        }
        return "paid API"
    }

    nonisolated static func markdown(
        entries: [AppState.SessionLogEntry],
        freeModelsOnly: Bool,
        date: Date = Date()
    ) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        var out: [String] = ["# OpticCue Study Notes", "", "_Session of \(formatter.string(from: date)) · \(entries.count) item\(entries.count == 1 ? "" : "s")_", ""]
        guard !entries.isEmpty else {
            return (out + ["_Nothing recorded in this session yet._", ""]).joined(separator: "\n")
        }

        let perfect = entries.filter { $0.scoreProgression.last.map(isFullScore) ?? false }.count
        let fixed = entries.filter { $0.scoreProgression.count > 1 }.count
        out += ["## Summary", "",
                "- Items: \(entries.count)",
                "- Reached 100%: \(perfect)",
                "- Improved by self-healing: \(fixed)",
                "- Cost: \(costLabel(freeModelsOnly: freeModelsOnly, provider: entries.first?.providerName ?? ""))",
                ""]

        for (index, entry) in entries.enumerated() {
            let number = entry.questionNumber.map { "Q\($0)" } ?? "#\(index + 1)"
            out.append("## \(number) — \(oneLine(entry.questionSnippet))")
            out.append("")
            if !entry.pickedAnswers.isEmpty { out.append("**Answer:** \(oneLine(entry.pickedAnswers))") }
            if !entry.scoreProgression.isEmpty { out.append("**Score:** \(progressionSummary(entry.scoreProgression))") }
            out.append("**Model:** \(entry.providerName) / \(entry.modelName) · \(entry.latencyMs) ms · confidence \(Int((entry.confidence * 100).rounded()))%")
            out.append("")
            if !entry.fixesApplied.isEmpty {
                out.append("**Mistakes fixed:**")
                out += entry.fixesApplied.prefix(12).map { "- \(oneLine($0))" }
                out.append("")
            }
            if !entry.reasoning.isEmpty {
                out.append("**Why:** \(entry.reasoning.trimmingCharacters(in: .whitespacesAndNewlines))")
                out.append("")
            }
            if !entry.solutionExcerpt.isEmpty {
                out.append("```")
                out.append(String(entry.solutionExcerpt.prefix(4000)))
                out.append("```")
                out.append("")
            }
            if !entry.citations.isEmpty {
                out.append("_Notes: \(entry.citations.joined(separator: "; "))_")
                out.append("")
            }
        }
        return out.joined(separator: "\n")
    }

    nonisolated static func isFullScore(_ score: String) -> Bool {
        if score.contains("100%") { return true }
        let parts = score.components(separatedBy: "/").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let a = Int(parts[0].components(separatedBy: " ").last ?? ""),
              let b = Int(parts[1].components(separatedBy: " ").first ?? "") else { return false }
        return a == b && b > 0
    }

    private nonisolated static func oneLine(_ text: String) -> String {
        text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
