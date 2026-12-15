import CoreGraphics
import XCTest
@testable import OpticCue

/// v2.5.0: Auto-Input escalation, tab filtering, cross-language paste guard, settle guard, circuit breaker.
final class CodeWorkspaceGuardTests: XCTestCase {
    private func line(_ text: String, x: CGFloat, y: CGFloat) -> ScreenLine {
        ScreenLine(text: text, rect: CGRect(x: x, y: y, width: 0.08, height: 0.03))
    }

    func testAutoInputEscalatesOnCodeWorkspaces() {
        XCTAssertTrue(WorkflowEscalation.shouldEscalate(mode: .autoInput, task: .webDevIDE))
        XCTAssertTrue(WorkflowEscalation.shouldEscalate(mode: .autoInput, task: .dsaCodeIDE))
        XCTAssertTrue(WorkflowEscalation.shouldEscalate(mode: .autoPilot, task: .webDevIDE))
        XCTAssertFalse(WorkflowEscalation.shouldEscalate(mode: .autoInput, task: .singleInput))
        XCTAssertFalse(WorkflowEscalation.shouldEscalate(mode: .autoMCQ, task: .webDevIDE))
        XCTAssertEqual(WorkflowEscalation.pipelineLabel(mode: .autoInput, task: .webDevIDE), "Auto-Input → \(ScreenTask.webDevIDE.displayName)")
    }

    func testWebIDEIsDetectedAndChromeTabsAreNotFiles() {
        let lines = [
            line("Description", x: 0.02, y: 0.08), line("Results", x: 0.12, y: 0.08), line("Submits", x: 0.2, y: 0.08),
            line("Build a pricing card with a centered layout.", x: 0.02, y: 0.2),
            line("Files", x: 0.45, y: 0.08), line("index.html", x: 0.52, y: 0.08), line("styles.css", x: 0.62, y: 0.08),
            line("script.js", x: 0.72, y: 0.08), line("Full screen", x: 0.85, y: 0.08),
            line("<!DOCTYPE html>", x: 0.5, y: 0.2), line("Live preview", x: 0.5, y: 0.8), line("Submit", x: 0.9, y: 0.92),
        ]
        let classification = ScreenTaskClassifier.classify(lines)
        XCTAssertEqual(classification.task, .webDevIDE)
        XCTAssertEqual(classification.fileTabs.map(\.text), ["index.html", "styles.css", "script.js"])
        for chrome in ["files", "full screen", "description", "results", "submits", "live preview", "console", "run", "submit", "reset"] {
            XCTAssertTrue(ScreenTaskClassifier.nonCodeTabs.contains(chrome), chrome)
        }
    }

    func testCrossLanguagePasteGuard() {
        let html = "<!DOCTYPE html>\n<html>\n<head><link rel=\"stylesheet\" href=\"styles.css\"></head>\n<body><div class=\"card\"></div></body>"
        XCTAssertTrue(EditorBufferGuard.wouldPasteIntoWrongBuffer(filename: "styles.css", bufferText: html))
        XCTAssertFalse(EditorBufferGuard.wouldPasteIntoWrongBuffer(filename: "index.html", bufferText: html))
        let css = ".card {\n  display: flex;\n  justify-content: center;\n}"
        XCTAssertTrue(EditorBufferGuard.wouldPasteIntoWrongBuffer(filename: "index.html", bufferText: css))
        XCTAssertFalse(EditorBufferGuard.wouldPasteIntoWrongBuffer(filename: "styles.css", bufferText: css))
        XCTAssertFalse(EditorBufferGuard.wouldPasteIntoWrongBuffer(filename: "styles.css", bufferText: ""), "an empty tab is fine")
        let js = "const btn = document.querySelector('.cta');\nbtn.addEventListener('click', () => {});"
        XCTAssertEqual(EditorBufferGuard.language(ofBuffer: js), .javascript)
        XCTAssertTrue(EditorBufferGuard.wouldPasteIntoWrongBuffer(filename: "styles.css", bufferText: js))
    }

    func testTabSwitchDetection() {
        XCTAssertTrue(EditorBufferGuard.tabSwitched(beforeText: "<html>", afterText: ".card { }", activeTabAfter: nil, target: "styles.css"))
        XCTAssertFalse(EditorBufferGuard.tabSwitched(beforeText: "<html>", afterText: "<html>", activeTabAfter: nil, target: "styles.css"))
        XCTAssertTrue(EditorBufferGuard.tabSwitched(beforeText: "", afterText: "", activeTabAfter: "styles.css", target: "styles.css"))
    }

    func testTopBarSessionButtonsAreBlocked() {
        for word in ["End", "Back", "Finish", "Exit", "Reset", "Sign out", "Clear"] {
            XCTAssertNotEqual(ButtonSafetyGuard.decision(forButtonText: word, buttonTopY: 0.02, allowRepeatable: true), .allowed, word)
        }
        XCTAssertEqual(ButtonSafetyGuard.decision(forButtonText: "Submit", buttonTopY: 0.9, allowRepeatable: true), .allowed)
        XCTAssertNotEqual(ButtonSafetyGuard.decision(forButtonText: "Submit", buttonTopY: 0.02, allowRepeatable: true), .allowed)
    }

    func testSettleGuard() {
        XCTAssertTrue(ScreenSettleGuard.looksUnsettled([ScreenLine(text: "Loading…", rect: .zero)]))
        XCTAssertTrue(ScreenSettleGuard.looksUnsettled([ScreenLine(text: "Q 3", rect: .zero)]))
        let page = [ScreenLine(text: "Which data structure uses FIFO ordering?", rect: .zero), ScreenLine(text: "A. Queue", rect: .zero)]
        XCTAssertFalse(ScreenSettleGuard.looksUnsettled(page))
        XCTAssertTrue(ScreenSettleGuard.framesMatch(0b1010, 0b1011))
        XCTAssertFalse(ScreenSettleGuard.framesMatch(0, 0xFF))
    }

    func testCircuitBreaker() {
        var breaker = RunCircuitBreaker()
        XCTAssertNil(breaker.recordScreen("a"))
        XCTAssertNil(breaker.recordScreen("a"))
        XCTAssertEqual(breaker.recordScreen("a"), .repeatedScreen(3))
        breaker.reset()
        XCTAssertNil(breaker.recordScreen("a"))
        XCTAssertNil(breaker.recordScreen("b"))
        XCTAssertNil(breaker.recordFailure())
        XCTAssertNil(breaker.recordFailure())
        breaker.recordSuccess()
        XCTAssertNil(breaker.recordFailure(), "a success resets the failure streak")
        XCTAssertNil(breaker.recordFailure())
        XCTAssertEqual(breaker.recordFailure(), .repeatedFailures(3))
    }

    func testPreflight() {
        let readable = [ScreenLine(text: "Which data structure uses FIFO ordering? A. Queue B. Stack", rect: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.03))]
        XCTAssertEqual(PreflightCheck.evaluate(hasScreenRecording: true, hasAccessibility: true, usableModelCount: 2, frameLines: readable, mode: .autoMCQ), [])
        let issues = PreflightCheck.evaluate(hasScreenRecording: false, hasAccessibility: true, usableModelCount: 0, frameLines: [], mode: .autoPilot)
        XCTAssertEqual(issues, [.screenRecordingMissing, .noHealthyModel, .frameUnreadable(characters: 0)])
        XCTAssertTrue(issues.allSatisfy(\.isBlocking))
    }
}
