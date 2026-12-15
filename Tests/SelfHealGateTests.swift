import XCTest
@testable import OpticCue

/// v2.5.0: Submit → Check → Repair gate and multi-page results aggregation.
final class SelfHealGateTests: XCTestCase {
    private let failing = ResultEvaluator.evaluate("Score: 13 / 18 (72%)\n✗ .card should use display: flex")

    func testPerfectAdvances() {
        let perfect = ResultEvaluator.evaluate("Score: 18 / 18 (100%)")
        XCTAssertEqual(ResultEvaluator.gate(perfect, failures: [], repairsDone: 0, maxRepairs: 4, previousSignatures: []), .advance)
    }

    func testFailureRepairsUpToTheLimit() {
        let failures = ["✗ .card should use display: flex"]
        XCTAssertEqual(ResultEvaluator.gate(failing, failures: failures, repairsDone: 0, maxRepairs: 4, previousSignatures: []), .repair(attempt: 1))
        XCTAssertEqual(ResultEvaluator.gate(failing, failures: failures, repairsDone: 3, maxRepairs: 4, previousSignatures: ["other"]), .repair(attempt: 4))
        guard case .pause = ResultEvaluator.gate(failing, failures: failures, repairsDone: 4, maxRepairs: 4, previousSignatures: ["other"]) else {
            return XCTFail("must pause once the repair limit is reached")
        }
    }

    func testSameFailuresTwicePauses() {
        let failures = ["✗ .card should use display: flex", "✗ footer text"]
        let signature = ResultEvaluator.failureSignature(failures.reversed())
        guard case .pause(let reason) = ResultEvaluator.gate(failing, failures: failures, repairsDone: 1, maxRepairs: 4, previousSignatures: [signature]) else {
            return XCTFail("repeated failures must pause")
        }
        XCTAssertTrue(reason.contains("Same failing checks"))
    }

    func testNoResultYetWaits() {
        let blank = ResultEvaluator.evaluate("Run your code to see results")
        XCTAssertEqual(ResultEvaluator.gate(blank, failures: [], repairsDone: 0, maxRepairs: 4, previousSignatures: []), .waitForResult)
    }

    func testAggregationDeduplicatesAcrossScrolledPages() {
        let page1 = "Score: 13 / 18 (72%)\n✗ .card should use display: flex\n✗ header must be sticky"
        let page2 = "✗ header must be sticky\n✗ footer should contain © 2026"
        let all = ResultEvaluator.aggregateFailures(pages: [page1, page2])
        XCTAssertEqual(all.count, 3, "\(all)")
        XCTAssertTrue(all.contains { $0.contains("footer") })
    }

    func testDefaultRepairLimitIsFour() {
        XCTAssertEqual(AppState.defaultMaxSelfHealRetries, 4)
    }

    func testRepairPromptKeepsPassingChecks() {
        let context = CodingContext(task: .webDevIDE, language: nil, description: "Build a card", starterFiles: [], testcases: nil, referenceBlock: nil)
        let prompt = CodingSolver.buildRepairPrompt(
            context,
            current: [CodeFile(filename: "styles.css", code: ".card {}")],
            failureReport: "✗ .card should use display: flex",
            attempt: 1,
            passedChecks: ["✓ header is sticky"]
        )
        XCTAssertTrue(prompt.contains("<already_passing_checks>"))
        XCTAssertTrue(prompt.contains("header is sticky"))
        XCTAssertTrue(prompt.contains("display: flex"))
    }
}
