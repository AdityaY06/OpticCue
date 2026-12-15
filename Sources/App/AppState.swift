import CryptoKit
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
                return "Gemini 3.5 Flash-Lite (fallback: Gemini 3.8 Flash)"
            case .maxAccuracy:
                return "Gemini 4 Hydrogen (fallback: Gemini 3.8 Flash) for code & math"
            case .ultraFast:
                return "Gemini 3.5 Flash-Lite or Groq Qwen 3.8 27B / GPT-OSS 20B"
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
                return ModelCatalog.geminiFastLite
            case .groq:
                return ModelCatalog.groqPrimary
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
                return ModelCatalog.geminiFlash
            case .groq:
                return ModelCatalog.groqFallback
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

    /// How the on-device model and the API waterfall work together.
    enum HybridMode: String, CaseIterable, Identifiable, Sendable {
        case smartFusion
        case apiOnly
        case localOnly
        case localFirst
        case apiFirst
        case race
        case crossCheck

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .smartFusion: return "Smart Fusion (fastest + most accurate)"
            case .apiOnly: return "API only"
            case .localOnly: return "On-device only"
            case .localFirst: return "On-device first, API backup"
            case .apiFirst: return "API first, on-device backup"
            case .race: return "Race both (fastest wins)"
            case .crossCheck: return "Cross-check both (most accurate)"
            }
        }

        var detail: String {
            switch self {
            case .smartFusion: return "Notes, on-device and API run together: a local answer your notes confirm is used instantly; otherwise the API decides, checked against your notes and the local model."
            case .apiOnly: return "Only the API waterfall answers."
            case .localOnly: return "Fully offline and free; no API calls."
            case .localFirst: return "Saves API quota; the API steps in if the local model fails."
            case .apiFirst: return "Best accuracy; the local model covers outages and cooldowns."
            case .race: return "Both run at once and the first valid answer is used."
            case .crossCheck: return "Both run; agreement raises confidence, disagreement trusts the stronger answer."
            }
        }

        var usesLocal: Bool { self != .apiOnly }
        var usesAPI: Bool { self != .localOnly }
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
        let citations: [String]
        /// Scores after each submission, e.g. ["9/23", "23/23"].
        var scoreProgression: [String] = []
        /// Failing checks that a repair fixed.
        var fixesApplied: [String] = []
        /// Final code (or answer text) for the study notes.
        var solutionExcerpt: String = ""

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
            latencyMs: Int,
            citations: [String] = [],
            scoreProgression: [String] = [],
            fixesApplied: [String] = [],
            solutionExcerpt: String = ""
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
            self.citations = citations
            self.scoreProgression = scoreProgression
            self.fixesApplied = fixesApplied
            self.solutionExcerpt = solutionExcerpt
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
        /// Set for slots generated by auto-arrange; the key then lives with the connection.
        var connectionID: UUID?

        var keyAccount: String {
            if let connectionID {
                return "connection_key_\(connectionID.uuidString)"
            }
            return usesDefaultAPIKey ? AppState.apiKeyAccount : "pool_api_key_\(id.uuidString)"
        }

        init(
            id: UUID = UUID(),
            name: String,
            provider: Provider,
            baseURL: String,
            modelName: String,
            isEnabled: Bool = true,
            dailyRequestCap: Int? = nil,
            usesDefaultAPIKey: Bool = false,
            connectionID: UUID? = nil
        ) {
            self.id = id
            self.name = name
            self.provider = provider
            self.baseURL = baseURL
            self.modelName = modelName
            self.isEnabled = isEnabled
            self.dailyRequestCap = dailyRequestCap
            self.usesDefaultAPIKey = usesDefaultAPIKey
            self.connectionID = connectionID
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
            case connectionID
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
            self.connectionID = try container.decodeIfPresent(UUID.self, forKey: .connectionID)
        }
    }

    nonisolated static let apiKeyAccount = "default_api_key"
    nonisolated static let primarySlotID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    nonisolated static let maxPoolSlots = 12

    enum DefaultsKey {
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
        static let didMigrateV220Models = "opticcue.didMigrateV220Models"
        static let inputPinX = "opticcue.inputPinX"
        static let connections = "opticcue.connections"
        static let waterfallStrategy = "opticcue.waterfallStrategy"
        static let autoArrangeWaterfall = "opticcue.autoArrangeWaterfall"
        static let modelsPerConnection = "opticcue.modelsPerConnection"
        static let requireVisionModels = "opticcue.requireVisionModels"
        static let freeModelsOnly = "opticcue.freeModelsOnly"
        static let settingsPane = "opticcue.settingsPane"
        static let notifyOnAutomationEvents = "opticcue.notifyOnAutomationEvents"
        static let autoRunSelfHeal = "opticcue.autoRunSelfHeal"
        static let maxSelfHealRetries = "opticcue.maxSelfHealRetries"
        // v2: earlier builds could leave this on; it now starts OFF until the user turns it on.
        static let skipCompletedQuestions = "opticcue.skipCompletedQuestions.v2"
        static let smartTaskRouting = "opticcue.smartTaskRouting"
        static let localModelName = "opticcue.localModelName"
        static let hybridMode = "opticcue.hybridMode"
        static let inputPinY = "opticcue.inputPinY"
        static let totalQuestionsOverride = "opticcue.totalQuestionsOverride"
        static let simulateKeystrokes = "opticcue.simulateKeystrokes"
        static let pauseOnMouseMove = "opticcue.pauseOnMouseMove"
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
    @AppStorage(DefaultsKey.modelName) var modelName: String = ModelCatalog.geminiFastLite {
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
    @AppStorage(DefaultsKey.fallbackModelName) var fallbackModelName: String = ModelCatalog.geminiFlash {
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
    /// Pause a run when the mouse is moved by hand. Esc and ⌘⇧K always stop a run, whatever this says.
    @AppStorage(DefaultsKey.pauseOnMouseMove) var pauseOnMouseMove: Bool = true {
        willSet { objectWillChange.send() }
    }

    @AppStorage(DefaultsKey.simulateKeystrokes) var simulateKeystrokes: Bool = false {
        willSet {
            objectWillChange.send()
        }
    }
    /// Auto-Input pin inside QuestionFrame, normalized top-left [0,1]; negative = not placed.
    @AppStorage(DefaultsKey.inputPinX) var inputPinX: Double = -1 {
        willSet {
            objectWillChange.send()
        }
    }
    @AppStorage(DefaultsKey.inputPinY) var inputPinY: Double = -1 {
        willSet {
            objectWillChange.send()
        }
    }

    var inputPinNormalized: CGPoint? {
        guard (0...1).contains(inputPinX), (0...1).contains(inputPinY) else { return nil }
        return CGPoint(x: inputPinX, y: inputPinY)
    }

    func setInputPin(_ point: CGPoint?) {
        if let point {
            inputPinX = Double(min(max(point.x, 0), 1))
            inputPinY = Double(min(max(point.y, 0), 1))
        } else {
            inputPinX = -1
            inputPinY = -1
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
    @Published var connections: [ProviderConnection] = []
    @AppStorage(DefaultsKey.waterfallStrategy) var waterfallStrategy: ModelRanker.Strategy = .balanced {
        willSet { objectWillChange.send() }
    }
    @AppStorage(DefaultsKey.autoArrangeWaterfall) var autoArrangeWaterfall: Bool = true {
        willSet { objectWillChange.send() }
    }
    @AppStorage(DefaultsKey.modelsPerConnection) var modelsPerConnection: Int = 3 {
        willSet { objectWillChange.send() }
    }
    @AppStorage(DefaultsKey.requireVisionModels) var requireVisionModels: Bool = false {
        willSet { objectWillChange.send() }
    }
    /// Free Mode (default on): the auto-arranged waterfall only uses $0 models — free-tier keys,
    /// OpenRouter ":free" models and the on-device model — so a subscription is the only cost.
    @AppStorage(DefaultsKey.freeModelsOnly) var freeModelsOnly: Bool = true {
        willSet { objectWillChange.send() }
    }
    @AppStorage(DefaultsKey.notifyOnAutomationEvents) var notifyOnAutomationEvents: Bool = true {
        willSet { objectWillChange.send() }
    }
    /// Coding IDEs: click the per-question Run / Submit, read the results and repair failing code.
    @AppStorage(DefaultsKey.autoRunSelfHeal) var autoRunSelfHeal: Bool = true {
        willSet { objectWillChange.send() }
    }
    /// Repair attempts per exercise before AutoPilot pauses with the remaining failures.
    nonisolated static let defaultMaxSelfHealRetries = 4
    @AppStorage(DefaultsKey.maxSelfHealRetries) var maxSelfHealRetries: Int = AppState.defaultMaxSelfHealRetries {
        willSet { objectWillChange.send() }
    }
    /// Skip questions that already show a passing / saved state instead of re-solving them.
    /// Latest AutoPilot agent step ("5 failed → Patching styles.css"), shown in the run HUD.
    @Published var agentThought: String?
    /// Brief green check in the HUD when an exercise reaches 100%.
    @Published var passPulse = false
    /// Amber "fix 1/4" badge in the HUD while self-healing.
    @Published var selfHealBadge: String?
    /// Setup problems found by the pre-flight check, shown with a fix button in the popover.
    @Published var preflightIssues: [PreflightCheck.Issue] = []

    @AppStorage(DefaultsKey.skipCompletedQuestions) var skipCompletedQuestions: Bool = false {
        willSet { objectWillChange.send() }
    }
    /// Fast models for MCQ / short answers, the strongest coding model for code and repairs.
    @AppStorage(DefaultsKey.smartTaskRouting) var smartTaskRouting: Bool = true {
        willSet { objectWillChange.send() }
    }
    /// Which Settings section is showing; the popover sets it to deep-link (e.g. "Connect a provider").
    @AppStorage(DefaultsKey.settingsPane) var settingsPane: SettingsPane = .overview {
        willSet { objectWillChange.send() }
    }
    /// Ollama tag of the on-device model (empty = none).
    @AppStorage(DefaultsKey.localModelName) var localModelName: String = "" {
        willSet { objectWillChange.send() }
    }
    @AppStorage(DefaultsKey.hybridMode) var hybridMode: HybridMode = .smartFusion {
        willSet { objectWillChange.send() }
    }
    @Published var apiKeyInput: String = ""
    @Published private(set) var hasSavedAPIKey: Bool = false

    /// Normalized `[0, 1]` bounding boxes in top-left origin relative to the overlay frame.
    @Published var highlightRects: [CGRect] = []
    @Published var answerBadgeText: String? = nil
    @Published var lastAnswerSummary: String? = nil
    @Published var lastReasoning: String? = nil
    @Published var lastCitations: [String] = []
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
    @Published var activeModelDisplayName: String = "Gemini 3.5 Flash-Lite"
    /// What Smart AutoPilot recognised on the current screen ("MCQ", "Coding IDE", ...).
    @Published var activeTaskLabel: String?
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
        self.connections = Self.loadConnections()
        migrateV210DefaultsIfNeeded()
        migrateV220RetiredModelsIfNeeded()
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
            modelName = ModelCatalog.geminiFastLite
            fallbackModelName = ModelCatalog.geminiFlash

        case .maxAccuracy:
            provider = .gemini
            baseURL = Provider.gemini.defaultBaseURL
            modelName = ModelCatalog.geminiPro
            fallbackModelName = ModelCatalog.geminiFlash

        case .ultraFast:
            if provider == .groq && allowMultiProviderPool {
                baseURL = Provider.groq.defaultBaseURL
                modelName = ModelCatalog.groqPrimary
                fallbackModelName = ModelCatalog.groqFallback
            } else {
                provider = .gemini
                baseURL = Provider.gemini.defaultBaseURL
                modelName = ModelCatalog.geminiFastLite
                fallbackModelName = ""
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
        modelName = ModelCatalog.groqPrimary
        fallbackModelName = ModelCatalog.groqFallback
        accuracyPreset = .ultraFast
        activeModelDisplayName = Self.friendlyModelDisplayName(modelName)
    }

    private func refreshDetectedPreset() {
        let model = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = fallbackModelName.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)

        if provider == .gemini && (url.isEmpty || url == Provider.gemini.defaultBaseURL) {
            if model == ModelCatalog.geminiFastLite && fallback == ModelCatalog.geminiFlash {
                accuracyPreset = .balanced
                return
            }
            if model == ModelCatalog.geminiPro && (fallback == ModelCatalog.geminiFlash || fallback.isEmpty) {
                accuracyPreset = .maxAccuracy
                return
            }
            if model == ModelCatalog.geminiFastLite && fallback.isEmpty {
                accuracyPreset = .ultraFast
                return
            }
        } else if provider == .groq && (url.isEmpty || url == Provider.groq.defaultBaseURL) {
            if model == ModelCatalog.groqPrimary
                && (fallback == ModelCatalog.groqFallback || fallback.isEmpty) {
                accuracyPreset = .ultraFast
                return
            }
        }

        if accuracyPreset != .custom {
            accuracyPreset = .custom
        }
    }

    private func migrateV210DefaultsIfNeeded() {
        // v2.1.0 rewrote gemini-3.5-flash-lite back to gemini-2.5-flash, which Google has since
        // retired. The flag is still set so the old rewrite can never run again.
        UserDefaults.standard.set(true, forKey: DefaultsKey.didMigrateV210Defaults)
    }

    /// v2.2.0: replace models Google/Groq have retired (they now 404 or silently reroute).
    private func migrateV220RetiredModelsIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: DefaultsKey.didMigrateV220Models) else { return }

        isApplyingPreset = true
        let trimmedModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedModel.isEmpty {
            modelName = provider.defaultModelName
        } else if let replacement = ModelCatalog.replacement(for: trimmedModel) {
            modelName = replacement
        }
        let trimmedFallback = fallbackModelName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let replacement = ModelCatalog.replacement(for: trimmedFallback) {
            fallbackModelName = replacement == modelName ? provider.defaultFallbackModelName : replacement
        }
        isApplyingPreset = false

        var poolUpdated = false
        for idx in apiPool.indices {
            if let replacement = ModelCatalog.replacement(for: apiPool[idx].modelName) {
                apiPool[idx].modelName = replacement
                poolUpdated = true
            }
        }
        if poolUpdated {
            saveAPIPool()
        }

        defaults.set(true, forKey: DefaultsKey.didMigrateV220Models)
    }

    nonisolated static func friendlyModelDisplayName(_ rawModel: String) -> String {
        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "AI Model" }

        let lower = trimmed.lowercased()
        switch lower {
        case ModelCatalog.geminiFastLite:
            return "Gemini 3.5 Flash-Lite"
        case ModelCatalog.geminiFlash:
            return "Gemini 3.8 Flash"
        case ModelCatalog.geminiPro:
            return "Gemini 4 Hydrogen"
        case ModelCatalog.groqPrimary:
            return "Qwen 3.8 27B"
        case ModelCatalog.groqFallback:
            return "GPT-OSS 20B"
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

        // Free tier or empty pool fallback: single primary Gemini slot only — the first enabled Gemini slot that
        // actually has a key (auto-arranged slots read it from their connection), best-working model first.
        func storedKey(_ profile: APIPoolProfile) -> String {
            let raw = profile.usesDefaultAPIKey ? (currentAPIKey() ?? "") : (KeychainStore.read(account: profile.keyAccount) ?? "")
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let geminiProfiles = apiPool.filter { $0.provider == .gemini && $0.isEnabled }
        let health = ModelHealthStore.shared
        let primaryProfile = geminiProfiles.first(where: {
            let key = storedKey($0)
            return !key.isEmpty && health.isUsable(apiKey: key, baseURL: $0.baseURL, model: $0.modelName)
        })
            ?? geminiProfiles.first(where: { !storedKey($0).isEmpty })
            ?? apiPool.first(where: { $0.usesDefaultAPIKey && $0.provider == .gemini })
            ?? apiPool.first(where: { $0.provider == .gemini })
        // Fall back to the next working Gemini model on the same key, not a fixed global name.
        let sameKeyFallback = primaryProfile.flatMap { primary in
            let key = storedKey(primary)
            return geminiProfiles.first {
                $0.id != primary.id && $0.keyAccount == primary.keyAccount && $0.modelName != primary.modelName
                    && health.isUsable(apiKey: key, baseURL: $0.baseURL, model: $0.modelName)
            }?.modelName
        }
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
                fallbackModelName: sameKeyFallback ?? fallbackModelName,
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

    // MARK: - Provider Connections & Auto-Arranged Waterfall

    /// Validates the key by listing the provider's models, stores the key in the Keychain, and re-arranges.
    @discardableResult
    func connectProvider(
        provider: Provider,
        name: String,
        baseURL: String,
        apiKey: String
    ) async throws -> ProviderConnection {
        let cleanURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? provider.defaultBaseURL
            : baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let models = try await ModelDiscovery.discover(provider: provider, baseURL: cleanURL, apiKey: cleanKey)

        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let connection = ProviderConnection(
            id: UUID(),
            provider: provider,
            name: cleanName.isEmpty ? provider.shortName : cleanName,
            baseURL: cleanURL,
            isEnabled: true,
            models: models,
            lastRefreshedAt: Date(),
            lastError: nil
        )
        if !cleanKey.isEmpty {
            try KeychainStore.save(cleanKey, account: connection.keyAccount)
        }
        connections.append(connection)
        saveConnections()
        statusMessage = "Connected \(connection.name): \(models.count) models found — testing which ones answer..."
        await verifyModels(connectionID: connection.id)
        if autoArrangeWaterfall {
            arrangeWaterfall()
        }
        return connection
    }

    func refreshConnection(id: UUID) async {
        guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
        let connection = connections[index]
        let key = KeychainStore.read(account: connection.keyAccount) ?? ""
        do {
            let models = try await ModelDiscovery.discover(provider: connection.provider, baseURL: connection.baseURL, apiKey: key)
            guard let current = connections.firstIndex(where: { $0.id == id }) else { return }
            connections[current].models = models
            connections[current].lastRefreshedAt = Date()
            connections[current].lastError = nil
            saveConnections()
            await verifyModels(connectionID: id, force: true)
        } catch {
            guard let current = connections.firstIndex(where: { $0.id == id }) else { return }
            connections[current].lastError = error.localizedDescription
        }
        saveConnections()
        if autoArrangeWaterfall {
            arrangeWaterfall()
        }
    }

    func setConnectionEnabled(id: UUID, enabled: Bool) {
        guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
        connections[index].isEnabled = enabled
        saveConnections()
        if autoArrangeWaterfall {
            arrangeWaterfall()
        }
    }

    func removeConnection(id: UUID) {
        guard let index = connections.firstIndex(where: { $0.id == id }) else { return }
        let removed = connections.remove(at: index)
        KeychainStore.delete(account: removed.keyAccount)
        apiPool.removeAll { $0.connectionID == id }
        saveConnections()
        saveAPIPool()
        if autoArrangeWaterfall {
            arrangeWaterfall()
        }
        statusMessage = "Disconnected \(removed.name)"
    }

    func rankedWaterfallPreview() -> [ModelRanker.RankedModel] {
        let access = Dictionary(uniqueKeysWithValues: connections.map {
            ($0.id, (key: KeychainStore.read(account: $0.keyAccount) ?? "", baseURL: $0.baseURL))
        })
        let store = ModelHealthStore.shared
        return ModelRanker.arrange(
            connections: connections,
            strategy: waterfallStrategy,
            preferVision: groundingMode != .localOCR,
            requireVision: requireVisionModels,
            freeOnly: freeModelsOnly,
            perConnection: modelsPerConnection,
            maxSlots: Self.maxPoolSlots,
            health: { connectionID, model in
                guard let entry = access[connectionID] else { return (1, Int.max) }
                return (
                    store.rank(apiKey: entry.key, baseURL: entry.baseURL, model: model),
                    store.latency(apiKey: entry.key, baseURL: entry.baseURL, model: model)
                )
            }
        )
    }

    /// Number of top-ranked candidates per connection that are live-tested.
    nonisolated static let modelsToVerify = 8
    @Published private(set) var verifyingConnectionIDs: Set<UUID> = []

    /// Live-tests a connection's best candidate models (tiny request each) so the waterfall only uses models that
    /// actually answer for this key. Results are cached; `force` re-tests even fresh ones.
    func verifyModels(connectionID: UUID, force: Bool = false) async {
        guard let connection = connections.first(where: { $0.id == connectionID }), connection.isEnabled,
              !verifyingConnectionIDs.contains(connectionID) else { return }
        let key = KeychainStore.read(account: connection.keyAccount)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty || connection.isLocal else { return }
        let candidates = ModelRanker.arrange(
            connections: [connection],
            strategy: waterfallStrategy,
            preferVision: groundingMode != .localOCR,
            requireVision: requireVisionModels,
            freeOnly: freeModelsOnly,
            perConnection: Self.modelsToVerify,
            maxSlots: Self.modelsToVerify
        ).map(\.model.id)
        let store = ModelHealthStore.shared
        let toTest = force ? candidates : candidates.filter { store.record(apiKey: key, baseURL: connection.baseURL, model: $0) == nil }
        guard !toTest.isEmpty else { return }

        verifyingConnectionIDs.insert(connectionID)
        defer { verifyingConnectionIDs.remove(connectionID) }
        let outcomes = await ModelProbe.probe(provider: connection.provider, baseURL: connection.baseURL, apiKey: key, models: toTest)
        let working = outcomes.filter { $0.status.isUsable }
        if let fastest = working.min(by: { ($0.latencyMs ?? .max) < ($1.latencyMs ?? .max) }) {
            statusMessage = "\(connection.name): \(working.count)/\(outcomes.count) models answer — fastest \(Self.friendlyModelDisplayName(fastest.model)) (\(fastest.latencyMs ?? 0)ms)"
        } else {
            statusMessage = "\(connection.name): none of the top \(outcomes.count) models answered — check the key or try again later"
        }
        DiagnosticLog.shared.record("Model check \(connection.name): " + outcomes.map { "\($0.model)=\($0.status.rawValue)" }.joined(separator: ", "))
    }

    func healthRecord(connectionID: UUID, model: String) -> ModelHealthStore.Record? {
        guard let connection = connections.first(where: { $0.id == connectionID }) else { return nil }
        let key = KeychainStore.read(account: connection.keyAccount) ?? ""
        return ModelHealthStore.shared.record(apiKey: key, baseURL: connection.baseURL, model: model)
    }

    /// One line describing the model that answers first right now, for Settings.
    func activeModelSummary(isPro: Bool = false) -> (text: String, isHealthy: Bool)? {
        let keyed = orderedWaterfallSlots(allowMultiProviderPool: isPro).filter { $0.isEnabled && !$0.apiKey.isEmpty }
        // The router skips models known to fail, so report the first one it will actually use.
        guard let slot = keyed.first(where: { ModelHealthStore.shared.isUsable($0) }) ?? keyed.first else {
            return connections.isEmpty ? nil : ("No connected model has a key — reconnect the provider", false)
        }
        let name = Self.friendlyModelDisplayName(slot.modelName)
        guard let record = ModelHealthStore.shared.record(apiKey: slot.apiKey, baseURL: slot.baseURL, model: slot.modelName) else {
            return ("Default model: \(name) — not tested yet", true)
        }
        if record.status.isUsable {
            return ("Default model: \(name) — working\(record.latencyMs.map { " (\($0)ms)" } ?? "")", true)
        }
        return ("Default model: \(name) — \(record.status.label.lowercased()); press Test Models Now", false)
    }

    /// At launch: tests connections whose top models have no recent result, then re-arranges.
    func verifyStaleConnections() async {
        for connection in connections where connection.isEnabled {
            await verifyModels(connectionID: connection.id)
        }
        if autoArrangeWaterfall && !connections.isEmpty {
            arrangeWaterfall()
        }
    }

    /// Rebuilds the waterfall from every connected model, best-first for the chosen strategy.
    /// Manually added slots are kept after the auto-arranged ones (duplicates of the same model are dropped).
    func arrangeWaterfall() {
        let manual = apiPool.filter { $0.connectionID == nil }
        let manualRoom = max(0, Self.maxPoolSlots - manual.count)
        let ranked = rankedWaterfallPreview().prefix(max(manualRoom, Self.maxPoolSlots / 2))

        let existingEnabled = Dictionary(uniqueKeysWithValues: apiPool.map { ($0.id, $0.isEnabled) })
        var generated: [APIPoolProfile] = ranked.map { item in
            let slotID = Self.stableSlotID(connectionID: item.connectionID, model: item.model.id)
            return APIPoolProfile(
                id: slotID,
                name: "\(item.connectionName) · \(Self.friendlyModelDisplayName(item.model.id))",
                provider: item.provider,
                baseURL: item.baseURL,
                modelName: item.model.id,
                isEnabled: existingEnabled[slotID] ?? true,
                dailyRequestCap: item.provider.defaultDailyRequestCap,
                usesDefaultAPIKey: false,
                connectionID: item.connectionID
            )
        }
        let generatedKeys = Set(generated.map { "\($0.provider.rawValue)|\($0.modelName)" })
        let hasDefaultKey = currentAPIKey() != nil
        let keptManual = manual.filter { profile in
            // The legacy "default key" slot is only useful while a default key exists.
            if profile.usesDefaultAPIKey { return hasDefaultKey || generated.isEmpty }
            return !generatedKeys.contains("\(profile.provider.rawValue)|\(profile.modelName)")
        }
        generated.append(contentsOf: keptManual)
        apiPool = Array(generated.prefix(Self.maxPoolSlots))
        saveAPIPool()
        statusMessage = "Waterfall arranged: \(apiPool.count) slots (\(waterfallStrategy.displayName))"
    }

    nonisolated static func stableSlotID(connectionID: UUID, model: String) -> UUID {
        let digest = SHA256.hash(data: Data("\(connectionID.uuidString)|\(model)".utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private func saveConnections() {
        if let data = try? JSONEncoder().encode(connections) {
            UserDefaults.standard.set(data, forKey: DefaultsKey.connections)
        }
    }

    private static func loadConnections() -> [ProviderConnection] {
        guard let data = UserDefaults.standard.data(forKey: DefaultsKey.connections),
              let decoded = try? JSONDecoder().decode([ProviderConnection].self, from: data)
        else {
            return []
        }
        return decoded
    }

    // MARK: - Local Model (Ollama) & Hybrid Routing

    nonisolated static let localSlotID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    nonisolated static let localBaseURL = "http://127.0.0.1:11434/v1"

    var localSlotCandidate: LLMRouter.SlotCandidate? {
        let tag = localModelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty else { return nil }
        return LLMRouter.SlotCandidate(
            id: Self.localSlotID,
            name: "On-device · \(Self.friendlyModelDisplayName(tag))",
            provider: .openAICompatible,
            baseURL: Self.localBaseURL,
            modelName: tag,
            fallbackModelName: "",
            apiKey: "",
            isEnabled: true,
            dailyRequestCap: nil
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
        lastCitations = []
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

    /// Review sheet with every item's answer / code, score progression, fixes and explanations.
    func studyNotesMarkdown() -> String {
        StudyNotesExporter.markdown(entries: Array(sessionLog.reversed()), freeModelsOnly: freeModelsOnly)
    }

    func sessionLogAsMarkdown() -> String {
        guard !sessionLog.isEmpty else {
            return "# OpticCue Session Log\n\n_No questions recorded in this session._\n"
        }
        let ordered = sessionLog.reversed()
        var lines = [
            "# OpticCue Session Log",
            "",
            "| # | Question | Answer | Score | Confidence | Reasoning | Sources | Model | Latency |",
            "|---|---|---|---|---|---|---|---|---|"
        ]
        for (idx, item) in ordered.enumerated() {
            let qLabel = item.questionNumber.map { "Q\($0)" } ?? "#\(idx + 1)"
            let qSafe = escapeMarkdownCell(item.questionSnippet)
            let aSafe = escapeMarkdownCell(item.pickedAnswers)
            let rSafe = escapeMarkdownCell(item.reasoning)
            let conf = "\(Int((item.confidence * 100).rounded()))%"
            let model = escapeMarkdownCell("\(item.providerName) / \(item.modelName)")
            let lat = "\(item.latencyMs)ms"
            let sources = escapeMarkdownCell(item.citations.isEmpty ? "—" : item.citations.joined(separator: "; "))
            let score = escapeMarkdownCell(item.scoreProgression.isEmpty ? "—" : StudyNotesExporter.progressionSummary(item.scoreProgression))
            lines.append("| \(qLabel) | \(qSafe) | \(aSafe) | \(score) | \(conf) | \(rSafe) | \(sources) | \(model) | \(lat) |")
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
