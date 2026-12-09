import AppKit
import KeyboardShortcuts
import ServiceManagement
import SwiftUI

private enum AppBrand {
    static let name = "OpticCue"
    static let githubURL = URL(string: "https://github.com/AdityaY06/OpticCue")!

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }
}

@main
struct OpticCueApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra(AppBrand.name, systemImage: "viewfinder") {
            MenuBarContentView(
                appState: appDelegate.coordinator.appState,
                coordinator: appDelegate.coordinator
            )
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(appState: appDelegate.coordinator.appState)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    let coordinator = AppCoordinator()

    func applicationDidFinishLaunching(_ notification: Notification) {
        coordinator.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator.stop()
    }
}

@MainActor
final class AppCoordinator: ObservableObject {
    let appState = AppState()
    @Published private(set) var isOverlayVisible = false

    private var overlayController: OverlayWindowController?
    private let hotkeyManager = HotkeyManager()
    private var captureTask: Task<Void, Never>?
    private var autoDismissTask: Task<Void, Never>?
    private var errorDismissTask: Task<Void, Never>?
    private var lastCaptureHotkeyAt: ContinuousClock.Instant?
    private var hasStarted = false

    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        hotkeyManager.start(
            onCaptureQuestion: { [weak self] in
                self?.handleCaptureHotkey()
            },
            onClearOverlay: { [weak self] in
                self?.clearHighlight()
            }
        )
    }

    func stop() {
        overlayController?.saveFrame()
        captureTask?.cancel()
        captureTask = nil
        cancelDismissTimers()
        hotkeyManager.stop()
    }

    func showOverlay(mode: AppState.Mode) {
        if mode == .armed && !appState.refreshScreenRecordingPermission() {
            appState.screenRecordingBannerVisible = true
        }
        ensureOverlay().show(mode: mode)
        isOverlayVisible = true
    }

    func toggleArmedMode() {
        let isCurrentlyArmed = (overlayController?.isVisible == true && appState.mode == .armed)
        if !isCurrentlyArmed && !appState.refreshScreenRecordingPermission() {
            appState.screenRecordingBannerVisible = true
            appState.statusMessage = "Screen Recording permission required"
            return
        }
        let nextMode: AppState.Mode = isCurrentlyArmed ? .setup : .armed
        showOverlay(mode: nextMode)
    }

    func openScreenRecordingSettings() {
        ScreenCaptureService.openSystemSettings()
    }

    func clearHighlight() {
        captureTask?.cancel()
        captureTask = nil
        cancelDismissTimers()
        appState.clearHighlight()
    }

    func handleCaptureHotkey() {
        let now = ContinuousClock.now
        if let lastCaptureHotkeyAt, now - lastCaptureHotkeyAt < .milliseconds(400) {
            return
        }
        lastCaptureHotkeyAt = now
        captureQuestion()
    }

    func captureQuestion() {
        guard !appState.isCapturing else { return }
        guard let overlayController, overlayController.isVisible else {
            showOverlay(mode: .setup)
            appState.statusMessage = "Position the overlay frame and click Start before capturing"
            return
        }
        guard appState.mode == .armed else {
            appState.statusMessage = "Click Start to enter Armed Mode before capturing"
            return
        }
        guard appState.refreshScreenRecordingPermission() else {
            cancelDismissTimers()
            appState.screenRecordingBannerVisible = true
            appState.highlightRects = []
            appState.answerBadgeText = nil
            appState.errorBadgeText = "Screen Permission"
            appState.statusMessage = "Screen Recording permission required — open menu bar"
            scheduleErrorAutoDismiss()
            return
        }

        cancelDismissTimers()

        let target = overlayController.captureTarget
        let config = LLMClient.RequestConfig(
            provider: appState.provider,
            groundingMode: appState.groundingMode,
            baseURL: appState.baseURL,
            modelName: appState.modelName,
            fallbackModelName: appState.fallbackModelName,
            apiKey: appState.currentAPIKey() ?? "",
            fullRowHighlight: appState.fullRowHighlight
        )

        appState.isCapturing = true
        appState.isLoading = true
        appState.isRetrying = false
        appState.highlightRects = []
        appState.answerBadgeText = nil
        appState.errorBadgeText = nil
        appState.statusMessage = "Capturing overlay region..."

        captureTask?.cancel()
        captureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.appState.isCapturing = false
                self.appState.isLoading = false
                self.appState.isRetrying = false
            }

            do {
                let captured = try await ScreenCaptureService.capture(target)
                guard !Task.isCancelled else { return }
                self.appState.lastCapture = captured

                self.appState.statusMessage = config.resolvedGroundingMode == .localOCR
                    ? "Running Vision OCR & solving..."
                    : "Solving with \(config.provider.displayName)..."

                let result = try await LLMClient.solveAndGround(
                    image: captured.cgImage,
                    config: config
                ) { [weak self] message in
                    await MainActor.run {
                        guard let self, !Task.isCancelled else { return }
                        self.appState.isRetrying = true
                        self.appState.statusMessage = message
                    }
                }
                guard !Task.isCancelled else { return }

                self.appState.isRetrying = false
                withAnimation(.easeOut(duration: 0.15)) {
                    self.appState.highlightRects = result.highlightRects
                    self.appState.answerBadgeText = result.badgeText
                }

                let answerText = result.badgeText ?? "No option"
                let validHighlightCount = result.highlightRects.compactMap(OverlayView.validNormalizedRect).count
                self.appState.statusMessage = validHighlightCount == 0
                    ? "Answer: \(answerText) (pill fallback)"
                    : "Answer: \(answerText)"

                self.scheduleAnswerAutoDismiss()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.appState.isRetrying = false
                self.appState.highlightRects = []
                self.appState.answerBadgeText = nil
                self.appState.errorBadgeText = Self.conciseErrorText(for: error)
                self.appState.statusMessage = error.localizedDescription
                self.scheduleErrorAutoDismiss()
            }
        }
    }

    private func cancelDismissTimers() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        errorDismissTask?.cancel()
        errorDismissTask = nil
    }

    private func scheduleAnswerAutoDismiss() {
        autoDismissTask?.cancel()
        autoDismissTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeOut(duration: 0.15)) {
                self.appState.highlightRects = []
                self.appState.answerBadgeText = nil
            }
            self.autoDismissTask = nil
        }
    }

    private func scheduleErrorAutoDismiss() {
        errorDismissTask?.cancel()
        errorDismissTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(3))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeOut(duration: 0.15)) {
                self.appState.errorBadgeText = nil
            }
            self.errorDismissTask = nil
        }
    }

    private static func conciseErrorText(for error: Error) -> String {
        if let llmError = error as? LLMClient.LLMError {
            switch llmError {
            case .httpError(let status, _):
                return "API Error: \(status)"
            case .missingAPIKey:
                return "Missing API Key"
            case .missingModelName:
                return "Missing Model"
            case .noTextDetected:
                return "No OCR Text"
            case .invalidURL:
                return "Invalid URL"
            case .invalidResponse:
                return "Bad Response"
            case .imageEncodingFailed:
                return "Encode Error"
            }
        }
        if let captureError = error as? ScreenCaptureService.CaptureError {
            switch captureError {
            case .permissionDenied:
                return "Screen Permission"
            case .invalidCaptureRect:
                return "Invalid Frame"
            case .displayNotFound:
                return "Display Not Found"
            case .overlayNotVisible:
                return "Overlay Hidden"
            case .imageEncodingFailed:
                return "Encode Error"
            case .captureFailed:
                return "Capture Failed"
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorTimedOut:
                return "Timeout"
            case NSURLErrorNotConnectedToInternet,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorCannotFindHost:
                return "Network Error"
            default:
                break
            }
        }
        let text = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count <= 28 {
            return text
        }
        return String(text.prefix(25)) + "..."
    }

    private func ensureOverlay() -> OverlayWindowController {
        if let overlayController {
            return overlayController
        }
        let controller = OverlayWindowController(appState: appState)
        self.overlayController = controller
        return controller
    }
}

