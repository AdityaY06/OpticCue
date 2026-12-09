import SwiftUI

@MainActor
final class AppState: ObservableObject {
    enum Mode: String, CaseIterable {
        case setup
        case armed
    }

    enum Provider: String, CaseIterable, Identifiable {
        case gemini
        case openAICompatible

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .gemini:
                return "Gemini"
            case .openAICompatible:
                return "OpenAI-Compatible"
            }
        }

        var defaultBaseURL: String {
            switch self {
            case .gemini:
                return "https://generativelanguage.googleapis.com/v1beta"
            case .openAICompatible:
                return "https://api.openai.com/v1"
            }
        }

        var defaultModelName: String {
            switch self {
            case .gemini:
                return "gemini-3.5-flash-lite"
            case .openAICompatible:
                return "gpt-4o-mini"
            }
        }

        var defaultFallbackModelName: String {
            switch self {
            case .gemini:
                return "gemini-2.5-flash-lite"
            case .openAICompatible:
                return ""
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

    static let apiKeyAccount = "default_api_key"

    private enum DefaultsKey {
        static let provider = "opticcue.provider"
        static let baseURL = "opticcue.baseURL"
        static let modelName = "opticcue.modelName"
        static let fallbackModelName = "opticcue.fallbackModelName"
        static let groundingMode = "opticcue.groundingMode"
        static let fullRowHighlight = "opticcue.fullRowHighlight"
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
        }
    }
    @AppStorage(DefaultsKey.baseURL) var baseURL: String = Provider.gemini.defaultBaseURL {
        willSet {
            objectWillChange.send()
        }
    }
    @AppStorage(DefaultsKey.modelName) var modelName: String = "gemini-3.5-flash-lite" {
        willSet {
            objectWillChange.send()
        }
    }
    @AppStorage(DefaultsKey.fallbackModelName) var fallbackModelName: String = "gemini-2.5-flash-lite" {
        willSet {
            objectWillChange.send()
        }
    }
    @AppStorage(DefaultsKey.groundingMode) var groundingMode: GroundingMode = .auto {
        willSet {
            objectWillChange.send()
        }
    }
    @AppStorage(DefaultsKey.fullRowHighlight) var fullRowHighlight: Bool = true {
        willSet {
            objectWillChange.send()
        }
    }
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
    @Published var hasScreenRecordingPermission: Bool = ScreenCaptureService.hasPermission()
    @Published var screenRecordingBannerVisible: Bool = false
    @Published var lastCapture: ScreenCaptureService.CapturedImage? = nil

    init() {
        let savedKey = KeychainStore.read(account: Self.apiKeyAccount)
        self.apiKeyInput = savedKey ?? ""
        self.hasSavedAPIKey = !(savedKey?.isEmpty ?? true)
        self.hasScreenRecordingPermission = ScreenCaptureService.hasPermission()
    }

    @discardableResult
    func refreshScreenRecordingPermission() -> Bool {
        let granted = ScreenCaptureService.hasPermission()
        hasScreenRecordingPermission = granted
        if granted {
            screenRecordingBannerVisible = false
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
