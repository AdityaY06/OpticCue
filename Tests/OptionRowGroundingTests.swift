import CoreGraphics
import XCTest
@testable import OpticCue

/// v2.5.0: option rows are found below the stem and matched by label + text.
final class OptionRowGroundingTests: XCTestCase {
    private func line(_ text: String, y: CGFloat, x: CGFloat = 0.1) -> ScreenLine {
        ScreenLine(text: text, rect: CGRect(x: x, y: y, width: 0.6, height: 0.03))
    }

    private var screen: [ScreenLine] {
        [
            line("Question 4 of 10", y: 0.04),
            line("Which option is NOT a stable sorting algorithm?", y: 0.12),
            line("A. Merge sort", y: 0.30),
            line("B. Quick sort", y: 0.38),
            line("C. Insertion sort", y: 0.46),
            line("D. Bubble sort, which compares adjacent", y: 0.54),
            line("elements repeatedly", y: 0.575),
        ]
    }

    func testRowsStartBelowTheStem() {
        let rows = OptionRowGrounding.optionRows(in: screen)
        XCTAssertEqual(rows.map(\.label), ["A", "B", "C", "D"])
        XCTAssertTrue(rows.allSatisfy { $0.rect.minY >= 0.29 })
        XCTAssertTrue(rows[3].text.contains("elements repeatedly"), "wrapped option text joins its row")
        XCTAssertEqual(OptionRowGrounding.stemLines(in: screen).map(\.text).last, "Which option is NOT a stable sorting algorithm?")
    }

    func testLabelAndTextAgree() {
        let rows = OptionRowGrounding.optionRows(in: screen)
        let match = OptionRowGrounding.match(labels: ["B"], texts: ["Quick sort"], rows: rows)
        XCTAssertEqual(match.first?.row.label, "B")
    }

    func testTextWinsWhenLabelIsMisread() {
        let rows = OptionRowGrounding.optionRows(in: screen)
        let match = OptionRowGrounding.match(labels: ["D"], texts: ["Insertion sort"], rows: rows)
        XCTAssertEqual(match.first?.row.label, "C")
    }

    func testFuzzyOCRTextStillMatches() {
        let rows = OptionRowGrounding.optionRows(in: screen)
        let match = OptionRowGrounding.match(labels: [], texts: ["Quik sort"], rows: rows)
        XCTAssertEqual(match.first?.row.label, "B")
        XCTAssertTrue(OptionRowGrounding.match(labels: [], texts: ["Heap sort with a binary tree"], rows: rows).isEmpty)
    }

    func testMultiSelectUsesDistinctRows() {
        let rows = OptionRowGrounding.optionRows(in: screen)
        let match = OptionRowGrounding.match(labels: ["A", "C"], texts: ["Merge sort", "Insertion sort"], rows: rows)
        XCTAssertEqual(match.map(\.row.label), ["A", "C"])
    }

    func testSafeClickPointIsInsideTheRow() {
        let row = OptionRowGrounding.OptionRow(label: "A", text: "Merge sort", rect: CGRect(x: 0.1, y: 0.3, width: 0.6, height: 0.04))
        let point = OptionRowGrounding.safeClickPoint(for: row)
        XCTAssertTrue(row.rect.contains(point))
        XCTAssertGreaterThan(point.x, row.rect.minX + 0.02)
        let highlight = OptionRowGrounding.highlightRect(for: row)
        XCTAssertTrue(highlight.contains(row.rect))
    }

    func testLevenshtein() {
        XCTAssertEqual(OptionRowGrounding.levenshtein("kitten", "sitting"), 3)
        XCTAssertEqual(OptionRowGrounding.textSimilarity("B. Quick sort", "Quick sort"), 1, accuracy: 0.001)
    }

    func testHardQuestionsNeverAcceptTheLocalModelEarly() {
        XCTAssertTrue(QuestionComplexity.requiresStrongModel("Which of the following is NOT a stable sort?"))
        XCTAssertTrue(QuestionComplexity.requiresStrongModel("Choose all that apply: which are prime?"))
        XCTAssertTrue(QuestionComplexity.requiresStrongModel("What is the output of the following code? print(2 ** 3)"))
        XCTAssertFalse(QuestionComplexity.requiresStrongModel("What is the capital of France?"))
        XCTAssertFalse(FusionPolicy.acceptLocalEarly(localConfidence: 0.99, support: 0.99, hasNotes: true, hardQuestion: true))
        XCTAssertTrue(FusionPolicy.acceptLocalEarly(localConfidence: 0.99, support: 0.99, hasNotes: true, hardQuestion: false))
        let pick = FusionPolicy.choose(apiConfidence: 0.6, apiSupport: 0.2, localConfidence: 0.95, localSupport: 0.9, agree: false, hardQuestion: true)
        XCTAssertEqual(pick.pick, .api)
    }
}
