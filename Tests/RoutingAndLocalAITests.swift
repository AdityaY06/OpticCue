import XCTest
@testable import OpticCue

final class RoutingAndLocalAITests: XCTestCase {
    private func model(_ id: String) -> DiscoveredModel {
        DiscoveredModel(id: id, displayName: id, contextWindow: nil)
    }

    func testRankerExcludesNonChatAndInterleavesProviders() {
        let gemini = ProviderConnection(
            id: UUID(), provider: .gemini, name: "Gemini", baseURL: "https://generativelanguage.googleapis.com/v1beta",
            isEnabled: true,
            models: ["gemini-4-hydrogen", "gemini-3.8-flash", "gemini-embedding-001", "imagen-4.0-generate"].map(model),
            lastRefreshedAt: nil, lastError: nil
        )
        let groq = ProviderConnection(
            id: UUID(), provider: .groq, name: "Groq", baseURL: "https://api.groq.com/openai/v1",
            isEnabled: true,
            models: ["openai/gpt-oss-120b", "whisper-large-v3"].map(model),
            lastRefreshedAt: nil, lastError: nil
        )
        let ranked = ModelRanker.arrange(
            connections: [gemini, groq], strategy: .accuracy, preferVision: true,
            requireVision: false, perConnection: 3, maxSlots: 12
        )
        let ids = ranked.map(\.model.id)
        XCTAssertEqual(ids.first, "gemini-4-hydrogen")
        XCTAssertFalse(ids.contains("gemini-embedding-001"))
        XCTAssertFalse(ids.contains("whisper-large-v3"))
        XCTAssertEqual(ids.count, 3)
    }

    func testStableSlotIDsSurviveRearrange() {
        let connection = UUID()
        XCTAssertEqual(
            AppState.stableSlotID(connectionID: connection, model: "gemini-3.8-flash"),
            AppState.stableSlotID(connectionID: connection, model: "gemini-3.8-flash")
        )
        XCTAssertNotEqual(
            AppState.stableSlotID(connectionID: connection, model: "a"),
            AppState.stableSlotID(connectionID: connection, model: "b")
        )
    }

    func testRecommendationMatchesHardware() {
        func pick(_ gb: Double, arm: Bool, disk: Double = 200) -> String? {
            LocalModelCatalog.recommendation(
                for: SystemProfile(chipName: "t", isAppleSilicon: arm, memoryGB: gb, performanceCores: 4, freeDiskGB: disk)
            )?.option.tag
        }
        XCTAssertEqual(pick(8, arm: true), "gemma4:e2b-it-qat")
        XCTAssertEqual(pick(16, arm: true), "gemma4:e4b-it-qat")
        XCTAssertEqual(pick(64, arm: true), "gemma4:31b-it-qat")
        XCTAssertEqual(pick(8, arm: false), "gemma4:e2b-it-qat")
        XCTAssertNil(pick(16, arm: true, disk: 1))
    }

    func testCrossCheckAgreement() {
        let a = LLMClient.GroundingResult(selectedOptions: ["B) Mitochondrial matrix"], highlightRects: [], confidence: 0.8, mode: .localOCR)
        let b = LLMClient.GroundingResult(selectedOptions: ["b) mitochondrial matrix"], highlightRects: [], confidence: 0.6, mode: .localOCR)
        let c = LLMClient.GroundingResult(selectedOptions: ["A) Cytoplasm"], highlightRects: [], confidence: 0.9, mode: .localOCR)
        XCTAssertTrue(LLMRouter.answersAgree(a, b))
        XCTAssertFalse(LLMRouter.answersAgree(a, c))
    }

    func testDocs2MDSectionsSkipFrontMatterContentsAndReport() {
        let markdown = """
        ---
        title: "x"
        ---
        # Title
        ## Contents
        1. [a.pdf](#a-pdf)
        <a id="a-pdf"></a>
        ## a.pdf
        | **Type** | PDF |
        <a id="a-pdf-p2"></a>
        ### Page 2
        #### Enzymes
        Enzymes lower activation energy.
        ---
        ## Extraction report
        | File | x |
        """
        let sections = Docs2MDBridge.sections(fromMarkdown: markdown)
        XCTAssertEqual(sections.count, 1)
        XCTAssertEqual(sections.first?.page, 2)
        XCTAssertEqual(sections.first?.breadcrumb, "Enzymes")
        XCTAssertEqual(sections.first?.text, "Enzymes lower activation energy.")
    }

    func testFreeModeKeepsOnlyZeroCostModels() {
        func connection(_ provider: AppState.Provider, _ url: String, _ ids: [String]) -> ProviderConnection {
            ProviderConnection(
                id: UUID(), provider: provider, name: provider.shortName, baseURL: url, isEnabled: true,
                models: ids.map(model), lastRefreshedAt: nil, lastError: nil
            )
        }
        let connections = [
            connection(.openAICompatible, "https://api.openai.com/v1", ["gpt-5"]),
            connection(.anthropic, "https://api.anthropic.com", ["claude-opus-5-5"]),
            connection(.openRouter, "https://openrouter.ai/api/v1", ["deepseek/deepseek-r2:free", "openai/gpt-5"]),
            connection(.groq, "https://api.groq.com/openai/v1", ["qwen/qwen3.8-27b", "llama-3.3-70b-versatile"]),
            connection(.openAICompatible, "https://api.mistral.ai/v1", ["mistral-medium-latest"]),
            connection(.gemini, "https://generativelanguage.googleapis.com/v1beta", ["gemini-3.8-flash"]),
        ]
        let free = Set(ModelRanker.arrange(
            connections: connections, strategy: .accuracy, preferVision: false, requireVision: false,
            freeOnly: true, perConnection: 3, maxSlots: 12
        ).map(\.model.id))
        XCTAssertEqual(free, ["deepseek/deepseek-r2:free", "qwen/qwen3.8-27b", "mistral-medium-latest", "gemini-3.8-flash"])

        let all = ModelRanker.arrange(
            connections: connections, strategy: .accuracy, preferVision: false, requireVision: false,
            freeOnly: false, perConnection: 3, maxSlots: 12
        )
        XCTAssertEqual(all.count, 8, "Free Mode off keeps paid models too")
    }
}
