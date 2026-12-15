import CryptoKit
import Foundation

/// Remembers which models actually answer for each API key, so the waterfall's default is always a model that
/// works, not just the one that ranks best on paper. Fed by live probes and by every real request.
final class ModelHealthStore: @unchecked Sendable {
    static let shared = ModelHealthStore()
    static let didChangeNotification = Notification.Name("OpticCueModelHealthDidChange")
    /// Posted when a model that was in use becomes unusable (the waterfall should be re-arranged).
    static let didDemoteNotification = Notification.Name("OpticCueModelHealthDidDemote")

    enum Status: String, Codable, Sendable {
        case ok
        case slow
        case overloaded
        case rateLimited
        case noQuota
        case unavailable
        case authFailed
        case timeout

        var isUsable: Bool { self == .ok || self == .slow }

        /// How long a result is trusted before the model is tried again.
        var lifetime: TimeInterval {
            switch self {
            case .ok: return 24 * 3600
            case .slow: return 6 * 3600
            case .overloaded: return 20 * 60
            case .rateLimited: return 5 * 60
            case .timeout: return 45 * 60
            case .noQuota: return 12 * 3600
            case .unavailable: return 7 * 24 * 3600
            case .authFailed: return 7 * 24 * 3600
            }
        }

        var label: String {
            switch self {
            case .ok: return "Working"
            case .slow: return "Slow"
            case .overloaded: return "Busy"
            case .rateLimited: return "Rate limited"
            case .noQuota: return "No free quota"
            case .unavailable: return "Unavailable"
            case .authFailed: return "Key rejected"
            case .timeout: return "Timed out"
            }
        }
    }

    struct Record: Codable, Sendable, Equatable {
        var status: Status
        var latencyMs: Int?
        var checkedAt: Date
        var detail: String

        func isFresh(now: Date = Date()) -> Bool {
            now.timeIntervalSince(checkedAt) < status.lifetime
        }
    }

    nonisolated static let slowThresholdMs = 9_000
    private static let defaultsKey = "opticcue.modelHealth.v1"

    private let lock = NSLock()
    private var records: [String: Record]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([String: Record].self, from: data) {
            records = decoded
        } else {
            records = [:]
        }
    }

    // MARK: Keys

    nonisolated static func fingerprint(_ apiKey: String) -> String {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "nokey" }
        return SHA256.hash(data: Data(trimmed.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func key(apiKey: String, baseURL: String, model: String) -> String {
        let host = URL(string: baseURL)?.host?.lowercased() ?? baseURL.lowercased()
        return "\(fingerprint(apiKey))|\(host)|\(model.lowercased())"
    }

    // MARK: Reading

    func record(apiKey: String, baseURL: String, model: String) -> Record? {
        lock.lock()
        defer { lock.unlock() }
        guard let record = records[Self.key(apiKey: apiKey, baseURL: baseURL, model: model)], record.isFresh() else { return nil }
        return record
    }

    /// Unknown models count as usable; known failures are skipped until their result expires.
    func isUsable(apiKey: String, baseURL: String, model: String) -> Bool {
        record(apiKey: apiKey, baseURL: baseURL, model: model)?.status.isUsable ?? true
    }

    func isUsable(_ slot: LLMRouter.SlotCandidate, model: String? = nil) -> Bool {
        isUsable(apiKey: slot.apiKey, baseURL: slot.baseURL, model: model ?? slot.modelName)
    }

    // MARK: Writing

    func update(apiKey: String, baseURL: String, model: String, record newRecord: Record) {
        let key = Self.key(apiKey: apiKey, baseURL: baseURL, model: model)
        lock.lock()
        let previous = records[key]
        records[key] = newRecord
        let snapshot = records
        lock.unlock()

        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
        let demoted = (previous?.status.isUsable ?? true) && !newRecord.status.isUsable
        let statusChanged = previous?.status != newRecord.status
        guard statusChanged || demoted else { return }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
            if demoted {
                NotificationCenter.default.post(name: Self.didDemoteNotification, object: nil)
            }
        }
    }

    func recordSuccess(apiKey: String, baseURL: String, model: String, latencyMs: Int) {
        let status: Status = latencyMs > Self.slowThresholdMs ? .slow : .ok
        update(apiKey: apiKey, baseURL: baseURL, model: model, record: Record(status: status, latencyMs: latencyMs, checkedAt: Date(), detail: ""))
    }

    func recordFailure(apiKey: String, baseURL: String, model: String, statusCode: Int?, message: String, timedOut: Bool = false) {
        guard let status = Self.classify(statusCode: statusCode, message: message, timedOut: timedOut) else { return }
        update(apiKey: apiKey, baseURL: baseURL, model: model, record: Record(status: status, latencyMs: nil, checkedAt: Date(), detail: String(message.prefix(160))))
    }

    /// Maps an HTTP failure to a health status; nil for errors that say nothing about the model (e.g. bad JSON).
    nonisolated static func classify(statusCode: Int?, message: String, timedOut: Bool) -> Status? {
        if timedOut { return .timeout }
        let lower = message.lowercased()
        guard let statusCode else { return nil }
        switch statusCode {
        case 200..<300:
            return .ok
        case 429:
            if lower.contains("exceeded your current quota") || lower.contains("limit: 0") || lower.contains("billing")
                || lower.contains("free tier") || lower.contains("insufficient") || lower.contains("credits") {
                return .noQuota
            }
            return .rateLimited
        case 500, 502, 503, 504, 529:
            return .overloaded
        case 401:
            return .authFailed
        case 402:
            return .noQuota
        case 403:
            if lower.contains("billing") || lower.contains("quota") { return .noQuota }
            if lower.contains("api key") || lower.contains("api_key") || lower.contains("unauthenticated") { return .authFailed }
            return .unavailable
        case 404, 410:
            return .unavailable
        case 400:
            let modelProblem = ["not found", "not supported", "no longer available", "does not exist", "unknown model",
                                "invalid model", "model_not_found", "decommissioned", "deprecated", "not available"]
            if modelProblem.contains(where: lower.contains) { return .unavailable }
            if lower.contains("api key not valid") || lower.contains("api_key_invalid") { return .authFailed }
            return nil
        default:
            return nil
        }
    }

    /// Sorting key: verified-working first (fastest first), then untested, then known-bad.
    func rank(apiKey: String, baseURL: String, model: String) -> Int {
        guard let record = record(apiKey: apiKey, baseURL: baseURL, model: model) else { return 1 }
        switch record.status {
        case .ok: return 0
        case .slow: return 2
        default: return 3
        }
    }

    func latency(apiKey: String, baseURL: String, model: String) -> Int {
        record(apiKey: apiKey, baseURL: baseURL, model: model)?.latencyMs ?? Int.max
    }

    func removeAll() {
        lock.lock()
        records = [:]
        lock.unlock()
        defaults.removeObject(forKey: Self.defaultsKey)
    }
}

