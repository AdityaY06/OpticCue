import CoreGraphics
import XCTest
@testable import OpticCue

/// v2.5.0: atomic page-transition lock and question fingerprints (no skipped questions).
final class MCQTransitionTests: XCTestCase {
    private func line(_ text: String, y: CGFloat) -> ScreenLine {
        ScreenLine(text: text, rect: CGRect(x: 0.1, y: y, width: 0.6, height: 0.03))
    }

    private func page(number: Int?, stem: String, options: [String] = ["A. Stack", "B. Queue", "C. Tree", "D. Graph"]) -> [ScreenLine] {
        var lines: [ScreenLine] = []
        if let number { lines.append(line("Question \(number) of 20", y: 0.05)) }
        lines.append(line(stem, y: 0.15))
        for (i, option) in options.enumerated() { lines.append(line(option, y: 0.35 + CGFloat(i) * 0.08)) }
        return lines
    }

    func testHeaderIncrementIsAdvance() {
        let before = QuestionFingerprint(lines: page(number: 3, stem: "Which data structure uses FIFO ordering?"))
        let after = QuestionFingerprint(lines: page(number: 4, stem: "Which data structure uses FIFO ordering?"))
        XCTAssertEqual(before.headerNumber, 3)
        let lock = PageTransitionLock(advancingFromIndex: 3, before: before)
        XCTAssertEqual(lock.evaluate(after), .advanced(verifiedNumber: 4))
    }

    func testSameQuestionIsUnchanged() {
        let before = QuestionFingerprint(lines: page(number: 3, stem: "Which data structure uses FIFO ordering?"))
        let lock = PageTransitionLock(advancingFromIndex: 3, before: before)
        XCTAssertEqual(lock.evaluate(before), .unchanged)
    }

    func testDoubleJumpIsDetectedAsSkip() {
        let before = QuestionFingerprint(lines: page(number: 3, stem: "Which data structure uses FIFO ordering?"))
        let after = QuestionFingerprint(lines: page(number: 5, stem: "What is the time complexity of binary search?"))
        let lock = PageTransitionLock(advancingFromIndex: 3, before: before)
        XCTAssertEqual(lock.evaluate(after), .skippedAhead(from: 3, to: 5))
    }

    func testGoingBackIsDetected() {
        let before = QuestionFingerprint(lines: page(number: 6, stem: "Which sort is stable?"))
        let after = QuestionFingerprint(lines: page(number: 5, stem: "Which sort is in place?"))
        XCTAssertEqual(PageTransitionLock(advancingFromIndex: 6, before: before).evaluate(after), .wentBack(to: 5))
    }

    func testStemChangeWithoutHeaderIsAdvance() {
        let before = QuestionFingerprint(lines: page(number: nil, stem: "Which data structure uses FIFO ordering?"))
        let after = QuestionFingerprint(lines: page(number: nil, stem: "What is the time complexity of binary search on a sorted array?"))
        XCTAssertLessThan(before.stemSimilarity(to: after), PageTransitionLock.stemChangeThreshold)
        XCTAssertEqual(PageTransitionLock(advancingFromIndex: 2, before: before).evaluate(after), .advanced(verifiedNumber: nil))
    }

    func testTimerTickOrSelectionIsNotAdvance() {
        let before = QuestionFingerprint(lines: page(number: nil, stem: "Time left 12:41 Which data structure uses FIFO ordering?"))
        let after = QuestionFingerprint(lines: page(number: nil, stem: "Time left 12:39 Which data structure uses FIFO ordering?"))
        XCTAssertEqual(PageTransitionLock(advancingFromIndex: 2, before: before).evaluate(after), .unchanged)
    }

    func testLoadingPageWithoutStemIsUnchanged() {
        let before = QuestionFingerprint(lines: page(number: nil, stem: "Which sort is stable?"))
        XCTAssertEqual(PageTransitionLock(advancingFromIndex: 2, before: before).evaluate(.empty), .unchanged)
    }

    func testNextTargetUsesVisibleNumber() {
        XCTAssertEqual(PageTransitionLock.nextTargetIndex(visibleNumber: 7, trackedIndex: 9), 8)
        XCTAssertEqual(PageTransitionLock.nextTargetIndex(visibleNumber: nil, trackedIndex: 4), 5)
    }

    func testStateMachineAdvanceCommitAndRevert() {
        var machine = AutomationEngine.SessionStateMachine()
        machine.startSession(plan: nil, startingQuestion: 3, manualOverride: nil, questionFrameTotal: 20)
        let start = machine.currentQuestionIndex
        _ = machine.advanceIndex(visibleNumber: start)
        XCTAssertEqual(machine.advancingFromIndex, start)
        XCTAssertEqual(machine.currentQuestionIndex, start + 1)
        machine.revertAdvance()
        XCTAssertEqual(machine.currentQuestionIndex, start)
        XCTAssertNil(machine.advancingFromIndex)
        _ = machine.advanceIndex(visibleNumber: start)
        machine.commitAdvance(verifiedNumber: start + 1)
        XCTAssertNil(machine.advancingFromIndex)
        XCTAssertEqual(machine.currentQuestionIndex, start + 1)
    }

    func testSkipCompletedNeedsExplicitSavedIndicator() {
        let legend = [line("Answered  Not Answered  Not Visited  Marked for review", y: 0.9), line("Which sort is stable?", y: 0.2)]
        XCTAssertFalse(ScreenTaskClassifier.isAlreadyCompleted(legend, task: .mcq))
        let saved = [line("Which sort is stable?", y: 0.2), line("Your answer has been saved", y: 0.8)]
        XCTAssertTrue(ScreenTaskClassifier.isAlreadyCompleted(saved, task: .mcq))
        let plain = [line("Which sort is stable?", y: 0.2), line("A. Merge sort", y: 0.4)]
        XCTAssertFalse(ScreenTaskClassifier.isAlreadyCompleted(plain, task: .mcq))
    }
}
