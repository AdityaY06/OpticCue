import CoreGraphics
import XCTest
@testable import OpticCue

/// After Submit: open the Results tab when needed, and move on only at 100%.
final class PostSubmitResultsTests: XCTestCase {
    private func line(_ text: String, x: CGFloat, y: CGFloat) -> ScreenLine {
        ScreenLine(text: text, rect: CGRect(x: x, y: y, width: 0.1, height: 0.03))
    }

    func testOpensResultsTabWhenLeftPaneStaysOnDescription() {
        let lines = [
            line("Description", x: 0.02, y: 0.1), line("Results", x: 0.13, y: 0.1), line("Submits", x: 0.24, y: 0.1),
            line("Build a pricing card. Requirements: the card is centered.", x: 0.02, y: 0.2),
            line("index.html", x: 0.5, y: 0.1), line("Submit", x: 0.9, y: 0.93),
        ]
        let tab = CodeIDECalibrator.resultsTab(in: lines, splitX: 0.45)
        XCTAssertEqual(tab?.text, "Results")
        let descriptionText = "Build a pricing card. Requirements: the card is centered."
        XCTAssertEqual(CodeIDECalibrator.postSubmitStep(visibleText: descriptionText, resultsTabVisible: true), .openResultsTab)
        XCTAssertEqual(CodeIDECalibrator.postSubmitStep(visibleText: descriptionText, resultsTabVisible: false), .keepWaiting)
        XCTAssertEqual(CodeIDECalibrator.postSubmitStep(visibleText: "Score: 13 / 18 (72%)", resultsTabVisible: true), .readResults)
        XCTAssertEqual(CodeIDECalibrator.postSubmitStep(visibleText: "Not passed\n.title is bold 0/1", resultsTabVisible: true), .readResults)
    }

    func testDSATestResultTab() {
        let lines = [line("Testcase", x: 0.5, y: 0.7), line("Test Result", x: 0.6, y: 0.7), line("Submit", x: 0.9, y: 0.06)]
        XCTAssertEqual(CodeIDECalibrator.resultsTab(in: lines, splitX: 0.45)?.text, "Test Result")
        XCTAssertNil(CodeIDECalibrator.resultsTab(in: [line("Results", x: 0.5, y: 0.01)], splitX: 0.45), "never a top-bar item")
    }

    func testRepairLoopAdvancesOnlyAtFullScore() {
        let submissions = [
            "Score: 13 / 18 (72%)\n✗ .card should use display: flex\n✗ footer text",
            "Score: 16 / 18 (89%)\n✗ footer text",
            "Score: 18 / 18 (100%)",
        ]
        var signatures: [String] = []
        var repairs = 0
        var decisions: [ResultEvaluator.GateDecision] = []
        for text in submissions {
            let evaluation = ResultEvaluator.evaluate(text)
            let failures = ResultEvaluator.aggregateFailures(pages: [text])
            let decision = ResultEvaluator.gate(evaluation, failures: failures, repairsDone: repairs, maxRepairs: 4, previousSignatures: signatures)
            signatures.append(ResultEvaluator.failureSignature(failures))
            decisions.append(decision)
            if case .repair(let attempt) = decision { repairs = attempt }
        }
        XCTAssertEqual(decisions, [.repair(attempt: 1), .repair(attempt: 2), .advance])
        XCTAssertTrue(ResultEvaluator.evaluate("Score: 100 / 100").isPerfect)
        XCTAssertFalse(ResultEvaluator.evaluate("Score: 99 / 100").isPerfect)
        XCTAssertFalse(ResultEvaluator.evaluate("Not passed").isPerfect)
    }

    func testRepairSeesEveryTab() {
        let starter = [CodeFile(filename: "index.html", code: "<div></div>"), CodeFile(filename: "styles.css", code: ""), CodeFile(filename: "script.js", code: "// todo")]
        let written = [CodeFile(filename: "styles.css", code: ".card{display:flex}")]
        let current = CodingSolver.currentFiles(starter: starter, written: written)
        XCTAssertEqual(current.map(\.filename).sorted(), ["index.html", "script.js", "styles.css"])
        XCTAssertEqual(current.first { $0.filename == "styles.css" }?.code, ".card{display:flex}")
    }

    func testPostSubmitTimings() {
        XCTAssertEqual(AutomationEngine.postSubmitDelay, .milliseconds(1500))
        XCTAssertEqual(AutomationEngine.resultsTabSettle, .milliseconds(400))
        XCTAssertEqual(AutomationEngine.dsaSubmitTimeout, .seconds(8))
    }
}
