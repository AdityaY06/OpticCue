import AppKit
import SwiftUI

// MARK: - Menu Bar Popover

enum PopoverDrawerTab: String, CaseIterable, Identifiable {
    case controls
    case sessionLog

    var id: String { rawValue }
}

struct PopoverContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

/// The menu bar popover: status header, mode tiles, one context-aware hero action, the latest answer,
/// what is powering answers (free/local/notes) and today's fuel.
struct MenuBarContentView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var licenseManager: LicenseManager
    @ObservedObject var quotaEngine: QuotaEngine
    @ObservedObject var coordinator: AppCoordinator
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss
    @State private var measuredContentHeight: CGFloat = 560
    @State private var selectedDrawer: PopoverDrawerTab = .controls
    @State private var copiedSessionMarkdown = false
    @Namespace private var drawerNamespace

    static let width: CGFloat = 360

    private var isArmedActive: Bool {
        coordinator.isOverlayVisible && appState.mode == .armed
    }

    private var isAutomationLive: Bool {
        appState.isAutomationRunning || appState.isAutomationPaused
    }

    private var modeTint: Color { OC.tint(for: appState.assistanceMode) }

    private var boundedPopoverHeight: CGFloat {
        min(max(measuredContentHeight, 320), 640)
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                header
                    .ocAppear(0)
                drawerSwitcher
                    .ocAppear(1)

                Group {
                    if selectedDrawer == .sessionLog {
                        SessionLogDrawerView(appState: appState, copiedFeedback: $copiedSessionMarkdown) {
                            coordinator.exportStudyNotes()
                        }
                            .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .opacity))
                    } else {
                        controlsBody
                            .transition(.asymmetric(insertion: .move(edge: .leading).combined(with: .opacity), removal: .opacity))
                    }
                }
                .animation(OC.spring, value: selectedDrawer)

                footer
                    .ocAppear(8)
            }
            .padding(14)
            .frame(width: Self.width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: PopoverContentHeightKey.self, value: proxy.size.height)
                }
            }
        }
        .frame(width: Self.width, height: boundedPopoverHeight)
        .background {
            // Soft brand glow behind the header, tinted by the active mode.
            ZStack {
                RadialGradient(colors: [OC.indigo.opacity(0.22), .clear], center: .topLeading, startRadius: 0, endRadius: 320)
                RadialGradient(colors: [modeTint.opacity(0.14), .clear], center: .topTrailing, startRadius: 0, endRadius: 260)
            }
            .animation(.easeInOut(duration: 0.5), value: appState.assistanceMode)
            .allowsHitTesting(false)
        }
        .onPreferenceChange(PopoverContentHeightKey.self) { newHeight in
            let rounded = newHeight.rounded(.up)
            guard rounded > 0, abs(measuredContentHeight - rounded) > 0.5 else { return }
            withAnimation(OC.spring) {
                measuredContentHeight = rounded
            }
        }
        .onAppear(perform: refreshStatuses)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshStatuses()
            coordinator.syncQuotaEngine()
        }
    }

    private func refreshStatuses() {
        appState.refreshScreenRecordingPermission()
        appState.refreshAccessibilityPermission()
        licenseManager.refreshDailyCaptureCounter()
        quotaEngine.refreshExpiredResets()
        coordinator.enforceTierEntitlements()
    }

    private func open(_ pane: SettingsPane) {
        appState.settingsPane = pane
        dismiss()
        NSApp.activate()
        openSettings()
    }

    // MARK: Header

    private var statusText: String {
        if appState.isAutomationPaused { return "Paused" }
        if appState.isAutomationRunning { return "Running" }
        if appState.isLoading || appState.isCapturing { return "Thinking" }
        if isArmedActive { return "Armed" }
        return "Ready"
    }

    private var statusColor: Color {
        if appState.isAutomationPaused { return OC.amber }
        if appState.isAutomationRunning || appState.isLoading || appState.isCapturing { return modeTint }
        if isArmedActive { return OC.mint }
        return .secondary
    }

    private var header: some View {
        HStack(spacing: 10) {
            BrandMark(size: 32, glowing: appState.isAutomationRunning || appState.isLoading)
            VStack(alignment: .leading, spacing: 1) {
                Text(AppBrand.name)
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                Text(appState.automationProgressText ?? appState.statusMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.2), value: appState.statusMessage)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 4) {
                HStack(spacing: 5) {
                    PulseDot(color: statusColor, isActive: appState.isAutomationRunning || appState.isLoading || appState.isCapturing)
                    Text(statusText)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(statusColor == .secondary ? Color.secondary : statusColor)
                        .contentTransition(.interpolate)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(statusColor.opacity(0.12)))
                .animation(OC.spring, value: statusText)
                PlanBadgeView(licenseManager: licenseManager)
            }
        }
    }

    private var drawerSwitcher: some View {
        HStack(spacing: 2) {
            drawerButton(.controls, title: "Control", icon: "slider.horizontal.3")
            drawerButton(.sessionLog, title: "Session", icon: "list.bullet.rectangle", count: appState.sessionLog.count)
        }
        .padding(3)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
    }

    private func drawerButton(_ tab: PopoverDrawerTab, title: String, icon: String, count: Int? = nil) -> some View {
        let selected = selectedDrawer == tab
        return Button {
            withAnimation(OC.spring) { selectedDrawer = tab }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                Text(title)
                if let count, count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .padding(.horizontal, 5)
                        .background(Capsule().fill(selected ? Color.white.opacity(0.25) : modeTint.opacity(0.18)))
                        .contentTransition(.numericText())
                }
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(selected ? Color.white : Color.secondary)
            .frame(maxWidth: .infinity, minHeight: 26)
            .background {
                if selected {
                    Capsule()
                        .fill(OC.gradient(modeTint))
                        .matchedGeometryEffect(id: "drawer", in: drawerNamespace)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: Controls

    @ViewBuilder
    private var controlsBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !appState.hasScreenRecordingPermission || !appState.hasAccessibilityPermission {
                PermissionSetupCard(
                    hasScreenRecording: appState.hasScreenRecordingPermission,
                    hasAccessibility: appState.hasAccessibilityPermission,
                    onOpenScreenRecording: { coordinator.openScreenRecordingSettings() },
                    onOpenAccessibility: { coordinator.openAccessibilitySettings() },
                    needsRelaunch: coordinator.screenRecordingNeedsRelaunch,
                    onRepair: { coordinator.repairPermissions() },
                    onRelaunch: { coordinator.relaunchApp() }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
                .ocAppear(2)
            }

            ModePickerGrid(
                selection: appState.assistanceMode,
                autoModesUnlocked: licenseManager.canUseAutoModes,
                isLocked: isAutomationLive
            ) { mode in
                withAnimation(OC.spring) {
                    coordinator.selectAssistanceMode(mode)
                }
            }
            .ocAppear(3)

            if appState.assistanceMode == .autoPilot {
                AssistanceLevelPicker(copilot: CopilotEngine.shared, isLocked: isAutomationLive)
                    .ocAppear(3)
            }

            WorkspaceProfilesRow(store: WorkspaceProfileStore.shared, isLocked: isAutomationLive) { profile in
                coordinator.applyWorkspaceProfile(profile)
            } onSave: {
                coordinator.promptSaveWorkspaceProfile()
            } onDelete: { profile in
                WorkspaceProfileStore.shared.delete(profile)
            }
            .ocAppear(3)

            if !appState.preflightIssues.isEmpty {
                PreflightCard(issues: appState.preflightIssues) { issue in
                    if issue == .noHealthyModel {
                        appState.preflightIssues.removeAll { $0 == issue }
                        open(.connections)
                    } else {
                        coordinator.fixPreflightIssue(issue)
                    }
                } onDismiss: {
                    appState.preflightIssues = []
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            actionArea
                .ocAppear(4)

            AskOpticCueBar(copilot: CopilotEngine.shared) { question in
                coordinator.askOpticCue(question)
            } onOpen: {
                coordinator.showCopilotDrawer()
            }
            .ocAppear(4)

            if licenseManager.tier == .free && !licenseManager.canCaptureToday {
                HStack(spacing: 8) {
                    Image(systemName: "hourglass")
                        .foregroundStyle(OC.amber)
                    Text("Today's 5 free captures are used up.")
                        .font(.system(size: 11.5))
                    Spacer()
                    Button("Go Pro") { licenseManager.openUpgradeCheckout() }
                        .buttonStyle(OCPrimaryButtonStyle(tint: OC.mint, height: 24))
                        .frame(width: 70)
                }
                .ocCard(tint: OC.amber, padding: 9)
            }

            if appState.answerBadgeText != nil || appState.lastReasoning != nil {
                LastAnswerCardView(
                    badgeText: appState.answerBadgeText,
                    answerSummary: appState.lastAnswerSummary,
                    reasoning: appState.lastReasoning,
                    confidence: appState.lastConfidence,
                    latencyMs: appState.lastLatencyMs,
                    citations: appState.lastCitations
                )
                .transition(.scale(scale: 0.95).combined(with: .opacity))
                .ocAppear(5)
            }

            PoweredByRow(appState: appState, knowledgeBase: KnowledgeBase.shared) { pane in
                open(pane)
            }
            .ocAppear(6)

            APIFuelCardView(quotaEngine: quotaEngine, coordinator: coordinator) {
                open(.connections)
            }
            .ocAppear(7)
        }
        .animation(OC.spring, value: appState.hasScreenRecordingPermission && appState.hasAccessibilityPermission)
        .animation(OC.spring, value: appState.lastReasoning)
    }

    // MARK: Hero action

    @ViewBuilder
    private var actionArea: some View {
        VStack(spacing: 8) {
            if isAutomationLive {
                HStack(spacing: 8) {
                    Button {
                        coordinator.togglePauseResumeAutomation()
                        if appState.isAutomationPaused { dismiss() }
                    } label: {
                        Label(appState.isAutomationPaused ? "Resume" : "Pause", systemImage: appState.isAutomationPaused ? "play.fill" : "pause.fill")
                    }
                    .buttonStyle(OCPrimaryButtonStyle(tint: appState.isAutomationPaused ? modeTint : OC.amber))
                    .keyboardShortcut("p", modifiers: [.command, .shift])

                    Button {
                        coordinator.stopAutomation(reason: "Automation stopped from menu")
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(OCPrimaryButtonStyle(tint: OC.rose))
                    .frame(width: 96)
                }
                HStack(spacing: 8) {
                    if appState.isAutomationPaused {
                        Button {
                            coordinator.stepOnceAutomation()
                            dismiss()
                        } label: {
                            Label("Step 1", systemImage: "forward.frame.fill")
                        }
                        .buttonStyle(OCTileButtonStyle(tint: modeTint, isProminent: true))
                    }
                    Text("⌘⇧P pause · Esc or ⌘⇧K stop")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity)
                }
            } else {
                heroButton
                HStack(spacing: 6) {
                    if coordinator.isOverlayVisible {
                        Button {
                            withAnimation(OC.spring) { coordinator.hideFrames() }
                        } label: {
                            Label("Hide Frames", systemImage: "eye.slash")
                        }
                        .buttonStyle(OCTileButtonStyle(tint: modeTint))
                        .help("Remove the frames from the screen (⌘⇧F)")
                    } else {
                        Button {
                            coordinator.showOverlay(mode: .setup)
                            dismiss()
                        } label: {
                            Label("Frames", systemImage: "rectangle.dashed")
                        }
                        .buttonStyle(OCTileButtonStyle(tint: modeTint))
                        .help("Position the QuestionFrame (and NavFrame for auto modes) · ⌘⇧F")
                    }

                    if appState.assistanceMode.isAutoMode && licenseManager.canUseAutoModes {
                        Button {
                            coordinator.stepOnceAutomation()
                            dismiss()
                        } label: {
                            Label("Step 1", systemImage: "forward.frame")
                        }
                        .buttonStyle(OCTileButtonStyle(tint: modeTint))
                        .disabled(appState.isCapturing || !appState.hasScreenRecordingPermission || !appState.hasAccessibilityPermission)
                        .help("Answer one question, then pause")
                    }

                    if isArmedActive {
                        Button {
                            coordinator.toggleArmedMode()
                        } label: {
                            Label("Disarm", systemImage: "stop.circle")
                        }
                        .buttonStyle(OCTileButtonStyle(tint: modeTint))
                    }

                    Button {
                        withAnimation(OC.spring) { coordinator.clearHighlight() }
                    } label: {
                        Label("Clear", systemImage: "eraser")
                    }
                    .buttonStyle(OCTileButtonStyle(tint: modeTint))
                    .help("Clear the highlight and last answer")
                }
                .labelStyle(.titleAndIcon)
            }
        }
    }

    @ViewBuilder
    private var heroButton: some View {
        if !isArmedActive {
            Button {
                let hadPermission = appState.refreshScreenRecordingPermission()
                coordinator.toggleArmedMode()
                if hadPermission { dismiss() }
            } label: {
                Label("Arm \(appState.assistanceMode.displayName)", systemImage: "scope")
            }
            .buttonStyle(OCPrimaryButtonStyle(tint: modeTint, height: 42))
            .help("Shows the frames and gets ready to read the question")
        } else if appState.assistanceMode.isAutoMode && licenseManager.canUseAutoModes {
            Button {
                coordinator.captureQuestion()
                dismiss()
            } label: {
                Label(appState.isCapturing ? "Starting…" : "Run \(appState.assistanceMode.displayName)", systemImage: "bolt.fill")
            }
            .buttonStyle(OCPrimaryButtonStyle(tint: modeTint, height: 42))
            .disabled(appState.isCapturing)
        } else {
            Button {
                coordinator.captureQuestion()
                dismiss()
            } label: {
                Label(appState.isCapturing ? "Reading…" : "Capture Question", systemImage: "camera.viewfinder")
            }
            .buttonStyle(OCPrimaryButtonStyle(tint: modeTint, height: 42))
            .disabled(appState.isCapturing || !licenseManager.canCaptureToday)
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 8) {
            Divider().opacity(0.5)
            HStack(spacing: 2) {
                Button {
                    dismiss()
                    coordinator.showOnboardingTour()
                } label: { Image(systemName: "sparkles") }
                    .buttonStyle(OCIconButtonStyle())
                    .help("Quick Tour")

                Button { open(.overview) } label: { Image(systemName: "gearshape") }
                    .buttonStyle(OCIconButtonStyle())
                    .keyboardShortcut(",", modifiers: .command)
                    .help("Settings (⌘,)")

                Link(destination: AppBrand.githubURL) { Image(systemName: "chevron.left.forwardslash.chevron.right") }
                    .buttonStyle(OCIconButtonStyle())
                    .help("OpticCue on GitHub")

                Spacer()

                Text("v\(AppBrand.version) · by SinOfGreed")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)

                Spacer()

                Button { NSApplication.shared.terminate(nil) } label: { Image(systemName: "power") }
                    .buttonStyle(OCIconButtonStyle())
                    .keyboardShortcut("q", modifiers: .command)
                    .help("Quit OpticCue (⌘Q)")
            }
        }
    }
}

// MARK: - Mode tiles

struct ModePickerGrid: View {
    let selection: AppState.AssistanceMode
    let autoModesUnlocked: Bool
    let isLocked: Bool
    let onSelect: (AppState.AssistanceMode) -> Void
    @Namespace private var namespace

    var body: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
            ForEach(AppState.AssistanceMode.allCases) { mode in
                ModeTile(
                    mode: mode,
                    isSelected: mode == selection,
                    isPro: mode.isAutoMode && !autoModesUnlocked,
                    namespace: namespace
                ) {
                    onSelect(mode)
                }
                .disabled(isLocked && mode != selection)
            }
        }
    }
}

