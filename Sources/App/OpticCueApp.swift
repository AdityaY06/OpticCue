import AppKit
import KeyboardShortcuts
import ServiceManagement
import SwiftUI

private enum AppBrand {
    static let name = "OpticCue"
    static let githubURL = URL(string: "https://github.com/AdityaY06/OpticCue")!

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.2.0"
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
            MenuBarIconLabel(appState: appDelegate.coordinator.appState)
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

private struct MenuBarIconLabel: View {
    @ObservedObject var appState: AppState

    private var symbolName: String {
        if appState.isAutomationRunning {
            return "bolt.circle.fill"
        }
        if appState.isAutomationPaused {
            return "pause.circle.fill"
        }
        return "viewfinder"
    }

    private var accessibilityText: String {
        if appState.isAutomationRunning {
            return "\(AppBrand.name) (Running)"
        }
        if appState.isAutomationPaused {
            return "\(AppBrand.name) (Paused)"
        }
        return AppBrand.name
    }

    var body: some View {
        Image(systemName: symbolName)
            .renderingMode(.template)
            .accessibilityLabel(accessibilityText)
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
    private var onboardingController: OnboardingWindowController?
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
            },
            onTogglePauseAutomation: { [weak self] in
                self?.togglePauseResumeAutomation()
            }
        )

        syncQuotaEngine()

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.licenseManager.revalidateOnLaunch()
            self.enforceTierEntitlements()
            self.syncQuotaEngine()
            await self.refreshOpenRouterQuotas()