private struct MenuBarContentView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var coordinator: AppCoordinator
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss

    private var isArmedActive: Bool {
        coordinator.isOverlayVisible && appState.mode == .armed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(AppBrand.name, systemImage: "viewfinder")
                    .font(.headline)
                Spacer()
                Text(isArmedActive ? "Armed" : "Setup")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (isArmedActive ? Color.green : Color.cyan).opacity(0.18),
                        in: Capsule()
                    )
                    .foregroundStyle(isArmedActive ? .green : .cyan)
            }

            if !appState.hasScreenRecordingPermission || appState.screenRecordingBannerVisible {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Screen Recording Access Required", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)

                    Text("Grant Screen Recording permission in System Settings so \(AppBrand.name) can capture questions.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Button("Open Screen Recording Settings") {
                        coordinator.openScreenRecordingSettings()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.orange.opacity(0.4), lineWidth: 1)
                )
            }

            VStack(spacing: 4) {
                MenuActionButton(title: "Setup Frame", systemImage: "rectangle.dashed") {
                    coordinator.showOverlay(mode: .setup)
                    dismiss()
                }

                MenuActionButton(
                    title: isArmedActive ? "Stop Armed Mode" : "Start Armed Mode",
                    systemImage: isArmedActive ? "stop.circle" : "play.circle"
                ) {
                    let hadPermission = appState.refreshScreenRecordingPermission()
                    coordinator.toggleArmedMode()
                    if isArmedActive || hadPermission {
                        dismiss()
                    }
                }

                MenuActionButton(
                    title: appState.isCapturing ? "Capturing..." : "Capture Question",
                    systemImage: "camera.viewfinder"
                ) {
                    coordinator.captureQuestion()
                    dismiss()
                }
                .disabled(appState.isCapturing || !isArmedActive)

                MenuActionButton(title: "Clear Highlight", systemImage: "xmark.circle") {
                    coordinator.clearHighlight()
                }
            }

            Divider()

            Text(appState.statusMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            MenuActionButton(title: "Settings...", systemImage: "gearshape", shortcutHint: "⌘,") {
                dismiss()
                NSApp.activate()
                openSettings()
            }
            .keyboardShortcut(",", modifiers: .command)

            MenuActionButton(title: "Quit \(AppBrand.name)", systemImage: "power", shortcutHint: "⌘Q") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q", modifiers: .command)

            Divider()

            CreditFooterView(appVersion: AppBrand.version)
        }
        .padding(12)
        .frame(width: 310)
        .onAppear {
            appState.refreshScreenRecordingPermission()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appState.refreshScreenRecordingPermission()
        }
    }
}

