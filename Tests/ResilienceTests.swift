import CoreGraphics
import XCTest
@testable import OpticCue

/// v2.5.0: JSON self-healing, request watchdog tiers, extra result formats, console errors, OCR prep.
final class ResilienceTests: XCTestCase {
    struct Answer: Decodable { let selected_labels: [String]; let confidence: Double }

    func testTrailingCommasAndFencesAreRepaired() throws {
        let raw = "Sure! Here is the JSON:\n```json\n{\"selected_labels\": [\"B\",], \"confidence\": 0.9,}\n```"
        let decoded = try LLMClient.decodeJSON(Answer.self, from: raw)
        XCTAssertEqual(decoded.selected_labels, ["B"])
        XCTAssertTrue(LLMClient.isRepairableJSON(raw))
        XCTAssertFalse(LLMClient.isRepairableJSON("I think the answer is B."))
        XCTAssertEqual(LLMClient.removingTrailingCommas(#"{"a": "x,}", "b": [1, 2,],}"#), #"{"a": "x,}", "b": [1, 2]}"#)
    }

    func testDeadlineTiers() {
        XCTAssertEqual(LLMRouter.requestDeadline(maxTokens: 1280, isLocal: false), .seconds(15))
        XCTAssertEqual(LLMRouter.requestDeadline(maxTokens: 8192, isLocal: false), .seconds(35))
        XCTAssertEqual(LLMRouter.requestDeadline(maxTokens: 512, isLocal: true), .seconds(120))
    }

    func testMoreResultFormats() {
        XCTAssertFalse(ResultEvaluator.evaluate("Score: 9 / 23 (39%)").isPerfect)
        XCTAssertEqual(ResultEvaluator.evaluate("Score: 9 / 23 (39%)").percent, 39)
        XCTAssertTrue(ResultEvaluator.evaluate("Score: 23 / 23 (100%)").isPerfect)
        XCTAssertTrue(ResultEvaluator.evaluate("Passed").isPerfect)
        XCTAssertTrue(ResultEvaluator.evaluate("All test cases passed").isPerfect)
        XCTAssertFalse(ResultEvaluator.evaluate("Runtime Error\nIndexError: list index out of range").isPerfect)
        XCTAssertFalse(ResultEvaluator.evaluate("Time Limit Exceeded").isPerfect)
        XCTAssertFalse(ResultEvaluator.evaluate("Passed\n.card has display flex 1/1\n.title is bold 0/1").isPerfect)
        XCTAssertEqual(ResultEvaluator.scoreLabel(ResultEvaluator.evaluate("Score: 13 / 18 (72%)")), "13/18")
    }

    func testConsoleErrorsAreCollected() {
        let console = "Console\nUncaught ReferenceError: total is not defined\n  at script.js:12\nHello\nUncaught ReferenceError: total is not defined"
        XCTAssertEqual(ResultEvaluator.consoleErrors(in: console), ["Console: Uncaught ReferenceError: total is not defined"])
    }

    private func solidImage(gray: UInt8, width: Int, height: Int) -> CGImage {
        let bytes = [UInt8](repeating: gray, count: width * height)
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    func testOCRPrepAdaptsToThemeAndSize() {
        let darkSmall = solidImage(gray: 20, width: 400, height: 120)
        XCTAssertEqual(OCRPreprocessor.plan(for: darkSmall), .init(invert: true, scale: 2))
        let lightLarge = solidImage(gray: 240, width: 1600, height: 1000)
        XCTAssertTrue(OCRPreprocessor.plan(for: lightLarge).isNoop)
        let prepared = OCRPreprocessor.prepared(darkSmall)
        XCTAssertEqual(prepared.width, 800)
        XCTAssertEqual(prepared.height, 240)
    }
}
