import CoreGraphics
import XCTest
@testable import OpticCue

final class SmartAutoPilotTests: XCTestCase {
    private func line(_ text: String, _ x: CGFloat, _ y: CGFloat, w: CGFloat = 0.08, h: CGFloat = 0.025) -> ScreenLine {
        ScreenLine(text: text, rect: CGRect(x: x, y: y, width: w, height: h))
    }

    // MARK: Classifier

    private var dsaScreen: [ScreenLine] {
        [
            line("Description", 0.02, 0.12), line("Results", 0.12, 0.12), line("Submits", 0.2, 0.12),
            line("Recursive Sum", 0.02, 0.18, w: 0.2),
            line("Given an array, return the sum using recursion.", 0.02, 0.24, w: 0.35),
            line("</> Code", 0.42, 0.12), line("Python 3", 0.52, 0.12), line("Run", 0.85, 0.12), line("Submit", 0.92, 0.12),
            line("1 def recursive_sum(arr):", 0.42, 0.2, w: 0.3), line("2     pass", 0.42, 0.23, w: 0.2),
            line("Testcase", 0.42, 0.7), line("Input", 0.42, 0.75), line("arr = [1, 2, 3]", 0.42, 0.78, w: 0.15)
        ]
    }

    func testClassifierRecognisesAllFourTasks() {
        let dsa = ScreenTaskClassifier.classify(dsaScreen)
        XCTAssertEqual(dsa.task, .dsaCodeIDE)
        XCTAssertEqual(dsa.language, "Python 3")
        XCTAssertEqual(dsa.lowerPaneTop ?? 0, 0.7, accuracy: 0.001)

        let web = ScreenTaskClassifier.classify([
            line("Description", 0.02, 0.12), line("index.html", 0.42, 0.12), line("styles.css", 0.52, 0.12),
            line("script.js", 0.62, 0.12), line("Live preview", 0.75, 0.6), line("CONSOLE", 0.42, 0.85)
        ])
        XCTAssertEqual(web.task, .webDevIDE)
        XCTAssertEqual(web.fileTabs.map(\.text), ["index.html", "styles.css", "script.js"])

        let mcq = ScreenTaskClassifier.classify([
            line("Which sort is stable?", 0.05, 0.1, w: 0.4),
            line("A. Quick sort", 0.05, 0.2, w: 0.3), line("B. Merge sort", 0.05, 0.26, w: 0.3),
            line("C. Heap sort", 0.05, 0.32, w: 0.3), line("D. Selection sort", 0.05, 0.38, w: 0.3)
        ])
        XCTAssertEqual(mcq.task, .mcq)

        let input = ScreenTaskClassifier.classify([
            line("What is the capital of France?", 0.05, 0.1, w: 0.5), line("Your answer", 0.05, 0.3, w: 0.2)
        ])
        XCTAssertEqual(input.task, .singleInput)
    }

    func testProgressCounterIgnoresScoresAndSections() {
        XCTAssertTrue(ScreenTaskClassifier.parseSlashProgress("WEB DEV  QUIZ\n< 2/19 >")! == (2, 19))
        XCTAssertTrue(ScreenTaskClassifier.parseSlashProgress("best 100/100\nCODING\n‹ 1/7 ›")! == (1, 7))
        XCTAssertNil(ScreenTaskClassifier.parseSlashProgress("Score: 60/100"))
        XCTAssertNil(ScreenTaskClassifier.parseSlashProgress("3/4 tests passed"))
    }

    func testCompletionDetection() {
        XCTAssertTrue(ScreenTaskClassifier.isAlreadyCompleted([line("best 100/100", 0.1, 0.1)], task: .webDevIDE))
        XCTAssertTrue(ScreenTaskClassifier.isAlreadyCompleted([line("Accepted", 0.1, 0.1)], task: .dsaCodeIDE))
        XCTAssertFalse(ScreenTaskClassifier.isAlreadyCompleted([line("best 60/100", 0.1, 0.1)], task: .webDevIDE))
    }

