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
        MenuBarExtra {
            MenuBarContentView(
                appState: appDelegate.coordinator.appState,
                licenseManager: appDelegate.coordinator.licenseManager,
                quotaEngine: appDelegate.coordinator.quotaEngine,
                coordinator: appDelegate.coordinator
            )
        } label: {
            Image(systemName: "viewfinder")
                .renderingMode(.template)
                .accessibilityLabel(AppBrand.name)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(
                appState: appDelegate.coordinator.appState,
                licenseManager: appDelegate.coordinator.licenseManager,
                quotaEngine: appDelegate.coordinator.quotaEngine,
                coordinator: appDelegate.coordinator
            )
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
    let licenseManager = LicenseManager()
    let quotaEngine = QuotaEngine()
    let automationEngine = AutomationEngine()
    let liveFrameBuffer = LiveFrameBuffer()
    @Published private(set) var isOverlayVisible = false

    private var overlayController: OverlayWindowController?
    private var navController: NavWindowController?
    private let hotkeyManager = HotkeyManager()
    private var captureTask: Task<Void, Never>?
    private var automationTask: Task<Void, Never>?
    private var modeSelectionTask: Task<Void, Never>?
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
            },
            onStopAutomation: { [weak self] in
                self?.stopAutomation(reason: "Automation stopped (⌘⇧K)")
            }
        )

        syncQuotaEngine()

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.licenseManager.revalidateOnLaunch()
            self.enforceTierEntitlements()
            self.syncQuotaEngine()
            await self.refreshOpenRouterQuotas()
        }
    }

    func activeQuotaSlots(includeAPIKeys: Bool = true) -> [LLMRouter.SlotCandidate] {
        appState.orderedWaterfallSlots(
            allowMultiProviderPool: licenseManager.canUseMultiProviderPool,
            includeAPIKeys: includeAPIKeys
        )
    }

    func syncQuotaEngine() {
        quotaEngine.syncConfiguredSlots(activeQuotaSlots())
    }

    func refreshOpenRouterQuotas() async {
        await quotaEngine.refreshOpenRouterKeys(for: activeQuotaSlots())
    }

    func stop() {
        overlayController?.saveFrame()
        navController?.saveFrame()
        automationTask?.cancel()
        automationTask = nil
        captureTask?.cancel()
        captureTask = nil
        modeSelectionTask?.cancel()
        modeSelectionTask = nil
        cancelDismissTimers()
        hotkeyManager.stop()
        let buffer = liveFrameBuffer
        Task { await buffer.stop() }
    }

    func enforceTierEntitlements() {
        if !licenseManager.canUseAutoModes && appState.assistanceMode.isAutoMode {
            appState.assistanceMode = .highlighter
            navController?.hideForArmedMode()
            appState.accessibilityBannerVisible = false
        }
        if !licenseManager.canUseMultiProviderPool && appState.provider != .gemini {
            appState.provider = .gemini
        }
        syncQuotaEngine()
    }

    func selectProvider(_ provider: AppState.Provider) {
        if provider != .gemini && !licenseManager.canUseMultiProviderPool {
            appState.provider = .gemini
            appState.statusMessage = "Multi-Provider endpoints require Pro — upgrade in Settings"
            return
        }
        appState.provider = provider
        syncQuotaEngine()
    }

    func selectAssistanceMode(_ mode: AppState.AssistanceMode) {
        modeSelectionTask?.cancel()
        modeSelectionTask = nil

        guard mode.isAutoMode else {
            automationTask?.cancel()
            automationTask = nil
            hotkeyManager.removeEscapeKillSwitch()
            let buffer = liveFrameBuffer
            Task { await buffer.stop() }
            appState.isAutomationRunning = false
            appState.assistanceMode = .highlighter
            appState.accessibilityBannerVisible = false
            automationEngine.clearCalibration()
            navController?.hideForArmedMode()
            return
        }
        if licenseManager.tier == .master {
            applyAutoModeSelection(mode)
            return
        }
        guard licenseManager.canUseAutoModes || licenseManager.hasStoredLicense else {
            appState.assistanceMode = .highlighter
            navController?.hideForArmedMode()
            appState.statusMessage = "\(mode.displayName) requires Pro — upgrade in Settings"
            return
        }
        appState.statusMessage = "Validating Pro license for \(mode.displayName)..."
        modeSelectionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let valid = await self.licenseManager.revalidateBeforeAutoMode()
            guard !Task.isCancelled else { return }
            if valid {
                self.applyAutoModeSelection(mode)
            } else {
                self.enforceTierEntitlements()
                self.appState.statusMessage = "Pro license required for \(mode.displayName)"
            }
        }
    }

    private func applyAutoModeSelection(_ mode: AppState.AssistanceMode) {
        appState.assistanceMode = mode
        if !appState.refreshAccessibilityPermission() {
            appState.accessibilityBannerVisible = true
            AccessibilityHelper.requestPermissionIfNeeded()
            appState.statusMessage = "\(mode.displayName) selected — grant Accessibility access"
        } else {
            appState.statusMessage = "\(mode.displayName) selected"
        }
        if overlayController?.isVisible == true && appState.mode == .setup {
            ensureNavPanel().showForSetup()
        }
    }

    func showOverlay(mode: AppState.Mode) {
        switch mode {
        case .setup:
            automationTask?.cancel()
            automationTask = nil
            hotkeyManager.removeEscapeKillSwitch()
            let buffer = liveFrameBuffer
            Task { await buffer.stop() }
            appState.isAutomationRunning = false
            appState.automationProgressText = nil
            appState.lowConfidenceFlashActive = false
            ensureOverlay().show(mode: .setup)
            if appState.assistanceMode.isAutoMode {
                ensureNavPanel().showForSetup()
            } else {
                navController?.hideForArmedMode()
            }
            isOverlayVisible = true

        case .armed:
            let requestedMode = appState.assistanceMode
            if requestedMode.isAutoMode {
                if !appState.refreshScreenRecordingPermission() {
                    appState.screenRecordingBannerVisible = true
                    appState.statusMessage = "Screen Recording permission required — open menu bar"
                    ensureOverlay().show(mode: .setup)
                    ensureNavPanel().showForSetup()
                    isOverlayVisible = true
                    return
                }
                if !appState.refreshAccessibilityPermission() {
                    appState.accessibilityBannerVisible = true
                    AccessibilityHelper.requestPermissionIfNeeded()
                    appState.statusMessage = "Accessibility permission required for \(requestedMode.displayName)"
                    ensureOverlay().show(mode: .setup)
                    ensureNavPanel().showForSetup()
                    isOverlayVisible = true
                    return
                }
                guard validateWaterfallCredentialsOrShowError() else {
                    ensureOverlay().show(mode: .setup)
                    ensureNavPanel().showForSetup()
                    isOverlayVisible = true
                    return
                }

                let navTarget = ensureNavPanel().captureTarget
                ensureNavPanel().hideForArmedMode()
                ensureOverlay().show(mode: .armed)
                isOverlayVisible = true

                startAutoModeSession(
                    assistanceMode: requestedMode,
                    navTargetForCalibration: navTarget
                )
            } else {
                if !appState.refreshScreenRecordingPermission() {
                    appState.screenRecordingBannerVisible = true
                }
                navController?.hideForArmedMode()
                ensureOverlay().show(mode: .armed)
                isOverlayVisible = true
            }
        }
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

    func openAccessibilitySettings() {
        AccessibilityHelper.openSystemSettings()
    }

    func requestAccessibilityPermission() {
        _ = AccessibilityHelper.requestPermissionIfNeeded()
        appState.refreshAccessibilityPermission()
    }

    func stopAutomation(reason: String = "Automation stopped") {
        let wasRunning = (automationTask != nil) || appState.isAutomationRunning || appState.isCapturing
        automationTask?.cancel()
        automationTask = nil
        captureTask?.cancel()
        captureTask = nil
        hotkeyManager.removeEscapeKillSwitch()
        let buffer = liveFrameBuffer
        Task { await buffer.stop() }
        automationEngine.cancelAmberFlash()
        appState.isAutomationRunning = false
        appState.isCapturing = false
        appState.isLoading = false
        appState.isRetrying = false
        appState.automationProgressText = nil
        appState.lowConfidenceFlashActive = false
        if wasRunning {
            showTransientErrorPill("Stopped", status: reason)
        }
    }

    func clearHighlight() {
        automationTask?.cancel()
        automationTask = nil
        captureTask?.cancel()
        captureTask = nil
        hotkeyManager.removeEscapeKillSwitch()
        let buffer = liveFrameBuffer
        Task { await buffer.stop() }
        automationEngine.cancelAmberFlash()
        cancelDismissTimers()
        appState.isAutomationRunning = false
        appState.automationProgressText = nil
        appState.lowConfidenceFlashActive = false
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
        guard !appState.isCapturing && !appState.isAutomationRunning else { return }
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
            showTransientErrorPill(
                "Screen Permission",
                status: "Screen Recording permission required — open menu bar"
            )
            appState.screenRecordingBannerVisible = true
            return
        }

        if appState.assistanceMode.isAutoMode {
            guard appState.refreshAccessibilityPermission() else {
                appState.accessibilityBannerVisible = true
                AccessibilityHelper.requestPermissionIfNeeded()
                showTransientErrorPill(
                    "Accessibility",
                    status: "Accessibility permission required for Auto modes"
                )
                return
            }
            guard validateWaterfallCredentialsOrShowError() else {
                return
            }
            let navTarget = (automationEngine.cachedCalibration == nil) ? ensureNavPanel().captureTarget : nil
            startAutoModeSession(
                assistanceMode: appState.assistanceMode,
                navTargetForCalibration: navTarget
            )
            return
        }

        licenseManager.refreshDailyCaptureCounter()
        guard licenseManager.canCaptureToday else {
            showTransientErrorPill(
                "Limit 5/5",
                status: "Free daily limit reached (5/5) — Upgrade to Pro in Settings"
            )
            return
        }

        if !licenseManager.canUseMultiProviderPool && appState.provider != .gemini {
            showTransientErrorPill(
                "Pro Required",
                status: "Multi-Provider endpoints require Pro — switch to Gemini or upgrade"
            )
            return
        }

        cancelDismissTimers()

        let target = overlayController.captureTarget
        let waterfallSlots = activeQuotaSlots()
        let enabledSlots = waterfallSlots.filter { $0.isEnabled }
        guard validateWaterfallCredentialsOrShowError() else {
            return
        }

        let routeConfig = LLMRouter.RouteRequestConfig(
            assistanceMode: .highlighter,
            groundingMode: appState.groundingMode,
            fullRowHighlight: appState.fullRowHighlight,
            slots: waterfallSlots
        )

        appState.isCapturing = true
        appState.isLoading = true
        appState.isRetrying = false
        appState.highlightRects = []
        appState.answerBadgeText = nil
        appState.errorBadgeText = nil
        appState.lowConfidenceFlashActive = false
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
                self.licenseManager.consumeFreeCaptureIfNeeded()

                self.appState.statusMessage = routeConfig.groundingMode == .visionBox
                    ? "Solving via \(enabledSlots[0].name)..."
                    : "Running Vision OCR & solving..."

                let result = try await LLMRouter.solveAndGround(
                    image: captured.cgImage,
                    config: routeConfig,
                    quotaEngine: self.quotaEngine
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
                let cacheSuffix = result.wasCacheHit ? " (0ms cached)" : ""
                self.appState.statusMessage = validHighlightCount == 0
                    ? "Answer: \(answerText) (pill fallback)\(cacheSuffix)"
                    : "Answer: \(answerText)\(cacheSuffix)"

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

    private func validateWaterfallCredentialsOrShowError() -> Bool {
        let waterfallSlots = activeQuotaSlots()
        let enabledSlots = waterfallSlots.filter { $0.isEnabled }
        if enabledSlots.isEmpty {
            showTransientErrorPill("No API Slots", status: "Enable at least one API slot in Settings")
            return false
        }
        if enabledSlots.allSatisfy({ $0.modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            showTransientErrorPill("Missing Model", status: LLMClient.LLMError.missingModelName.localizedDescription)
            return false
        }
        let hasUsableCredential = enabledSlots.contains { slot in
            if !slot.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            if slot.provider == .openAICompatible,
               let host = URL(string: slot.baseURL)?.host?.lowercased(),
               host == "localhost" || host == "127.0.0.1" || host == "::1" {
                return true
            }
            return false
        }
        if !hasUsableCredential {
            showTransientErrorPill("Missing API Key", status: LLMClient.LLMError.missingAPIKey.localizedDescription)
            return false
        }
        return true
    }

    private func startAutoModeSession(
        assistanceMode: AppState.AssistanceMode,
        navTargetForCalibration: ScreenCaptureService.CaptureTarget?
    ) {
        cancelDismissTimers()
        automationTask?.cancel()
        automationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.hotkeyManager.installEscapeKillSwitch { [weak self] in
                self?.stopAutomation(reason: "Automation stopped (Esc)")
            }
            defer {
                self.hotkeyManager.removeEscapeKillSwitch()
                self.automationTask = nil
            }

            let allowed = await self.licenseManager.revalidateBeforeAutoMode()
            guard !Task.isCancelled else { return }
            if !allowed {
                self.enforceTierEntitlements()
                self.showTransientErrorPill(
                    "Pro Required",
                    status: "Pro license required for Auto modes — reverted to Highlighter"
                )
                return
            }

            self.navController?.hideForArmedMode()

            if let navTargetForCalibration {
                self.appState.statusMessage = "Calibrating NavFrame..."
                self.appState.automationProgressText = "Calibrating NavFrame..."
                do {
                    let calibration = try await NavCalibrator.calibrate(
                        target: navTargetForCalibration,
                        totalQuestionsHint: self.appState.totalQuestionsOverride
                    )
                    guard !Task.isCancelled else { return }
                    self.automationEngine.updateCalibration(calibration)
                } catch is CancellationError {
                    return
                } catch {
                    // Proceed even if NavFrame had no text (allows single-question Auto mode).
                    self.automationEngine.updateCalibration(nil)
                }
            }

            if let questionTarget = self.overlayController?.captureTarget {
                try? await self.liveFrameBuffer.start(target: questionTarget)
                if Task.isCancelled {
                    await self.liveFrameBuffer.stop()
                    return
                }
            }

            await self.automationEngine.runLoop(
                startingQuestion: 1,
                assistanceMode: assistanceMode,
                appState: self.appState,
                licenseManager: self.licenseManager,
                quotaEngine: self.quotaEngine,
                liveFrameBuffer: self.liveFrameBuffer,
                captureTargetProvider: { [weak self] in
                    guard let self, let overlay = self.overlayController, overlay.isVisible else {
                        return nil
                    }
                    return overlay.captureTarget
                },
                waterfallSlotsProvider: { [weak self] in
                    self?.activeQuotaSlots() ?? []
                },
                onRequireRevalidation: { [weak self] in
                    guard let self else { return false }
                    let valid = await self.licenseManager.revalidateBeforeAutoMode()
                    if !valid {
                        self.enforceTierEntitlements()
                    }
                    return valid
                },
                onShowTransientError: { [weak self] pill, status in
                    self?.showTransientErrorPill(pill, status: status)
                },
                onScheduleAnswerDismiss: { [weak self] in
                    self?.scheduleAnswerAutoDismiss()
                }
            )

            await self.liveFrameBuffer.stop()
        }
    }

    private func showTransientErrorPill(_ pillText: String, status: String) {
        cancelDismissTimers()
        appState.highlightRects = []
        appState.answerBadgeText = nil
        appState.errorBadgeText = pillText
        appState.statusMessage = status
        scheduleErrorAutoDismiss()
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
        let controller = OverlayWindowController(appState: appState) { [weak self] in
            self?.showOverlay(mode: .armed)
        }
        self.overlayController = controller
        return controller
    }

    private func ensureNavPanel() -> NavWindowController {
        if let navController {
            return navController
        }
        let controller = NavWindowController(appState: appState)
        self.navController = controller
        return controller
    }
}

private struct PopoverContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

private struct MenuBarContentView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var licenseManager: LicenseManager
    @ObservedObject var quotaEngine: QuotaEngine
    @ObservedObject var coordinator: AppCoordinator
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss
    @State private var measuredContentHeight: CGFloat = 440

    private var isArmedActive: Bool {
        coordinator.isOverlayVisible && appState.mode == .armed
    }

    private var boundedPopoverHeight: CGFloat {
        min(max(measuredContentHeight, 260), 520)
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Label(AppBrand.name, systemImage: "viewfinder")
                    .font(.headline)
                Spacer()
                PlanBadgeView(licenseManager: licenseManager)
                Text(isArmedActive ? "Armed" : "Setup")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7)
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

            if (appState.assistanceMode.isAutoMode && !appState.hasAccessibilityPermission) || appState.accessibilityBannerVisible {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Accessibility Access Required", systemImage: "hand.raised.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)

                    Text("Grant Accessibility permission so \(AppBrand.name) can click answers and type into fields in Auto modes.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        Button("Request Access") {
                            coordinator.requestAccessibilityPermission()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button("Open Settings") {
                            coordinator.openAccessibilitySettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.orange.opacity(0.4), lineWidth: 1)
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                Picker("Mode", selection: Binding(
                    get: { appState.assistanceMode },
                    set: { coordinator.selectAssistanceMode($0) }
                )) {
                    ForEach(AppState.AssistanceMode.allCases) { mode in
                        if mode.isAutoMode && !licenseManager.canUseAutoModes {
                            Text("\(mode.displayName) (Pro)").tag(mode)
                        } else {
                            Text(mode.displayName).tag(mode)
                        }
                    }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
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

                if appState.isAutomationRunning {
                    MenuActionButton(
                        title: "Stop Automation",
                        systemImage: "hand.raised.slash.fill",
                        shortcutHint: "Esc / ⌘⇧K"
                    ) {
                        coordinator.stopAutomation(reason: "Automation stopped from menu")
                    }
                } else {
                    MenuActionButton(
                        title: appState.isCapturing ? "Capturing..." : "Capture Question",
                        systemImage: "camera.viewfinder"
                    ) {
                        coordinator.captureQuestion()
                        dismiss()
                    }
                    .disabled(appState.isCapturing || !isArmedActive || !licenseManager.canCaptureToday)
                }

                MenuActionButton(title: "Clear Highlight", systemImage: "xmark.circle") {
                    coordinator.clearHighlight()
                }
            }

            if licenseManager.tier == .free && !licenseManager.canCaptureToday {
                HStack {
                    Text("Daily free limit reached (5/5).")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Upgrade") {
                        licenseManager.openUpgradeCheckout()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }
            }

            Divider()

            APIFuelCardView(
                quotaEngine: quotaEngine,
                coordinator: coordinator
            )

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
        .frame(width: 340, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: PopoverContentHeightKey.self,
                    value: proxy.size.height
                )
            }
        }
        }
        .frame(width: 340, height: boundedPopoverHeight)
        .onPreferenceChange(PopoverContentHeightKey.self) { newHeight in
            let rounded = newHeight.rounded(.up)
            guard rounded > 0, abs(measuredContentHeight - rounded) > 0.5 else { return }
            measuredContentHeight = rounded
        }
        .onAppear {
            appState.refreshScreenRecordingPermission()
            appState.refreshAccessibilityPermission()
            licenseManager.refreshDailyCaptureCounter()
            quotaEngine.refreshExpiredResets()
            coordinator.enforceTierEntitlements()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appState.refreshScreenRecordingPermission()
            appState.refreshAccessibilityPermission()
            licenseManager.refreshDailyCaptureCounter()
            quotaEngine.refreshExpiredResets()
            coordinator.syncQuotaEngine()
        }
    }
}