private struct MenuActionButton: View {
    let title: String
    let systemImage: String
    var shortcutHint: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Label(title, systemImage: systemImage)
                Spacer()
                if let shortcutHint {
                    Text(shortcutHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
    }
}

private struct CreditFooterView: View {
    let appVersion: String

    var body: some View {
        HStack(spacing: 6) {
            Text("Built by SinOfGreed")
                .foregroundStyle(.secondary)
            Text("·")
                .foregroundStyle(.tertiary)
            Link("GitHub", destination: AppBrand.githubURL)
            Spacer()
            Text("v\(appVersion)")
                .foregroundStyle(.secondary)
        }
        .font(.caption)
    }
}

private struct SettingsView: View {
    @ObservedObject var appState: AppState
    @State private var hasScreenPermission = ScreenCaptureService.hasPermission()
    @State private var launchAtLogin = (SMAppService.mainApp.status == .enabled)
    @State private var loginItemNote: String? = nil

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("General") {
                    Toggle("Launch at Login", isOn: Binding(
                        get: { launchAtLogin },
                        set: { newValue in
                            updateLaunchAtLogin(enabled: newValue)
                        }
                    ))

                    if let loginItemNote {
                        Text(loginItemNote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Provider & Grounding") {
                    Picker("Provider", selection: $appState.provider) {
                        ForEach(AppState.Provider.allCases) { provider in
                            Text(provider.displayName).tag(provider)
                        }
                    }

                    TextField("Base URL", text: $appState.baseURL, prompt: Text(appState.provider.defaultBaseURL))
                        .textFieldStyle(.roundedBorder)

                    TextField("Model", text: $appState.modelName, prompt: Text(appState.provider.defaultModelName))
                        .textFieldStyle(.roundedBorder)

                    TextField(
                        "Fallback Model",
                        text: $appState.fallbackModelName,
                        prompt: Text("gemini-2.5-flash-lite (optional)")
                    )
                    .textFieldStyle(.roundedBorder)

                    Picker("Grounding Mode", selection: $appState.groundingMode) {
                        ForEach(AppState.GroundingMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }

                    Toggle("Full-Row Highlight", isOn: $appState.fullRowHighlight)
                }

                Section("API Key") {
                    SecureField("API Key", text: $appState.apiKeyInput, prompt: Text("Paste API key"))
                        .textFieldStyle(.roundedBorder)

                    HStack {
                        Label(
                            appState.hasSavedAPIKey ? "API Key stored locally on this Mac" : "No API key stored",
                            systemImage: appState.hasSavedAPIKey ? "checkmark.shield.fill" : "key.slash"
                        )
                        .font(.caption)
                        .foregroundStyle(appState.hasSavedAPIKey ? .green : .secondary)

                        Spacer()

                        Button("Delete", role: .destructive) {
                            appState.deleteAPIKey()
                        }
                        .disabled(!appState.hasSavedAPIKey)

                        Button("Save") {
                            appState.saveAPIKey()
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    Text(appState.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Global Hotkeys") {
                    KeyboardShortcuts.Recorder("Capture Question:", name: .captureQuestion)
                    KeyboardShortcuts.Recorder("Clear Overlay:", name: .clearOverlay)
                }

                Section("Screen Recording") {
                    HStack {
                        Text("Permission:")
                        Spacer()
                        Text(hasScreenPermission ? "Granted" : "Not Granted")
                            .foregroundStyle(hasScreenPermission ? .green : .orange)
                    }
                    HStack {
                        Button("Request Access") {
                            hasScreenPermission = ScreenCaptureService.requestPermissionIfNeeded()
                            appState.refreshScreenRecordingPermission()
                        }
                        Button("Open Screen Recording Settings") {
                            ScreenCaptureService.openSystemSettings()
                        }
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            CreditFooterView(appVersion: AppBrand.version)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
        }
        .frame(width: 470)
        .onAppear {
            refreshSystemStatuses()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshSystemStatuses()
        }
    }

    private func refreshSystemStatuses() {
        hasScreenPermission = appState.refreshScreenRecordingPermission()
        let status = SMAppService.mainApp.status
        launchAtLogin = (status == .enabled || status == .requiresApproval)
        loginItemNote = status == .requiresApproval
            ? "Approve \(AppBrand.name) in System Settings > General > Login Items."
            : nil
    }

    private func updateLaunchAtLogin(enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshSystemStatuses()
        } catch {
            refreshSystemStatuses()
            loginItemNote = "Could not update Launch at Login: \(error.localizedDescription)"
        }
    }
}

@MainActor
final class OverlayWindowController {
    private let panel: OverlayPanel

    init(appState: AppState) {
        self.panel = OverlayPanel(appState: appState)
    }

    var isVisible: Bool {
        panel.isVisible
    }

    var captureTarget: ScreenCaptureService.CaptureTarget {
        panel.captureTarget
    }

    func show(mode: AppState.Mode) {
        panel.setMode(mode)
    }

    func saveFrame() {
        panel.saveFrame()
    }
}