            if !self.appState.didCompleteOnboarding {
                self.showOnboardingTour()
            }
        }
    }

    func showOnboardingTour() {
        if onboardingController == nil {
            onboardingController = OnboardingWindowController(
                appState: appState,
                coordinator: self
            )
        }
        onboardingController?.show()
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
            appState.isAutomationPaused = false
            appState.pausedReason = nil
            appState.assistanceMode = .highlighter
            appState.accessibilityBannerVisible = false
            automationEngine.clearNavPlan()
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
            automationEngine.clearNavPlan()
            appState.isAutomationRunning = false
            appState.isAutomationPaused = false
            appState.pausedReason = nil
            appState.lastFailoverNotice = nil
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
                    navTargetForCalibration: navTarget,
                    isResuming: false,
                    maxSteps: nil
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

    func togglePauseResumeAutomation() {
        if appState.isAutomationRunning {
            automationEngine.requestPause(appState: appState, reason: "Paused by user")
            let buffer = liveFrameBuffer
            Task { await buffer.stop() }
            return
        }

        if appState.isAutomationPaused && appState.assistanceMode.isAutoMode {
            guard appState.refreshScreenRecordingPermission(),
                  appState.refreshAccessibilityPermission(),
                  validateWaterfallCredentialsOrShowError()
            else {
                return
            }
            let navTarget = (automationEngine.cachedNavPlan == nil) ? ensureNavPanel().captureTarget : nil
            ensureNavPanel().hideForArmedMode()
            ensureOverlay().show(mode: .armed)
            isOverlayVisible = true
            startAutoModeSession(
                assistanceMode: appState.assistanceMode,
                navTargetForCalibration: navTarget,
                isResuming: true,
                maxSteps: nil
            )
        }
    }

    func stepOnceAutomation() {
        guard !appState.isAutomationRunning else { return }
        guard appState.assistanceMode.isAutoMode else { return }
        guard appState.refreshScreenRecordingPermission(),
              appState.refreshAccessibilityPermission(),
              validateWaterfallCredentialsOrShowError()
        else {
            return
        }

        let isResuming = appState.isAutomationPaused && (automationEngine.cachedNavPlan != nil)
        let navTarget = isResuming ? nil : ensureNavPanel().captureTarget
        ensureNavPanel().hideForArmedMode()
        ensureOverlay().show(mode: .armed)
        isOverlayVisible = true

        startAutoModeSession(
            assistanceMode: appState.assistanceMode,
            navTargetForCalibration: navTarget,
            isResuming: isResuming,
            maxSteps: 1
        )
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
        let wasActive = (automationTask != nil) || appState.isAutomationRunning || appState.isAutomationPaused || appState.isCapturing
        automationTask?.cancel()
        automationTask = nil
        captureTask?.cancel()
        captureTask = nil
        hotkeyManager.removeEscapeKillSwitch()
        let buffer = liveFrameBuffer
        Task { await buffer.stop() }
        automationEngine.cancelAmberFlash()
        automationEngine.clearNavPlan()
        appState.isAutomationRunning = false
        appState.isAutomationPaused = false
        appState.pausedReason = nil
        appState.lastFailoverNotice = nil
        appState.isCapturing = false
        appState.isLoading = false
        appState.isRetrying = false
        appState.automationProgressText = nil
        appState.lowConfidenceFlashActive = false
        if wasActive {
            DiagnosticLog.shared.record(reason)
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
        appState.isAutomationPaused = false
        appState.pausedReason = nil
        appState.automationProgressText = nil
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
            let isResuming = appState.isAutomationPaused && (automationEngine.cachedNavPlan != nil)
            let navTarget = (automationEngine.cachedNavPlan == nil) ? ensureNavPanel().captureTarget : nil
            startAutoModeSession(
                assistanceMode: appState.assistanceMode,
                navTargetForCalibration: navTarget,
                isResuming: isResuming,
                maxSteps: nil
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

        let solverLabel: String = {
            if appState.hybridMode == .localOnly, let local = appState.localSlotCandidate {
                return local.name
            }
            if appState.hybridMode.usesLocal && appState.localSlotCandidate != nil {
                return "\(enabledSlots.first?.name ?? "API") + on-device"
            }
            return enabledSlots.first?.name ?? "API"
        }()

        let routeConfig = LLMRouter.RouteRequestConfig(
            assistanceMode: .highlighter,
            groundingMode: appState.groundingMode,
            fullRowHighlight: appState.fullRowHighlight,
            enableLowConfidenceVerification: appState.accuracyPreset == .maxAccuracy,
            slots: waterfallSlots,
            hybridMode: appState.hybridMode,
            localSlot: appState.localSlotCandidate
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

                self.appState.statusMessage = routeConfig.groundingMode == .localOCR
                    ? "Running Vision OCR & solving via \(solverLabel)..."
                    : "Solving via \(solverLabel)..."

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
                self.appState.lastReasoning = result.reasoning
                self.appState.lastCitations = result.citations
                self.appState.lastAnswerSummary = result.optionsSummary
                self.appState.lastConfidence = result.confidence
                self.appState.lastLatencyMs = result.latencyMs
                self.appState.lastFailoverNotice = result.failoverNotice
                self.appState.lowConfidenceFlashActive = result.confidence < LLMRouter.lowConfidenceThreshold

                self.appState.appendSessionEntry(
                    AppState.SessionLogEntry(
                        questionNumber: nil,
                        questionSnippet: result.questionSnippet ?? "Highlighter Capture",
                        pickedAnswers: result.optionsSummary ?? "—",
                        reasoning: result.reasoning ?? "No reasoning provided",
                        confidence: result.confidence,
                        providerName: result.servedProviderName ?? self.appState.provider.shortName,
                        modelName: result.servedModelName ?? self.appState.modelName,
                        latencyMs: result.latencyMs ?? 0,
                        citations: result.citations
                    )
                )

                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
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
        // An on-device model needs no API key; the router uses it even when no API slot is usable.
        if appState.hybridMode.usesLocal && appState.localSlotCandidate != nil {
            return true
        }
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
        navTargetForCalibration: ScreenCaptureService.CaptureTarget?,
        isResuming: Bool,
        maxSteps: Int?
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

            var startingQuestion = self.automationEngine.stateMachine.currentQuestionIndex
            var questionProgress: NavCalibrator.QuestionProgress? = nil

            if !isResuming {
                startingQuestion = 1
                if let questionTarget = self.overlayController?.captureTarget {
                    self.appState.statusMessage = "Reading QuestionFrame header..."
                    self.appState.automationProgressText = "Calibrating..."
                    if let initialCapture = try? await ScreenCaptureService.capture(questionTarget),
                       let initialLines = try? await VisionOCRService.recognizeLines(
                           in: initialCapture.cgImage,
                           recognitionLevel: .accurate,
                           usesLanguageCorrection: false
                       ) {
                        let parsed = NavCalibrator.parseQuestionFrameProgress(from: initialLines)
                        questionProgress = parsed
                        if let current = parsed.currentQuestion, current >= 1 {
                            startingQuestion = current
                        }
                    }
                    guard !Task.isCancelled else { return }
                }

                if let navTargetForCalibration {
                    self.appState.statusMessage = "Calibrating NavFrame..."
                    self.appState.automationProgressText = "Calibrating NavFrame..."
                    do {
                        let plan = try await NavCalibrator.calibrate(
                            target: navTargetForCalibration,
                            manualTotalQuestions: self.appState.totalQuestionsOverride,
                            questionFrameProgress: questionProgress
                        )
                        guard !Task.isCancelled else { return }
                        self.automationEngine.updateNavPlan(plan)
                    } catch is CancellationError {
                        return
                    } catch {
                        let fallbackTotal = self.appState.totalQuestionsOverride ?? questionProgress?.totalQuestions
                        let quartzRect = AccessibilityHelper.quartzRect(
                            fromAppKitRect: navTargetForCalibration.screenRect,
                            primaryDisplayHeight: navTargetForCalibration.primaryDisplayHeight
                        )
                        let center = AccessibilityHelper.quartzScreenPoint(
                            forNormalizedTopLeftRect: CGRect(x: 0, y: 0, width: 1, height: 1),
                            insideQuartzRect: quartzRect
                        )
                        self.automationEngine.updateNavPlan(
                            NavCalibrator.NavPlan(
                                mode: .directCenter(point: center),
                                totalQuestions: fallbackTotal,
                                calibratedAt: Date(),
                                detectedNumbers: [],
                                barPitchDX: nil,
                                navBounds: quartzRect,
                                fallbackNextPoint: center,
                                inferredProgressTotal: nil,
                                setupHelperText: "✓ Next button mode (will click center)",
                                isValidSetupFraming: true
                            )
                        )
                    }
                }
            }

            if let questionTarget = self.overlayController?.captureTarget {
                try? await self.liveFrameBuffer.start(
                    target: questionTarget,
                    targetProvider: { [weak self] in
                        guard let self, let overlay = self.overlayController, overlay.isVisible else {
                            return nil
                        }
                        return overlay.captureTarget
                    }
                )
                if Task.isCancelled {
                    await self.liveFrameBuffer.stop()
                    return
                }
            }

            await self.automationEngine.runLoop(
                startingQuestion: startingQuestion,
                questionFrameTotal: questionProgress?.totalQuestions,
                isResuming: isResuming,
                maxSteps: maxSteps,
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
        let controller = OverlayWindowController(
            appState: appState,
            onStartArmed: { [weak self] in
                self?.showOverlay(mode: .armed)
            },
            onTogglePause: { [weak self] in
                self?.togglePauseResumeAutomation()
            },
            onStepOnce: { [weak self] in
                self?.stepOnceAutomation()
            },
            onStopAutomation: { [weak self] in
                self?.stopAutomation(reason: "Automation stopped from HUD")
            }
        )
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

private enum PopoverDrawerTab: String, CaseIterable, Identifiable {
    case controls
    case sessionLog

    var id: String { rawValue }
}

private struct MenuBarContentView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var licenseManager: LicenseManager
    @ObservedObject var quotaEngine: QuotaEngine
    @ObservedObject var coordinator: AppCoordinator
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss
    @State private var measuredContentHeight: CGFloat = 500
    @State private var showQuickTips: Bool = false
    @State private var selectedDrawer: PopoverDrawerTab = .controls
    @State private var copiedSessionMarkdown = false

    private var isArmedActive: Bool {
        coordinator.isOverlayVisible && appState.mode == .armed
    }

    private var boundedPopoverHeight: CGFloat {
        min(max(measuredContentHeight, 300), 600)
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Label(AppBrand.name, systemImage: "viewfinder")
                        .font(.headline)
                    Spacer()
                    PlanBadgeView(licenseManager: licenseManager)
                    Text(appState.isAutomationPaused ? "Paused" : (isArmedActive ? "Armed" : "Setup"))
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            (appState.isAutomationPaused ? Color.orange : (isArmedActive ? Color.green : Color.cyan)).opacity(0.18),
                            in: Capsule()
                        )
                        .foregroundStyle(appState.isAutomationPaused ? .orange : (isArmedActive ? .green : .cyan))
                }

                Picker("View", selection: $selectedDrawer) {
                    Text("Controls").tag(PopoverDrawerTab.controls)
                    Text("Session Log (\(appState.sessionLog.count))").tag(PopoverDrawerTab.sessionLog)
                }
                .pickerStyle(.segmented)
                .controlSize(.small)

                if selectedDrawer == .sessionLog {
                    SessionLogDrawerView(
                        appState: appState,
                        copiedFeedback: $copiedSessionMarkdown
                    )
                } else {
                    controlsBody
                }

                Divider()

                HStack(spacing: 8) {
                    MenuActionButton(title: "Quick Tour", systemImage: "sparkles.rectangle.stack") {
                        dismiss()
                        coordinator.showOnboardingTour()
                    }
                    .controlSize(.small)

                    MenuActionButton(title: "Settings...", systemImage: "gearshape", shortcutHint: "⌘,") {
                        dismiss()
                        NSApp.activate()
                        openSettings()
                    }
                    .keyboardShortcut(",", modifiers: .command)
                    .controlSize(.small)
                }

                MenuActionButton(title: "Quit \(AppBrand.name)", systemImage: "power", shortcutHint: "⌘Q") {
                    NSApplication.shared.terminate(nil)
                }
                .keyboardShortcut("q", modifiers: .command)

                Divider()

                CreditFooterView(appVersion: AppBrand.version)
            }
            .padding(12)
            .frame(width: 356, alignment: .leading)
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
        .frame(width: 356, height: boundedPopoverHeight)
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

    @ViewBuilder
    private var controlsBody: some View {
        PermissionHealthBar(
            hasScreenRecording: appState.hasScreenRecordingPermission,
            hasAccessibility: appState.hasAccessibilityPermission,
            onOpenScreenRecording: { coordinator.openScreenRecordingSettings() },
            onOpenAccessibility: { coordinator.openAccessibilitySettings() }
        )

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

            if appState.isAutomationRunning || appState.isAutomationPaused {
                HStack(spacing: 6) {
                    MenuActionButton(
                        title: appState.isAutomationPaused ? "Resume" : "Pause",
                        systemImage: appState.isAutomationPaused ? "play.fill" : "pause.fill",
                        shortcutHint: "⌘⇧P"
                    ) {
                        coordinator.togglePauseResumeAutomation()
                        if appState.isAutomationPaused {
                            dismiss()
                        }
                    }

                    if appState.isAutomationPaused {
                        MenuActionButton(title: "Step 1", systemImage: "forward.frame.fill") {
                            coordinator.stepOnceAutomation()
                            dismiss()
                        }
                    }
                }

                MenuActionButton(
                    title: "Stop Automation",
                    systemImage: "hand.raised.slash.fill",
                    shortcutHint: "Esc / ⌘⇧K"
                ) {
                    coordinator.stopAutomation(reason: "Automation stopped from menu")
                }
            } else {
                if appState.assistanceMode.isAutoMode && licenseManager.canUseAutoModes {
                    HStack(spacing: 6) {
                        MenuActionButton(
                            title: appState.isCapturing ? "Capturing..." : "Run Auto",
                            systemImage: "bolt.fill"
                        ) {
                            coordinator.captureQuestion()
                            dismiss()
                        }
                        .disabled(appState.isCapturing || !isArmedActive)

                        MenuActionButton(title: "Step 1", systemImage: "forward.frame.fill") {
                            coordinator.stepOnceAutomation()
                            dismiss()
                        }
                        .disabled(appState.isCapturing || !appState.hasScreenRecordingPermission || !appState.hasAccessibilityPermission)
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

        RAGStatusPill(knowledgeBase: KnowledgeBase.shared)

        if appState.answerBadgeText != nil || appState.lastReasoning != nil {
            LastAnswerCardView(
                badgeText: appState.answerBadgeText,
                answerSummary: appState.lastAnswerSummary,
                reasoning: appState.lastReasoning,
                confidence: appState.lastConfidence,
                latencyMs: appState.lastLatencyMs,
                citations: appState.lastCitations
            )
        }

        QuickTipsCardView(isExpanded: $showQuickTips)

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
    }
}

private struct SessionLogDrawerView: View {
    @ObservedObject var appState: AppState
    @Binding var copiedFeedback: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    let markdown = appState.sessionLogAsMarkdown()
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(markdown, forType: .string)
                    copiedFeedback = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.8))
                        copiedFeedback = false
                    }
                } label: {
                    Label(
                        copiedFeedback ? "Copied Markdown!" : "Copy as Markdown",
                        systemImage: copiedFeedback ? "checkmark" : "doc.on.doc"
                    )
                    .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(appState.sessionLog.isEmpty)

                Spacer()

                Button("Clear Session", role: .destructive) {
                    appState.clearSessionLog()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(appState.sessionLog.isEmpty)
            }

            if appState.sessionLog.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    Text("No solved questions in memory yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Solved items stay strictly in RAM for this session.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(appState.sessionLog) { entry in
                            SessionLogRowCard(entry: entry)
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
    }
}

private struct SessionLogRowCard: View {
    let entry: AppState.SessionLogEntry

    private var isLowConf: Bool {
        entry.confidence < LLMRouter.lowConfidenceThreshold
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let qNum = entry.questionNumber {
                    Text("Q\(qNum)")
                        .font(.caption2.monospacedDigit().weight(.bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }

                Text(entry.pickedAnswers)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isLowConf ? .orange : .green)
                    .lineLimit(1)

                Spacer()

                let pct = Int((entry.confidence * 100).rounded())
                Text("\(pct)%")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(isLowConf ? .orange : .secondary)

                Text("\(entry.latencyMs)ms")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            Text(entry.questionSnippet)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2)

            Text(entry.reasoning)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .help(entry.reasoning)

            if !entry.citations.isEmpty {
                CitationsLine(citations: entry.citations)
            }

            Text("\(entry.providerName) · \(AppState.friendlyModelDisplayName(entry.modelName))")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke((isLowConf ? Color.orange : Color.secondary).opacity(0.22), lineWidth: 1)
        )
    }
}

private struct PermissionHealthBar: View {
    let hasScreenRecording: Bool
    let hasAccessibility: Bool
    let onOpenScreenRecording: () -> Void
    let onOpenAccessibility: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            PermissionStatusPill(
                title: "Screen Recording",
                granted: hasScreenRecording,
                onOpenSettings: onOpenScreenRecording
            )
            PermissionStatusPill(
                title: "Accessibility",
                granted: hasAccessibility,
                onOpenSettings: onOpenAccessibility
            )
        }
    }
}