private struct APIFuelCardView: View {
    @ObservedObject var quotaEngine: QuotaEngine
    @ObservedObject var coordinator: AppCoordinator

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let now = context.date
            let slots = coordinator.activeQuotaSlots(includeAPIKeys: false)
            let summary = quotaEngine.fuelSummary(for: slots, now: now)
            let hasOpenRouter = slots.contains { $0.provider == .openRouter && $0.isEnabled }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Label("Today's API Fuel", systemImage: "fuelpump.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)

                    Spacer()

                    if hasOpenRouter {
                        Button {
                            Task {
                                await coordinator.refreshOpenRouterQuotas()
                            }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                        .help("Refresh OpenRouter key balance")
                    }

                    Text(summary.badgeText)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }

                if summary.rows.isEmpty {
                    Text("No active API slots configured")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(summary.rows) { row in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 4) {
                                    Text(row.detailText)
                                        .font(.caption2)
                                        .foregroundStyle(row.isExhausted ? .red : .secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)

                                    Spacer(minLength: 4)

                                    if row.isExhausted {
                                        Text("0 left")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.red)
                                    } else if row.isCoolingDown {
                                        Text("Cooling \(row.cooldownSecondsRemaining)s")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.orange)
                                    }
                                }

                                if let fraction = row.progressFraction {
                                    FuelProgressBar(
                                        fraction: fraction,
                                        isCoolingDown: row.isCoolingDown,
                                        isExhausted: row.isExhausted
                                    )
                                }
                            }
                        }
                    }
                }

                if let failover = quotaEngine.liveFailoverStatus, !failover.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                        Text(failover)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.secondary.opacity(0.18), lineWidth: 1)
            )
        }
    }
}

