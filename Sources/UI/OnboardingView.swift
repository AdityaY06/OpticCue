import AppKit
import SwiftUI

/// First-run tour: Welcome → Permissions → Free AI → Frames, with animated page transitions.
struct OnboardingView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var coordinator: AppCoordinator
    var onFinish: () -> Void
    var onOpenFrames: () -> Void
    var initialStep: Int = 0

    @Environment(\.openSettings) private var openSettings
    @State private var step = 0
    @State private var forward = true
    @State private var geminiKey = ""
    @State private var isConnecting = false
    @State private var connectMessage: String?
    @State private var connectSucceeded = false

    private let stepCount = 4

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                switch step {
                case 0: welcome.transition(pageTransition)
                case 1: permissions.transition(pageTransition)
                case 2: freeAI.transition(pageTransition)
                default: frames.transition(pageTransition)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            bottomBar
        }
        .frame(width: 620, height: 540)
        .background {
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                RadialGradient(
                    colors: [OC.indigo.opacity(0.30), OC.violet.opacity(0.10), .clear],
                    center: .top,
                    startRadius: 10,
                    endRadius: 560
                )
            }
            .ignoresSafeArea()
        }
        .onAppear {
            step = initialStep
            appState.refreshScreenRecordingPermission()
            appState.refreshAccessibilityPermission()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            appState.refreshScreenRecordingPermission()
            appState.refreshAccessibilityPermission()
        }
    }

    private var pageTransition: AnyTransition {
        .asymmetric(
            insertion: .move(edge: forward ? .trailing : .leading).combined(with: .opacity),
            removal: .move(edge: forward ? .leading : .trailing).combined(with: .opacity)
        )
    }

    private func go(to target: Int) {
        forward = target > step
        withAnimation(OC.spring) { step = min(max(target, 0), stepCount - 1) }
    }

    // MARK: Pages

    private var welcome: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 20)
            BrandMark(size: 84, glowing: true)
                .ocAppear(0)
            VStack(spacing: 6) {
                Text("Welcome to OpticCue")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                Text("Your on-screen study copilot. It reads the question you frame, works out the answer, and can click or type it for you.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
            }
            .ocAppear(1)

            HStack(spacing: 12) {
                featureCard(icon: "eye.fill", tint: OC.cyan, title: "Reads", detail: "On-device OCR of your frame")
                featureCard(icon: "brain.head.profile", tint: OC.violet, title: "Solves", detail: "Free AI, on-device or cloud")
                featureCard(icon: "cursorarrow.click.2", tint: OC.mint, title: "Acts", detail: "Clicks, types and advances")
            }
            .padding(.horizontal, 40)
            .ocAppear(2)
            Spacer()
        }
    }

    private func featureCard(icon: String, tint: Color, title: String, detail: String) -> some View {
        VStack(spacing: 8) {
            IconTile(systemName: icon, tint: tint, size: 36)
            Text(title).font(.system(size: 13, weight: .semibold, design: .rounded))
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .ocCard(tint: tint, padding: 14)
    }

    private var permissions: some View {
        pageScaffold(
            icon: "lock.shield.fill",
            tint: OC.amber,
            title: "Two macOS permissions",
            subtitle: "OpticCue only looks inside the frame you draw, and only acts when you start it. Nothing leaves your Mac except the question sent to the AI you choose."
        ) {
            VStack(spacing: 10) {
                permissionRow(
                    icon: "rectangle.dashed.badge.record",
                    title: "Screen Recording",
                    detail: "Read the question inside your QuestionFrame.",
                    granted: appState.hasScreenRecordingPermission
                ) { coordinator.openScreenRecordingSettings() }
                permissionRow(
                    icon: "hand.point.up.left.fill",
                    title: "Accessibility",
                    detail: "Click answers and type into text boxes (auto modes).",
                    granted: appState.hasAccessibilityPermission
                ) { coordinator.openAccessibilitySettings() }
                Text("After granting Screen Recording, macOS may ask you to reopen OpticCue.")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                if !appState.hasScreenRecordingPermission || !appState.hasAccessibilityPermission {
                    HStack(spacing: 8) {
                        Button("Already on but still asked? Fix") { coordinator.repairPermissions() }
                            .controlSize(.small)
                        if !appState.hasScreenRecordingPermission {
                            Button("Reopen OpticCue") { coordinator.relaunchApp() }
                                .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    private func permissionRow(icon: String, title: String, detail: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            IconTile(systemName: granted ? "checkmark" : icon, tint: granted ? OC.mint : OC.amber, size: 34)
                .contentTransition(.symbolEffect(.replace))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13.5, weight: .semibold))
                Text(granted ? "Granted — thank you" : detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !granted {
                Button("Open Settings", action: action)
                    .buttonStyle(OCPrimaryButtonStyle(tint: OC.amber, height: 28))
                    .frame(width: 120)
            }
        }
        .ocCard(tint: granted ? OC.mint : nil, padding: 12)
        .animation(OC.spring, value: granted)
    }

    private var freeAI: some View {
        pageScaffold(
            icon: "sparkles",
            tint: OC.mint,
            title: "Power it with free AI",
            subtitle: "Paste a free Gemini key and OpticCue finds every model on it and orders them automatically. You can add Groq, OpenRouter or Mistral later for more free answers."
        ) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        IconTile(systemName: "sparkles", tint: OC.indigo, size: 26)
                        Text("Google Gemini").font(.system(size: 13, weight: .semibold))
                        Chip(text: "FREE · RECOMMENDED", tint: OC.mint)
                        Spacer()
                        Link("Get a free key ↗", destination: URL(string: "https://aistudio.google.com/apikey")!)
                            .font(.system(size: 12, weight: .medium))
                    }
                    HStack(spacing: 8) {
                        SecureField("Paste your Gemini API key", text: $geminiKey)
                            .textFieldStyle(.roundedBorder)
                            .disabled(isConnecting || connectSucceeded)
                            .onSubmit(connectGemini)
                        Button {
                            connectGemini()
                        } label: {
                            if isConnecting {
                                ProgressView().controlSize(.small).tint(.white)
                            } else {
                                Label(connectSucceeded ? "Connected" : "Connect", systemImage: connectSucceeded ? "checkmark" : "link")
                            }
                        }
                        .buttonStyle(OCPrimaryButtonStyle(tint: connectSucceeded ? OC.mint : OC.indigo, height: 28))
                        .frame(width: 118)
                        .disabled(isConnecting || connectSucceeded || geminiKey.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if let connectMessage {
                        Label(connectMessage, systemImage: connectSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(connectSucceeded ? OC.mint : OC.rose)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .ocCard(tint: connectSucceeded ? OC.mint : nil, padding: 12)

                HStack(spacing: 10) {
                    optionCard(icon: "cpu.fill", tint: OC.cyan, title: "On-device AI", detail: "Free Gemma, works offline") {
                        appState.settingsPane = .localAI
                        openSettingsWindow()
                    }
                    optionCard(icon: "point.3.connected.trianglepath.dotted", tint: OC.violet, title: "Other providers", detail: "Groq, OpenRouter, Mistral…") {
                        appState.settingsPane = .connections
                        openSettingsWindow()
                    }
                }
            }
            .animation(OC.spring, value: connectMessage)
        }
    }

    private func optionCard(icon: String, tint: Color, title: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                IconTile(systemName: icon, tint: tint, size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 12.5, weight: .semibold))
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "arrow.up.forward.app").foregroundStyle(.tertiary)
            }
            .ocCard(padding: 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var frames: some View {
        pageScaffold(
            icon: "rectangle.dashed",
            tint: OC.cyan,
            title: "Draw your frames",
            subtitle: "The QuestionFrame goes around the question and its choices. For auto modes, the NavFrame goes over the question numbers or the Next ‘>’ button."
        ) {
            HStack(alignment: .top, spacing: 12) {
                frameDiagram(
                    title: "QuestionFrame",
                    tint: OC.mint,
                    caption: "Include “Question X of Y” at the top for the most reliable page tracking."
                ) {
                    VStack(alignment: .leading, spacing: 5) {
                        Capsule().fill(Color.primary.opacity(0.25)).frame(width: 90, height: 6)
                        Capsule().fill(Color.primary.opacity(0.15)).frame(width: 150, height: 6)
                        ForEach(0..<4, id: \.self) { index in
                            HStack(spacing: 6) {
                                Circle()
                                    .strokeBorder(index == 1 ? OC.mint : Color.primary.opacity(0.3), lineWidth: 1.5)
                                    .background(Circle().fill(index == 1 ? OC.mint.opacity(0.5) : .clear))
                                    .frame(width: 9, height: 9)
                                Capsule().fill(Color.primary.opacity(0.12)).frame(width: CGFloat(70 + index * 14), height: 5)
                            }
                        }
                    }
                }
                frameDiagram(
                    title: "NavFrame",
                    tint: OC.cyan,
                    caption: "Span the numbered bar, or fit tightly over ‘>’. Submit/Finish is never clicked."
                ) {
                    VStack(spacing: 10) {
                        HStack(spacing: 3) {
                            ForEach(1...6, id: \.self) { n in
                                Text("\(n)")
                                    .font(.system(size: 8, weight: .bold))
                                    .frame(width: 15, height: 15)
                                    .background(Circle().fill(n == 2 ? OC.cyan : OC.cyan.opacity(0.2)))
                                    .foregroundStyle(n == 2 ? .white : .primary)
                            }
                        }
                        Text("or")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                        Text("Next  ›")
                            .font(.system(size: 11, weight: .semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(OC.cyan.opacity(0.2)))
                    }
                }
            }
        }
    }

    private func frameDiagram<Content: View>(title: String, tint: Color, caption: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 12.5, weight: .semibold))
            content()
                .padding(12)
                .frame(maxWidth: .infinity, minHeight: 110)
                .overlay(MarchingAntsBorder(tint: tint))
            Text(caption)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .ocCard(padding: 12)
    }

    private func pageScaffold<Content: View>(icon: String, tint: Color, title: String, subtitle: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                IconTile(systemName: icon, tint: tint, size: 46)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 22, weight: .bold, design: .rounded))
                    Text(subtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .ocAppear(0)
            content()
                .ocAppear(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 36)
        .padding(.top, 44)
    }

    // MARK: Navigation

    private var bottomBar: some View {
        HStack(spacing: 12) {
            if step == 0 {
                Button("Skip Tour") { onFinish() }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            } else {
                Button {
                    go(to: step - 1)
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 6) {
                ForEach(0..<stepCount, id: \.self) { index in
                    Capsule()
                        .fill(index == step ? AnyShapeStyle(OC.brandGradient) : AnyShapeStyle(Color.primary.opacity(index < step ? 0.35 : 0.14)))
                        .frame(width: index == step ? 22 : 7, height: 7)
                        .onTapGesture { go(to: index) }
                }
            }
            .animation(OC.spring, value: step)

            Spacer()

            if step < stepCount - 1 {
                Button {
                    go(to: step + 1)
                } label: {
                    Label(step == 0 ? "Get Started" : "Continue", systemImage: "chevron.right")
                        .labelStyle(TrailingIconLabelStyle())
                }
                .buttonStyle(OCPrimaryButtonStyle(tint: OC.indigo, height: 32))
                .frame(width: 150)
                .keyboardShortcut(.defaultAction)
            } else {
                Button {
                    onOpenFrames()
                } label: {
                    Label("Draw My Frames", systemImage: "rectangle.dashed")
                }
                .buttonStyle(OCPrimaryButtonStyle(tint: OC.mint, height: 32))
                .frame(width: 170)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 16)
        .background(.bar)
    }

    // MARK: Actions

    private func connectGemini() {
        let key = geminiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !isConnecting else { return }
        isConnecting = true
        connectMessage = nil
        Task { @MainActor in
            do {
                let connection = try await appState.connectProvider(
                    provider: .gemini,
                    name: "Gemini",
                    baseURL: AppState.Provider.gemini.defaultBaseURL,
                    apiKey: key
                )
                coordinator.syncQuotaEngine()
                connectSucceeded = true
                connectMessage = "Connected — \(connection.models.count) models found and ranked."
            } catch {
                connectSucceeded = false
                connectMessage = error.localizedDescription
            }
            isConnecting = false
        }
    }

    private func openSettingsWindow() {
        NSApp.activate()
        openSettings()
    }
}

private struct TrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.title
            configuration.icon
        }
    }
}

/// Animated dashed border, like the real on-screen frames.
struct MarchingAntsBorder: View {
    var tint: Color
    var cornerRadius: CGFloat = 8
    @State private var phase: CGFloat = 0

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .strokeBorder(tint, style: StrokeStyle(lineWidth: 1.6, dash: [6, 4], dashPhase: phase))
            .onAppear {
                withAnimation(.linear(duration: 1.2).repeatForever(autoreverses: false)) {
                    phase = -20
                }
            }
    }
}