private struct ModeTile: View {
    let mode: AppState.AssistanceMode
    let isSelected: Bool
    let isPro: Bool
    let namespace: Namespace.ID
    let action: () -> Void
    @State private var hovering = false
    @State private var bounce = 0

    var body: some View {
        let tint = OC.tint(for: mode)
        Button {
            bounce += 1
            action()
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: OC.icon(for: mode))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(isSelected ? .white : tint)
                        .frame(width: 28, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isSelected ? AnyShapeStyle(OC.gradient(tint)) : AnyShapeStyle(tint.opacity(0.14)))
                        )
                        .symbolEffect(.bounce, value: bounce)
                    Spacer()
                    if isPro {
                        Chip(text: "PRO", tint: OC.mint)
                    } else if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(tint)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                Text(mode == .autoPilot ? "AutoPilot" : mode.displayName)
                    .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                Text(OC.blurb(for: mode))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                ZStack {
                    shape.fill(Color.primary.opacity(hovering ? 0.07 : 0.045))
                    if isSelected {
                        shape
                            .fill(LinearGradient(colors: [tint.opacity(0.22), tint.opacity(0.06)], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .matchedGeometryEffect(id: "modeSelection", in: namespace)
                    }
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(isSelected ? tint.opacity(0.65) : Color.primary.opacity(hovering ? 0.14 : 0.07), lineWidth: isSelected ? 1.5 : 1)
            }
            .scaleEffect(hovering && !isSelected ? 1.015 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(OC.snappy, value: hovering)
        .animation(OC.spring, value: isSelected)
        .accessibilityLabel("\(mode.displayName) mode\(isSelected ? ", selected" : "")")
    }
}

// MARK: - Permissions

struct PermissionSetupCard: View {
    let hasScreenRecording: Bool
    let hasAccessibility: Bool
    let onOpenScreenRecording: () -> Void
    let onOpenAccessibility: () -> Void
    var needsRelaunch: Bool = false
    var onRepair: () -> Void = {}
    var onRelaunch: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "lock.shield.fill")
                    .foregroundStyle(OC.amber)
                    .symbolEffect(.pulse)
                Text("Finish setup — macOS permissions needed")
                    .font(.system(size: 12, weight: .semibold))
            }
            PermissionStatusPill(title: "Screen Recording", detail: "to read the question", granted: hasScreenRecording, onOpenSettings: onOpenScreenRecording)
            PermissionStatusPill(title: "Accessibility", detail: "to click and type answers", granted: hasAccessibility, onOpenSettings: onOpenAccessibility)
            Divider().opacity(0.4)
            Text(needsRelaunch && !hasScreenRecording
                 ? "Switched it on? Reopen OpticCue so macOS applies Screen Recording."
                 : "Already switched on in System Settings but still asked? Use Fix — it removes the old entry so you can switch it on again.")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button { onRepair() } label: {
                    Label("Fix Permissions", systemImage: "wrench.and.screwdriver")
                }
                .buttonStyle(OCTileButtonStyle(tint: OC.amber))
                .help("Removes OpticCue's stale permission entries and asks again")
                if !hasScreenRecording {
                    Button { onRelaunch() } label: {
                        Label("Reopen OpticCue", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(OCTileButtonStyle(tint: OC.amber, isProminent: needsRelaunch))
                    .help("macOS applies Screen Recording only after the app restarts")
                }
            }
            .labelStyle(.titleAndIcon)
        }
        .ocCard(tint: OC.amber, padding: 10)
    }
}