private struct FuelProgressFillShape: Shape {
    let fraction: Double

    func path(in rect: CGRect) -> Path {
        let clamped = min(max(fraction, 0), 1)
        guard clamped > 0, rect.width > 0, rect.height > 0 else {
            return Path()
        }
        let fillRect = CGRect(
            x: rect.minX,
            y: rect.minY,
            width: rect.width * clamped,
            height: rect.height
        )
        return Path(roundedRect: fillRect, cornerSize: CGSize(width: rect.height / 2, height: rect.height / 2))
    }
}

private struct FuelProgressBar: View {
    let fraction: Double
    let isCoolingDown: Bool
    let isExhausted: Bool

    private var barColor: Color {
        if isExhausted || fraction <= 0 {
            return .red
        }
        if isCoolingDown || fraction <= 0.25 {
            return .orange
        }
        return Color(red: 0.08, green: 0.80, blue: 0.45)
    }

    var body: some View {
        Capsule()
            .fill(Color.secondary.opacity(0.18))
            .overlay {
                FuelProgressFillShape(fraction: fraction)
                    .fill(barColor)
            }
            .clipShape(Capsule())
            .frame(height: 4)
    }
}

private struct PlanBadgeView: View {
    @ObservedObject var licenseManager: LicenseManager

    private var badgeColor: Color {
        switch licenseManager.tier {
        case .free:
            return .secondary
        case .pro:
            return .green
        case .master:
            return .purple
        }
    }