private struct PermissionStatusPill: View {
    let title: String
    let granted: Bool
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(granted ? .green : .orange)

            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(granted ? Color.primary : Color.orange)
                .lineLimit(1)

            if !granted {
                Button("Open") {
                    onOpenSettings()
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.mini)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((granted ? Color.green : Color.orange).opacity(0.11), in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke((granted ? Color.green : Color.orange).opacity(0.32), lineWidth: 1)
        )
    }
}

private struct LastAnswerCardView: View {
    let badgeText: String?
    let answerSummary: String?
    let reasoning: String?
    let confidence: Double
    let latencyMs: Int?
    var citations: [String] = []

    private var tint: Color {
        confidence < LLMRouter.lowConfidenceThreshold ? .orange : .green
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Label("Last Answer", systemImage: confidence < LLMRouter.lowConfidenceThreshold ? "exclamationmark.triangle.fill" : "lightbulb.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(tint)

                Spacer()

                if let latencyMs {
                    Text("\(latencyMs)ms")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if let badgeText, !badgeText.isEmpty {
                    Text(badgeText)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(tint.opacity(0.15), in: Capsule())
                        .foregroundStyle(tint)
                } else if let answerSummary, !answerSummary.isEmpty {
                    Text(answerSummary)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(tint)
                        .lineLimit(1)
                }
            }

            if let reasoning, !reasoning.isEmpty {
                Text(reasoning)
                    .font(.caption2)
                    .foregroundStyle(confidence < LLMRouter.lowConfidenceThreshold ? tint : .secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(reasoning)
            }

            if !citations.isEmpty {
                CitationsLine(citations: citations)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(tint.opacity(0.28), lineWidth: 1)
        )
    }
}

/// Compact "RAG: 4 docs active" pill with a quick on/off switch; hidden until the Knowledge Base has documents.
private struct RAGStatusPill: View {
    @ObservedObject var knowledgeBase: KnowledgeBase

    var body: some View {
        if !knowledgeBase.documents.isEmpty {
            let active = knowledgeBase.activeDocumentCount
            HStack(spacing: 6) {
                Image(systemName: "book.closed.fill")
                    .foregroundStyle(knowledgeBase.isEnabled ? .purple : .secondary)
                Text(knowledgeBase.isEnabled
                     ? "RAG: \(active) doc\(active == 1 ? "" : "s") active"
                     : "RAG: off")
                    .font(.caption.weight(.medium))
                Spacer()
                Toggle("", isOn: $knowledgeBase.isEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                    .help("Ground answers in your Knowledge Base notes")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.purple.opacity(knowledgeBase.isEnabled ? 0.08 : 0.03), in: Capsule())
        }
    }
}

/// "From your notes: notes.pdf › p.12, Week4.md › Merge Sort" — shown under answers grounded by the Knowledge Base.
private struct CitationsLine: View {
    let citations: [String]

    var body: some View {
        Label {
            Text(citations.joined(separator: " · "))
                .lineLimit(2)
                .help(citations.joined(separator: "\n"))
        } icon: {
            Image(systemName: "book.closed.fill")
        }
        .font(.caption2)
        .foregroundStyle(.purple)
    }
}

private struct QuickTipsCardView: View {
    @Binding var isExpanded: Bool

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 6) {
                QuickTipRow(
                    number: "1",
                    title: "QuestionFrame",
                    detail: "Drag the green frame around the question, code, and choices (include 'QUESTION X OF Y' at top)."
                )
                QuickTipRow(
                    number: "2",
                    title: "NavFrame (Auto modes)",
                    detail: "Span the full numbered bar (1..15) OR shrink tightly (≤110pt) over just the '>' button. Target dots preview live."
                )
                QuickTipRow(
                    number: "3",
                    title: "Start, Pause & Guard",
                    detail: "Click Start or Step 1. OpticCue blocks Finish/Submit clicks automatically unless opted in. Press ⌘⇧P to pause or Esc to stop."
                )
            }
            .padding(.top, 6)
        } label: {
            Label("Quick Tips", systemImage: "questionmark.circle")
                .font(.caption.weight(.semibold))
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.secondary.opacity(0.18), lineWidth: 1)
        )
    }
}

