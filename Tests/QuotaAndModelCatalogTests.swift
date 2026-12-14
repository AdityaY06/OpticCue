import XCTest
@testable import OpticCue

@MainActor
final class QuotaAndModelCatalogTests: XCTestCase {
    private func slot(id: UUID, model: String, key: String = "k1") -> LLMRouter.SlotCandidate {
        LLMRouter.SlotCandidate(
            id: id,
            name: "Gemini",
            provider: .gemini,
            baseURL: AppState.Provider.gemini.defaultBaseURL,
            modelName: model,
            fallbackModelName: "",
            apiKey: key,
            isEnabled: true,
            dailyRequestCap: 1500
        )
    }

    private func dailyLock(_ engine: QuotaEngine, _ candidate: LLMRouter.SlotCandidate) {
        let body = Data(#"{"error":{"status":"RESOURCE_EXHAUSTED","message":"Quota exceeded for metric: generate_content_free_tier_requests, limit: 1500 per day"}}"#.utf8)
        engine.recordRateLimitOrBusy(
            for: candidate,
            statusCode: 429,
            headers: ["retry-after": "65971"],
            errorBody: body,
            errorMessage: "Quota exceeded per day"
        )
    }

    func testRetiredModelsMapToCurrentOnes() {
        XCTAssertEqual(ModelCatalog.replacement(for: "gemini-2.5-flash"), ModelCatalog.geminiFastLite)
        XCTAssertEqual(ModelCatalog.replacement(for: " meta-llama/llama-4-scout-17b-16e-instruct "), ModelCatalog.groqFallback)
        XCTAssertNil(ModelCatalog.replacement(for: ModelCatalog.geminiFastLite))
        XCTAssertNil(ModelCatalog.replacement(for: ModelCatalog.geminiPro))
        XCTAssertEqual(AppState.Provider.gemini.defaultModelName, ModelCatalog.geminiFastLite)
    }

    func testChangingModelClearsDailyLockout() {
        let engine = QuotaEngine(persistsLedger: false)
        let id = UUID()
        let old = slot(id: id, model: "gemini-2.5-flash")
        engine.syncConfiguredSlots([old])
        dailyLock(engine, old)
        XCTAssertFalse(engine.isSlotAvailable(id))

        engine.syncConfiguredSlots([slot(id: id, model: ModelCatalog.geminiFastLite)])
        XCTAssertTrue(engine.isSlotAvailable(id), "saving a new model must lift the old model's cooldown")
    }

    func testChangingKeyClearsDailyLockout() {
        let engine = QuotaEngine(persistsLedger: false)
        let id = UUID()
        let candidate = slot(id: id, model: ModelCatalog.geminiFastLite)
        engine.syncConfiguredSlots([candidate])
        dailyLock(engine, candidate)
        XCTAssertFalse(engine.isSlotAvailable(id))

        engine.syncConfiguredSlots([slot(id: id, model: ModelCatalog.geminiFastLite, key: "k2")])
        XCTAssertTrue(engine.isSlotAvailable(id))
    }

    func testManualResetClearsAllCooldowns() {
        let engine = QuotaEngine(persistsLedger: false)
        let a = slot(id: UUID(), model: ModelCatalog.geminiFastLite)
        let b = slot(id: UUID(), model: ModelCatalog.geminiFlash, key: "k2")
        engine.syncConfiguredSlots([a, b])
        dailyLock(engine, a)
        engine.recordRateLimitOrBusy(for: b, statusCode: 429, headers: ["retry-after": "30"], errorBody: nil, errorMessage: nil)
        XCTAssertFalse(engine.isSlotAvailable(a.id))
        XCTAssertFalse(engine.isSlotAvailable(b.id))

        engine.resetAllCooldowns()
        XCTAssertTrue(engine.isSlotAvailable(a.id))
        XCTAssertTrue(engine.isSlotAvailable(b.id))
        XCTAssertNil(engine.liveFailoverStatus)
    }
}
