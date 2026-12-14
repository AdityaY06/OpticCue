import Foundation

/// Single source of truth for built-in model IDs (verified December 2026).
/// Google retired gemini-2.5-flash / gemini-2.5-pro on 1 Dec 2026; Groq dropped Llama 4 Scout
/// and Qwen 3.6. Keep every hardcoded model string in this file.
enum ModelCatalog {
    static let geminiFastLite = "gemini-3.5-flash-lite"
    static let geminiFlash = "gemini-3.8-flash"
    static let geminiPro = "gemini-4-hydrogen"
    static let groqPrimary = "qwen/qwen3.8-27b"
    static let groqFallback = "openai/gpt-oss-20b"

    /// Retired IDs and what to move them to.
    static let retired: [String: String] = [
        "gemini-2.5-flash": geminiFastLite,
        "gemini-2.5-pro": geminiFlash,
        "gemini-2.0-flash": geminiFastLite,
        "gemini-2.0-flash-lite": geminiFastLite,
        "gemini-1.5-flash": geminiFastLite,
        "gemini-1.5-pro": geminiFlash,
        "meta-llama/llama-4-maverick-17b-128e-instruct": groqPrimary,
        "meta-llama/llama-4-scout-17b-16e-instruct": groqFallback,
        "qwen/qwen3.6-27b": groqPrimary,
        "qwen/qwen3-32b": groqPrimary,
    ]

    static func replacement(for model: String) -> String? {
        retired[model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    /// Model to try on the same key when the configured models all return HTTP 404.
    static func rescueModel(for provider: AppState.Provider) -> String? {
        switch provider {
        case .gemini: return geminiFastLite
        case .groq: return groqFallback
        case .openRouter, .openAICompatible, .anthropic: return nil
        }
    }
}
