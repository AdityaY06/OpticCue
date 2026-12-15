import XCTest
@testable import OpticCue

final class ModelHealthTests: XCTestCase {
    private func makeStore() -> ModelHealthStore {
        let suite = "opticcue.tests.health.\(UUID().uuidString)"
        return ModelHealthStore(defaults: UserDefaults(suiteName: suite)!)
    }

    func testClassifiesGeminiFailures() {
        XCTAssertEqual(ModelHealthStore.classify(statusCode: 429, message: "You exceeded your current quota, please check your plan and billing details.", timedOut: false), .noQuota)
        XCTAssertEqual(ModelHealthStore.classify(statusCode: 429, message: "Resource has been exhausted (e.g. check quota).", timedOut: false), .rateLimited)
        XCTAssertEqual(ModelHealthStore.classify(statusCode: 503, message: "This model is currently experiencing high demand.", timedOut: false), .overloaded)
        XCTAssertEqual(ModelHealthStore.classify(statusCode: 404, message: "models/gemini-2.5-flash is no longer available to new users", timedOut: false), .unavailable)
        XCTAssertEqual(ModelHealthStore.classify(statusCode: 400, message: "API key not valid. Please pass a valid API key.", timedOut: false), .authFailed)
        XCTAssertEqual(ModelHealthStore.classify(statusCode: nil, message: "", timedOut: true), .timeout)
        XCTAssertNil(ModelHealthStore.classify(statusCode: 400, message: "Invalid JSON payload received.", timedOut: false))
    }

    func testFailedModelIsSkippedAndSuccessRestoresIt() {
        let store = makeStore()
        let url = "https://generativelanguage.googleapis.com/v1beta"
        XCTAssertTrue(store.isUsable(apiKey: "k1", baseURL: url, model: "gemini-4-carbon"), "untested models are tried")
        store.recordFailure(apiKey: "k1", baseURL: url, model: "gemini-4-carbon", statusCode: 429, message: "You exceeded your current quota")
        XCTAssertFalse(store.isUsable(apiKey: "k1", baseURL: url, model: "gemini-4-carbon"))
        XCTAssertTrue(store.isUsable(apiKey: "k2", baseURL: url, model: "gemini-4-carbon"), "health is per key")
        store.recordSuccess(apiKey: "k1", baseURL: url, model: "gemini-4-carbon", latencyMs: 600)
        XCTAssertTrue(store.isUsable(apiKey: "k1", baseURL: url, model: "gemini-4-carbon"))
        XCTAssertEqual(store.rank(apiKey: "k1", baseURL: url, model: "gemini-4-carbon"), 0)
    }

    func testStaleFailureExpires() {
        let record = ModelHealthStore.Record(status: .overloaded, latencyMs: nil, checkedAt: Date().addingTimeInterval(-3600), detail: "")
        XCTAssertFalse(record.isFresh())
        let fresh = ModelHealthStore.Record(status: .noQuota, latencyMs: nil, checkedAt: Date().addingTimeInterval(-60), detail: "")
        XCTAssertTrue(fresh.isFresh())
    }

    func testFingerprintNeverContainsTheKey() {
        let key = "opticcue-test-key-not-real-0000000000"
        let fingerprint = ModelHealthStore.fingerprint(key)
        XCTAssertFalse(fingerprint.contains("opticcue"))
        XCTAssertEqual(fingerprint.count, 16)
        XCTAssertEqual(ModelHealthStore.fingerprint(""), "nokey")
    }

    func testRankerPutsWorkingModelFirstAndDropsBrokenOnes() {
        let connectionID = UUID()
        let models = ["gemini-4-hydrogen", "gemini-4-carbon", "gemini-3.5-flash-lite"].map {
            DiscoveredModel(id: $0, displayName: $0, contextWindow: nil, acceptsImages: true, promptPricePerMillion: nil, isFree: true)
        }
        let connection = ProviderConnection(
            id: connectionID, provider: .gemini, name: "Gemini", baseURL: "https://generativelanguage.googleapis.com/v1beta",
            isEnabled: true, models: models, lastRefreshedAt: Date(), lastError: nil
        )
        let unhealthy: Set<String> = ["gemini-4-hydrogen", "gemini-4-carbon"]
        let ranked = ModelRanker.arrange(
            connections: [connection], strategy: .costSaver, preferVision: true, requireVision: false,
            freeOnly: false, perConnection: 3, maxSlots: 3,
            health: { _, model in unhealthy.contains(model) ? (3, Int.max) : (0, 700) }
        )
        XCTAssertEqual(ranked.first?.model.id, "gemini-3.5-flash-lite")
        XCTAssertEqual(ranked.count, 1, "known-broken models are dropped while a working one exists")

        let allBroken = ModelRanker.arrange(
            connections: [connection], strategy: .costSaver, preferVision: true, requireVision: false,
            freeOnly: false, perConnection: 3, maxSlots: 3,
            health: { _, _ in (3, Int.max) }
        )
        XCTAssertEqual(allBroken.count, 3, "if everything failed, keep them all so a retry can still happen")
    }
}