private struct QuickTipRow: View {
    let number: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Text(number)
                .font(.caption2.weight(.bold))
                .frame(width: 16, height: 16)
                .background(Color.accentColor.opacity(0.18), in: Circle())
                .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption2.weight(.semibold))
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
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

                    if summary.rows.contains(where: { $0.isCoolingDown || $0.isExhausted }) {
                        Button {
                            quotaEngine.resetAllCooldowns()
                            DiagnosticLog.shared.record("Cooldowns reset manually")
                        } label: {
                            Label("Reset Cooldowns", systemImage: "arrow.counterclockwise.circle")
                                .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                        .help("Clear local cooldowns and daily locks so every slot is retried on the next request")
                    }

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

private struct HelpTipButton: View {
    let text: String
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "questionmark.circle")
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $isPresented, arrowEdge: .trailing) {
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 260, alignment: .leading)
                .padding(10)
        }
        .help(text)
    }
}

// MARK: - First-Run Interactive Onboarding Sheet

@MainActor
private final class OnboardingWindowController {
    private let window: NSWindow

    init(appState: AppState, coordinator: AppCoordinator) {
        let panel = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 560),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = "Welcome to OpticCue v\(AppBrand.version)"
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.center()

        let view = OnboardingView(
            appState: appState,
            coordinator: coordinator,
            onFinish: { [weak panel] in
                appState.didCompleteOnboarding = true
                panel?.close()
            },
            onOpenFrames: { [weak panel] in
                appState.didCompleteOnboarding = true
                panel?.close()
                coordinator.showOverlay(mode: .setup)
            }
        )
        panel.contentView = NSHostingView(rootView: view)
        self.window = panel
    }

    func show() {
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct OnboardingView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var coordinator: AppCoordinator
    var onFinish: () -> Void
    var onOpenFrames: () -> Void

    @State private var isTesting = false
    @State private var testResult: LLMRouter.ConnectionTestResult?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "viewfinder")
                    .font(.title)
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("OpticCue Quick Tour")
                        .font(.title3.weight(.semibold))
                    Text("3 quick steps to launch hands-free vision quiz solving.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            // Card 1: Permissions
            OnboardingCard(step: "1", title: "Grant macOS Permissions", systemImage: "checkmark.shield") {
                HStack(spacing: 8) {
                    PermissionStatusPill(
                        title: "Screen Recording",
                        granted: appState.hasScreenRecordingPermission,
                        onOpenSettings: { coordinator.openScreenRecordingSettings() }
                    )
                    PermissionStatusPill(
                        title: "Accessibility",
                        granted: appState.hasAccessibilityPermission,
                        onOpenSettings: { coordinator.openAccessibilitySettings() }
                    )
                }
            }

            // Card 2: API Key & Live Connection Check
            OnboardingCard(step: "2", title: "Connect Your AI Model", systemImage: "sparkles") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        SecureField("Paste Gemini / OpenAI / Groq API Key", text: $appState.apiKeyInput)
                            .textFieldStyle(.roundedBorder)
                        Button("Save") {
                            appState.saveAPIKey()
                            coordinator.syncQuotaEngine()
                        }
                        .buttonStyle(.bordered)
                    }

                    HStack(spacing: 8) {
                        Button {
                            runTest()
                        } label: {
                            Label(isTesting ? "Testing..." : "Test Connection", systemImage: "bolt.horizontal.circle")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isTesting)

                        if isTesting {
                            ProgressView().controlSize(.small)
                        } else if let testResult {
                            Text(testResult.message)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(testResult.isSuccess ? .green : .red)
                        } else {
                            Text("Default: \(appState.modelName)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            // Card 3: Frame Placement Visual Diagram
            OnboardingCard(step: "3", title: "Position QuestionFrame & NavFrame", systemImage: "rectangle.dashed") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Numbered Bar (1..15)")
                                .font(.caption2.weight(.semibold))
                            HStack(spacing: 3) {
                                ForEach(1...6, id: \.self) { n in
                                    Text("\(n)")
                                        .font(.system(size: 8, weight: .bold))
                                        .frame(width: 15, height: 15)
                                        .background(Color.blue.opacity(0.25), in: Circle())
                                }
                                Text("… 15")
                                    .font(.system(size: 8, weight: .semibold))
                            }
                            .padding(5)
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                                    .foregroundStyle(.blue)
                            )
                            Text("Live dots confirm each circle")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Compact '>' Button")
                                .font(.caption2.weight(.semibold))
                            Text(">")
                                .font(.caption.weight(.bold))
                                .frame(width: 34, height: 22)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4)
                                        .stroke(style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                                        .foregroundStyle(.blue)
                                )
                            Text("Shrink ≤110pt over '>' only")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("Keep Finish/Submit buttons outside NavFrame — OpticCue also guards against clicking them automatically.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                Button("Skip for Now") {
                    onFinish()
                }
                .buttonStyle(.bordered)

                Spacer()

                Button("Open Setup Frames") {
                    onOpenFrames()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(width: 540)
        .onAppear {
            appState.refreshScreenRecordingPermission()
            appState.refreshAccessibilityPermission()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appState.refreshScreenRecordingPermission()
            appState.refreshAccessibilityPermission()
        }
    }

    private func runTest() {
        isTesting = true
        testResult = nil
        let provider = appState.provider
        let baseURL = appState.baseURL
        let model = appState.modelName
        let key = appState.currentAPIKey() ?? ""
        Task { @MainActor in
            testResult = await LLMRouter.testConnection(
                provider: provider,
                baseURL: baseURL,
                modelName: model,
                apiKey: key
            )
            isTesting = false
        }
    }
}

