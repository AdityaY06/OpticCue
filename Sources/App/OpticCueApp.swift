import AppKit
import KeyboardShortcuts
import ServiceManagement
import SwiftUI

enum AppBrand {
    static let name = "OpticCue"
    static let githubURL = URL(string: "https://github.com/AdityaY06/OpticCue")!

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.5.0"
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
            .symbolEffect(.pulse, isActive: appState.isAutomationRunning || appState.isLoading)
            .contentTransition(.symbolEffect(.replace))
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
    private var permissionWatchTask: Task<Void, Never>?
    private var copilotPanel: CopilotPanel?
    private var isPreflighting = false
    private var copilotObserver: NSObjectProtocol?
    /// macOS applies a new Screen Recording grant only after OpticCue is reopened.
    @Published var screenRecordingNeedsRelaunch = false

    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        // After an upgrade whose signature changed, macOS keeps permission entries that look on but no longer
        // match this app. Clear OpticCue's own stale entries before anything asks for permission.
        PermissionRepair.repairIfSigningChanged(
            hasScreenRecording: ScreenCaptureService.hasPermission(),
            hasAccessibility: AccessibilityHelper.isTrusted()
        )
        appState.refreshScreenRecordingPermission()
        appState.refreshAccessibilityPermission()
        if !appState.hasScreenRecordingPermission || !appState.hasAccessibilityPermission {
            startPermissionWatcher()
        }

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
            },
            onToggleFrames: { [weak self] in
                self?.toggleFrames()
            },
            onAskOpticCue: { [weak self] in
                self?.toggleCopilotDrawer()
            }
        )
        configureCopilot()

        syncQuotaEngine()

        // When a model in use stops working (no free quota, removed, overloaded), re-arrange so the
        // next request goes to a model that works.
        NotificationCenter.default.addObserver(
            forName: ModelHealthStore.didDemoteNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.appState.autoArrangeWaterfall && !self.appState.connections.isEmpty {
                    self.appState.arrangeWaterfall()
                }
                self.syncQuotaEngine()
            }
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.licenseManager.revalidateOnLaunch()
            self.enforceTierEntitlements()
            self.syncQuotaEngine()
            await self.refreshOpenRouterQuotas()
            // Make sure the default model is one that actually answers for the saved key(s).
            await self.appState.verifyStaleConnections()
            self.syncQuotaEngine()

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
        // Requesting first puts OpticCue in the System Settings list (it may be missing after a reset).
        if !ScreenCaptureService.requestPermissionIfNeeded() {
            screenRecordingNeedsRelaunch = true
            ScreenCaptureService.openSystemSettings()
        }
        startPermissionWatcher()
    }

    func openAccessibilitySettings() {
        if !AccessibilityHelper.requestPermissionIfNeeded() {
            AccessibilityHelper.openSystemSettings()
        }
        startPermissionWatcher()
    }

    /// For when a permission is switched on in System Settings but OpticCue still asks: removes OpticCue's stale
    /// entries and asks again, so macOS lists the current version.
    func repairPermissions() {
        let missing = [
            appState.hasScreenRecordingPermission ? nil : "ScreenCapture",
            appState.hasAccessibilityPermission ? nil : "Accessibility",
        ].compactMap { $0 }
        PermissionRepair.resetEntries(missing.isEmpty ? PermissionRepair.services : missing)
        DiagnosticLog.shared.record("Permissions repaired: \(missing.joined(separator: ", "))")
        appState.statusMessage = "Old permission entries removed — switch OpticCue on again in System Settings"
        if missing.contains("Accessibility") || missing.isEmpty {
            _ = AccessibilityHelper.requestPermissionIfNeeded()
        }
        if missing.contains("ScreenCapture") || missing.isEmpty {
            _ = ScreenCaptureService.requestPermissionIfNeeded()
            screenRecordingNeedsRelaunch = true
            ScreenCaptureService.openSystemSettings()
        } else {
            AccessibilityHelper.openSystemSettings()
        }
        startPermissionWatcher()
    }

    func relaunchApp() {
        PermissionRepair.relaunch()
    }

    /// Re-checks permissions every 1.5 s while one is missing, so the app continues as soon as it is granted.
    func startPermissionWatcher() {
        guard permissionWatchTask == nil else { return }
        permissionWatchTask = Task { @MainActor [weak self] in
            for _ in 0..<400 {
                try? await Task.sleep(for: .seconds(1.5))
                guard let self, !Task.isCancelled else { return }
                let screen = self.appState.refreshScreenRecordingPermission()
                let accessibility = self.appState.refreshAccessibilityPermission()
                if screen { self.screenRecordingNeedsRelaunch = false }
                if screen && accessibility {
                    self.appState.accessibilityBannerVisible = false
                    self.appState.statusMessage = "Permissions granted — ready"
                    break
                }
            }
            self?.permissionWatchTask = nil
        }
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

    // MARK: - Pre-flight, profiles, study notes

    /// Sub-second readiness check: permissions, a usable model, readable QuestionFrame, expected task.
    func runPreflight(mode: AppState.AssistanceMode, target: ScreenCaptureService.CaptureTarget) async -> [PreflightCheck.Issue] {
        let slots = activeQuotaSlots().filter { $0.isEnabled }
        let usable = slots.filter { ModelHealthStore.shared.isUsable($0) }.count
            + (appState.hybridMode.usesLocal && appState.localSlotCandidate != nil ? 1 : 0)
        var lines: [ScreenLine]?
        if let capture = try? await ScreenCaptureService.capture(target),
           let ocr = try? await VisionOCRService.recognizeLines(in: capture.cgImage, recognitionLevel: .fast, usesLanguageCorrection: false) {
            lines = ocr.map(ScreenLine.init)
        }
        return PreflightCheck.evaluate(
            hasScreenRecording: appState.refreshScreenRecordingPermission(),
            hasAccessibility: appState.refreshAccessibilityPermission(),
            usableModelCount: usable,
            frameLines: lines,
            mode: mode
        )
    }

    /// The pre-flight card's fix button.
    func fixPreflightIssue(_ issue: PreflightCheck.Issue) {
        switch issue {
        case .screenRecordingMissing, .accessibilityMissing:
            repairPermissions()
        case .noHealthyModel:
            break // the popover opens Settings › Connections itself
        case .frameUnreadable, .unexpectedTask:
            showOverlay(mode: .setup)
        }
        appState.preflightIssues.removeAll { $0 == issue }
    }

    func saveWorkspaceProfile(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let profile = WorkspaceProfile(
            name: trimmed,
            questionFrame: overlayController.map { $0.frame },
            navFrame: navController.map { $0.frame },
            assistanceMode: appState.assistanceMode.rawValue,
            assistanceLevel: CopilotEngine.shared.level.rawValue,
            maxSelfHealRetries: appState.maxSelfHealRetries
        )
        WorkspaceProfileStore.shared.save(profile)
        appState.statusMessage = "Saved workspace profile “\(trimmed)”"
    }

    func applyWorkspaceProfile(_ profile: WorkspaceProfile) {
        guard !appState.isAutomationRunning else {
            appState.statusMessage = "Stop the run before switching profiles"
            return
        }
        if let rect = profile.questionFrame {
            ensureOverlay().applyFrame(rect)
        }
        if let rect = profile.navFrame {
            ensureNavPanel().applyFrame(rect)
        }
        if let mode = AppState.AssistanceMode(rawValue: profile.assistanceMode) {
            selectAssistanceMode(mode)
        }
        if let level = AssistanceLevel(rawValue: profile.assistanceLevel) {
            CopilotEngine.shared.level = level
        }
        appState.maxSelfHealRetries = max(0, min(6, profile.maxSelfHealRetries))
        automationEngine.updateNavPlan(nil)
        appState.statusMessage = "Workspace profile “\(profile.name)” applied"
    }

    /// Asks for a name, then saves the current frames and settings as a profile.
    func promptSaveWorkspaceProfile() {
        let alert = NSAlert()
        alert.messageText = "Save Workspace Profile"
        alert.informativeText = "Stores the QuestionFrame and NavFrame positions, mode, assistance level and repair limit."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "e.g. Web Dev Split IDE"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            saveWorkspaceProfile(named: field.stringValue)
        }
    }

    func exportStudyNotes() {
        let panel = NSSavePanel()
        panel.title = "Export Study Notes"
        panel.nameFieldStringValue = "OpticCue Study Notes.md"
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try appState.studyNotesMarkdown().write(to: url, atomically: true, encoding: .utf8)
            appState.statusMessage = "Study notes saved to \(url.lastPathComponent)"
        } catch {
            showTransientErrorPill("Export", status: "Couldn't save: \(error.localizedDescription)")
        }
    }

    // MARK: - Copilot

    private func copilotRunContext(label: String) -> AutomationEngine.CodingRunContext? {
        guard let target = overlayController?.captureTarget else { return nil }
        return AutomationEngine.CodingRunContext(
            target: target,
            progressLabel: label,
            appState: appState,
            quotaEngine: quotaEngine,
            slots: activeQuotaSlots(),
            liveFrameBuffer: nil,
            captureTargetProvider: { [weak self] in self?.overlayController?.captureTarget }
        )
    }

    private func requireManualActionAllowed() throws -> AutomationEngine.CodingRunContext {
        guard !appState.isAutomationRunning else { throw CodingWorkflowError("Pause AutoPilot first") }
        guard appState.refreshAccessibilityPermission() else {
            appState.accessibilityBannerVisible = true
            throw CodingWorkflowError("Accessibility permission is needed to click or type")
        }
        guard let context = copilotRunContext(label: "Copilot") else {
            throw CodingWorkflowError("Show the QuestionFrame over the exercise first")
        }
        return context
    }

    private func configureCopilot() {
        let copilot = CopilotEngine.shared
        copilot.configure(
            appState: appState,
            quotaEngine: quotaEngine,
            slots: { [weak self] in self?.activeQuotaSlots() ?? [] },
            capture: { [weak self] in self?.overlayController?.captureTarget },
            actions: CopilotActions(
                applyCode: { [weak self] files in
                    guard let self else { return }
                    let context = try self.requireManualActionAllowed()
                    try await self.automationEngine.copilotApplyCode(files, context: context)
                },
                selectOptions: { [weak self] rects in
                    guard let self else { return }
                    let context = try self.requireManualActionAllowed()
                    let quartz = AccessibilityHelper.quartzRect(fromAppKitRect: context.target.screenRect, primaryDisplayHeight: context.target.primaryDisplayHeight)
                    try await self.automationEngine.copilotSelectOptions(rects, questionQuartzRect: quartz, allowSubmitClicks: self.appState.allowSubmitClicks)
                },
                resubmitWithFix: { [weak self] files in
                    guard let self else { return "" }
                    let context = try self.requireManualActionAllowed()
                    return try await self.automationEngine.copilotResubmit(files, context: context)
                },
                resumeAgent: { [weak self] in
                    guard let self else { return }
                    if self.appState.isAutomationPaused {
                        self.togglePauseResumeAutomation()
                    } else if !self.appState.isAutomationRunning {
                        self.captureQuestion()
                    }
                }
            )
        )
        copilotObserver = NotificationCenter.default.addObserver(
            forName: CopilotEngine.openDrawerNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.showCopilotDrawer() }
        }
    }

    func showCopilotDrawer() {
        if copilotPanel == nil {
            copilotPanel = CopilotPanel(copilot: CopilotEngine.shared) { [weak self] in self?.hideCopilotDrawer() }
        }
        copilotPanel?.orderFrontRegardless()
        CopilotEngine.shared.isDrawerOpen = true
    }

    func hideCopilotDrawer() {
        copilotPanel?.orderOut(nil)
        CopilotEngine.shared.isDrawerOpen = false
    }

    /// ⌘⇧A: open the drawer and focus the chat field, or close it.
    func toggleCopilotDrawer() {
        if copilotPanel?.isVisible == true {
            hideCopilotDrawer()
        } else {
            showCopilotDrawer()
            copilotPanel?.makeKey()
        }
    }

    /// Asks a question from the popover's chat bar.
    func askOpticCue(_ question: String) {
        showCopilotDrawer()
        CopilotEngine.shared.send(question)
    }

    /// Stops anything running and removes every frame, header and HUD from the screen.
    func hideFrames() {
        stopAutomation(reason: "Frames hidden")
        cancelDismissTimers()
        appState.clearHighlight()
        overlayController?.hide()
        navController?.hideForArmedMode()
        if appState.mode != .setup {
            appState.mode = .setup
        }
        isOverlayVisible = false
        appState.statusMessage = "Frames hidden — ⌘⇧F or Frames to show them again"
    }

    /// ⌘⇧F: show the frames for setup, or hide them if they are on screen.
    func toggleFrames() {
        if overlayController?.isVisible == true || navController?.isVisible == true {
            hideFrames()
        } else {
            showOverlay(mode: .setup)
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

        // Hint & Tutor and Copilot Review never drive the mouse / keyboard on their own: Run opens the
        // Copilot drawer with a hint or a proposal instead.
        let copilot = CopilotEngine.shared
        if appState.assistanceMode.isAutoMode && !copilot.level.drivesInputAutomatically {
            showCopilotDrawer()
            switch copilot.level {
            case .hintTutor: copilot.requestHint()
            case .copilotReview: copilot.review()
            case .autoPilotAgent: break
            }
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
            let mode = appState.assistanceMode
            guard !isPreflighting else { return }
            isPreflighting = true
            appState.statusMessage = "Pre-flight check..."
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.isPreflighting = false }
                let issues = await self.runPreflight(mode: mode, target: overlayController.captureTarget)
                self.appState.preflightIssues = issues
                if let blocking = issues.first(where: \.isBlocking) {
                    self.appState.statusMessage = "Not started: \(blocking.message)"
                    self.showTransientErrorPill("Pre-flight", status: blocking.message)
                    DiagnosticLog.shared.record("Pre-flight blocked: " + issues.map(\.message).joined(separator: " | "))
                    return
                }
                self.startAutoModeSession(
                    assistanceMode: mode,
                    navTargetForCalibration: navTarget,
                    isResuming: isResuming,
                    maxSteps: nil
                )
            }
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

            // Load the on-device model into memory now, so its first answer is not slowed by a cold start.
            if self.appState.hybridMode.usesLocal, let local = self.appState.localSlotCandidate {
                let tag = local.modelName
                Task { await OllamaRuntime.shared.warmUp(tag) }
            }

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

            // Tell the user when a hands-free run ends on its own or stops to ask for help.
            if !Task.isCancelled, maxSteps == nil, self.appState.notifyOnAutomationEvents {
                let modeName = assistanceMode.displayName
                if self.appState.isAutomationPaused {
                    AutomationNotifier.post(.needsAttention(reason: self.appState.pausedReason ?? ""), modeName: modeName)
                } else if !self.appState.isAutomationRunning {
                    let answered = self.appState.sessionLog.filter { $0.questionNumber != nil }.count
                    AutomationNotifier.post(.finished(answered: answered), modeName: modeName)
                }
            }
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
            },
            onHideFrames: { [weak self] in
                self?.hideFrames()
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

// MARK: - First-Run Interactive Onboarding Sheet

@MainActor
private final class OnboardingWindowController {
    private let window: NSWindow

    init(appState: AppState, coordinator: AppCoordinator) {
        let panel = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 540),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = "Welcome to OpticCue"
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isMovableByWindowBackground = true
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

// MARK: - Settings Window (sidebar)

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
        HStack(spacing: 0) {
            SettingsSidebar(selection: $appState.settingsPane, licenseManager: licenseManager)

            Divider()

            VStack(alignment: .leading, spacing: 0) {
                PaneHeader(pane: appState.settingsPane)
                    .id("header-\(appState.settingsPane.rawValue)")
                    .transition(.opacity)

                paneContent
                    .scrollContentBackground(.hidden)
                    .id(appState.settingsPane)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 10)),
                        removal: .opacity
                    ))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                Divider()
                CreditFooterView(appVersion: AppBrand.version)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 9)
            }
            .animation(OC.spring, value: appState.settingsPane)
        }
        .frame(width: 900, height: 660)
        .onAppear {
            refreshSystemStatuses()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshSystemStatuses()
        }
    }

    @ViewBuilder
    private var paneContent: some View {
        switch appState.settingsPane {
        case .overview:
            OverviewPane(appState: appState, coordinator: coordinator, knowledgeBase: KnowledgeBase.shared, runtime: OllamaRuntime.shared)
        case .connections:
            apiPoolTab
        case .localAI:
            LocalAISettingsView(appState: appState, runtime: OllamaRuntime.shared)
        case .knowledgeBase:
            KnowledgeBaseSettingsView(knowledgeBase: KnowledgeBase.shared) {
                KnowledgeBase.embeddingKey(from: coordinator.activeQuotaSlots(includeAPIKeys: true))
            }
        case .automation:
            automationTab
        case .model:
            aiModelTab
        case .license:
            licenseHotkeysTab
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
                    Toggle("Pause on Mouse Move", isOn: $appState.pauseOnMouseMove)
                        .help("Pause the run when you move the mouse by hand (more than 65 pt). OpticCue's own clicks and scrolls never count. Esc and ⌘⇧K always stop a run.")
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
                    Toggle("Notify me when a run finishes or pauses", isOn: $appState.notifyOnAutomationEvents)
                    Spacer()
                    HelpTipButton(
                        text: "Shows a macOS notification when Auto-MCQ / Auto-Input finishes the quiz or pauses to ask for help, so you don't have to watch the screen."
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

            Section("Smart AutoPilot · Coding IDEs") {
                HStack {
                    Toggle("Auto-Run & Self-Heal", isOn: $appState.autoRunSelfHeal)
                    Spacer()
                    HelpTipButton(
                        text: "In web-dev and coding IDEs, AutoPilot clicks the question's own Run / Submit, reads the results, and asks the AI to fix failing checks. Finish, Exit, Reset, Clear, Leave and Sign out are never clicked, and top-bar buttons are ignored."
                    )
                }
                Stepper(
                    "Repair attempts per question: \(appState.maxSelfHealRetries)",
                    value: $appState.maxSelfHealRetries,
                    in: 0...6
                )
                .disabled(!appState.autoRunSelfHeal)
                AssistanceLevelPicker(copilot: CopilotEngine.shared, isLocked: appState.isAutomationRunning)
                HStack {
                    Toggle("Skip already completed questions", isOn: $appState.skipCompletedQuestions)
                    Spacer()
                    HelpTipButton(
                        text: "If a question already shows best 100/100, Accepted, or a saved answer, AutoPilot moves on without calling the AI, saving time and quota."
                    )
                }
                HStack {
                    Toggle("Smart per-task model routing", isOn: $appState.smartTaskRouting)
                    Spacer()
                    HelpTipButton(
                        text: "MCQ and short answers use a fast model (Gemini 3.5 Flash-Lite); code and repairs use the strongest coding model (Gemini 4 Hydrogen → 3.8 Flash → 3.5 Flash-Lite). Max Accuracy always keeps your own order."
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
                KeyboardShortcuts.Recorder("Show / Hide Frames:", name: .toggleFrames)
                KeyboardShortcuts.Recorder("Ask OpticCue (Copilot):", name: .askOpticCue)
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
        onStopAutomation: (() -> Void)? = nil,
        onHideFrames: (() -> Void)? = nil
    ) {
        self.panel = OverlayPanel(
            appState: appState,
            onStartArmed: onStartArmed,
            onTogglePause: onTogglePause,
            onStepOnce: onStepOnce,
            onStopAutomation: onStopAutomation,
            onHideFrames: onHideFrames
        )
    }

    func hide() {
        panel.hideFrames()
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

    var frame: NSRect { panel.frame }

    func applyFrame(_ rect: NSRect) {
        panel.applyFrame(rect)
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

    var frame: NSRect { panel.frame }

    func applyFrame(_ rect: NSRect) {
        panel.applyFrame(rect)
    }
}