struct PermissionStatusPill: View {
    let title: String
    var detail: String? = nil
    let granted: Bool
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: granted ? "checkmark.circle.fill" : "circle.dashed")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(granted ? OC.mint : OC.amber)
                .contentTransition(.symbolEffect(.replace))
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                if let detail {
                    Text(granted ? "Granted" : detail)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if !granted {
                Button("Grant") { onOpenSettings() }
                    .buttonStyle(OCPrimaryButtonStyle(tint: OC.amber, height: 22))
                    .frame(width: 64)
            }
        }
        .animation(OC.spring, value: granted)
    }
}

// MARK: - Last answer

struct LastAnswerCardView: View {
    let badgeText: String?
    let answerSummary: String?
    let reasoning: String?
    let confidence: Double
    let latencyMs: Int?
    var citations: [String] = []
    @State private var copied = false
    @State private var expanded = false

    private var tint: Color { OC.confidenceColor(confidence) }
    private var answer: String { (answerSummary?.isEmpty == false ? answerSummary : badgeText) ?? "—" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                RingGauge(fraction: confidence, tint: tint, lineWidth: 4, size: 40) {
                    Text("\(Int((confidence * 100).rounded()))")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .contentTransition(.numericText(value: confidence))
                }
                VStack(alignment: .leading, spacing: 2) {
                    SectionCaption(
                        title: confidence < LLMRouter.lowConfidenceThreshold ? "Check this one" : "Last answer",
                        systemImage: confidence < LLMRouter.lowConfidenceThreshold ? "exclamationmark.triangle.fill" : "lightbulb.fill"
                    )
                    Text(answer)
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(tint)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 0)
                Button {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(answer, forType: .string)
                    withAnimation(OC.snappy) { copied = true }
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.4))
                        withAnimation(OC.snappy) { copied = false }
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(OCIconButtonStyle(size: 26))
                .help("Copy answer")
            }

            if let reasoning, !reasoning.isEmpty {
                Text(reasoning)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(expanded ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .onTapGesture { withAnimation(OC.spring) { expanded.toggle() } }
                    .help(expanded ? "Click to collapse" : "Click to read the full reasoning")
            }

            if !citations.isEmpty {
                CitationsLine(citations: citations)
            }

            if let latencyMs {
                HStack(spacing: 6) {
                    Chip(text: latencyMs == 0 ? "Cached" : "\(latencyMs) ms", systemImage: "timer", tint: .secondary)
                }
            }
        }
        .ocCard(tint: tint, padding: 11)
    }
}

