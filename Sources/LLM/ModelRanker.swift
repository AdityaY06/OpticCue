import Foundation

/// Estimates each model's competence, speed and vision support, then orders every connected model into
/// a failover waterfall. Known models use curated scores; unknown ones are inferred from their names
/// and provider metadata (parameter count, "pro"/"flash"/"mini" tiers, modalities, pricing).
enum ModelRanker {
    enum Strategy: String, CaseIterable, Identifiable, Codable, Sendable {
        case accuracy
        case balanced
        case speed
        case costSaver

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .accuracy: return "Most Accurate"
            case .balanced: return "Balanced"
            case .speed: return "Fastest"
            case .costSaver: return "Free / Cheapest First"
            }
        }

        var detail: String {
            switch self {
            case .accuracy: return "Strongest reasoning models lead; fast models catch failures."
            case .balanced: return "Good accuracy with low latency for timed quizzes."
            case .speed: return "Lowest latency first (Groq LPU, Flash-Lite, small models)."
            case .costSaver: return "Free tiers and local models first, paid models as backup."
            }
        }
    }

    struct Capability: Sendable, Equatable {
        /// 0–10 reasoning / answer quality.
        let quality: Double
        /// 0–10 response speed.
        let speed: Double
        let vision: Bool
        let isFreeOrLocal: Bool
        let isChatModel: Bool
        let source: String

        var qualityStars: Int { max(1, min(5, Int((quality / 2).rounded()))) }
        var speedBolts: Int { max(1, min(5, Int((speed / 2).rounded()))) }
    }

    struct RankedModel: Sendable, Identifiable, Equatable {
        var id: String { "\(connectionID.uuidString)|\(model.id)" }
        let connectionID: UUID
        let connectionName: String
        let provider: AppState.Provider
        let baseURL: String
        let model: DiscoveredModel
        let capability: Capability
        let score: Double
    }

    // MARK: - Capability estimation

    private struct Known {
        let quality: Double
        let speed: Double
        let vision: Bool
    }

    /// Curated December 2026 scores; matched by longest prefix after stripping provider prefixes.
    private static let known: [(prefix: String, Known)] = [
        ("gemini-4-hydrogen", Known(quality: 9.4, speed: 7.0, vision: true)),
        ("gemini-3.8-flash", Known(quality: 8.6, speed: 8.2, vision: true)),
        ("gemini-3.5-flash-lite", Known(quality: 7.2, speed: 9.4, vision: true)),
        ("gemini-3.1-flash-lite", Known(quality: 6.6, speed: 9.4, vision: true)),
        ("gemini-2.5-flash-lite", Known(quality: 5.8, speed: 9.2, vision: true)),
        ("qwen3.8-27b", Known(quality: 7.6, speed: 9.0, vision: false)),
        ("gpt-oss-120b", Known(quality: 8.0, speed: 8.6, vision: false)),
        ("gpt-oss-20b", Known(quality: 6.6, speed: 9.6, vision: false)),
        ("llama-3.3-70b", Known(quality: 7.0, speed: 8.6, vision: false)),
        ("llama-3.1-8b", Known(quality: 5.0, speed: 9.8, vision: false)),
        ("claude-opus", Known(quality: 9.6, speed: 5.0, vision: true)),
        ("claude-sonnet", Known(quality: 9.1, speed: 6.5, vision: true)),
        ("claude-haiku", Known(quality: 7.6, speed: 8.6, vision: true)),
        ("gpt-4o-mini", Known(quality: 6.4, speed: 8.4, vision: true)),
        ("gpt-4o", Known(quality: 8.0, speed: 7.0, vision: true)),
        ("gemma4:31b", Known(quality: 8.0, speed: 3.5, vision: true)),
        ("gemma4:26b", Known(quality: 7.8, speed: 5.5, vision: true)),
        ("gemma4:12b", Known(quality: 7.2, speed: 5.5, vision: true)),
        ("gemma4:e4b", Known(quality: 6.6, speed: 6.5, vision: true)),
        ("gemma4:e2b", Known(quality: 5.8, speed: 7.5, vision: true)),
        ("gemma3:27b", Known(quality: 7.2, speed: 3.5, vision: true)),
        ("gemma3:12b", Known(quality: 6.4, speed: 5.0, vision: true)),
        ("gemma3:4b", Known(quality: 5.2, speed: 7.0, vision: true)),
        ("gemma3:1b", Known(quality: 3.2, speed: 8.5, vision: false)),
    ]

    private static let nonChatMarkers = [
        "embed", "embedding", "tts", "whisper", "transcribe", "audio", "speech", "imagen", "veo", "dall-e",
        "image-generation", "-image", "guard", "moderation", "rerank", "aqa", "live", "computer-use",
        "robotics", "orpheus", "playai", "distil-whisper", "learnlm", "safety", "prompt-guard", "lyria",
    ]

    private static let visionMarkers = [
        "gemini", "gpt-4o", "gpt-4.1", "gpt-5", "claude", "gemma3:4", "gemma3:12", "gemma3:27", "gemma4",
        "llava", "vision", "-vl", "pixtral", "mistral-medium", "mistral-small", "llama-4", "llama4", "qwen2.5-vl", "qwen3-vl", "minicpm-v", "moondream",
    ]

    /// True when calls cost nothing: on-device, OpenRouter ":free", or a provider whose keys carry a permanent
    /// free tier (Gemini, Groq's gpt-oss/Qwen models — Llama left Groq's free plan — and Mistral's Experiment tier).
    static func isFreeTier(model: DiscoveredModel, provider: AppState.Provider, baseURL: String, isLocal: Bool) -> Bool {
        let lower = model.id.lowercased()
        let host = baseURL.lowercased()
        if isLocal || model.isFree == true || lower.hasSuffix(":free") { return true }
        if host.contains("127.0.0.1") || host.contains("localhost") { return true }
        switch provider {
        case .gemini:
            return true
        case .groq:
            return !lower.contains("llama")
        case .openAICompatible:
            return host.contains("api.mistral.ai")
        case .openRouter, .anthropic:
            return false
        }
    }

    static func capability(for model: DiscoveredModel, provider: AppState.Provider, isLocal: Bool, baseURL: String = "") -> Capability {
        let lower = model.id.lowercased()
        let bare = lower.split(separator: "/").last.map(String.init) ?? lower

        if nonChatMarkers.contains(where: { lower.contains($0) }) {
            return Capability(quality: 0, speed: 0, vision: false, isFreeOrLocal: isLocal, isChatModel: false, source: "excluded")
        }

        let free = isFreeTier(model: model, provider: provider, baseURL: baseURL, isLocal: isLocal)

        if let match = known
            .filter({ bare.hasPrefix($0.prefix) || lower.hasPrefix($0.prefix) })
            .max(by: { $0.prefix.count < $1.prefix.count }) {
            var speed = match.1.speed
            if provider == .groq { speed = min(10, speed + 0.5) }
            if provider == .openRouter { speed = max(0, speed - 0.6) }
            let stability = (lower.contains("preview") || lower.contains("-exp")) ? -0.3 : 0
            return Capability(
                quality: match.1.quality + stability,
                speed: speed,
                vision: model.acceptsImages ?? match.1.vision,
                isFreeOrLocal: free,
                isChatModel: true,
                source: "curated"
            )
        }

        // Heuristic inference.
        var quality = 5.5
        var speed = 6.5
        if let billions = parameterBillions(in: bare) {
            quality = min(9, 3.2 + log2(max(1, billions)) * 0.85)
            speed = max(2, 9.5 - log2(max(1, billions)) * 0.9)
        }
        let strongTier = ["pro", "opus", "ultra", "large", "max", "o3", "o4", "reasoner", "thinking", "-r1", "-r2", "-r3"]
        let fastTier = ["flash", "haiku", "mini", "small", "lite", "nano", "instant", "turbo", "fast", "8b", "7b", "3b", "1b"]
        if strongTier.contains(where: { bare.contains($0) }) {
            quality += 1.6
            speed -= 1.8
        }
        if fastTier.contains(where: { bare.contains($0) }) {
            speed += 1.8
            quality -= 0.6
        }
        if let version = geminiVersion(in: bare) {
            quality += (version - 2.5) * 0.6
        }
        if lower.contains("preview") || lower.contains("-exp") {
            quality -= 0.4
        }
        if provider == .groq { speed += 1.2 }
        if isLocal { speed -= 1.0 }

        let vision = model.acceptsImages ?? visionMarkers.contains { lower.contains($0) }
        return Capability(
            quality: min(10, max(1, quality)),
            speed: min(10, max(1, speed)),
            vision: vision,
            isFreeOrLocal: free,
            isChatModel: true,
            source: "inferred"
        )
    }

    private static func parameterBillions(in name: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: #"(?:^|[^a-z0-9])e?(\d+(?:\.\d+)?)b(?:[^a-z]|$)"#) else { return nil }
        let range = NSRange(name.startIndex..., in: name)
        guard let match = regex.firstMatch(in: name, range: range),
              let numberRange = Range(match.range(at: 1), in: name)
        else {
            return nil
        }
        return Double(name[numberRange])
    }

    private static func geminiVersion(in name: String) -> Double? {
        guard name.hasPrefix("gemini-") else { return nil }
        let rest = name.dropFirst(7)
        return Double(rest.prefix { $0.isNumber || $0 == "." })
    }

    // MARK: - Scoring & arrangement

    static func score(_ capability: Capability, strategy: Strategy, preferVision: Bool) -> Double {
        let visionBonus = preferVision && capability.vision ? 1.0 : 0
        switch strategy {
        case .accuracy:
            return capability.quality * 1.0 + capability.speed * 0.15 + visionBonus * 1.5
        case .balanced:
            return capability.quality * 0.6 + capability.speed * 0.4 + visionBonus * 1.0
        case .speed:
            return capability.quality * 0.3 + capability.speed * 0.7 + visionBonus * 0.5
        case .costSaver:
            return capability.quality * 0.5 + capability.speed * 0.3 + visionBonus * 0.8
                + (capability.isFreeOrLocal ? 3 : 0)
        }
    }

    /// Ranks every chat model across connections, keeps the best `perConnection` from each, and interleaves
    /// providers so one provider's outage or 429 is followed by a different provider.
    static func arrange(
        connections: [ProviderConnection],
        strategy: Strategy,
        preferVision: Bool,
        requireVision: Bool,
        freeOnly: Bool = false,
        perConnection: Int,
        maxSlots: Int,
        health: ((UUID, String) -> (rank: Int, latencyMs: Int))? = nil
    ) -> [RankedModel] {
        // Live health decides first: verified-working models (fastest first) beat untested ones, and models that
        // failed for this key (no free quota, removed, overloaded) are dropped while any alternative exists.
        func priority(_ item: RankedModel) -> Double {
            guard let health else { return item.score }
            let state = health(item.connectionID, item.model.id)
            let tierBonus: Double
            switch state.rank {
            case 0: tierBonus = 1000
            case 1: tierBonus = 0
            case 2: tierBonus = -300
            default: tierBonus = -2000
            }
            let latencyPenalty = state.latencyMs == Int.max ? 0 : Double(min(state.latencyMs, 20_000)) / 1000.0
            return item.score + tierBonus - latencyPenalty
        }
        var pools: [[RankedModel]] = []
        for connection in connections where connection.isEnabled {
            let ranked = connection.models.compactMap { model -> RankedModel? in
                let capability = capability(for: model, provider: connection.provider, isLocal: connection.isLocal, baseURL: connection.baseURL)
                guard capability.isChatModel else { return nil }
                if requireVision && !capability.vision { return nil }
                if freeOnly && !capability.isFreeOrLocal { return nil }
                return RankedModel(
                    connectionID: connection.id,
                    connectionName: connection.name,
                    provider: connection.provider,
                    baseURL: connection.baseURL,
                    model: model,
                    capability: capability,
                    score: score(capability, strategy: strategy, preferVision: preferVision)
                )
            }
            .sorted { priority($0) > priority($1) }
            let healthy = health == nil ? ranked : ranked.filter { health!($0.connectionID, $0.model.id).rank < 3 }
            let usable = healthy.isEmpty ? ranked : healthy
            if !usable.isEmpty {
                pools.append(Array(usable.prefix(max(1, perConnection))))
            }
        }

        var remaining = pools.flatMap { $0 }.sorted { priority($0) > priority($1) }
        var ordered: [RankedModel] = []
        while !remaining.isEmpty && ordered.count < maxSlots {
            let best = remaining[0]
            var pickIndex = 0
            // Prefer a different provider than the previous slot if it is within 12% of the best score.
            if let last = ordered.last, best.connectionID == last.connectionID,
               let alternative = remaining.firstIndex(where: {
                   $0.connectionID != last.connectionID && $0.score >= best.score * 0.88 && priority($0) >= priority(best) - 100
               }) {
                pickIndex = alternative
            }
            ordered.append(remaining.remove(at: pickIndex))
        }
        return ordered
    }
}
