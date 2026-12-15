import CoreGraphics
import XCTest
@testable import OpticCue

/// Numbered AND ticked ✓ question buttons are all detected; `PRACTICE · 3` and `3/3` give the total.
final class NavCircleTests: XCTestCase {
    private let size = CGSize(width: 600, height: 60)

    /// `PRACTICE · 3   [1]  [✓ filled]  [✓ ring]   3/3`, drawn as shapes (text glyphs as small blocks).
    private func navBarImage() -> CGImage {
        let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        // "PRACTICE · 3" label: solid letter blocks (not round, not hollow).
        context.setFillColor(CGColor(red: 0.3, green: 0.3, blue: 0.35, alpha: 1))
        for i in 0..<9 { context.fill(CGRect(x: 12 + i * 11, y: 24, width: 8, height: 12)) }
        // Question 1: outlined ring with a digit-like bar inside.
        context.setStrokeColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
        context.setLineWidth(3)
        context.strokeEllipse(in: CGRect(x: 183, y: 13, width: 34, height: 34))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 198, y: 22, width: 4, height: 16))
        // Question 2: filled green disc with a white tick.
        context.setFillColor(CGColor(red: 0.1, green: 0.7, blue: 0.4, alpha: 1))
        context.fillEllipse(in: CGRect(x: 243, y: 13, width: 34, height: 34))
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.setLineWidth(3)
        context.strokeLineSegments(between: [CGPoint(x: 252, y: 30), CGPoint(x: 258, y: 24), CGPoint(x: 258, y: 24), CGPoint(x: 270, y: 38)])
        // Question 3: amber ring with an amber tick inside.
        context.setStrokeColor(CGColor(red: 0.95, green: 0.6, blue: 0.1, alpha: 1))
        context.strokeEllipse(in: CGRect(x: 303, y: 13, width: 34, height: 34))
        context.strokeLineSegments(between: [CGPoint(x: 312, y: 30), CGPoint(x: 318, y: 24), CGPoint(x: 318, y: 24), CGPoint(x: 330, y: 38)])
        // A tiny round icon (not a question button) and the "3/3" counter blocks.
        context.setFillColor(CGColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        context.fillEllipse(in: CGRect(x: 420, y: 27, width: 6, height: 6))
        for i in 0..<3 { context.fill(CGRect(x: 520 + i * 10, y: 24, width: 7, height: 12)) }
        return context.makeImage()!
    }

    private func visionBox(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) -> CGRect {
        // Top-left pixel rect → Vision normalized (bottom-left origin).
        CGRect(x: x / size.width, y: 1 - (y + h) / size.height, width: w / size.width, height: h / size.height)
    }

    func testDetectsNumberedAndTickedCircles() {
        let circles = NavCircleDetector.detect(in: navBarImage())
        XCTAssertEqual(circles.count, 3, "\(circles)")
        for (circle, expected) in zip(circles, [200.0, 260.0, 320.0]) {
            XCTAssertEqual(Double(circle.center.x * size.width), expected, accuracy: 3)
        }
    }

    func testSlotsAnchorOnVisibleDigits() {
        let circles = NavCircleDetector.detect(in: navBarImage())
        let slots = NavCircleDetector.slots(for: circles, digitAnchors: [(1, CGPoint(x: 200 / size.width, y: 0.5))])
        XCTAssertEqual(slots.keys.sorted(), [1, 2, 3])
        let shifted = NavCircleDetector.slots(for: circles, digitAnchors: [(6, CGPoint(x: 200 / size.width, y: 0.5))])
        XCTAssertEqual(shifted.keys.sorted(), [6, 7, 8], "a bar that starts at 6 keeps its numbering")
        XCTAssertEqual(NavCircleDetector.slots(for: circles, digitAnchors: []).keys.sorted(), [1, 2, 3])
    }

    func testPlanFromMixedBarHasThreeSlotsAndTotalThree() {
        let tokens = [
            NavCalibrator.DetectedToken(text: "PRACTICE", visionBox: visionBox(x: 12, y: 24, w: 70, h: 12)),
            NavCalibrator.DetectedToken(text: "·", visionBox: visionBox(x: 86, y: 24, w: 4, h: 12)),
            NavCalibrator.DetectedToken(text: "3", visionBox: visionBox(x: 96, y: 24, w: 8, h: 12)),
            NavCalibrator.DetectedToken(text: "1", visionBox: visionBox(x: 195, y: 22, w: 10, h: 16)),
            NavCalibrator.DetectedToken(text: "3/3", visionBox: visionBox(x: 520, y: 24, w: 28, h: 12)),
        ]
        let image = navBarImage()
        let circles = NavCalibrator.detectQuestionCircles(in: image, tokens: tokens)
        let plan = NavCalibrator.buildNavPlan(from: tokens, quartzNavRect: CGRect(origin: .zero, size: size), circles: circles)
        guard case .numberedBar(let coords) = plan.mode else { return XCTFail("expected a numbered bar, got \(plan.mode)") }
        XCTAssertEqual(coords.keys.sorted(), [1, 2, 3])
        XCTAssertEqual(coords[1]!.x, 200, accuracy: 3)
        XCTAssertEqual(coords[3]!.x, 320, accuracy: 3)
        XCTAssertEqual(plan.totalQuestions, 3, "never Q1 / 1")
        XCTAssertEqual(plan.inferredProgressTotal, 3)
        XCTAssertTrue(plan.setupHelperText.contains("2 answered"), plan.setupHelperText)
        XCTAssertEqual(plan.previewTargetDots().map(\.label), ["1", "2", "3"], "preview dots over numbered and ticked buttons")
        XCTAssertEqual(NavCalibrator.resolveTotalQuestions(manualOverride: nil, questionFrameTotal: nil, navPlan: plan), 3)
        XCTAssertEqual(NavCalibrator.resolveTotalQuestions(manualOverride: 5, questionFrameTotal: 3, navPlan: plan), 5)
    }

    func testSectionAndCounterParsing() {
        XCTAssertEqual(NavCalibrator.parseSectionCount("PRACTICE · 3"), 3)
        XCTAssertEqual(NavCalibrator.parseSectionCount("Web Dev · 2"), 2)
        XCTAssertEqual(NavCalibrator.parseSectionCount("QUIZ: 5"), 5)
        XCTAssertNil(NavCalibrator.parseSectionCount("3"))
        XCTAssertEqual(NavCalibrator.parseProgressTotal(from: "3/3"), 3)
        XCTAssertEqual(NavCalibrator.parseProgressTotal(from: "12/19"), 19)
        XCTAssertTrue(NavCalibrator.isChromeToken("Mark for review"))
        XCTAssertTrue(NavCalibrator.isChromeToken("3/3"))
        XCTAssertTrue(NavCalibrator.isChromeToken(">"))
        XCTAssertFalse(NavCalibrator.isChromeToken("2"))
        XCTAssertFalse(NavCalibrator.isChromeToken("v"), "a tick read as a letter is still a question button")
    }

    func testThreeOfThreeCounterNeverEndsTheRun() {
        typealias Machine = AutomationEngine.SessionStateMachine
        XCTAssertFalse(Machine.shouldAdoptCounterPosition(current: 3, total: 3, tracked: 1), "3/3 is an answered counter")
        XCTAssertTrue(Machine.shouldAdoptCounterPosition(current: 2, total: 3, tracked: 1))
        XCTAssertTrue(Machine.shouldAdoptCounterPosition(current: 3, total: 3, tracked: 2))
        XCTAssertTrue(Machine.shouldAdoptCounterPosition(current: 7, total: 19, tracked: 1), "a mid-run position is adopted")
        var machine = Machine()
        machine.startSession(plan: nil, startingQuestion: 1, manualOverride: nil, questionFrameTotal: nil)
        machine.syncProgress(current: 3, total: 3, keepManualTotal: false)
        XCTAssertEqual(machine.currentQuestionIndex, 1)
        XCTAssertEqual(machine.totalQuestions, 3)
        XCTAssertNil(machine.shouldStopBeforeAdvancing())
    }
}