/// "From your notes: notes.pdf › p.12 · Week4.md › Merge Sort" under answers grounded by the Knowledge Base.
struct CitationsLine: View {
    let citations: [String]

    var body: some View {
        Label {
            Text(citations.joined(separator: " · "))
                .lineLimit(2)
                .help(citations.joined(separator: "\n"))
        } icon: {
            Image(systemName: "book.closed.fill")
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(OC.violet)
    }
}

// MARK: - What powers answers

struct PoweredByRow: View {
    @ObservedObject var appState: AppState
    @ObservedObject var knowledgeBase: KnowledgeBase
    let onOpen: (SettingsPane) -> Void

    var body: some View {
        HStack(spacing: 6) {
            poweredChip(
                title: appState.freeModelsOnly ? "Free AI" : "All models",
                icon: appState.freeModelsOnly ? "leaf.fill" : "cloud.fill",
                tint: appState.freeModelsOnly ? OC.mint : OC.indigo,
                active: !appState.apiPool.isEmpty || !appState.connections.isEmpty,
                help: appState.freeModelsOnly ? "Free Mode: only $0 models are used" : "Paid models are allowed in the waterfall"
            ) { onOpen(.connections) }

            poweredChip(
                title: appState.localModelName.isEmpty ? "Local AI" : (appState.hybridMode.usesLocal ? "Local on" : "Local idle"),
                icon: "cpu",
                tint: OC.cyan,
                active: !appState.localModelName.isEmpty && appState.hybridMode.usesLocal,
                help: appState.localModelName.isEmpty ? "Install a free on-device model" : "\(appState.localModelName) · \(appState.hybridMode.displayName)"
            ) { onOpen(.localAI) }

            poweredChip(
                title: knowledgeBase.documents.isEmpty ? "No notes" : "Notes \(knowledgeBase.activeDocumentCount)",
                icon: "books.vertical.fill",
                tint: OC.violet,
                active: knowledgeBase.isEnabled && knowledgeBase.activeDocumentCount > 0,
                help: knowledgeBase.documents.isEmpty ? "Add PDFs or notes to ground answers" : (knowledgeBase.isEnabled ? "Answers use your notes" : "Notes are switched off")
            ) { onOpen(.knowledgeBase) }
        }
    }

