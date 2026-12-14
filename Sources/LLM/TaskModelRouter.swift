import Foundation

/// Picks the model tier per task: quick MCQ / short answers go to fast, cheap models to save quota; code and
/// self-heal repairs go to the strongest coding model, falling back down the chain.
enum TaskModelRouter {
    enum Tier: Sendable, Equatable {
        case fast
        case coding
    }

    nonisolated static let codingGeminiChain = ["gemini-4-hydrogen", "gemini-3.8-flash", "gemini-3.5-flash-lite"]
    nonisolated static let fastGeminiModel = "gemini-3.5-flash-lite"

    nonisolated static func tier(for task: ScreenTask) -> Tier {
        task.isCoding ? .coding : .fast
    }

    /// Returns the slots in the order to try for `tier`. Google Gemini keys gain derived slots for the tier's
    /// preferred models; they reuse the same slot id, so quota and cooldowns stay shared with that key.
    nonisolated static func route(_ slots: [LLMRouter.SlotCandidate], tier: Tier) -> [LLMRouter.SlotCandidate] {
        let enabled = slots.filter(\.isEnabled)
        guard !enabled.isEmpty else { return slots }
        var routed: [LLMRouter.SlotCandidate] = []
        let geminiKeySlot = enabled.first { $0.provider == .gemini && !$0.apiKey.isEmpty }

        switch tier {
        case .coding:
            if let gemini = geminiKeySlot {
                routed.append(derived(from: gemini, model: codingGeminiChain[0], fallback: codingGeminiChain[1]))
                routed.append(derived(from: gemini, model: codingGeminiChain[2], fallback: ""))
            }
            routed += stableSorted(enabled) { codingScore($0.modelName) }
        case .fast:
            if let gemini = geminiKeySlot {
                routed.append(derived(from: gemini, model: fastGeminiModel, fallback: gemini.modelName))
            }
            routed += stableSorted(enabled) { speedScore($0.modelName) }
        }

        var seen = Set<String>()
        return routed.filter { seen.insert("\($0.id)|\($0.modelName.lowercased())").inserted }
    }

    nonisolated static func codingScore(_ model: String) -> Int {
        let name = model.lowercased()
        if name.contains("gemini-4") { return 100 }
        if name.contains("coder") || name.contains("codestral") || name.contains("devstral") { return 90 }
        if name.contains("claude") || name.contains("gpt-5") || name.contains("pro") { return 85 }
        if name.contains("gpt-oss-120b") || name.contains("deepseek") || name.contains("qwen3") || name.contains("kimi") { return 80 }
        if name.contains("3.8-flash") || name.contains("3.6-flash") { return 75 }
        if name.contains("lite") || name.contains("8b") || name.contains("mini") || name.contains("instant") { return 40 }
        return 60
    }

    nonisolated static func speedScore(_ model: String) -> Int {
        let name = model.lowercased()
        if name.contains("flash-lite") || name.contains("lite") || name.contains("instant") || name.contains("8b") { return 100 }
        if name.contains("flash") || name.contains("mini") || name.contains("20b") || name.contains("haiku") { return 80 }
        if name.contains("pro") || name.contains("opus") || name.contains("120b") { return 40 }
        return 60
    }

    private nonisolated static func derived(from slot: LLMRouter.SlotCandidate, model: String, fallback: String) -> LLMRouter.SlotCandidate {
        LLMRouter.SlotCandidate(
            id: slot.id,
            name: "\(slot.name) · \(AppState.friendlyModelDisplayName(model))",
            provider: slot.provider,
            baseURL: slot.baseURL,
            modelName: model,
            fallbackModelName: fallback == model ? "" : fallback,
            apiKey: slot.apiKey,
            isEnabled: true,
            dailyRequestCap: slot.dailyRequestCap
        )
    }

    private nonisolated static func stableSorted(
        _ slots: [LLMRouter.SlotCandidate],
        by score: (LLMRouter.SlotCandidate) -> Int
    ) -> [LLMRouter.SlotCandidate] {
        slots.enumerated()
            .sorted { lhs, rhs in
                let a = score(lhs.element), b = score(rhs.element)
                return a != b ? a > b : lhs.offset < rhs.offset
            }
            .map(\.element)
    }
}