    // MARK: Targeting & safety

    func testDSAEditorFocusStaysInsideEditor() {
        let classification = ScreenTaskClassifier.classify(dsaScreen)
        let size = CGSize(width: 1400, height: 900)
        let point = CodeIDECalibrator.editorFocusPoint(for: classification, frameSize: size)!
        let editor = CodeIDECalibrator.editorRegion(for: classification)
        XCTAssertGreaterThan(point.x, classification.splitX * size.width)
        XCTAssertGreaterThan(point.y, 0.137 * size.height) // below the toolbar row
        XCTAssertLessThan(point.y, 0.7 * size.height)       // above the Testcase pane
        XCTAssertTrue(editor.insetBy(dx: -0.001, dy: -0.001).contains(CGPoint(x: point.x / size.width, y: point.y / size.height)))
    }

    func testDescriptionTabRestoredOnlyWhenResultsShowing() {
        let resultsPane = [
            line("Description", 0.02, 0.12), line("Results", 0.12, 0.12), line("Submits", 0.2, 0.12),
            line("Score: 60 / 100", 0.02, 0.2, w: 0.2), line("Status: Not passed", 0.02, 0.25, w: 0.2),
            line("index.html", 0.42, 0.12)
        ]
        XCTAssertEqual(CodeIDECalibrator.descriptionTabToRestore(in: resultsPane, splitX: 0.41)?.text, "Description")
        XCTAssertNil(CodeIDECalibrator.descriptionTabToRestore(in: dsaScreen, splitX: 0.41))
    }

    func testTwoTierButtonGuard() {
        XCTAssertEqual(ButtonSafetyGuard.decision(forButtonText: "Finish session", buttonTopY: 0.5, allowRepeatable: true), .blocked("finish session"))
        XCTAssertEqual(ButtonSafetyGuard.decision(forButtonText: "Reset", buttonTopY: 0.5, allowRepeatable: true), .blocked("reset"))
        XCTAssertEqual(ButtonSafetyGuard.decision(forButtonText: "▷ Run", buttonTopY: 0.4, allowRepeatable: true), .allowed)
        XCTAssertEqual(ButtonSafetyGuard.decision(forButtonText: "Submit", buttonTopY: 0.4, allowRepeatable: true), .allowed)
        XCTAssertEqual(ButtonSafetyGuard.decision(forButtonText: "Submit", buttonTopY: 0.4, allowRepeatable: false), .blocked("submit"))
        XCTAssertEqual(ButtonSafetyGuard.decision(forButtonText: "Submit", buttonTopY: 0.04, allowRepeatable: true), .blocked("submit (top bar)"))
        XCTAssertEqual(ButtonSafetyGuard.decision(forButtonText: "Submit test", buttonTopY: 0.5, allowRepeatable: true), .blocked("submit"))
        XCTAssertEqual(ButtonSafetyGuard.decision(forButtonText: "index.html", buttonTopY: 0.12, allowRepeatable: false), .allowed)
        XCTAssertNotNil(NavCalibrator.matchDestructiveKeyword(in: "Finish session"))
    }

    // MARK: Results parser

