import CoreGraphics
import XCTest
@testable import OpticCue

/// v2.5.0: Monaco-safe editing — modifiers always released, peek widget detected, neutral focus point.
final class EditorSafetyTests: XCTestCase {
    func testShortcutReleasesEveryModifier() {
        let steps = AccessibilityHelper.keyComboSequence(virtualKey: 0x00, flags: [.maskCommand, .maskShift])
        XCTAssertEqual(steps.count, 6)
        XCTAssertEqual(steps.filter(\.keyDown).count, 3)
        XCTAssertEqual(steps.last?.flags, 0, "the last event must carry no modifier flags")
        XCTAssertEqual(steps.first?.keyCode, 0x38)
        XCTAssertEqual(steps.last?.keyCode, 0x38)
        let keyDown = steps.first { $0.keyCode == 0x00 && $0.keyDown }
        XCTAssertEqual(keyDown?.flags, CGEventFlags([.maskCommand, .maskShift]).rawValue)
    }

    func testPlainKeyHasNoModifiers() {
        let steps = AccessibilityHelper.keyComboSequence(virtualKey: 0x35, flags: [])
        XCTAssertEqual(steps.map(\.keyCode), [0x35, 0x35])
        XCTAssertTrue(steps.allSatisfy { $0.flags == 0 })
        XCTAssertEqual(AccessibilityHelper.modifierKeyCodes(for: [.maskCommand]), [0x37])
    }

    private func classification() -> ScreenClassification {
        ScreenClassification(task: .webDevIDE, language: nil, fileTabs: [], toolbarRect: CGRect(x: 0.45, y: 0.05, width: 0.5, height: 0.04),
                             lowerPaneTop: 0.75, splitX: 0.45, signals: [])
    }

    func testPeekWidgetIsDetectedInsideTheEditor() {
        let lines = [ScreenLine(text: "styles.css - References (3)", rect: CGRect(x: 0.5, y: 0.3, width: 0.3, height: 0.03)),
                     ScreenLine(text: "References - References", rect: CGRect(x: 0.55, y: 0.35, width: 0.3, height: 0.03))]
        XCTAssertTrue(CodeIDECalibrator.peekWidgetVisible(in: lines, classification: classification()))
        let description = [ScreenLine(text: "Read the references below", rect: CGRect(x: 0.05, y: 0.3, width: 0.3, height: 0.03))]
        XCTAssertFalse(CodeIDECalibrator.peekWidgetVisible(in: description, classification: classification()))
    }

    func testNeutralPointAvoidsCodeLines() {
        let size = CGSize(width: 1400, height: 900)
        let code = (0..<30).map { i in
            ScreenLine(text: "  color: red; /* \(i) */", rect: CGRect(x: 0.47, y: 0.1 + CGFloat(i) * 0.02, width: 0.4, height: 0.018))
        }
        guard let point = CodeIDECalibrator.neutralEditorPoint(for: classification(), lines: code, frameSize: size) else {
            return XCTFail("no point")
        }
        let normalized = CGPoint(x: point.x / size.width, y: point.y / size.height)
        XCTAssertGreaterThan(normalized.x, 0.45)
        XCTAssertLessThan(normalized.y, 0.75)
        XCTAssertFalse(code.contains { $0.rect.contains(normalized) })
    }

    func testCheckAndVerifyCountAsSubmit() {
        let lines = [ScreenLine(text: "Check Answer", rect: CGRect(x: 0.8, y: 0.9, width: 0.1, height: 0.03))]
        XCTAssertNotNil(CodeIDECalibrator.actionButton(.submit, in: lines, classification: classification()))
    }
}
