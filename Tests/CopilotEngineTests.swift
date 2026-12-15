import CoreGraphics
import XCTest
@testable import OpticCue

/// v2.5.0: Copilot context assembly, level routing, cards and diffs.
final class CopilotEngineTests: XCTestCase {
    func testRoutingByLevel() {
        XCTAssertEqual(CopilotRouting.plan(level: .hintTutor, task: .mcq, hasFailures: false, hintLevel: 5), .hint(level: 3))
        XCTAssertEqual(CopilotRouting.plan(level: .copilotReview, task: .mcq, hasFailures: false, hintLevel: 1), .proposeOption)
        XCTAssertEqual(CopilotRouting.plan(level: .copilotReview, task: .webDevIDE, hasFailures: false, hintLevel: 1), .proposeCode)
        XCTAssertEqual(CopilotRouting.plan(level: .copilotReview, task: .webDevIDE, hasFailures: true, hintLevel: 1), .proposeFix)
        XCTAssertEqual(CopilotRouting.plan(level: .autoPilotAgent, task: .mcq, hasFailures: false, hintLevel: 1), .runAgent)
        XCTAssertFalse(AssistanceLevel.hintTutor.drivesInputAutomatically)
        XCTAssertFalse(AssistanceLevel.copilotReview.drivesInputAutomatically)
        XCTAssertTrue(AssistanceLevel.autoPilotAgent.drivesInputAutomatically)
    }

    func testContextIncludesQuestionOptionsCodeFailuresAndNotes() {
        let lines = [
            ScreenLine(text: "Question 2 of 5", rect: CGRect(x: 0.1, y: 0.04, width: 0.3, height: 0.03)),
            ScreenLine(text: "Which CSS property centers flex items horizontally?", rect: CGRect(x: 0.1, y: 0.12, width: 0.7, height: 0.03)),
            ScreenLine(text: "A. align-items", rect: CGRect(x: 0.1, y: 0.3, width: 0.4, height: 0.03)),
            ScreenLine(text: "B. justify-content", rect: CGRect(x: 0.1, y: 0.38, width: 0.4, height: 0.03)),
        ]
        let notes = KBReferenceBundle(block: "<notes>[CSS.pdf p3] justify-content aligns on the main axis</notes>", labels: ["CSS.pdf p3"], passages: [])
        let context = CopilotContext.assemble(lines: lines, failures: ["✗ .row should center items"],
                                              code: [CodeFile(filename: "styles.css", code: ".row { display: flex; }")], notes: notes)
        XCTAssertTrue(context.question.contains("centers flex items"))
        XCTAssertEqual(context.options.count, 2)
        let block = context.promptBlock()
        for needle in ["QUESTION:", "OPTIONS:", "B. justify-content", "<current_code>", "styles.css", "<failing_checks>", "should center items", "CSS.pdf p3"] {
            XCTAssertTrue(block.contains(needle), "missing \(needle)")
        }
        XCTAssertEqual(context.notesLabels, ["CSS.pdf p3"])
    }

    func testPromptBlockIsBounded() {
        let big = CodeFile(filename: "app.js", code: String(repeating: "x", count: 50_000))
        let context = CopilotContext(task: .webDevIDE, question: "q", options: [], screenText: String(repeating: "s", count: 50_000),
                                     failures: [], code: [big], notesBlock: nil, notesLabels: [])
        XCTAssertLessThanOrEqual(context.promptBlock(maxCharacters: 8000).count, 8000)
    }

    func testLineDiff() {
        let diff = LineDiff.diff(old: "a\nb\nc", new: "a\nB\nc\nd")
        XCTAssertEqual(diff, [.same("a"), .removed("b"), .added("B"), .same("c"), .added("d")])
        XCTAssertEqual(LineDiff.changeCount(diff), 3)
    }

    func testFailingChecksCardOffersFixActions() {
        let card = AssistantCard.failingChecks(task: "Web IDE", score: 72, reason: "Paused: Still 72% after 4 fixes", failures: ["✗ footer"])
        XCTAssertEqual(card.actions, [.applyAndResubmit, .tryStrongerModel, .retryWithHint])
        XCTAssertTrue(card.title.contains("72%"))
        XCTAssertTrue(CopilotEngine.defaultRetryHint(for: card).contains("footer"))
    }

    func testChatReplyParsing() {
        let parsed = CopilotEngine.parseChat(#"{"answer":"Use justify-content.","suggested_files":[{"filename":"styles.css","code":".row{justify-content:center}"}],"citations":["CSS.pdf p3"]}"#)
        XCTAssertEqual(parsed.answer, "Use justify-content.")
        XCTAssertEqual(parsed.files.first?.filename, "styles.css")
        XCTAssertEqual(parsed.citations, ["CSS.pdf p3"])
        XCTAssertEqual(CopilotEngine.parseChat("plain words").answer, "plain words")
    }
}