    func testResultsParser() {
        let web = TestResultParser.parse("Results\nScore: 60 / 100\nNot passed\nnot found: #theme-section p:nth-of-type(2)\nexpected \"This paragraph breaks the theme\"")
        XCTAssertEqual(web.status, .failed)
        XCTAssertEqual(web.score, 60)
        XCTAssertTrue(web.failures.contains { $0.contains("not found: #theme-section") })
        XCTAssertTrue(web.failureReport.contains("expected"))

        XCTAssertEqual(TestResultParser.parse("Score: 100 / 100\nPassed").status, .passed)
        XCTAssertEqual(TestResultParser.parse(">_ Test Result\nAccepted\nRuntime: 0 ms").status, .passed)
        XCTAssertEqual(TestResultParser.parse("5 passed, 0 failed").status, .passed)

        let wrong = TestResultParser.parse("Wrong Answer\nInput: arr = [1,2]\nOutput: 2\nExpected: 3")
        XCTAssertEqual(wrong.status, .failed)
        XCTAssertEqual(wrong.failureKind, "Wrong Answer")
        XCTAssertTrue(wrong.failures.contains("Expected: 3"))

        let runtime = TestResultParser.parse("Runtime Error\nTraceback (most recent call last):\nRecursionError: maximum recursion depth")
        XCTAssertEqual(runtime.failureKind, "Runtime Error")
        XCTAssertEqual(TestResultParser.parse("Running...").status, .pending)
    }

    // MARK: Gemini payloads & routing

    func testGemini4PayloadHasNoSamplingParameters() {
        for model in ["gemini-4-hydrogen", "gemini-3.8-flash", "gemini-3.6-flash", "gemini-3.5-flash-lite", "models/gemini-4-carbon"] {
            let config = LLMRouter.geminiGenerationConfig(model: model, maxTokens: 2048, schema: .code)
            XCTAssertNil(config["temperature"], model)
            XCTAssertNil(config["topP"], model)
            XCTAssertNil(config["topK"], model)
            XCTAssertEqual(config["responseMimeType"] as? String, "application/json")
            XCTAssertNotNil(config["responseSchema"])
        }
        XCTAssertNotNil(LLMRouter.geminiGenerationConfig(model: "gemini-2.0-flash", maxTokens: 10, schema: .none)["temperature"])
        let properties = LLMRouter.geminiCodeSchema()["properties"] as? [String: Any]
        XCTAssertNotNil(properties?["files"])
        XCTAssertNotNil(properties?["code"])
    }

    private func slot(_ provider: AppState.Provider, _ model: String) -> LLMRouter.SlotCandidate {
        LLMRouter.SlotCandidate(id: UUID(), name: model, provider: provider, baseURL: provider.defaultBaseURL, modelName: model,
                                fallbackModelName: "", apiKey: "k", isEnabled: true, dailyRequestCap: nil)
    }

    func testPerTaskRouting() {
        let slots = [slot(.groq, "llama-3.1-8b-instant"), slot(.gemini, "gemini-3.8-flash"), slot(.groq, "qwen3-coder")]
        let coding = TaskModelRouter.route(slots, tier: .coding)
        XCTAssertEqual(coding.first?.modelName, "gemini-4-hydrogen")
        XCTAssertEqual(coding.first?.fallbackModelName, "gemini-3.8-flash")
        XCTAssertEqual(coding.first?.id, slots[1].id, "derived slots share the key's quota")
        XCTAssertEqual(coding.last?.modelName, "llama-3.1-8b-instant")

        let fast = TaskModelRouter.route(slots, tier: .fast)
        XCTAssertEqual(fast.first?.modelName, "gemini-3.5-flash-lite")
        XCTAssertEqual(fast.first?.fallbackModelName, "gemini-3.8-flash")
        XCTAssertEqual(TaskModelRouter.tier(for: .mcq), .fast)
        XCTAssertEqual(TaskModelRouter.tier(for: .webDevIDE), .coding)
    }

    // MARK: Coding solver