private struct OnboardingCard<Content: View>: View {
    let step: String
    let title: String
    let systemImage: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(step)
                    .font(.caption2.weight(.bold))
                    .frame(width: 18, height: 18)
                    .background(Color.accentColor.opacity(0.2), in: Circle())
                    .foregroundStyle(Color.accentColor)
                Label(title, systemImage: systemImage)
                    .font(.subheadline.weight(.semibold))
            }
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
        )
    }
}

// MARK: - 6-Tab Settings Window

private struct SettingsView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var licenseManager: LicenseManager
    @ObservedObject var quotaEngine: QuotaEngine
    @ObservedObject var coordinator: AppCoordinator

    @State private var hasScreenPermission = ScreenCaptureService.hasPermission()
    @State private var hasAccessibilityPermission = AccessibilityHelper.isTrusted()
    @State private var launchAtLogin = (SMAppService.mainApp.status == .enabled)
    @State private var loginItemNote: String? = nil

    @State private var isTestingConnection = false
    @State private var connectionTestResult: LLMRouter.ConnectionTestResult? = nil
    @State private var copiedDiagnostics = false

    @State private var newPoolName = ""
    @State private var newPoolProvider: AppState.Provider = .groq
    @State private var newPoolBaseURL = AppState.Provider.groq.defaultBaseURL
    @State private var newPoolModel = AppState.Provider.groq.defaultModelName
    @State private var newPoolDailyCapText = ""
    @State private var newPoolAPIKey = ""

    var body: some View {
        VStack(spacing: 0) {
            TabView {
                aiModelTab
                    .tabItem {
                        Label("AI & Model", systemImage: "sparkles")
                    }

                automationTab
                    .tabItem {
                        Label("Automation", systemImage: "bolt.circle")
                    }

                apiPoolTab
                    .tabItem {
                        Label("Connections", systemImage: "point.3.connected.trianglepath.dotted")
                    }

                LocalAISettingsView(appState: appState, runtime: OllamaRuntime.shared)
                    .tabItem {
                        Label("Local AI", systemImage: "desktopcomputer")
                    }

                licenseHotkeysTab
                    .tabItem {
                        Label("License & Hotkeys", systemImage: "checkmark.seal")
                    }

                KnowledgeBaseSettingsView(knowledgeBase: KnowledgeBase.shared) {
                    KnowledgeBase.embeddingKey(from: coordinator.activeQuotaSlots(includeAPIKeys: true))
                }
                .tabItem {
                    Label("Knowledge Base", systemImage: "books.vertical")
                }
            }
            .padding(.top, 8)

            Divider()

            CreditFooterView(appVersion: AppBrand.version)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
        }
        .frame(width: 680, height: 620)
        .onAppear {
            refreshSystemStatuses()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshSystemStatuses()
        }
    }

    // MARK: - Tab 1: AI & Model

    private var aiModelTab: some View {
        Form {
            Section("Accuracy Preset") {
                Picker("Preset", selection: Binding(
                    get: { appState.accuracyPreset },
                    set: { newPreset in
                        appState.applyAccuracyPreset(
                            newPreset,
                            allowMultiProviderPool: licenseManager.canUseMultiProviderPool
                        )
                        coordinator.syncQuotaEngine()
                        connectionTestResult = nil
                    }
                )) {
                    ForEach(AppState.AccuracyPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                .pickerStyle(.segmented)

                HStack {
                    Text(appState.accuracyPreset.detailText)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Spacer()

                    if appState.accuracyPreset == .ultraFast
                        && appState.provider != .groq
                        && licenseManager.canUseMultiProviderPool {
                        Button("Use Groq Qwen 3.8") {
                            appState.applyGroqUltraFastPreset()
                            coordinator.syncQuotaEngine()
                            connectionTestResult = nil
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            Section("Provider & Endpoint") {
                Picker("Provider", selection: Binding(
                    get: { appState.provider },
                    set: { newProvider in
                        coordinator.selectProvider(newProvider)
                        connectionTestResult = nil
                    }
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
                    prompt: Text(appState.provider.defaultFallbackModelName.isEmpty ? "Optional" : appState.provider.defaultFallbackModelName)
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
            }

            Section("API Key & Connection Check") {
                SecureField("API Key", text: $appState.apiKeyInput, prompt: Text("Paste API key"))
                    .textFieldStyle(.roundedBorder)

                HStack(spacing: 8) {
                    Label(
                        appState.hasSavedAPIKey ? "API Key stored locally" : "No API key stored",
                        systemImage: appState.hasSavedAPIKey ? "checkmark.shield.fill" : "key.slash"
                    )
                    .font(.caption)
                    .foregroundStyle(appState.hasSavedAPIKey ? .green : .secondary)

                    Spacer()

                    Button("Delete", role: .destructive) {
                        appState.deleteAPIKey()
                        coordinator.syncQuotaEngine()
                        connectionTestResult = nil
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

                HStack(spacing: 10) {
                    Button {
                        runConnectionTest()
                    } label: {
                        Label(
                            isTestingConnection ? "Testing..." : "Test Connection",
                            systemImage: "bolt.horizontal.circle"
                        )
                    }
                    .buttonStyle(.bordered)
                    .disabled(isTestingConnection)

                    if isTestingConnection {
                        ProgressView()
                            .controlSize(.small)
                    } else if let result = connectionTestResult {
                        Text(result.message)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(result.isSuccess ? .green : .red)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer()
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 2: Automation

    private var automationTab: some View {
        Form {
            Section("Assistance & Grounding") {
                HStack {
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
                    HelpTipButton(
                        text: "Choose Highlighter to preview answers only, or Auto-MCQ, Auto-Input, and AutoPilot to click, type, and advance automatically."
                    )
                }

                HStack {
                    Picker("Grounding Mode", selection: $appState.groundingMode) {
                        ForEach(AppState.GroundingMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    HelpTipButton(
                        text: "Auto sends both a high-resolution crop and clean OCR rows for top accuracy; Vision Box relies on visual boxes and Local OCR sends text only."
                    )
                }

                HStack {
                    Toggle("Full-Row Highlight", isOn: $appState.fullRowHighlight)
                    Spacer()
                    HelpTipButton(
                        text: "Expands single-column answer highlights across the entire row width so clicks land reliably even beside small radio circles."
                    )
                }
            }

            Section("Navigation, Safety & Typing") {
                HStack {
                    TextField(
                        "Total Questions",
                        text: $appState.totalQuestionsOverrideText,
                        prompt: Text("Auto-detected from frame or continuous")
                    )
                    .textFieldStyle(.roundedBorder)
                    HelpTipButton(
                        text: "Optional manual limit; leave blank to auto-detect from QuestionFrame, the numbered bar, or continue until the page stops changing."
                    )
                }

                HStack {
                    Toggle("Simulate Keystrokes (15–30ms)", isOn: $appState.simulateKeystrokes)
                    Spacer()
                    HelpTipButton(
                        text: "Types short-answer text character by character instead of pasting, helpful on quiz sites that block clipboard paste."
                    )
                }

                HStack {
                    Label(
                        appState.inputPinNormalized == nil
                            ? "Input Pin: auto-detect text field"
                            : "Input Pin: placed",
                        systemImage: "scope"
                    )
                    .font(.callout)
                    Spacer()
                    if appState.inputPinNormalized != nil {
                        Button("Clear") { appState.setInputPin(nil) }
                            .controlSize(.small)
                    }
                    HelpTipButton(
                        text: "In Setup Mode with Auto-Input selected, drag the purple crosshair inside QuestionFrame onto the answer box. Auto-Input then always clicks there; otherwise it finds the field via Accessibility."
                    )
                }

                HStack {
                    Toggle("Allow Submit / Finish Clicks", isOn: $appState.allowSubmitClicks)
                    Spacer()
                    HelpTipButton(
                        text: "Off by default for safety: OpticCue pauses if any click lands within 40pt of Finish, Submit, End Exam, End Test, Sign out, Reset, or Clear."
                    )
                }
            }

            Section("Startup") {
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
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 3: API Pool

    private var apiPoolTab: some View {
        Form {
            ConnectionsHubSections(
                appState: appState,
                isPro: licenseManager.canUseMultiProviderPool,
                onPoolChanged: {
                    coordinator.syncQuotaEngine()
                    Task { await coordinator.refreshOpenRouterQuotas() }
                },
                onUpgrade: { licenseManager.openUpgradeCheckout() }
            )

            Section("Waterfall Order (Drag or Reorder · Max \(AppState.maxPoolSlots))") {
                if licenseManager.canUseMultiProviderPool {
                    if appState.apiPool.isEmpty {
                        Text("No API waterfall slots configured yet.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(appState.apiPool.enumerated()), id: \.element.id) { index, profile in
                            let slotState = quotaEngine.entriesBySlotID[profile.id]
                            let slotCandidate = LLMRouter.SlotCandidate(
                                id: profile.id,
                                name: profile.name,
                                provider: profile.provider,
                                baseURL: profile.baseURL,
                                modelName: profile.modelName,
                                fallbackModelName: "",
                                apiKey: "",
                                isEnabled: profile.isEnabled,
                                dailyRequestCap: profile.dailyRequestCap
                            )
                            let fuelRow = quotaEngine.fuelSummary(for: [slotCandidate]).rows.first

                            VStack(alignment: .leading, spacing: 6) {
                                HStack(alignment: .center, spacing: 8) {
                                    Image(systemName: "line.3.horizontal")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                        .help("Drag to reorder slot priority")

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
                                            .lineLimit(1)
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
                                        .help("Daily RPD cap for this slot")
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

                                if let fuelRow {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack {
                                            Text(fuelRow.detailText)
                                                .font(.caption2)
                                                .foregroundStyle(fuelRow.isExhausted ? .red : .secondary)
                                            Spacer()
                                            if let ledger = slotState {
                                                Text(slotLedgerSummary(ledger))
                                                    .font(.caption2)
                                                    .foregroundStyle(.tertiary)
                                            }
                                        }
                                        if let fraction = fuelRow.progressFraction {
                                            FuelProgressBar(
                                                fraction: fraction,
                                                isCoolingDown: fuelRow.isCoolingDown,
                                                isExhausted: fuelRow.isExhausted
                                            )
                                        }
                                    }
                                    .padding(.leading, 30)
                                }
                            }
                            .padding(.vertical, 3)
                            .draggable(profile.id.uuidString)
                            .dropDestination(for: String.self) { items, _ in
                                guard let first = items.first,
                                      let draggedID = UUID(uuidString: first)
                                else { return false }
                                appState.movePoolSlot(fromID: draggedID, toID: profile.id)
                                coordinator.syncQuotaEngine()
                                return true
                            }
                        }
                    }
                } else {
                    HStack {
                        Label("Unlock the multi-provider waterfall with Pro", systemImage: "lock.fill")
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

            if licenseManager.canUseMultiProviderPool {
                Section("Add a Single Slot Manually") {
                    if appState.apiPool.count < AppState.maxPoolSlots {
                        HStack(spacing: 6) {
                            Text("Presets:")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("+ Gemini") {
                                applyPoolPreset(.gemini)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            Button("+ Groq") {
                                applyPoolPreset(.groq)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            Button("+ OpenRouter") {
                                applyPoolPreset(.openRouter)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            Button("+ Ollama") {
                                applyOllamaPoolPreset()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        TextField("Label", text: $newPoolName, prompt: Text("Slot Label (e.g. Groq Backup)"))
                            .textFieldStyle(.roundedBorder)

                        Picker("Provider", selection: $newPoolProvider) {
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

                        TextField("Base URL", text: $newPoolBaseURL)
                            .textFieldStyle(.roundedBorder)

                        TextField("Model", text: $newPoolModel)
                            .textFieldStyle(.roundedBorder)

                        TextField(
                            "Daily RPD Cap (optional)",
                            text: $newPoolDailyCapText,
                            prompt: Text(newPoolProvider == .gemini ? "1500" : "Auto from server")
                        )
                        .textFieldStyle(.roundedBorder)

                        SecureField("API Key", text: $newPoolAPIKey, prompt: Text("Paste API key (blank for localhost Ollama)"))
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
                        .buttonStyle(.borderedProminent)
                        .disabled(newPoolModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        Text("Maximum of \(AppState.maxPoolSlots) waterfall slots configured.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 4: License & Hotkeys

    private var licenseHotkeysTab: some View {
        Form {
            Section("License & Plan") {
                HStack {
                    Text("Current Plan:")
                    Spacer()
                    PlanBadgeView(licenseManager: licenseManager)
                }

                TextField(
                    "License Key",
                    text: Binding(
                        get: { licenseManager.licenseKeyInput },
                        set: { newValue in
                            licenseManager.licenseKeyInput = LicenseManager.sanitizeLicenseKey(newValue)
                        }
                    ),
                    prompt: Text("Paste license key or OPTICCUE-M- master key")
                )
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    let sanitized = LicenseManager.sanitizeLicenseKey(licenseManager.licenseKeyInput)
                    guard !sanitized.isEmpty, !licenseManager.isProcessing else { return }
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
                            || LicenseManager.sanitizeLicenseKey(licenseManager.licenseKeyInput).isEmpty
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

            Section("Global Hotkeys") {
                KeyboardShortcuts.Recorder("Capture Question:", name: .captureQuestion)
                KeyboardShortcuts.Recorder("Clear Overlay:", name: .clearOverlay)
                KeyboardShortcuts.Recorder("Pause / Resume:", name: .togglePauseAutomation)
                KeyboardShortcuts.Recorder("Stop Automation:", name: .stopAutomation)
            }

            Section("Permissions & Diagnostics") {
                HStack {
                    Label(
                        "Screen Recording",
                        systemImage: hasScreenPermission ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(hasScreenPermission ? .green : .orange)
                    Spacer()
                    Button("Request") {
                        hasScreenPermission = ScreenCaptureService.requestPermissionIfNeeded()
                        appState.refreshScreenRecordingPermission()
                    }
                    .controlSize(.small)
                    Button("Open Settings") {
                        ScreenCaptureService.openSystemSettings()
                    }
                    .controlSize(.small)
                }

                HStack {
                    Label(
                        "Accessibility",
                        systemImage: hasAccessibilityPermission ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(hasAccessibilityPermission ? .green : .orange)
                    Spacer()
                    Button("Request") {
                        hasAccessibilityPermission = AccessibilityHelper.requestPermissionIfNeeded()
                        appState.refreshAccessibilityPermission()
                    }
                    .controlSize(.small)
                    Button("Open Settings") {
                        AccessibilityHelper.openSystemSettings()
                    }
                    .controlSize(.small)
                }

                HStack {
                    Button {
                        let report = DiagnosticLog.shared.buildSummaryReport(
                            appState: appState,
                            licenseManager: licenseManager
                        )
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(report, forType: .string)
                        copiedDiagnostics = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(1.8))
                            copiedDiagnostics = false
                        }
                    } label: {
                        Label(
                            copiedDiagnostics ? "✓ Copied Diagnostic Summary" : "Copy Diagnostic Summary",
                            systemImage: copiedDiagnostics ? "checkmark" : "stethoscope"
                        )
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Button("Open Quick Tour") {
                        coordinator.showOnboardingTour()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Helpers

    private func runConnectionTest() {
        guard !isTestingConnection else { return }
        isTestingConnection = true
        connectionTestResult = nil

        let provider = appState.provider
        let baseURL = appState.baseURL
        let model = appState.modelName
        let key = appState.currentAPIKey() ?? ""

        Task { @MainActor in
            let result = await LLMRouter.testConnection(
                provider: provider,
                baseURL: baseURL,
                modelName: model,
                apiKey: key
            )
            connectionTestResult = result
            isTestingConnection = false
        }
    }

    private func applyPoolPreset(_ presetProvider: AppState.Provider) {
        newPoolProvider = presetProvider
        newPoolName = presetProvider.shortName
        newPoolBaseURL = presetProvider.defaultBaseURL
        newPoolModel = presetProvider.defaultModelName
        newPoolDailyCapText = presetProvider.defaultDailyRequestCap.map(String.init) ?? ""
    }

    private func applyOllamaPoolPreset() {
        newPoolProvider = .openAICompatible
        newPoolName = "Ollama Local"
        newPoolBaseURL = "http://localhost:11434/v1"
        newPoolModel = "llama3.2-vision"
        newPoolDailyCapText = ""
        newPoolAPIKey = ""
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

    init(
        appState: AppState,
        onStartArmed: (() -> Void)? = nil,
        onTogglePause: (() -> Void)? = nil,
        onStepOnce: (() -> Void)? = nil,
        onStopAutomation: (() -> Void)? = nil
    ) {
        self.panel = OverlayPanel(
            appState: appState,
            onStartArmed: onStartArmed,
            onTogglePause: onTogglePause,
            onStepOnce: onStepOnce,
            onStopAutomation: onStopAutomation
        )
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
