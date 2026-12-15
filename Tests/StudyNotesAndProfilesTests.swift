import CoreGraphics
import XCTest
@testable import OpticCue

/// v2.5.0: Markdown study notes, score progression, workspace profiles, Copilot patches.
final class StudyNotesAndProfilesTests: XCTestCase {
    private func entry(_ number: Int, scores: [String], fixes: [String] = []) -> AppState.SessionLogEntry {
        AppState.SessionLogEntry(
            questionNumber: number, questionSnippet: "Web IDE · Pricing card", pickedAnswers: "styles.css · Passed",
            reasoning: "Center the card with flexbox.", confidence: 0.9, providerName: "Gemini", modelName: "gemini-3.5-flash-lite",
            latencyMs: 1800, citations: ["CSS.pdf p3"], scoreProgression: scores, fixesApplied: fixes,
            solutionExcerpt: "// styles.css\n.card { display: flex; }"
        )
    }

    func testProgressionSummary() {
        XCTAssertEqual(StudyNotesExporter.progressionSummary(["9/23", "23/23"]), "9/23 → 23/23 in 2 passes")
        XCTAssertEqual(StudyNotesExporter.progressionSummary(["12/12"]), "12/12")
        XCTAssertEqual(StudyNotesExporter.progressionSummary([]), "")
        XCTAssertTrue(StudyNotesExporter.isFullScore("23/23"))
        XCTAssertTrue(StudyNotesExporter.isFullScore("100%"))
        XCTAssertFalse(StudyNotesExporter.isFullScore("9/23"))
    }

    func testStudyNotesMarkdown() {
        let markdown = StudyNotesExporter.markdown(
            entries: [entry(1, scores: ["9/23", "23/23"], fixes: ["✗ .card should use display: flex"]), entry(2, scores: ["5/5"])],
            freeModelsOnly: true
        )
        for needle in ["# OpticCue Study Notes", "Reached 100%: 2", "Improved by self-healing: 1", "$0 (free models)",
                       "## Q1 — Web IDE · Pricing card", "9/23 → 23/23 in 2 passes", "**Mistakes fixed:**",
                       ".card should use display: flex", "```", "_Notes: CSS.pdf p3_"] {
            XCTAssertTrue(markdown.contains(needle), "missing \(needle)")
        }
        XCTAssertTrue(StudyNotesExporter.markdown(entries: [], freeModelsOnly: false).contains("Nothing recorded"))
    }

    func testProfilesRoundTripAndReplaceByName() {
        let first = WorkspaceProfile(name: "Web Dev Split IDE", questionFrame: CGRect(x: -1200, y: 80, width: 1100, height: 700),
                                     navFrame: CGRect(x: 10, y: 10, width: 300, height: 40), assistanceMode: "autoPilot",
                                     assistanceLevel: AssistanceLevel.autoPilotAgent.rawValue, maxSelfHealRetries: 4)
        var list = WorkspaceProfileStore.upserting(first, into: [])
        let renamed = WorkspaceProfile(name: "web dev split ide", questionFrame: nil, navFrame: nil, assistanceMode: "autoMCQ",
                                       assistanceLevel: AssistanceLevel.hintTutor.rawValue, maxSelfHealRetries: 2)
        list = WorkspaceProfileStore.upserting(renamed, into: list)
        XCTAssertEqual(list.count, 1, "same name (any case) replaces the old profile")
        let decoded = WorkspaceProfileStore.decode(WorkspaceProfileStore.encode([first]))
        XCTAssertEqual(decoded, [first])
        XCTAssertEqual(decoded.first?.questionFrame?.origin.x, -1200)
        XCTAssertTrue(first.detail.contains("4 fixes"))
    }

    func testPatchText() {
        let files = [CodeFile(filename: "styles.css", code: ".card { display: flex; }")]
        let patch = CopilotEngine.patchText(files: files, diffs: ["styles.css": LineDiff.diff(old: ".card { }", new: ".card { display: flex; }")])
        XCTAssertTrue(patch.hasPrefix("--- a/styles.css\n+++ b/styles.css"))
        XCTAssertTrue(patch.contains("-.card { }"))
        XCTAssertTrue(patch.contains("+.card { display: flex; }"))
    }

    func testCopilotContextIncludesConsoleErrors() {
        let lines = [
            ScreenLine(text: "Make the counter button work.", rect: CGRect(x: 0.05, y: 0.2, width: 0.3, height: 0.03)),
            ScreenLine(text: "Uncaught ReferenceError: count is not defined", rect: CGRect(x: 0.5, y: 0.85, width: 0.4, height: 0.03)),
        ]
        let context = CopilotContext.assemble(lines: lines, failures: [], code: [], notes: nil)
        XCTAssertTrue(context.failures.contains { $0.contains("count is not defined") })
    }
}
