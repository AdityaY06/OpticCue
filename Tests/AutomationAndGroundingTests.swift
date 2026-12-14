import AppKit
import XCTest
@testable import OpticCue

/// v2.2.0 checks for Auto-MCQ advance detection, Auto-Input targeting/typing, and RAG grounding + citations.
final class AutomationAndGroundingTests: XCTestCase {
    // MARK: - Auto-MCQ advance verification

    func testQuestionHeaderChangeCountsAsPageTurn() {
        let before = "QUESTION 3 OF 15\nWhich sort is stable?\nA. Quick sort\nB. Merge sort"
        let after = "QUESTION 4 OF 15\nWhich sort is stable?\nA. Quick sort\nB. Merge sort"
        XCTAssertEqual(AutomationEngine.questionHeaderNumber(in: before), 3)
        XCTAssertEqual(AutomationEngine.questionHeaderNumber(in: "Q 7/20 Pick one"), 7)
        XCTAssertNil(AutomationEngine.questionHeaderNumber(in: "Which sort is stable?"))
        let check = AutomationEngine.evaluatePageTurn(preOCRText: before, postOCRText: after, preCroppedHash: 0, postCroppedHash: 0)
        XCTAssertTrue(check.turned, "a new question number must register even when the stem is near-identical")
    }

    func testTickingTimerIsNotAPageTurn() {
        let before = "Time left 12:41\nWhat is the derivative of x^2?\nA. x\nB. 2x\nC. x^2"
        let after = "Time left 12:39\nWhat is the derivative of x^2?\nA. x\nB. 2x\nC. x^2"
        let check = AutomationEngine.evaluatePageTurn(preOCRText: before, postOCRText: after, preCroppedHash: 7, postCroppedHash: 7)
        XCTAssertFalse(check.turned)
        XCTAssertEqual(check.jaccardSimilarity, 1.0, accuracy: 0.0001)
    }

    func testDifferentStemTurnsAndIdenticalStemDoesNot() {
        let q1 = "Which data structure uses FIFO ordering? A. Stack B. Queue C. Tree D. Graph"
        let q2 = "What is the time complexity of binary search? A. O(n) B. O(log n) C. O(1) D. O(n log n)"
        XCTAssertTrue(AutomationEngine.evaluatePageTurn(preOCRText: q1, postOCRText: q2, preCroppedHash: 1, postCroppedHash: 1).turned)
        XCTAssertFalse(AutomationEngine.evaluatePageTurn(preOCRText: q1, postOCRText: q1, preCroppedHash: 1, postCroppedHash: 1).turned)
        // Same text but a visibly different question area (image-based questions).
        XCTAssertTrue(AutomationEngine.evaluatePageTurn(preOCRText: q1, postOCRText: q1, preCroppedHash: 0, postCroppedHash: 0xFF).turned)
    }

    // MARK: - Auto-Input

    func testKeystrokePlanHandlesNewlinesTabsAndUnicode() {
        let multi = AutomationEngine.keystrokePlan(for: "if x:\n\treturn π≠3", singleLine: false)
        XCTAssertEqual(multi.first, .text("i"))
        XCTAssertTrue(multi.contains(.key(virtualKey: 0x24, shift: true)))
        XCTAssertTrue(multi.contains(.key(virtualKey: 0x30, shift: false)))
        XCTAssertTrue(multi.contains(.text("π")))
        XCTAssertTrue(multi.contains(.text("≠")))

        let single = AutomationEngine.keystrokePlan(for: "a\nb", singleLine: true)
        XCTAssertEqual(single, [.text("a"), .text(" "), .text("b")], "Return would submit a single-line form")

        let emoji = AutomationEngine.keystrokePlan(for: "👍🏽", singleLine: true)
        XCTAssertEqual(emoji.count, 1, "a grapheme cluster is typed as one unit")
    }

    func testLowerCenterFallbackSitsInsideFrame() throws {
        let frame = CGRect(x: 100, y: 200, width: 400, height: 300)
        let point = try XCTUnwrap(AutomationEngine.lowerCenterFallbackPoint(in: frame))
        XCTAssertTrue(frame.contains(point))
        XCTAssertEqual(point.x, frame.midX)
        XCTAssertGreaterThan(point.y, frame.midY, "Quartz y grows downward: the answer box is below the stem")
        XCTAssertNil(AutomationEngine.lowerCenterFallbackPoint(in: .zero))
    }

    func testInputAnswerSanitizer() {
        XCTAssertEqual(LLMRouter.sanitizeInputAnswer("The answer is: 42"), "42")
        XCTAssertEqual(LLMRouter.sanitizeInputAnswer("Answer - Paris"), "Paris")
        XCTAssertEqual(LLMRouter.sanitizeInputAnswer("\"photosynthesis\""), "photosynthesis")
        XCTAssertEqual(LLMRouter.sanitizeInputAnswer("```python\ndef f():\n    return 1\n```"), "def f():\n    return 1")
        XCTAssertEqual(LLMRouter.sanitizeInputAnswer("say \"hi\" twice"), "say \"hi\" twice")
        XCTAssertNil(LLMRouter.sanitizeInputAnswer("  "))
        XCTAssertNil(LLMRouter.sanitizeInputAnswer("null"))
    }

