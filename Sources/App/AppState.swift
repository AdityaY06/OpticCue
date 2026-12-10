import SwiftUI

@MainActor
final class AppState: ObservableObject {
    enum Mode: String, CaseIterable {
        case setup
        case armed
    }

    enum AccuracyPreset: String, CaseIterable, Identifiable, Sendable {
        case balanced
        case maxAccuracy
        case ultraFast
        case custom

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .balanced:
                return "Balanced"
            case .maxAccuracy:
                return "Max Accuracy"
            case .ultraFast:
                return "Ultra-Fast"
            case .custom:
                return "Custom"
            }
        }

        var detailText: String {
            switch self {
            case .balanced:
                return "Gemini 2.5 Flash (fallback: Gemini 2.5 Flash Lite)"
            case .maxAccuracy:
                return "Gemini 2.5 Pro (fallback: Gemini 2.5 Flash) for code & math"
            case .ultraFast:
                return "Gemini 2.5 Flash Lite or Groq Llama 4 Maverick / Scout"
            case .custom:
                return "Custom provider, endpoint, and model pairing"
            }
        }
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
                return "gemini-2.5-flash"
            case .groq:
                return "meta-llama/llama-4-maverick-17b-128e-instruct"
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
            case .groq:
                return "meta-llama/llama-4-scout-17b-16e-instruct"
            case .openRouter, .openAICompatible, .anthropic:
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
                return "Auto (Vision + OCR)"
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

    struct SessionLogEntry: Identifiable, Sendable, Equatable {
        let id: UUID
        let timestamp: Date
        let questionNumber: Int?
        let questionSnippet: String
        let pickedAnswers: String
        let reasoning: String
        let confidence: Double
        let providerName: String
        let modelName: String
        let latencyMs: Int

        init(
            id: UUID = UUID(),
            timestamp: Date = Date(),
            questionNumber: Int?,
            questionSnippet: String,
            pickedAnswers: String,
            reasoning: String,
            confidence: Double,
            providerName: String,
            modelName: String,
            latencyMs: Int
        ) {
            self.id = id
            self.timestamp = timestamp
            self.questionNumber = questionNumber
            self.questionSnippet = questionSnippet
            self.pickedAnswers = pickedAnswers
            self.reasoning = reasoning
            self.confidence = confidence
            self.providerName = providerName
            self.modelName = modelName
            self.latencyMs = latencyMs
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
        static let accuracyPreset = "opticcue.accuracyPreset"
        static let groundingMode = "opticcue.groundingMode"
        static let assistanceMode = "opticcue.assistanceMode"
        static let fullRowHighlight = "opticcue.fullRowHighlight"
        static let apiPool = "opticcue.apiPool"
        static let primaryDailyRequestCap = "opticcue.primaryDailyRequestCap"
        static let didSeedPrimarySlot = "opticcue.didSeedPrimarySlot"
        static let didMigrateV210Defaults = "opticcue.didMigrateV210Defaults"
        static let totalQuestionsOverride = "opticcue.totalQuestionsOverride"
        static let simulateKeystrokes = "opticcue.simulateKeystrokes"
        static let allowSubmitClicks = "opticcue.allowSubmitClicks"
        static let didCompleteOnboarding = "opticcue.didCompleteOnboarding"
    }

    private var isApplyingPreset = false

    @Published var mode: Mode = .setup
    @AppStorage(DefaultsKey.accuracyPreset) var accuracyPreset: AccuracyPreset = .balanced {
        willSet { objectWillChange.send() }
    }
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
            if !isApplyingPreset {
                refreshDetectedPreset()
            }
        }
    }
    @AppStorage(DefaultsKey.baseURL) var baseURL: String = Provider.gemini.defaultBaseURL {
        willSet {
            objectWillChange.send()
        }
        didSet {
            syncPrimarySlotFromSettings(createIfEmpty: false)
            if !isApplyingPreset {
                refreshDetectedPreset()
            }
        }
    }
    @AppStorage(DefaultsKey.modelName) var modelName: String = "gemini-2.5-flash" {
        willSet {
            objectWillChange.send()
        }
        didSet {
            syncPrimarySlotFromSettings(createIfEmpty: false)
            if !isApplyingPreset {
                refreshDetectedPreset()
            }
        }
    }
    @AppStorage(DefaultsKey.fallbackModelName) var fallbackModelName: String = "gemini-2.5-flash-lite" {
        willSet {
            objectWillChange.send()
        }
        didSet {
            if !isApplyingPreset {
                refreshDetectedPreset()
            }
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
    @AppStorage(DefaultsKey.allowSubmitClicks) var allowSubmitClicks: Bool = false {
        willSet {
            objectWillChange.send()
        }
    }
    @AppStorage(DefaultsKey.didCompleteOnboarding) var didCompleteOnboarding: Bool = false {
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
    @Published var lastAnswerSummary: String? = nil
    @Published var lastReasoning: String? = nil
    @Published var lastConfidence: Double = 1.0
    @Published var lastLatencyMs: Int? = nil
    @Published var lastFailoverNotice: String? = nil
    @Published var errorBadgeText: String? = nil
    @Published var statusMessage: String = "Ready in Setup Mode"
    @Published var isLoading: Bool = false
    @Published var isRetrying: Bool = false
    @Published var isCapturing: Bool = false
    @Published var isAutomationRunning: Bool = false
    @Published var isAutomationPaused: Bool = false
    @Published var pausedReason: String? = nil
    @Published var automationProgressText: String? = nil
    @Published var activeQuestionNumber: Int = 1
    @Published var activeTotalQuestions: Int? = nil
    @Published var activeModelDisplayName: String = "Gemini 2.5 Flash"
    @Published var navPreviewBadgeText: String = "Tip: Shrink tightly around numbers 1..15 OR only around the '>' button"
    @Published var navPreviewIsReady: Bool = false
    @Published var navPreviewPlan: NavCalibrator.NavPlan? = nil
    @Published var lowConfidenceFlashActive: Bool = false
    @Published var sessionLog: [SessionLogEntry] = []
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
        migrateV210DefaultsIfNeeded()
        seedPrimarySlotIfNeeded()
        refreshDetectedPreset()
        self.activeModelDisplayName = Self.friendlyModelDisplayName(self.modelName)
    }

    func applyAccuracyPreset(_ preset: AccuracyPreset, allowMultiProviderPool: Bool) {
        isApplyingPreset = true
        defer {
            isApplyingPreset = false
            syncPrimarySlotFromSettings(createIfEmpty: false)
        }

        accuracyPreset = preset
        switch preset {
        case .balanced:
            provider = .gemini
            baseURL = Provider.gemini.defaultBaseURL
            modelName = "gemini-2.5-flash"
            fallbackModelName = "gemini-2.5-flash-lite"

        case .maxAccuracy:
            provider = .gemini
            baseURL = Provider.gemini.defaultBaseURL
            modelName = "gemini-2.5-pro"
            fallbackModelName = "gemini-2.5-flash"

        case .ultraFast:
            if provider == .groq && allowMultiProviderPool {
                baseURL = Provider.groq.defaultBaseURL
                modelName = "meta-llama/llama-4-maverick-17b-128e-instruct"
                fallbackModelName = "meta-llama/llama-4-scout-17b-16e-instruct"
            } else {
                provider = .gemini
                baseURL = Provider.gemini.defaultBaseURL
                modelName = "gemini-2.5-flash-lite"
                fallbackModelName = "gemini-2.5-flash"
            }

        case .custom:
            break
        }
        activeModelDisplayName = Self.friendlyModelDisplayName(modelName)
    }

    func applyGroqUltraFastPreset() {
        isApplyingPreset = true
        defer {
            isApplyingPreset = false
            syncPrimarySlotFromSettings(createIfEmpty: false)
        }
        provider = .groq
        baseURL = Provider.groq.defaultBaseURL
        modelName = "meta-llama/llama-4-maverick-17b-128e-instruct"
        fallbackModelName = "meta-llama/llama-4-scout-17b-16e-instruct"
        accuracyPreset = .ultraFast
        activeModelDisplayName = Self.friendlyModelDisplayName(modelName)
    }

    private func refreshDetectedPreset() {
        let model = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = fallbackModelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)

        if provider == .gemini && (url.isEmpty || url == Provider.gemini.defaultBaseURL) {
            if model == "gemini-2.5-flash" && (fallback == "gemini-2.5-flash-lite" || fallback.isEmpty) {
                accuracyPreset = .balanced
                return
            }
            if model == "gemini-2.5-pro" && (fallback == "gemini-2.5-flash" || fallback.isEmpty) {
                accuracyPreset = .maxAccuracy
                return
            }
            if model == "gemini-2.5-flash-lite" && (fallback == "gemini-2.5-flash" || fallback.isEmpty) {
                accuracyPreset = .ultraFast
                return
            }
        } else if provider == .groq && (url.isEmpty || url == Provider.groq.defaultBaseURL) {
            if model == "meta-llama/llama-4-maverick-17b-128e-instruct"
                && (fallback == "meta-llama/llama-4-scout-17b-16e-instruct" || fallback.isEmpty) {
                accuracyPreset = .ultraFast
                return
            }
        }

        if accuracyPreset != .custom {
            accuracyPreset = .custom
        }
    }

    private func migrateV210DefaultsIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: DefaultsKey.didMigrateV210Defaults) else { return }

        if modelName.trimmingCharacters(in: .whitespacesAndNewlines) == "gemini-3.5-flash-lite"
            || modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            modelName = "gemini-2.5-flash"
            if fallbackModelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                fallbackModelName = "gemini-2.5-flash-lite"
            }
            accuracyPreset = .balanced
        }

        var poolUpdated = false
        for idx in apiPool.indices {
            if apiPool[idx].provider == .gemini && apiPool[idx].modelName == "gemini-3.5-flash-lite" {
                apiPool[idx].modelName = "gemini-2.5-flash"
                poolUpdated = true
            }
        }
        if poolUpdated {
            saveAPIPool()
        }

        defaults.set(true, forKey: DefaultsKey.didMigrateV210Defaults)
    }

    nonisolated static func friendlyModelDisplayName(_ rawModel: String) -> String {
        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "AI Model" }

        let lower = trimmed.lowercased()
        switch lower {
        case "gemini-2.5-flash":
            return "Gemini 2.5 Flash"
        case "gemini-2.5-flash-lite":
            return "Gemini 2.5 Flash Lite"
        case "gemini-2.5-pro":
            return "Gemini 2.5 Pro"
        case "meta-llama/llama-4-maverick-17b-128e-instruct":
            return "Llama 4 Maverick"
        case "meta-llama/llama-4-scout-17b-16e-instruct":
            return "Llama 4 Scout"
        default:
            let tail = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
            return tail
        }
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

    func movePoolSlot(fromID draggedID: UUID, toID targetID: UUID) {
        guard draggedID != targetID,
              let fromIndex = apiPool.firstIndex(where: { $0.id == draggedID }),
              let toIndex = apiPool.firstIndex(where: { $0.id == targetID })
        else {
            return
        }
        let item = apiPool.remove(at: fromIndex)
        apiPool.insert(item, at: toIndex)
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
                let resolvedFallback = profile.usesDefaultAPIKey
                    ? fallbackModelName
                    : profile.provider.defaultFallbackModelName
                return LLMRouter.SlotCandidate(
                    id: profile.id,
                    name: profile.name,
                    provider: profile.provider,
                    baseURL: profile.baseURL,
                    modelName: profile.modelName,
                    fallbackModelName: resolvedFallback,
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
        lastAnswerSummary = nil
        lastReasoning = nil
        errorBadgeText = nil
        lowConfidenceFlashActive = false
        statusMessage = "Highlight cleared"
    }

    func appendSessionEntry(_ entry: SessionLogEntry) {
        sessionLog.insert(entry, at: 0)
        if sessionLog.count > 200 {
            sessionLog.removeLast(sessionLog.count - 200)
        }
    }

    func clearSessionLog() {
        sessionLog.removeAll()
    }

    func sessionLogAsMarkdown() -> String {
        guard !sessionLog.isEmpty else {
            return "# OpticCue Session Log\n\n_No questions recorded in this session._\n"
        }
        let ordered = sessionLog.reversed()
        var lines = [
            "# OpticCue Session Log",
            "",
            "| # | Question | Answer | Confidence | Reasoning | Model | Latency |",
            "|---|---|---|---|---|---|---|"
        ]
        for (idx, item) in ordered.enumerated() {
            let qLabel = item.questionNumber.map { "Q\($0)" } ?? "#\(idx + 1)"
            let qSafe = escapeMarkdownCell(item.questionSnippet)
            let aSafe = escapeMarkdownCell(item.pickedAnswers)
            let rSafe = escapeMarkdownCell(item.reasoning)
            let conf = "\(Int((item.confidence * 100).rounded()))%"
            let model = escapeMarkdownCell("\(item.providerName) / \(item.modelName)")
            let lat = "\(item.latencyMs)ms"
            lines.append("| \(qLabel) | \(qSafe) | \(aSafe) | \(conf) | \(rSafe) | \(model) | \(lat) |")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func escapeMarkdownCell(_ text: String) -> String {
        text
            .replacingOccurrences(of: "|", with: "\\|")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