    func testCodingSolverParsesBothShapesAndKeepsSignatureInPrompt() throws {
        let dsaContext = CodingContext(task: .dsaCodeIDE, language: "Python 3", description: "Sum an array recursively.",
                                       starterFiles: [CodeFile(filename: "Python 3", code: "def recursive_sum(arr):\n    pass")])
        let prompt = CodingSolver.buildPrompt(dsaContext)
        XCTAssertTrue(prompt.contains("<starter_code>"))
        XCTAssertTrue(prompt.contains("def recursive_sum(arr):"))
        XCTAssertTrue(CodingSolver.systemPrompt.contains("do not read stdin"))

        let dsa = try CodingSolver.parse(#"{"task_type":"dsa_code_ide","language":"python3","code":"def recursive_sum(arr):\n    return 0 if not arr else arr[0] + recursive_sum(arr[1:])","reasoning":"r","citations":[]}"#, context: dsaContext)
        XCTAssertEqual(dsa.files.count, 1)
        XCTAssertTrue(dsa.files[0].code.hasPrefix("def recursive_sum(arr):"))

        let webContext = CodingContext(task: .webDevIDE, language: nil, description: "Build it", starterFiles: [CodeFile(filename: "index.html", code: "")])
        let web = try CodingSolver.parse("```json\n{\"task_type\":\"web_dev_ide\",\"files\":[{\"filename\":\"index.html\",\"code\":\"<p>x</p>\"},{\"filename\":\"styles.css\",\"code\":\"p{}\"}],\"reasoning\":\"r\"}\n```", context: webContext)
        XCTAssertEqual(web.files.map(\.filename), ["index.html", "styles.css"])
        XCTAssertEqual(CodingSolver.tabIndex(for: CodeFile(filename: "style.css", code: ""), tabs: ["index.html", "styles.css"]), 1)

        let repair = CodingSolver.buildRepairPrompt(webContext, current: web.files, failureReport: "not found: #theme-section", attempt: 1)
        XCTAssertTrue(repair.contains("<failing_checks attempt=\"1\">"))
        XCTAssertTrue(repair.contains("<current_code>"))
    }

    func testScrollStitchDropsOverlap() {
        let first = ["Requirements", "1. Add a header", "2. Add a footer"]
        let second = ["2. Add a footer", "Constraints", "n <= 10^5"]
        XCTAssertEqual(ScrollStitchCapture.stitch(first, second), ["Requirements", "1. Add a header", "2. Add a footer", "Constraints", "n <= 10^5"])
        XCTAssertTrue(ScrollStitchCapture.descriptionOverflows([line("text", 0.02, 0.93)], splitX: 0.4))
    }

    // MARK: Fusion

    func testEvidenceAndFusionPolicy() {
        let passages = ["Merge sort is stable: equal keys keep their order because the merge step takes from the left half first."]
        XCTAssertEqual(EvidenceScorer.answerText(selectedOptions: ["B · Merge sort"], inputText: nil), "Merge sort")
        XCTAssertEqual(EvidenceScorer.support(answer: "Merge sort", passages: passages), 1)
        XCTAssertLessThan(EvidenceScorer.support(answer: "Quick sort", passages: passages), 0.6)

        XCTAssertTrue(FusionPolicy.acceptLocalEarly(localConfidence: 0.9, support: 1, hasNotes: true))
        XCTAssertFalse(FusionPolicy.acceptLocalEarly(localConfidence: 0.9, support: 1, hasNotes: false))
        XCTAssertFalse(FusionPolicy.acceptLocalEarly(localConfidence: 0.7, support: 1, hasNotes: true))

        let agree = FusionPolicy.choose(apiConfidence: 0.8, apiSupport: 1, localConfidence: 0.7, localSupport: 1, agree: true)
        XCTAssertEqual(agree.pick, .api)
        XCTAssertGreaterThan(agree.confidence, 0.9)

        let notesBackLocal = FusionPolicy.choose(apiConfidence: 0.7, apiSupport: 0, localConfidence: 0.8, localSupport: 1, agree: false)
        XCTAssertEqual(notesBackLocal.pick, .local)
        let keepAPI = FusionPolicy.choose(apiConfidence: 0.9, apiSupport: 0.5, localConfidence: 0.6, localSupport: 0.5, agree: false)
        XCTAssertEqual(keepAPI.pick, .api)
        XCTAssertLessThanOrEqual(keepAPI.confidence, 0.75)
        XCTAssertEqual(AppState.HybridMode.allCases.first, .smartFusion)
    }
}
