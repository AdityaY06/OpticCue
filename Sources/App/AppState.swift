import SwiftUI

@MainActor
final class AppState: ObservableObject {
    enum Mode: String, CaseIterable {
        case setup
        case armed
    }

    enum Provider: String, Codable, CaseIterable, Identifiable, Sendable {
        case gemini
        case groq
        case openRouter
        case openAICompatible
        case anthropic

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .gemini:
                return "Gemini"
            case .groq:
                return "Groq"
            case .openRouter:
                return "OpenRouter"
            case .openAICompatible:
                return "OpenAI-Compatible / Ollama"
            case .anthropic:
                return "Anthropic"
            }
        }

        var shortName: String {
            switch self {
            case .gemini:
                return "Gemini"
            case .groq:
                return "Groq"
            case .openRouter:
                return "OpenRouter"
            case .openAICompatible:
                return "OpenAI / Local"
            case .anthropic:
                return "Anthropic"
            }
        }

        var defaultBaseURL: String {
            switch self {
            case .gemini:
                return "https://generativelanguage.googleapis.com/v1beta"
            case .groq:
                return "https://api.groq.com/openai/v1"
            case .openRouter:
                return "https://openrouter.ai/api/v1"
            case .openAICompatible:
                return "https://api.openai.com/v1"
            case .anthropic:
                return "https://api.anthropic.com/v1"
            }
        }

        var defaultModelName: String {
            switch self {
            case .gemini:
                return "gemini-3.5-flash-lite"
            case .groq:
                return "meta-llama/llama-4-scout-17b-16e-instruct"
            case .openRouter:
                return "google/gemini-2.5-flash-lite"
            case .openAICompatible:
                return "gpt-4o-mini"
            case .anthropic:
                return "claude-haiku-4-5-20251001"
            }
        }

        var defaultFallbackModelName: String {
            switch self {
            case .gemini:
                return "gemini-2.5-flash-lite"
            case .groq, .openRouter, .openAICompatible, .anthropic:
                return ""
            }
        }

        var defaultDailyRequestCap: Int? {
            switch self {
            case .gemini:
                return 1500
            case .groq, .openRouter, .openAICompatible, .anthropic:
                return nil
            }
        }
    }

    enum GroundingMode: String, CaseIterable, Identifiable {
        case auto
        case visionBox
        case localOCR

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .auto:
                return "Auto"
            case .visionBox:
                return "Vision Box"
            case .localOCR:
                return "Local OCR + LLM"
            }
        }
    }

    enum AssistanceMode: String, CaseIterable, Identifiable, Sendable {
        case highlighter
        case autoMCQ
        case autoInput
        case autoPilot

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .highlighter:
                return "Highlighter"
            case .autoMCQ:
                return "Auto-MCQ"
            case .autoInput:
                return "Auto-Input"
            case .autoPilot:
                return "AutoPilot (Smart)"
            }
        }

        var isAutoMode: Bool {
            self != .highlighter
        }
    }

    struct APIPoolProfile: Identifiable, Codable, Sendable, Equatable {
        let id: UUID
        var name: String
        var provider: Provider
        var baseURL: String
        var modelName: String
        var isEnabled: Bool
        var dailyRequestCap: Int?
        var usesDefaultAPIKey: Bool

        var keyAccount: String {
            usesDefaultAPIKey ? AppState.apiKeyAccount : "pool_api_key_\(id.uuidString)"
        }

        init(
            id: UUID = UUID(),
            name: String,
            provider: Provider,
            baseURL: String,
            modelName: String,
            isEnabled: Bool = true,
            dailyRequestCap: Int? = nil,
            usesDefaultAPIKey: Bool = false
        ) {
            self.id = id
            self.name = name
            self.provider = provider
            self.baseURL = baseURL
            self.modelName = modelName
            self.isEnabled = isEnabled
            self.dailyRequestCap = dailyRequestCap
            self.usesDefaultAPIKey = usesDefaultAPIKey
        }

        enum CodingKeys: String, CodingKey {
            case id
            case name
            case provider
            case baseURL
            case modelName
            case isEnabled
            case dailyRequestCap
            case usesDefaultAPIKey
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.id = try container.decode(UUID.self, forKey: .id)
            self.name = try container.decode(String.self, forKey: .name)
            self.provider = try container.decode(Provider.self, forKey: .provider)
            self.baseURL = try container.decode(String.self, forKey: .baseURL)
            self.modelName = try container.decode(String.self, forKey: .modelName)
            self.isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
            self.dailyRequestCap = try container.decodeIfPresent(Int.self, forKey: .dailyRequestCap)
                ?? self.provider.defaultDailyRequestCap
            self.usesDefaultAPIKey = try container.decodeIfPresent(Bool.self, forKey: .usesDefaultAPIKey) ?? false
        }
    }

    nonisolated static let apiKeyAccount = "default_api_key"
    nonisolated static let primarySlotID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    nonisolated static let maxPoolSlots = 4

    private enum DefaultsKey {
        static let provider = "opticcue.provider"
        static let baseURL = "opticcue.baseURL"
        static let modelName = "opticcue.modelName"
        static let fallbackModelName = "opticcue.fallbackModelName"
        static let groundingMode = "opticcue.groundingMode"
        static let assistanceMode = "opticcue.assistanceMode"
        static let fullRowHighlight = "opticcue.fullRowHighlight"
        static let apiPool = "opticcue.apiPool"
        static let primaryDailyRequestCap = "opticcue.primaryDailyRequestCap"
        static let didSeedPrimarySlot = "opticcue.didSeedPrimarySlot"
        static let totalQuestionsOverride = "opticcue.totalQuestionsOverride"
        static let simulateKeystrokes = "opticcue.simulateKeystrokes"
    }

    @Published var mode: Mode = .setup
    @AppStorage(DefaultsKey.provider) var provider: Provider = .gemini {
        willSet {
            objectWillChange.send()
        }
        didSet {
            guard oldValue != provider else { return }
            let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedURL.isEmpty || trimmedURL == oldValue.defaultBaseURL {
                baseURL = provider.defaultBaseURL
            }
            let trimmedModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedModel.isEmpty || trimmedModel == oldValue.defaultModelName {
                modelName = provider.defaultModelName
            }
            let trimmedFallback = fallbackModelName.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedFallback.isEmpty || trimmedFallback == oldValue.defaultFallbackModelName {
                fallbackModelName = provider.defaultFallbackModelName
            }
            if provider == .gemini && primaryDailyRequestCap <= 0 {
                primaryDailyRequestCap = 1500
            }
            syncPrimarySlotFromSettings(createIfEmpty: false)
        }
    }
    @AppStorage(DefaultsKey.baseURL) var baseURL: String = Provider.gemini.defaultBaseURL {
        willSet {
            objectWillChange.send()
        }
        didSet {
            syncPrimarySlotFromSettings(createIfEmpty: false)
        }
    }
    @AppStorage(DefaultsKey.modelName) var modelName: String = "gemini-3.5-flash-lite" {
        willSet {
            objectWillChange.send()
        }
        didSet {
            syncPrimarySlotFromSettings(createIfEmpty: false)
        }
    }
    @AppStorage(DefaultsKey.fallbackModelName) var fallbackModelName: String = "gemini-2.5-flash-lite" {
        willSet {
            objectWillChange.send()
        }
    }
    @AppStorage(DefaultsKey.primaryDailyRequestCap) var primaryDailyRequestCap: Int = 1500 {
        willSet {
            objectWillChange.send()
        }
        didSet {
            syncPrimarySlotFromSettings(createIfEmpty: false)
        }
    }
    @AppStorage(DefaultsKey.groundingMode) var groundingMode: GroundingMode = .auto {
        willSet {
            objectWillChange.send()
        }
    }
    @AppStorage(DefaultsKey.assistanceMode) var assistanceMode: AssistanceMode = .highlighter {
        willSet {
            objectWillChange.send()
        }
    }
    @AppStorage(DefaultsKey.fullRowHighlight) var fullRowHighlight: Bool = true {
        willSet {
            objectWillChange.send()
        }
    }
    @AppStorage(DefaultsKey.totalQuestionsOverride) var totalQuestionsOverrideText: String = "" {
        willSet {
            objectWillChange.send()
        }
    }
    @AppStorage(DefaultsKey.simulateKeystrokes) var simulateKeystrokes: Bool = false {
        willSet {
            objectWillChange.send()
        }
    }
    @Published var apiPool: [APIPoolProfile] = []
    @Published var apiKeyInput: String = ""
    @Published private(set) var hasSavedAPIKey: Bool = false

    /// Normalized `[0, 1]` bounding boxes in top-left origin relative to the overlay frame.
    @Published var highlightRects: [CGRect] = []
    @Published var answerBadgeText: String? = nil
    @Published var errorBadgeText: String? = nil
    @Published var statusMessage: String = "Ready in Setup Mode"
    @Published var isLoading: Bool = false
    @Published var isRetrying: Bool = false
    @Published var isCapturing: Bool = false
    @Published var isAutomationRunning: Bool = false
    @Published var automationProgressText: String? = nil
    @Published var lowConfidenceFlashActive: Bool = false
    @Published var hasScreenRecordingPermission: Bool = ScreenCaptureService.hasPermission()
    @Published var screenRecordingBannerVisible: Bool = false
    @Published var hasAccessibilityPermission: Bool = AccessibilityHelper.isTrusted()
    @Published var accessibilityBannerVisible: Bool = false
    @Published var lastCapture: ScreenCaptureService.CapturedImage? = nil

    var totalQuestionsOverride: Int? {
        let trimmed = totalQuestionsOverrideText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), value > 0 else { return nil }
        return value
    }

    init() {
        let savedKey = KeychainStore.read(account: Self.apiKeyAccount)
        self.apiKeyInput = savedKey ?? ""
        self.hasSavedAPIKey = !(savedKey?.isEmpty ?? true)
        self.hasScreenRecordingPermission = ScreenCaptureService.hasPermission()
        self.hasAccessibilityPermission = AccessibilityHelper.isTrusted()
        self.apiPool = Self.loadAPIPool()
        seedPrimarySlotIfNeeded()
    }

    func addPoolProfile(
        name: String,
        provider: Provider,
        baseURL: String,
        modelName: String,
        apiKey: String,
        dailyRequestCap: Int? = nil
    ) {
        guard apiPool.count < Self.maxPoolSlots else {
            statusMessage = "Waterfall pool supports up to \(Self.maxPoolSlots) API slots"
            return
        }

        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanModel.isEmpty else {
            statusMessage = "Enter a model name for the pool entry"
            return
        }

        let resolvedCap = dailyRequestCap ?? provider.defaultDailyRequestCap
        let profile = APIPoolProfile(
            id: UUID(),
            name: cleanName.isEmpty ? provider.shortName : cleanName,
            provider: provider,
            baseURL: cleanURL.isEmpty ? provider.defaultBaseURL : cleanURL,
            modelName: cleanModel,
            isEnabled: true,
            dailyRequestCap: resolvedCap,
            usesDefaultAPIKey: false
        )
        do {
            if !cleanKey.isEmpty {
                try KeychainStore.save(cleanKey, account: profile.keyAccount)
            }
            apiPool.append(profile)
            saveAPIPool()
            statusMessage = "Added \(profile.name) to API pool"
        } catch {
            statusMessage = "Failed to save pool key: \(error.localizedDescription)"
        }
    }

    func removePoolProfile(id: UUID) {
        if let index = apiPool.firstIndex(where: { $0.id == id }) {
            let removed = apiPool.remove(at: index)
            if !removed.usesDefaultAPIKey {
                KeychainStore.delete(account: removed.keyAccount)
            }
            saveAPIPool()
            statusMessage = "Removed \(removed.name) from API pool"
        }
    }

    func togglePoolSlot(id: UUID) {
        guard let index = apiPool.firstIndex(where: { $0.id == id }) else { return }
        apiPool[index].isEnabled.toggle()
        saveAPIPool()
        let slot = apiPool[index]
        statusMessage = "\(slot.name) \(slot.isEnabled ? "enabled" : "paused")"
    }

    func movePoolSlot(id: UUID, direction: Int) {
        guard let index = apiPool.firstIndex(where: { $0.id == id }) else { return }
        let targetIndex = index + direction
        guard apiPool.indices.contains(targetIndex) else { return }
        apiPool.swapAt(index, targetIndex)
        saveAPIPool()
    }

    func updatePoolSlotDailyCap(id: UUID, cap: Int?) {
        guard let index = apiPool.firstIndex(where: { $0.id == id }) else { return }
        let normalized = cap.flatMap { $0 > 0 ? $0 : nil }
        apiPool[index].dailyRequestCap = normalized
        if apiPool[index].usesDefaultAPIKey, let normalized {
            primaryDailyRequestCap = normalized
        }
        saveAPIPool()
    }

    func orderedWaterfallSlots(
        allowMultiProviderPool: Bool,
        includeAPIKeys: Bool = true
    ) -> [LLMRouter.SlotCandidate] {
        if allowMultiProviderPool {
            let candidates = apiPool.prefix(Self.maxPoolSlots).map { profile -> LLMRouter.SlotCandidate in
                let rawKey: String
                if !includeAPIKeys {
                    rawKey = ""
                } else if profile.usesDefaultAPIKey {
                    rawKey = currentAPIKey() ?? ""
                } else {
                    rawKey = KeychainStore.read(account: profile.keyAccount)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                }
                return LLMRouter.SlotCandidate(
                    id: profile.id,
                    name: profile.name,
                    provider: profile.provider,
                    baseURL: profile.baseURL,
                    modelName: profile.modelName,
                    fallbackModelName: profile.provider == .gemini ? fallbackModelName : "",
                    apiKey: rawKey,
                    isEnabled: profile.isEnabled,
                    dailyRequestCap: profile.dailyRequestCap
                )
            }
            if !candidates.isEmpty {
                return candidates
            }
        }

        // Free tier or empty pool fallback: single primary Gemini slot only.
        let primaryProfile = apiPool.first(where: { $0.usesDefaultAPIKey && $0.provider == .gemini })
            ?? apiPool.first(where: { $0.provider == .gemini })
        let resolvedModel = primaryProfile?.modelName
            ?? (provider == .gemini ? modelName : Provider.gemini.defaultModelName)
        let resolvedURL = primaryProfile?.baseURL
            ?? (provider == .gemini ? baseURL : Provider.gemini.defaultBaseURL)
        let resolvedKey: String
        if !includeAPIKeys {
            resolvedKey = ""
        } else if let primaryProfile, !primaryProfile.usesDefaultAPIKey {
            resolvedKey = KeychainStore.read(account: primaryProfile.keyAccount)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        } else {
            resolvedKey = currentAPIKey() ?? ""
        }
        let resolvedCap = primaryProfile?.dailyRequestCap ?? max(1, primaryDailyRequestCap)
        return [
            LLMRouter.SlotCandidate(
                id: primaryProfile?.id ?? Self.primarySlotID,
                name: primaryProfile?.name ?? "Gemini",
                provider: .gemini,
                baseURL: resolvedURL,
                modelName: resolvedModel,
                fallbackModelName: fallbackModelName,
                apiKey: resolvedKey,
                isEnabled: true,
                dailyRequestCap: resolvedCap
            )
        ]
    }

    private func seedPrimarySlotIfNeeded() {
        let didSeed = UserDefaults.standard.bool(forKey: DefaultsKey.didSeedPrimarySlot)
        let hasPrimary = apiPool.contains { $0.id == Self.primarySlotID || $0.usesDefaultAPIKey }
        if (!didSeed || apiPool.isEmpty) && !hasPrimary && apiPool.count < Self.maxPoolSlots {
            let slot = makePrimarySlot()
            apiPool.insert(slot, at: 0)
            saveAPIPool()
        }
        UserDefaults.standard.set(true, forKey: DefaultsKey.didSeedPrimarySlot)
    }

    private func syncPrimarySlotFromSettings(createIfEmpty: Bool) {
        if let index = apiPool.firstIndex(where: { $0.usesDefaultAPIKey }) {
            let oldProvider = apiPool[index].provider
            let oldName = apiPool[index].name
            apiPool[index].provider = provider
            apiPool[index].baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? provider.defaultBaseURL
                : baseURL
            apiPool[index].modelName = modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? provider.defaultModelName
                : modelName
            if oldName == oldProvider.shortName || oldName == "Primary (\(oldProvider.shortName))" {
                apiPool[index].name = provider.shortName
            }
            if provider == .gemini {
                apiPool[index].dailyRequestCap = primaryDailyRequestCap > 0 ? primaryDailyRequestCap : 1500
            } else if oldProvider != provider {
                apiPool[index].dailyRequestCap = provider.defaultDailyRequestCap
            }
            saveAPIPool()
        } else if createIfEmpty && apiPool.count < Self.maxPoolSlots {
            apiPool.insert(makePrimarySlot(), at: 0)
            saveAPIPool()
        }
    }

    private func makePrimarySlot() -> APIPoolProfile {
        APIPoolProfile(
            id: Self.primarySlotID,
            name: provider.shortName,
            provider: provider,
            baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? provider.defaultBaseURL : baseURL,
            modelName: modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? provider.defaultModelName : modelName,
            isEnabled: true,
            dailyRequestCap: provider == .gemini ? max(1, primaryDailyRequestCap) : provider.defaultDailyRequestCap,
            usesDefaultAPIKey: true
        )
    }

    private func saveAPIPool() {
        if let data = try? JSONEncoder().encode(apiPool) {
            UserDefaults.standard.set(data, forKey: DefaultsKey.apiPool)
        }
    }

    private static func loadAPIPool() -> [APIPoolProfile] {
        guard let data = UserDefaults.standard.data(forKey: DefaultsKey.apiPool),
              let decoded = try? JSONDecoder().decode([APIPoolProfile].self, from: data)
        else {
            return []
        }
        return Array(decoded.prefix(maxPoolSlots))
    }

    @discardableResult
    func refreshScreenRecordingPermission() -> Bool {
        let granted = ScreenCaptureService.hasPermission()
        if hasScreenRecordingPermission != granted {
            hasScreenRecordingPermission = granted
        }
        if granted && screenRecordingBannerVisible {
            screenRecordingBannerVisible = false
        }
        return granted
    }

    @discardableResult
    func refreshAccessibilityPermission() -> Bool {
        let granted = AccessibilityHelper.isTrusted()
        if hasAccessibilityPermission != granted {
            hasAccessibilityPermission = granted
        }
        if granted && accessibilityBannerVisible {
            accessibilityBannerVisible = false
        }
        return granted
    }

    func saveAPIKey() {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            statusMessage = "Enter an API key before saving"
            return
        }
        do {
            try KeychainStore.save(trimmed, account: Self.apiKeyAccount)
            apiKeyInput = trimmed
            hasSavedAPIKey = true
            syncPrimarySlotFromSettings(createIfEmpty: true)
            statusMessage = "API key saved locally"
        } catch {
            statusMessage = "Failed to save API key: \(error.localizedDescription)"
        }
    }

    func deleteAPIKey() {
        KeychainStore.delete(account: Self.apiKeyAccount)
        apiKeyInput = ""
        hasSavedAPIKey = false
        statusMessage = "API key removed"
    }

    func currentAPIKey() -> String? {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        let stored = KeychainStore.read(account: Self.apiKeyAccount)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (stored?.isEmpty == false) ? stored : nil
    }

    func clearHighlight() {
        highlightRects = []
        answerBadgeText = nil
        errorBadgeText = nil
        statusMessage = "Highlight cleared"
    }
}