    private func poweredChip(title: String, icon: String, tint: Color, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .bold))
                Text(title)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .lineLimit(1)
            }
            .foregroundStyle(active ? tint : Color.secondary)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 26)
            .background(Capsule().fill((active ? tint : Color.secondary).opacity(active ? 0.14 : 0.07)))
            .overlay(Capsule().strokeBorder((active ? tint : Color.secondary).opacity(0.18), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

// MARK: - Fuel

struct APIFuelCardView: View {
    @ObservedObject var quotaEngine: QuotaEngine
    @ObservedObject var coordinator: AppCoordinator
    var onManage: (() -> Void)? = nil

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let now = context.date
            let slots = coordinator.activeQuotaSlots(includeAPIKeys: false)
            let summary = quotaEngine.fuelSummary(for: slots, now: now)
            let hasOpenRouter = slots.contains { $0.provider == .openRouter && $0.isEnabled }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    SectionCaption(title: "Today's AI fuel", systemImage: "fuelpump.fill")
                    if summary.rows.contains(where: { $0.isCoolingDown || $0.isExhausted }) {
                        Button {
                            withAnimation(OC.spring) { quotaEngine.resetAllCooldowns() }
                            DiagnosticLog.shared.record("Cooldowns reset manually")
                        } label: {
                            Label("Reset", systemImage: "arrow.counterclockwise")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .buttonStyle(.borderless)
                        .help("Clear local cooldowns and daily locks so every slot is retried")
                    }
                    if hasOpenRouter {
                        Button {
                            Task { await coordinator.refreshOpenRouterQuotas() }
                        } label: {
                            Image(systemName: "arrow.clockwise").font(.system(size: 10.5))
                        }
                        .buttonStyle(.borderless)
                        .help("Refresh OpenRouter key balance")
                    }
                    Chip(text: summary.badgeText, tint: OC.indigo)
                }

                if summary.rows.isEmpty {
                    Button {
                        onManage?()
                    } label: {
                        Label("Connect a free AI provider", systemImage: "plus.circle.fill")
                    }
                    .buttonStyle(OCTileButtonStyle(tint: OC.mint, isProminent: true))
                } else {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(summary.rows.prefix(4)) { row in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 4) {
                                    Text(row.detailText)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(row.isExhausted ? OC.rose : .secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 4)
                                    if row.isExhausted {
                                        Text("0 left").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(OC.rose)
                                    } else if row.isCoolingDown {
                                        Text("Cooling \(row.cooldownSecondsRemaining)s")
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundStyle(OC.amber)
                                            .contentTransition(.numericText())
                                    }
                                }
                                if let fraction = row.progressFraction {
                                    FuelProgressBar(fraction: fraction, isCoolingDown: row.isCoolingDown, isExhausted: row.isExhausted)
                                }
                            }
                        }
                        if summary.rows.count > 4 {
                            Text("+\(summary.rows.count - 4) more backup slots")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }

                if let failover = quotaEngine.liveFailoverStatus, !failover.isEmpty {
                    Label(failover, systemImage: "arrow.triangle.branch")
                        .font(.system(size: 10.5))
                        .foregroundStyle(OC.amber)
                        .lineLimit(1)
                        .transition(.opacity)
                }
            }
            .ocCard(padding: 11)
        }
    }
}