    func testPasteboardSnapshotRestoresEveryType() {
        let board = NSPasteboard(name: NSPasteboard.Name("com.sinofgreed.opticcue.tests.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        let item = NSPasteboardItem()
        item.setString("original", forType: .string)
        item.setString("<b>original</b>", forType: .html)
        board.writeObjects([item])

        let snapshot = AutomationEngine.PasteboardSnapshot.capture(from: board)
        board.clearContents()
        board.setString("ANSWER", forType: .string)
        snapshot.restore(to: board)

        XCTAssertEqual(board.string(forType: .string), "original")
        XCTAssertEqual(board.string(forType: .html), "<b>original</b>")
    }

    // MARK: - RAG grounding + citations

    private func hit(_ name: String, page: Int?, crumb: String = "", text: String = String(repeating: "x", count: 900)) -> KBRetrievedChunk {
        KBRetrievedChunk(
            chunk: KBChunk(id: UUID(), documentID: UUID(), ordinal: 0, text: text, breadcrumb: crumb, page: page),
            documentName: name,
            fusedScore: 0.03,
            bm25Score: 2,
            cosine: nil
        )
    }

    func testCitationsMapOnlyToRetrievedSources() {
        let labels = ["bio.pdf › p.12", "Week4.md › Divide and Conquer › Merge Sort"]
        XCTAssertEqual(LLMRouter.resolveCitations(modelCitations: ["[2]"], reasoning: nil, labels: labels), [labels[1]])
        XCTAssertEqual(LLMRouter.resolveCitations(modelCitations: ["bio.pdf (p. 12)"], reasoning: nil, labels: labels), [labels[0]])
        XCTAssertEqual(LLMRouter.resolveCitations(modelCitations: [], reasoning: "Per [1], mitosis…", labels: labels), [labels[0]])
        XCTAssertEqual(LLMRouter.resolveCitations(modelCitations: ["madeup.pdf", "[9]"], reasoning: nil, labels: labels), [], "hallucinated sources are dropped")
        XCTAssertEqual(LLMRouter.resolveCitations(modelCitations: ["[1]"], reasoning: nil, labels: []), [])
    }

    func testReferenceBudgetAndBlockFormat() {
        let hits = (1...4).map { hit("n\($0).pdf", page: $0) }
        let kept = KnowledgeBase.limitToBudget(hits, maxCharacters: KnowledgeBase.maxReferenceCharacters)
        XCTAssertEqual(kept.count, 3, "4 × 900 chars exceeds the 3,200 budget")
        XCTAssertEqual(KnowledgeBase.limitToBudget([hit("big.pdf", page: 1, text: String(repeating: "y", count: 5000))], maxCharacters: 3200).count, 1)

        let block = KnowledgeBase.formatReferenceBlock([hit("bio.pdf", page: 12, crumb: "Cells", text: "Mitosis has four phases.")])
        XCTAssertTrue(block.hasPrefix("<reference_notes>"))
        XCTAssertTrue(block.contains("[1] bio.pdf › p.12 › Cells"))
        XCTAssertTrue(block.contains("\"citations\""))
    }

    func testFolderImportExpansionAndHashDedupe() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("opticcue-kb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let nested = root.appendingPathComponent("week1/sub")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try "# A".write(to: root.appendingPathComponent("a.md"), atomically: true, encoding: .utf8)
        try "plain".write(to: nested.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try "# A".write(to: nested.appendingPathComponent("copy.md"), atomically: true, encoding: .utf8)
        try "skip".write(to: nested.appendingPathComponent("photo.png"), atomically: true, encoding: .utf8)
        try "hidden".write(to: root.appendingPathComponent(".secret.md"), atomically: true, encoding: .utf8)

        let files = KnowledgeBase.expandImportURLs([root, root.appendingPathComponent("a.md")])
        XCTAssertEqual(Set(files.map(\.lastPathComponent)), ["a.md", "b.txt", "copy.md"])
        XCTAssertEqual(files.count, 3, "a file listed twice is imported once")

        let hashA = KnowledgeBase.sha256Hex(ofFileAt: root.appendingPathComponent("a.md"))
        XCTAssertEqual(hashA, KnowledgeBase.sha256Hex(ofFileAt: nested.appendingPathComponent("copy.md")))
        XCTAssertEqual(hashA?.count, 64)
    }

    func testOldManifestDecodesAsActiveDocument() throws {
        let json = #"[{"id":"6F1C7F2B-6E0A-4C3B-9C55-1D1B2B3C4D5E","fileName":"old.md","kind":"markdown","importedAt":0,"chunkCount":3,"ocrPageCount":0}]"#
        let docs = try JSONDecoder().decode([KBDocument].self, from: Data(json.utf8))
        XCTAssertEqual(docs.first?.isActive, true)
        XCTAssertNil(docs.first?.contentHash)
        XCTAssertEqual(KBDocument.Kind.text.badge, "TXT")
    }
}
