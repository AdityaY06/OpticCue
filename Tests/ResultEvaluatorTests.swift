import XCTest
@testable import OpticCue

/// v2.5.0: only a 100% result lets AutoPilot move on from an exercise.
final class ResultEvaluatorTests: XCTestCase {
    func testPartialScoreFails() {
        let result = ResultEvaluator.evaluate("Results\nScore: 13 / 18 (72%)\n✗ .card should use display: flex")
        XCTAssertEqual(result.percent, 72)
        XCTAssertFalse(result.isPerfect)
        XCTAssertEqual(result.report.status, .failed)
    }

    func testFullScorePasses() {
        let result = ResultEvaluator.evaluate("Results\nScore: 18 / 18 (100%)\nAll checks passed")
        XCTAssertEqual(result.percent, 100)
        XCTAssertTrue(result.isPerfect)
    }

    func testHundredOutOfHundredAndPercent() {
        XCTAssertTrue(ResultEvaluator.evaluate("Score 100/100").isPerfect)
        XCTAssertTrue(ResultEvaluator.evaluate("You scored 100%").isPerfect)
        XCTAssertFalse(ResultEvaluator.evaluate("You scored 95%").isPerfect)
    }

    func testNotPassedIsNotAPass() {
        let result = ResultEvaluator.evaluate("Status: Not passed\nTest case 3 failed")
        XCTAssertFalse(result.isPerfect)
    }

    func testAcceptedPasses() {
        let result = ResultEvaluator.evaluate("Accepted\nRuntime: 52 ms\n12 / 12 test cases passed")
        XCTAssertTrue(result.isPerfect)
    }

    func testWrongAnswerFails() {
        let result = ResultEvaluator.evaluate("Wrong Answer\n7 / 12 test cases passed\nInput: [1,2]\nExpected: 3\nOutput: 2")
        XCTAssertFalse(result.isPerfect)
        XCTAssertNotNil(result.report.failureKind)
    }

    func testFailedCountBlocksAPass() {
        XCTAssertFalse(ResultEvaluator.evaluate("Passed: 17\n1 test failed").isPerfect)
    }

    func testPassedChecksAreCollected() {
        let passed = ResultEvaluator.passedCheckLines(in: "✓ header is sticky\n✗ footer is missing\nnav links passed\nlayout not passed")
        XCTAssertEqual(passed, ["✓ header is sticky", "nav links passed"])
    }
}