    var body: some View {
        Text(licenseManager.planBadgeText)
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(badgeColor.opacity(0.16), in: Capsule())
            .foregroundStyle(badgeColor)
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
    @ObservedObject var licenseManager: LicenseManager
    @ObservedObject var quotaEngine: QuotaEngine
    @ObservedObject var coordinator: AppCoordinator

    @State private var hasScreenPermission = ScreenCaptureService.hasPermission()
    @State private var hasAccessibilityPermission = AccessibilityHelper.isTrusted()
    @State private var launchAtLogin = (SMAppService.mainApp.status == .enabled)
    @State private var loginItemNote: String? = nil

    @State private var newPoolName = ""
    @State private var newPoolProvider: AppState.Provider = .groq
    @State private var newPoolBaseURL = AppState.Provider.groq.defaultBaseURL
    @State private var newPoolModel = AppState.Provider.groq.defaultModelName
    @State private var newPoolDailyCapText = ""
    @State private var newPoolAPIKey = ""

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("License & Plan") {
                    HStack {
                        Text("Current Plan:")
                        Spacer()
                        PlanBadgeView(licenseManager: licenseManager)
                    }

                    TextField(
                        "License Key",
                        text: $licenseManager.licenseKeyInput,
                        prompt: Text("Enter license key or OPTICCUE-M- master key")
                    )
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        let trimmed = licenseManager.licenseKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty, !licenseManager.isProcessing else { return }
                        Task {
                            await licenseManager.activateEnteredKey()
                            coordinator.enforceTierEntitlements()
                        }
                    }

                    HStack {
                        Button("Activate") {
                            Task {
                                await licenseManager.activateEnteredKey()
                                coordinator.enforceTierEntitlements()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(
                            licenseManager.isProcessing
                                || licenseManager.licenseKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )

                        Button("Deactivate", role: .destructive) {
                            Task {
                                await licenseManager.deactivate()
                                coordinator.enforceTierEntitlements()
                            }
                        }
                        .disabled(
                            licenseManager.isProcessing
                                || (licenseManager.tier == .free && !licenseManager.hasStoredLicense)
                        )

                        if licenseManager.isProcessing {
                            ProgressView()
                                .controlSize(.small)
                        }

                        Spacer()

                        if licenseManager.tier == .free {
                            Button("Upgrade to Pro") {
                                licenseManager.openUpgradeCheckout()
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    if !licenseManager.statusMessage.isEmpty {
                        Text(licenseManager.statusMessage)
                            .font(.caption)
                            .foregroundStyle(licenseManager.statusIsError ? .red : .secondary)
                    }
                }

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
                    Picker("Mode", selection: Binding(
                        get: { appState.assistanceMode },
                        set: { coordinator.selectAssistanceMode($0) }
                    )) {
                        ForEach(AppState.AssistanceMode.allCases) { mode in
                            if mode.isAutoMode && !licenseManager.canUseAutoModes {
                                Text("\(mode.displayName) (Pro)").tag(mode)
                            } else {
                                Text(mode.displayName).tag(mode)
                            }
                        }
                    }

                    Picker("Provider", selection: Binding(
                        get: { appState.provider },
                        set: { coordinator.selectProvider($0) }
                    )) {
                        ForEach(AppState.Provider.allCases) { provider in
                            if provider != .gemini && !licenseManager.canUseMultiProviderPool {
                                Text("\(provider.displayName) (Pro)").tag(provider)
                            } else {
                                Text(provider.displayName).tag(provider)
                            }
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

                    if appState.provider == .gemini {
                        TextField(
                            "Daily RPD Cap",
                            value: Binding(
                                get: { appState.primaryDailyRequestCap },
                                set: { newValue in
                                    appState.primaryDailyRequestCap = max(1, newValue)
                                    coordinator.syncQuotaEngine()
                                }
                            ),
                            format: .number
                        )
                        .textFieldStyle(.roundedBorder)
                    }

                    Picker("Grounding Mode", selection: $appState.groundingMode) {
                        ForEach(AppState.GroundingMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }

                    Toggle("Full-Row Highlight", isOn: $appState.fullRowHighlight)

                    TextField(
                        "Total Questions",
                        text: $appState.totalQuestionsOverrideText,
                        prompt: Text("Auto-detected from NavFrame")
                    )
                    .textFieldStyle(.roundedBorder)

                    Toggle("Simulate Keystrokes (20ms)", isOn: $appState.simulateKeystrokes)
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
                            coordinator.syncQuotaEngine()
                        }
                        .disabled(!appState.hasSavedAPIKey)

                        Button("Save") {
                            appState.saveAPIKey()
                            coordinator.syncQuotaEngine()
                            Task {
                                await coordinator.refreshOpenRouterQuotas()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    Text(appState.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Multi-Provider API Pool (Waterfall · Max \(AppState.maxPoolSlots))") {
                    if licenseManager.canUseMultiProviderPool {
                        if appState.apiPool.isEmpty {
                            Text("No API waterfall slots configured yet.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(Array(appState.apiPool.enumerated()), id: \.element.id) { index, profile in
                                HStack(alignment: .center, spacing: 8) {
                                    Text("#\(index + 1)")
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 22, alignment: .leading)

                                    Toggle("", isOn: Binding(
                                        get: { profile.isEnabled },
                                        set: { _ in
                                            appState.togglePoolSlot(id: profile.id)
                                            coordinator.syncQuotaEngine()
                                        }
                                    ))
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                    .controlSize(.mini)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(profile.name)
                                            .font(.subheadline.weight(.medium))
                                        Text("\(profile.provider.shortName) · \(profile.modelName)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        if let ledger = quotaEngine.entriesBySlotID[profile.id] {
                                            Text(slotLedgerSummary(ledger))
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }

                                    Spacer()

                                    if profile.provider == .gemini || profile.dailyRequestCap != nil {
                                        TextField(
                                            "RPD",
                                            text: Binding(
                                                get: {
                                                    profile.dailyRequestCap.map(String.init) ?? ""
                                                },
                                                set: { text in
                                                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                                                    let parsed = Int(trimmed)
                                                    appState.updatePoolSlotDailyCap(id: profile.id, cap: parsed)
                                                    coordinator.syncQuotaEngine()
                                                }
                                            ),
                                            prompt: Text("RPD")
                                        )
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 62)
                                        .help("Daily RPD cap for this key")
                                    }

                                    Button {
                                        appState.movePoolSlot(id: profile.id, direction: -1)
                                        coordinator.syncQuotaEngine()
                                    } label: {
                                        Image(systemName: "arrow.up")
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(index == 0)

                                    Button {
                                        appState.movePoolSlot(id: profile.id, direction: 1)
                                        coordinator.syncQuotaEngine()
                                    } label: {
                                        Image(systemName: "arrow.down")
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(index >= appState.apiPool.count - 1)

                                    Button(role: .destructive) {
                                        appState.removePoolProfile(id: profile.id)
                                        coordinator.syncQuotaEngine()
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                        }

                        if appState.apiPool.count < AppState.maxPoolSlots {
                            VStack(alignment: .leading, spacing: 6) {
                                TextField("Label", text: $newPoolName, prompt: Text("Slot Label (e.g. Groq Backup)"))
                                    .textFieldStyle(.roundedBorder)
                                Picker("Pool Provider", selection: $newPoolProvider) {
                                    ForEach(AppState.Provider.allCases) { provider in
                                        Text(provider.displayName).tag(provider)
                                    }
                                }
                                .onChange(of: newPoolProvider) { oldValue, newValue in
                                    if newPoolBaseURL.isEmpty || newPoolBaseURL == oldValue.defaultBaseURL {
                                        newPoolBaseURL = newValue.defaultBaseURL
                                    }
                                    if newPoolModel.isEmpty || newPoolModel == oldValue.defaultModelName {
                                        newPoolModel = newValue.defaultModelName
                                    }
                                    if newValue == .gemini {
                                        if newPoolDailyCapText.isEmpty {
                                            newPoolDailyCapText = "1500"
                                        }
                                    } else if newPoolDailyCapText == "1500" {
                                        newPoolDailyCapText = ""
                                    }
                                }
                                TextField("Pool Base URL", text: $newPoolBaseURL)
                                    .textFieldStyle(.roundedBorder)
                                TextField("Pool Model", text: $newPoolModel)
                                    .textFieldStyle(.roundedBorder)
                                TextField(
                                    "Daily RPD Cap (optional)",
                                    text: $newPoolDailyCapText,
                                    prompt: Text(newPoolProvider == .gemini ? "1500" : "Auto from server")
                                )
                                .textFieldStyle(.roundedBorder)
                                SecureField("Pool API Key", text: $newPoolAPIKey, prompt: Text("Paste API key (blank for localhost)"))
                                    .textFieldStyle(.roundedBorder)
                                Button("Add to Waterfall (\(appState.apiPool.count)/\(AppState.maxPoolSlots))") {
                                    let cap = Int(newPoolDailyCapText.trimmingCharacters(in: .whitespacesAndNewlines))
                                    appState.addPoolProfile(
                                        name: newPoolName,
                                        provider: newPoolProvider,
                                        baseURL: newPoolBaseURL,
                                        modelName: newPoolModel,
                                        apiKey: newPoolAPIKey,
                                        dailyRequestCap: cap
                                    )
                                    coordinator.syncQuotaEngine()
                                    Task {
                                        await coordinator.refreshOpenRouterQuotas()
                                    }
                                    newPoolName = ""
                                    newPoolAPIKey = ""
                                }
                                .disabled(newPoolModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        } else {
                            Text("Maximum of \(AppState.maxPoolSlots) waterfall slots configured.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        HStack {
                            Label("Unlock 4-Slot Waterfall Pool with Pro", systemImage: "lock.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Upgrade to Pro") {
                                licenseManager.openUpgradeCheckout()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }

                Section("Global Hotkeys") {
                    KeyboardShortcuts.Recorder("Capture Question:", name: .captureQuestion)
                    KeyboardShortcuts.Recorder("Clear Overlay:", name: .clearOverlay)
                    KeyboardShortcuts.Recorder("Stop Automation:", name: .stopAutomation)
                }

                Section("Accessibility") {
                    HStack {
                        Text("Permission:")
                        Spacer()
                        Text(hasAccessibilityPermission ? "Granted" : "Not Granted")
                            .foregroundStyle(hasAccessibilityPermission ? .green : .orange)
                    }
                    HStack {
                        Button("Request Access") {
                            hasAccessibilityPermission = AccessibilityHelper.requestPermissionIfNeeded()
                            appState.refreshAccessibilityPermission()
                        }
                        Button("Open Accessibility Settings") {
                            AccessibilityHelper.openSystemSettings()
                        }
                    }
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
        .frame(width: 490)
        .onAppear {
            refreshSystemStatuses()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshSystemStatuses()
        }
    }

    private func refreshSystemStatuses() {
        hasScreenPermission = appState.refreshScreenRecordingPermission()
        hasAccessibilityPermission = appState.refreshAccessibilityPermission()
        licenseManager.refreshDailyCaptureCounter()
        coordinator.enforceTierEntitlements()
        coordinator.syncQuotaEngine()
        let status = SMAppService.mainApp.status
        launchAtLogin = (status == .enabled || status == .requiresApproval)
        loginItemNote = status == .requiresApproval
            ? "Approve \(AppBrand.name) in System Settings > General > Login Items."
            : nil
    }

    private func slotLedgerSummary(_ ledger: QuotaEngine.SlotQuotaState) -> String {
        let totalTok = ledger.inputTokens + ledger.outputTokens
        if ledger.provider == .openRouter, let remainingUSD = ledger.serverRemainingCreditsUSD {
            return String(
                format: "Today: %d reqs · %d tok · $%.2f left",
                ledger.requestsUsed,
                totalTok,
                max(0, remainingUSD)
            )
        }
        if let remaining = ledger.effectiveRemainingRequests(),
           let limit = ledger.effectiveLimitRequests() {
            return String(
                format: "Today: %d/%d left · %d tok · $%.3f",
                remaining,
                limit,
                totalTok,
                ledger.estimatedCostUSD
            )
        }
        return String(
            format: "Today: %d reqs · %d tok · $%.3f",
            ledger.requestsUsed,
            totalTok,
            ledger.estimatedCostUSD
        )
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

    init(appState: AppState, onStartArmed: (() -> Void)? = nil) {
        self.panel = OverlayPanel(appState: appState, onStartArmed: onStartArmed)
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

@MainActor
final class NavWindowController {
    private let panel: NavPanel

    init(appState: AppState) {
        self.panel = NavPanel(appState: appState)
    }

    var isVisible: Bool {
        panel.isVisible
    }

    var captureTarget: ScreenCaptureService.CaptureTarget {
        panel.captureTarget
    }

    func showForSetup() {
        panel.showForSetup()
    }

    func hideForArmedMode() {
        panel.hideForArmedMode()
    }

    func saveFrame() {
        panel.saveFrame()
    }
}