/// Sends a tiny request to each candidate model and records whether, and how fast, it answers.
enum ModelProbe {
    nonisolated static let timeout: TimeInterval = 12
    nonisolated static let maxConcurrent = 4

    struct Outcome: Sendable, Equatable {
        let model: String
        let status: ModelHealthStore.Status
        let latencyMs: Int?
    }

    static func probe(
        provider: AppState.Provider,
        baseURL: String,
        apiKey: String,
        models: [String],
        store: ModelHealthStore = .shared
    ) async -> [Outcome] {
        var outcomes: [Outcome] = []
        var queue = models[...]
        await withTaskGroup(of: Outcome.self) { group in
            func launchNext() {
                guard let model = queue.popFirst() else { return }
                group.addTask { await probeOne(provider: provider, baseURL: baseURL, apiKey: apiKey, model: model, store: store) }
            }
            for _ in 0..<maxConcurrent { launchNext() }
            for await outcome in group {
                outcomes.append(outcome)
                launchNext()
            }
        }
        return models.compactMap { model in outcomes.first { $0.model == model } }
    }

    static func probeOne(
        provider: AppState.Provider,
        baseURL: String,
        apiKey: String,
        model: String,
        store: ModelHealthStore
    ) async -> Outcome {
        guard let request = makeRequest(provider: provider, baseURL: baseURL, apiKey: apiKey, model: model) else {
            return Outcome(model: model, status: .unavailable, latencyMs: nil)
        }
        let start = Date()
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            let latency = Int(Date().timeIntervalSince(start) * 1000)
            if (200..<300).contains(code) {
                store.recordSuccess(apiKey: apiKey, baseURL: baseURL, model: model, latencyMs: latency)
                return Outcome(model: model, status: latency > ModelHealthStore.slowThresholdMs ? .slow : .ok, latencyMs: latency)
            }
            let message = errorMessage(from: data)
            store.recordFailure(apiKey: apiKey, baseURL: baseURL, model: model, statusCode: code, message: message)
            return Outcome(model: model, status: ModelHealthStore.classify(statusCode: code, message: message, timedOut: false) ?? .unavailable, latencyMs: nil)
        } catch {
            let timedOut = (error as? URLError)?.code == .timedOut
            if timedOut {
                store.recordFailure(apiKey: apiKey, baseURL: baseURL, model: model, statusCode: nil, message: "Timed out", timedOut: true)
            }
            return Outcome(model: model, status: timedOut ? .timeout : .unavailable, latencyMs: nil)
        }
    }

    static func makeRequest(provider: AppState.Provider, baseURL: String, apiKey: String, model: String) -> URLRequest? {
        let trimmedBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        var request: URLRequest
        let body: [String: Any]
        switch provider {
        case .gemini:
            guard let url = URL(string: "\(trimmedBase)/models/\(model):generateContent") else { return nil }
            request = URLRequest(url: url)
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            body = [
                "contents": [["role": "user", "parts": [["text": "Reply with the single word OK."]]]],
                "generationConfig": ["maxOutputTokens": 16]
            ]
        case .anthropic:
            guard let url = URL(string: "\(trimmedBase)/messages") else { return nil }
            request = URLRequest(url: url)
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body = ["model": model, "max_tokens": 8, "messages": [["role": "user", "content": "Reply with OK."]]]
        case .groq, .openRouter, .openAICompatible:
            guard let url = URL(string: "\(trimmedBase)/chat/completions") else { return nil }
            request = URLRequest(url: url)
            if !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
            body = ["model": model, "max_tokens": 8, "messages": [["role": "user", "content": "Reply with OK."]]]
        }
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return request
    }

    nonisolated static func errorMessage(from data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let error = object["error"] as? [String: Any], let message = error["message"] as? String { return message }
            if let message = object["error"] as? String { return message }
            if let message = object["message"] as? String { return message }
        }
        return String(data: data.prefix(300), encoding: .utf8) ?? ""
    }
}