struct FuelProgressBar: View {
    let fraction: Double
    let isCoolingDown: Bool
    let isExhausted: Bool

    private var barColor: Color {
        if isExhausted || fraction <= 0 { return OC.rose }
        if isCoolingDown || fraction <= 0.25 { return OC.amber }
        return OC.mint
    }

    var body: some View {
        ProgressPill(fraction: fraction, tint: barColor, height: 5)
    }
}

// MARK: - Session log

struct SessionLogDrawerView: View {
    @ObservedObject var appState: AppState
    @Binding var copiedFeedback: Bool
    var onExportStudyNotes: () -> Void = {}

    private var averageConfidence: Double {
        guard !appState.sessionLog.isEmpty else { return 0 }
        return appState.sessionLog.map(\.confidence).reduce(0, +) / Double(appState.sessionLog.count)
    }

    private var averageLatency: Int {
        let timed = appState.sessionLog.map(\.latencyMs).filter { $0 > 0 }
        guard !timed.isEmpty else { return 0 }
        return timed.reduce(0, +) / timed.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if appState.sessionLog.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(OC.brandGradient)
                        .symbolEffect(.pulse)
                    Text("No answers yet this session")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text("Solved questions stay in memory only — nothing is saved to disk.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 26)
                .ocCard()
            } else {
                HStack(spacing: 8) {
                    statTile(value: "\(appState.sessionLog.count)", label: "answered", tint: OC.indigo)
                    statTile(value: "\(Int((averageConfidence * 100).rounded()))%", label: "avg confidence", tint: OC.confidenceColor(averageConfidence))
                    statTile(value: averageLatency > 0 ? String(format: "%.1fs", Double(averageLatency) / 1000) : "—", label: "avg speed", tint: OC.cyan)
                }

                HStack(spacing: 6) {
                    Button {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(appState.sessionLogAsMarkdown(), forType: .string)
                        withAnimation(OC.snappy) { copiedFeedback = true }
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(1.8))
                            withAnimation(OC.snappy) { copiedFeedback = false }
                        }
                    } label: {
                        Label(copiedFeedback ? "Copied!" : "Copy as Markdown", systemImage: copiedFeedback ? "checkmark" : "doc.on.doc")
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .buttonStyle(OCTileButtonStyle(tint: OC.indigo, isProminent: true))

                    Button {
                        onExportStudyNotes()
                    } label: {
                        Label("Study Notes", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(OCTileButtonStyle(tint: OC.violet))
                    .help("Export Markdown study notes: questions, solutions, mistakes fixed and explanations")

                    Button(role: .destructive) {
                        withAnimation(OC.spring) { appState.clearSessionLog() }
                    } label: {
                        Label("Clear", systemImage: "trash")
                    }
                    .buttonStyle(OCTileButtonStyle(tint: OC.rose))
                    .frame(width: 90)
                }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 7) {
                        ForEach(Array(appState.sessionLog.enumerated()), id: \.element.id) { index, entry in
                            SessionLogRowCard(entry: entry)
                                .ocAppear(min(index, 8))
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
    }

    private func statTile(value: String, label: String, tint: Color) -> some View {
        VStack(spacing: 1) {
            Text(value)
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .foregroundStyle(tint)
                .contentTransition(.numericText())
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .ocCard(tint: tint, padding: 8)
    }
}

struct SessionLogRowCard: View {
    let entry: AppState.SessionLogEntry

    private var tint: Color { OC.confidenceColor(entry.confidence) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let qNum = entry.questionNumber {
                    Text("Q\(qNum)")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(OC.indigo.opacity(0.16)))
                        .foregroundStyle(OC.indigo)
                }
                Text(entry.pickedAnswers)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
                    .lineLimit(1)
                Spacer()
                Text("\(Int((entry.confidence * 100).rounded()))%")
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(tint)
                Text(entry.latencyMs == 0 ? "cache" : "\(entry.latencyMs)ms")
                    .font(.system(size: 10, design: .rounded))
                    .foregroundStyle(.tertiary)
            }
            Text(entry.questionSnippet)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(2)
            if !entry.scoreProgression.isEmpty {
                Label(StudyNotesExporter.progressionSummary(entry.scoreProgression), systemImage: "chart.line.uptrend.xyaxis")
                    .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(StudyNotesExporter.isFullScore(entry.scoreProgression.last ?? "") ? OC.mint : OC.amber)
            }
            Text(entry.reasoning)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .help(entry.reasoning)
            if !entry.citations.isEmpty {
                CitationsLine(citations: entry.citations)
            }
            Text("\(entry.providerName) · \(AppState.friendlyModelDisplayName(entry.modelName))")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
        .ocCard(tint: entry.confidence < LLMRouter.lowConfidenceThreshold ? OC.amber : nil, padding: 9, cornerRadius: 10)
    }
}

// MARK: - Shared bits (also used by Settings)

struct PlanBadgeView: View {
    @ObservedObject var licenseManager: LicenseManager

    var body: some View {
        switch licenseManager.tier {
        case .free:
            Chip(text: licenseManager.planBadgeText, tint: .secondary)
        case .pro:
            Chip(text: licenseManager.planBadgeText, systemImage: "checkmark.seal.fill", tint: OC.mint, filled: true)
        case .master:
            Chip(text: licenseManager.planBadgeText, systemImage: "crown.fill", tint: OC.violet, filled: true)
        }
    }
}

struct CreditFooterView: View {
    let appVersion: String

    var body: some View {
        HStack(spacing: 6) {
            BrandMark(size: 16)
            Text("OpticCue v\(appVersion)")
                .foregroundStyle(.secondary)
            Text("·").foregroundStyle(.tertiary)
            Text("Built by SinOfGreed").foregroundStyle(.secondary)
            Spacer()
            Link("GitHub", destination: AppBrand.githubURL)
        }
        .font(.system(size: 11))
    }
}

struct HelpTipButton: View {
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


// MARK: - Copilot

/// Hint & Tutor / Copilot Review / AutoPilot Agent for coding sandboxes, web editors and exercises.
struct AssistanceLevelPicker: View {
    @ObservedObject var copilot: CopilotEngine
    var isLocked: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker("", selection: $copilot.level) {
                ForEach(AssistanceLevel.allCases) { level in
                    Label(level.displayName, systemImage: level.icon).tag(level)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(isLocked)
            Text(copilot.level.detail)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// One-line "Ask OpticCue" field; answers open in the Copilot drawer (⌘⇧A).
struct AskOpticCueBar: View {
    @ObservedObject var copilot: CopilotEngine
    var onAsk: (String) -> Void
    var onOpen: () -> Void
    @State private var text = ""

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles")
                .foregroundStyle(OC.violet)
            TextField("Ask OpticCue about this exercise…", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .onSubmit(submit)
            if !copilot.cards.isEmpty {
                Button(action: onOpen) {
                    Label("\(copilot.cards.count)", systemImage: "exclamationmark.bubble.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(OC.amber)
                }
                .buttonStyle(.borderless)
                .help("Open the Copilot drawer")
            }
            Button(action: submit) {
                Image(systemName: "arrow.up.circle.fill")
            }
            .buttonStyle(.borderless)
            .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Text("⌘⇧A")
                .font(.system(size: 10).monospaced())
                .foregroundStyle(.tertiary)
        }
        .ocCard(tint: OC.violet, padding: 8)
    }

    private func submit() {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        text = ""
        onAsk(question)
    }
}


/// Saved frame + behaviour presets per workspace layout.
struct WorkspaceProfilesRow: View {
    @ObservedObject var store: WorkspaceProfileStore
    var isLocked: Bool
    var onApply: (WorkspaceProfile) -> Void
    var onSave: () -> Void
    var onDelete: (WorkspaceProfile) -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "rectangle.3.group")
                .foregroundStyle(OC.cyan)
            Menu {
                if store.profiles.isEmpty {
                    Text("No saved profiles yet")
                }
                ForEach(store.profiles) { profile in
                    Button("\(profile.name) — \(profile.detail)") { onApply(profile) }
                }
                Divider()
                Button("Save Current Layout…", action: onSave)
                if !store.profiles.isEmpty {
                    Menu("Delete") {
                        ForEach(store.profiles) { profile in
                            Button(profile.name, role: .destructive) { onDelete(profile) }
                        }
                    }
                }
            } label: {
                Text(store.profiles.isEmpty ? "Workspace Profiles" : "Workspace Profiles (\(store.profiles.count))")
                    .font(.system(size: 12))
            }
            .menuStyle(.borderlessButton)
            .disabled(isLocked)
            Spacer()
        }
        .ocCard(tint: OC.cyan, padding: 8)
    }
}

/// Setup problems found before a run, each with a one-click fix.
struct PreflightCard: View {
    let issues: [PreflightCheck.Issue]
    var onFix: (PreflightCheck.Issue) -> Void
    var onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "checklist.unchecked").foregroundStyle(OC.amber)
                Text("Pre-flight check").font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Button(action: onDismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
            }
            ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: issue.isBlocking ? "exclamationmark.triangle.fill" : "info.circle")
                        .foregroundStyle(issue.isBlocking ? OC.amber : .secondary)
                    Text(issue.message)
                        .font(.system(size: 11.5))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button(issue.fixTitle) { onFix(issue) }
                        .controlSize(.small)
                }
            }
        }
        .ocCard(tint: OC.amber, padding: 9)
    }
}
