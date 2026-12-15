import CoreGraphics
import XCTest
@testable import OpticCue

/// Synthetic pointer actions (scroll-stitch hover warps, scroll ticks, clicks) never count as a manual move.
final class PointerGuardTests: XCTestCase {
    typealias Tracker = AutomationEngine.KillSwitchTracker

    func testSyntheticWindowSuppressesDetection() {
        var tracker = Tracker(syntheticDepth: 0, graceUntil: nil, expectedCursorPoint: CGPoint(x: 100, y: 100))
        tracker.beginSyntheticWindow()
        // Scroll-stitch warps the cursor to the description pane and scrolls: never a manual move.
        XCTAssertFalse(tracker.evaluate(currentCursor: CGPoint(x: 900, y: 500)))
        XCTAssertFalse(tracker.evaluate(currentCursor: CGPoint(x: 900, y: 700)))
        tracker.beginSyntheticWindow() // nested (results stitch inside a submit)
        tracker.endSyntheticWindow(restoredCursor: CGPoint(x: 900, y: 700))
        XCTAssertTrue(tracker.isSuppressed(), "still inside the outer window")
        XCTAssertFalse(tracker.evaluate(currentCursor: CGPoint(x: 900, y: 700)))
    }

    func testGraceWindowAndRebaseline() {
        let start = ContinuousClock.now
        var tracker = Tracker(syntheticDepth: 0, graceUntil: nil, expectedCursorPoint: CGPoint(x: 100, y: 100))
        tracker.beginSyntheticWindow()
        // The cursor did not land exactly back on its old spot: the baseline becomes where it really is.
        tracker.endSyntheticWindow(restoredCursor: CGPoint(x: 140, y: 130), now: start, graceDuration: .milliseconds(400))
        XCTAssertEqual(tracker.expectedCursorPoint, CGPoint(x: 140, y: 130))
        // A late synthetic event inside the grace window is ignored.
        XCTAssertFalse(tracker.evaluate(currentCursor: CGPoint(x: 700, y: 400), now: start + .milliseconds(200)))
        // After the grace window the cursor sits at the re-baselined point: 0 pt delta, no pause.
        XCTAssertFalse(tracker.evaluate(currentCursor: CGPoint(x: 140, y: 130), now: start + .milliseconds(600)))
        XCTAssertFalse(tracker.evaluate(currentCursor: CGPoint(x: 141, y: 131), now: start + .milliseconds(700)))
    }

    func testRealMoveNeedsTwoPollsAbove65pt() {
        let later = ContinuousClock.now + .seconds(2)
        var tracker = Tracker(syntheticDepth: 0, graceUntil: nil, expectedCursorPoint: CGPoint(x: 100, y: 100))
        XCTAssertFalse(tracker.evaluate(currentCursor: CGPoint(x: 150, y: 120), now: later), "54 pt is under the threshold")
        XCTAssertFalse(tracker.evaluate(currentCursor: CGPoint(x: 400, y: 100), now: later), "one sample is not enough")
        XCTAssertTrue(tracker.evaluate(currentCursor: CGPoint(x: 420, y: 110), now: later), "two polls in a row pause")
        var jitter = Tracker(syntheticDepth: 0, graceUntil: nil, expectedCursorPoint: CGPoint(x: 100, y: 100))
        XCTAssertFalse(jitter.evaluate(currentCursor: CGPoint(x: 400, y: 100), now: later))
        XCTAssertFalse(jitter.evaluate(currentCursor: CGPoint(x: 110, y: 100), now: later), "back within range resets the streak")
        XCTAssertFalse(jitter.evaluate(currentCursor: CGPoint(x: 400, y: 100), now: later))
    }

    func testToggleOffNeverPauses() {
        let later = ContinuousClock.now + .seconds(2)
        var tracker = Tracker(syntheticDepth: 0, graceUntil: nil, expectedCursorPoint: CGPoint(x: 0, y: 0))
        tracker.isEnabled = false
        XCTAssertFalse(tracker.evaluate(currentCursor: CGPoint(x: 900, y: 900), now: later))
        XCTAssertFalse(tracker.evaluate(currentCursor: CGPoint(x: 900, y: 900), now: later))
    }

    func testThresholdsMatchTheSpec() {
        XCTAssertEqual(AutomationEngine.manualMoveThresholdPoints, 65)
        XCTAssertEqual(AutomationEngine.syntheticMoveGraceDuration, .milliseconds(400))
        XCTAssertEqual(Tracker.requiredConsecutiveSamples, 2)
    }
}
