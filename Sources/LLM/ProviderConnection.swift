import Foundation

/// A connected provider account (one API key / endpoint) whose models are discovered automatically.
struct ProviderConnection: Codable, Identifiable, Sendable, Equatable {
    let id: UUID
    var provider: AppState.Provider
    var name: String
    var baseURL: String
    var isEnabled: Bool
    var models: [DiscoveredModel]
    var lastRefreshedAt: Date?
    var lastError: String?

    var keyAccount: String { "connection_key_\(id.uuidString)" }

    var isLocal: Bool {
        let lower = baseURL.lowercased()
        return lower.contains("localhost") || lower.contains("127.0.0.1") || lower.contains("[::1]")
    }
}

/// One model reported by a provider's model-list endpoint, with whatever metadata it exposes.
struct DiscoveredModel: Codable, Identifiable, Sendable, Equatable, Hashable {
    let id: String
    var displayName: String
    var contextWindow: Int?
    /// From provider metadata when available (OpenRouter modalities); nil = unknown, inferred by ModelRanker.
    var acceptsImages: Bool?
    var promptPricePerMillion: Double?
    var isFree: Bool?
}

/// Lists models from each provider's own catalog endpoint, using the user's key (direct HTTPS, BYOK).
enum ModelDiscovery {
    enum DiscoveryError: LocalizedError {
        case http(Int, String)
        case malformed
        case missingKey

        var errorDescription: String? {
            switch self {
            case .http(let status, let message):
                switch status {
                case 401, 403: return "Key rejected (\(status)) — check the API key"
                default: return "HTTP \(status): \(message)"
                }
            case .malformed:
                return "Unexpected model-list response"
            case .missingKey:
                return "Enter an API key"
            }
        }
    }

    static func discover(provider: AppState.Provider, baseURL: String, apiKey: String) async throws -> [DiscoveredModel] {
        let base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let isLocal = base.contains("localhost") || base.contains("127.0.0.1")
        if key.isEmpty && !isLocal {
            throw DiscoveryError.missingKey
        }

        switch provider {
        case .gemini:
            return try await discoverGemini(base: base, key: key)
        case .anthropic:
            return try await discoverAnthropic(base: base, key: key)
        case .groq, .openRouter, .openAICompatible:
            return try await discoverOpenAIStyle(base: base, key: key, provider: provider)
        }
    }

    private static func getJSON(_ url: URL, headers: [String: String]) async throws -> Any {
        var request = URLRequest(url: url, timeoutInterval: 15)
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
                .flatMap { json -> String? in
                    if let error = json["error"] as? [String: Any] { return error["message"] as? String }
                    return json["error"] as? String
                }
                ?? HTTPURLResponse.localizedString(forStatusCode: status)
            throw DiscoveryError.http(status, message)
        }
        return try JSONSerialization.jsonObject(with: data)
    }

    private static func discoverGemini(base: String, key: String) async throws -> [DiscoveredModel] {
        var models: [DiscoveredModel] = []
        var pageToken: String?
        repeat {
            var components = URLComponents(string: "\(base)/models")
            var items = [URLQueryItem(name: "pageSize", value: "1000")]
            if let pageToken { items.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            components?.queryItems = items
            guard let url = components?.url else { throw DiscoveryError.malformed }
            guard let json = try await getJSON(url, headers: ["x-goog-api-key": key]) as? [String: Any] else {
                throw DiscoveryError.malformed
            }
            for item in json["models"] as? [[String: Any]] ?? [] {
                guard let name = item["name"] as? String else { continue }
                let methods = item["supportedGenerationMethods"] as? [String] ?? []
                guard methods.contains("generateContent") else { continue }
                let id = name.hasPrefix("models/") ? String(name.dropFirst(7)) : name
                models.append(DiscoveredModel(
                    id: id,
                    displayName: item["displayName"] as? String ?? id,
                    contextWindow: item["inputTokenLimit"] as? Int,
                    acceptsImages: nil,
                    promptPricePerMillion: nil,
                    isFree: nil
                ))
            }
            pageToken = json["nextPageToken"] as? String
        } while pageToken?.isEmpty == false
        return models
    }

    private static func discoverAnthropic(base: String, key: String) async throws -> [DiscoveredModel] {
        guard let url = URL(string: "\(base)/models?limit=100") else { throw DiscoveryError.malformed }
        guard let json = try await getJSON(url, headers: ["x-api-key": key, "anthropic-version": "2023-06-01"]) as? [String: Any] else {
            throw DiscoveryError.malformed
        }
        return (json["data"] as? [[String: Any]] ?? []).compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            return DiscoveredModel(id: id, displayName: item["display_name"] as? String ?? id, contextWindow: nil, acceptsImages: true)
        }
    }

    private static func discoverOpenAIStyle(base: String, key: String, provider: AppState.Provider) async throws -> [DiscoveredModel] {
        guard let url = URL(string: "\(base)/models") else { throw DiscoveryError.malformed }
        var headers: [String: String] = [:]
        if !key.isEmpty { headers["Authorization"] = "Bearer \(key)" }
        guard let json = try await getJSON(url, headers: headers) as? [String: Any] else {
            throw DiscoveryError.malformed
        }
        return (json["data"] as? [[String: Any]] ?? []).compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            if let active = item["active"] as? Bool, !active { return nil }
            var model = DiscoveredModel(
                id: id,
                displayName: item["name"] as? String ?? id,
                contextWindow: item["context_length"] as? Int ?? item["context_window"] as? Int
            )
            if let architecture = item["architecture"] as? [String: Any],
               let modalities = architecture["input_modalities"] as? [String] {
                model.acceptsImages = modalities.contains("image")
            }
            if let pricing = item["pricing"] as? [String: Any],
               let promptText = pricing["prompt"] as? String,
               let perToken = Double(promptText) {
                model.promptPricePerMillion = perToken * 1_000_000
                model.isFree = perToken == 0
            }
            if id.hasSuffix(":free") {
                model.isFree = true
            }
            return model
        }
    }
}
