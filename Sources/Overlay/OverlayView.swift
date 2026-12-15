import SwiftUI

enum OverlayStyle {
    static let emeraldGreen = Color(red: 0.08, green: 0.88, blue: 0.48)
    static let navBlue = Color(red: 0.22, green: 0.56, blue: 0.98)
    static let warningAmber = Color(red: 0.98, green: 0.68, blue: 0.12)
    static let errorRed = Color(red: 0.84, green: 0.18, blue: 0.20)
    static let inputPinPurple = Color(red: 0.66, green: 0.36, blue: 0.98)
    static let maxAllowedHighlightArea: CGFloat = 0.70
}

struct OverlayView: View {
    @ObservedObject var appState: AppState
    var onMoveChanged: () -> Void = {}
    var onMoveEnded: () -> Void = {}
    var onResizeChanged: () -> Void = {}
    var onResizeEnded: () -> Void = {}

    private var isLowConfidence: Bool {
        appState.lowConfidenceFlashActive || appState.lastConfidence < LLMRouter.lowConfidenceThreshold
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if appState.mode == .setup {
                    setupLayer
                    if appState.assistanceMode == .autoInput || appState.assistanceMode == .autoPilot {
                        InputPinOverlay(appState: appState, size: geometry.size)
                    }
                } else {
                    armedLayer(in: geometry.size)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var setupLayer: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(OverlayStyle.emeraldGreen.opacity(0.07))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                        .foregroundStyle(OverlayStyle.emeraldGreen)
                )
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { _ in
                            onMoveChanged()
                        }
                        .onEnded { _ in
                            onMoveEnded()
                        }
                )
        }
        .overlay(alignment: .bottomTrailing) {
            CornerResizeHandle(color: OverlayStyle.emeraldGreen, label: "Resize QuestionFrame")
                .padding(4)
                .contentShape(Rectangle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in
                            onResizeChanged()
                        }
                        .onEnded { _ in
                            onResizeEnded()
                        }
                )
        }
    }

    private func armedLayer(in size: CGSize) -> some View {
        let validBoxes = projectedHighlights(in: size)
        let highlightColor = isLowConfidence ? OverlayStyle.warningAmber : OverlayStyle.emeraldGreen

        return ZStack(alignment: .bottomTrailing) {
            Color.clear

            if isLowConfidence && !validBoxes.isEmpty {
                RoundedRectangle(cornerRadius: 8)
                    .fill(OverlayStyle.warningAmber.opacity(0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(OverlayStyle.warningAmber.opacity(0.85), lineWidth: 2.5)
                    )
                    .shadow(color: OverlayStyle.warningAmber.opacity(0.55), radius: 8)
                    .transition(.opacity)
            }

            ForEach(validBoxes) { box in
                HighlightBoxView(rect: box.rect, tint: highlightColor)
            }

            statusPill
                .padding(10)
                .animation(OC.spring, value: appState.answerBadgeText)
                .animation(OC.spring, value: appState.isLoading)
                .animation(OC.spring, value: appState.errorBadgeText)
        }
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var statusPill: some View {
        if appState.isLoading && !appState.isAutomationRunning {
            PulsingDotView(statusText: appState.isRetrying ? appState.statusMessage : nil)
                .transition(.opacity)
        } else if let errorText = appState.errorBadgeText, !errorText.isEmpty {
            Text(errorText)
                .font(.system(.caption, design: .rounded).weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(OverlayStyle.errorRed.opacity(0.90), in: Capsule())
                .overlay(
                    Capsule()
                        .stroke(Color.white.opacity(0.25), lineWidth: 1)
                )
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.4), radius: 4, x: 0, y: 1)
                .transition(.opacity)
        } else if let badge = appState.answerBadgeText, !badge.isEmpty {
            let tint = isLowConfidence ? OverlayStyle.warningAmber : OverlayStyle.emeraldGreen
            VStack(alignment: .trailing, spacing: 4) {
                if isLowConfidence, let reasoning = appState.lastReasoning, !reasoning.isEmpty {
                    Text(reasoning)
                        .font(.caption2.weight(.medium))
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .frame(maxWidth: 340, alignment: .trailing)
                        .background(Color.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(OverlayStyle.warningAmber.opacity(0.65), lineWidth: 1)
                        )
                        .foregroundStyle(OverlayStyle.warningAmber)
                        .shadow(color: .black.opacity(0.35), radius: 4, y: 1)
                }

                HStack(spacing: 5) {
                    Image(systemName: isLowConfidence ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    Text(badge)
                    Text("\(Int((appState.lastConfidence * 100).rounded()))%")
                        .font(.system(.caption2, design: .rounded).weight(.semibold))
                        .opacity(0.75)
                }
                    .font(.system(.caption, design: .rounded).weight(.bold))
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.82), in: Capsule())
                    .overlay(
                        Capsule()
                            .stroke(tint.opacity(0.65), lineWidth: 1)
                    )
                    .foregroundStyle(tint)
                    .shadow(color: .black.opacity(0.4), radius: 4, x: 0, y: 1)
            }
            .transition(.scale(scale: 0.8, anchor: .topTrailing).combined(with: .opacity))
        }
    }

    private func projectedHighlights(in size: CGSize) -> [ProjectedHighlight] {
        guard size.width > 0, size.height > 0 else { return [] }
        return appState.highlightRects.enumerated().compactMap { index, normalized in
            guard let clamped = Self.validNormalizedRect(normalized) else { return nil }
            let projected = CGRect(
                x: clamped.minX * size.width,
                y: clamped.minY * size.height,
                width: clamped.width * size.width,
                height: clamped.height * size.height
            )
            guard projected.width > 0, projected.height > 0 else { return nil }
            return ProjectedHighlight(index: index, normalizedRect: clamped, rect: projected)
        }
    }

    static func validNormalizedRect(_ normalized: CGRect) -> CGRect? {
        let minX = min(max(normalized.minX, 0), 1)
        let minY = min(max(normalized.minY, 0), 1)
        let maxX = min(max(normalized.maxX, minX), 1)
        let maxY = min(max(normalized.maxY, minY), 1)
        let width = maxX - minX
        let height = maxY - minY
        guard width > 0, height > 0 else { return nil }
        guard (width * height) <= OverlayStyle.maxAllowedHighlightArea else { return nil }
        return CGRect(x: minX, y: minY, width: width, height: height)
    }

    static func denormalize(_ normalized: CGRect, in size: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0,
              let clamped = validNormalizedRect(normalized)
        else {
            return .zero
        }
        return CGRect(
            x: clamped.minX * size.width,
            y: clamped.minY * size.height,
            width: clamped.width * size.width,
            height: clamped.height * size.height
        )
    }
}

/// Draggable purple crosshair marking the exact text box Auto-Input should click and type into.
/// Stored normalized (top-left origin) so it survives QuestionFrame moves/resizes. Double-click clears it.
private struct InputPinOverlay: View {
    @ObservedObject var appState: AppState
    let size: CGSize
    @State private var dragPoint: CGPoint?

    private static let parkedPoint = CGPoint(x: 0.08, y: 0.90)

    var body: some View {
        let placed = appState.inputPinNormalized
        let normalized = dragPoint ?? placed ?? Self.parkedPoint
        let position = CGPoint(x: normalized.x * size.width, y: normalized.y * size.height)

        ZStack {
            InputPinReticle(isPlaced: placed != nil || dragPoint != nil)
            Text(placed == nil && dragPoint == nil ? "Drag onto answer box" : "Input Pin")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.78), in: Capsule())
                .foregroundStyle(OverlayStyle.inputPinPurple)
                .fixedSize()
                .offset(y: -22)
        }
        .frame(width: 34, height: 34)
        .contentShape(Rectangle())
        .position(position)
        .highPriorityGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named(InputPinOverlay.space))
                .onChanged { value in
                    guard size.width > 0, size.height > 0 else { return }
                    dragPoint = CGPoint(
                        x: min(max(value.location.x / size.width, 0), 1),
                        y: min(max(value.location.y / size.height, 0), 1)
                    )
                }
                .onEnded { _ in
                    if let dragPoint {
                        appState.setInputPin(dragPoint)
                    }
                    dragPoint = nil
                }
        )
        .simultaneousGesture(
            TapGesture(count: 2).onEnded {
                appState.setInputPin(nil)
            }
        )
        .help("Drag onto the answer text box. Double-click to clear and use automatic field detection.")
        .frame(width: size.width, height: size.height)
        .coordinateSpace(name: InputPinOverlay.space)
    }

    static let space = "InputPinSpace"
}

private struct InputPinReticle: View {
    let isPlaced: Bool

    var body: some View {
        let tint = OverlayStyle.inputPinPurple
        ZStack {
            Circle()
                .stroke(tint, style: StrokeStyle(lineWidth: 1.8, dash: isPlaced ? [] : [3, 2]))
                .frame(width: 20, height: 20)
                .background(tint.opacity(isPlaced ? 0.30 : 0.14), in: Circle())
            Path { path in
                path.move(to: CGPoint(x: 13, y: 1))
                path.addLine(to: CGPoint(x: 13, y: 25))
                path.move(to: CGPoint(x: 1, y: 13))
                path.addLine(to: CGPoint(x: 25, y: 13))
            }
            .stroke(tint, lineWidth: 1.4)
            .frame(width: 26, height: 26)
        }
        .shadow(color: .black.opacity(0.5), radius: 2, y: 1)
    }
}

/// Exterior header bar positioned ABOVE `QuestionFrame` so it never covers quiz headings (`QUESTION 1 OF 15`).
struct QuestionHeaderChromeView: View {
    var onStartArmed: () -> Void
    var onMoveChanged: () -> Void = {}
    var onMoveEnded: () -> Void = {}
    var onHide: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "viewfinder")
                    .font(.caption2.weight(.semibold))
                Text("QuestionFrame")
                    .font(.caption2.weight(.semibold))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(.ultraThinMaterial, in: Capsule())
            .background(Color.black.opacity(0.65), in: Capsule())
            .overlay(
                Capsule()
                    .stroke(OverlayStyle.emeraldGreen.opacity(0.65), lineWidth: 1)
            )
            .foregroundStyle(OverlayStyle.emeraldGreen)
            .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { _ in onMoveChanged() }
                    .onEnded { _ in onMoveEnded() }
            )

            Spacer(minLength: 4)

            Button(action: onHide) {
                Label("Hide", systemImage: "eye.slash")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Remove the frames from the screen (⌘⇧F brings them back)")
            .shadow(color: .black.opacity(0.25), radius: 3, y: 1)

            Button(action: onStartArmed) {
                Label("Start", systemImage: "play.fill")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(OverlayStyle.emeraldGreen)
            .controlSize(.small)
            .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
        }
        .padding(.horizontal, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Compact floating Run HUD pill with Pause / Resume, Step 1, Stop, Live Latency, Model badge, and Alert banner.
struct RunHUDView: View {
    @ObservedObject var appState: AppState
    var onTogglePause: () -> Void
    var onStepOnce: () -> Void
    var onStopAutomation: () -> Void

    private var progressSegment: String {
        if let total = appState.activeTotalQuestions {
            return "Q\(appState.activeQuestionNumber) / \(total)"
        }
        return "Q\(appState.activeQuestionNumber)"
    }

    private var statusDotColor: Color {
        if appState.isAutomationPaused {
            return OverlayStyle.warningAmber
        }
        return OverlayStyle.emeraldGreen
    }

    var body: some View {
        VStack(alignment: .center, spacing: 4) {
            HStack(spacing: 7) {
                PulseDot(color: statusDotColor, isActive: appState.isAutomationRunning && !appState.isAutomationPaused)

                Image(systemName: OC.icon(for: appState.assistanceMode))
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(OC.tint(for: appState.assistanceMode))

                Text(appState.assistanceMode.displayName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)

                if appState.assistanceMode == .autoPilot || appState.assistanceMode == .autoInput, let task = appState.activeTaskLabel {
                    Text(task)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(OC.tint(for: appState.assistanceMode).opacity(0.25), in: Capsule())
                        .foregroundStyle(OC.tint(for: appState.assistanceMode))
                        .transition(.scale.combined(with: .opacity))
                }

                Text("•")
                    .foregroundStyle(.white.opacity(0.45))

                Text(progressSegment)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(statusDotColor)
                    .contentTransition(.numericText(value: Double(appState.activeQuestionNumber)))
                    .animation(.spring(response: 0.3, dampingFraction: 0.8), value: appState.activeQuestionNumber)

                Text("•")
                    .foregroundStyle(.white.opacity(0.45))

                Text(appState.activeModelDisplayName)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(1)

                if let latencyMs = appState.lastLatencyMs {
                    Text("\(latencyMs)ms")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.12), in: Capsule())
                        .foregroundStyle(.white.opacity(0.85))
                }

                if appState.passPulse {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(OverlayStyle.emeraldGreen)
                        .symbolEffect(.bounce, value: appState.passPulse)
                        .transition(.scale.combined(with: .opacity))
                        .help("100% — moving on")
                }

                if let badge = appState.selfHealBadge {
                    Label(badge, systemImage: "wrench.adjustable")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(OverlayStyle.warningAmber.opacity(0.25), in: Capsule())
                        .foregroundStyle(OverlayStyle.warningAmber)
                        .transition(.scale.combined(with: .opacity))
                }

                if appState.isAutomationPaused {
                    Button(action: onTogglePause) {
                        Label("Resume", systemImage: "play.fill")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(OverlayStyle.emeraldGreen.opacity(0.92), in: Capsule())
                            .foregroundStyle(.black)
                    }
                    .buttonStyle(.plain)

                    Button(action: onStepOnce) {
                        Label("Step 1", systemImage: "forward.frame.fill")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.white.opacity(0.18), in: Capsule())
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                } else {
                    Button(action: onTogglePause) {
                        Label("Pause", systemImage: "pause.fill")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(OverlayStyle.warningAmber.opacity(0.90), in: Capsule())
                            .foregroundStyle(.black)
                    }
                    .buttonStyle(.plain)
                }

                Button(action: onStopAutomation) {
                    Label("Stop / Esc", systemImage: "stop.fill")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(OverlayStyle.errorRed.opacity(0.92), in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.black.opacity(0.84), in: Capsule())
            .overlay(alignment: .bottom) {
                if let total = appState.activeTotalQuestions, total > 0 {
                    GeometryReader { proxy in
                        Capsule()
                            .fill(OC.gradient(OC.tint(for: appState.assistanceMode)))
                            .frame(width: proxy.size.width * min(1, Double(appState.activeQuestionNumber) / Double(total)), height: 2)
                            .animation(.spring(response: 0.5, dampingFraction: 0.85), value: appState.activeQuestionNumber)
                    }
                    .frame(height: 2)
                    .padding(.horizontal, 14)
                }
            }
            .overlay(
                Capsule()
                    .stroke(
                        (appState.isAutomationPaused ? OverlayStyle.warningAmber : OC.tint(for: appState.assistanceMode)).opacity(0.45),
                        lineWidth: 1
                    )
            )
            .shadow(color: OC.tint(for: appState.assistanceMode).opacity(0.25), radius: 10, y: 2)
            .shadow(color: .black.opacity(0.35), radius: 6, y: 2)

            // Live agent step ("Reading 18 checks... 5 failed → Patching styles.css → Re-submitting...").
            if let thought = appState.agentThought, appState.isAutomationRunning || appState.isAutomationPaused {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(OC.tint(for: appState.assistanceMode))
                    Text(thought)
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.white.opacity(0.9))
                        .contentTransition(.opacity)
                }
                .frame(maxWidth: 560)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.8), in: Capsule())
                .animation(.easeOut(duration: 0.2), value: thought)
            }

            if let alertText = activeAlertBanner {
                Text(alertText)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.86), in: Capsule())
                    .overlay(
                        Capsule()
                            .stroke(OverlayStyle.warningAmber.opacity(0.65), lineWidth: 1)
                    )
                    .foregroundStyle(OverlayStyle.warningAmber)
            }
        }
        .fixedSize()
        .animation(.spring(response: 0.28, dampingFraction: 0.85), value: appState.isAutomationPaused)
    }

    private var activeAlertBanner: String? {
        if appState.isAutomationPaused, let reason = appState.pausedReason, !reason.isEmpty {
            return reason
        }
        if let failover = appState.lastFailoverNotice, !failover.isEmpty {
            return failover
        }
        return nil
    }
}

struct NavFrameView: View {
    @ObservedObject var appState: AppState
    var onMoveChanged: () -> Void = {}
    var onMoveEnded: () -> Void = {}
    var onResizeChanged: () -> Void = {}
    var onResizeEnded: () -> Void = {}

    var body: some View {
        GeometryReader { geometry in
            let targets = appState.navPreviewPlan?.previewTargetDots() ?? []

            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(OverlayStyle.navBlue.opacity(0.09))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                            .foregroundStyle(OverlayStyle.navBlue)
                    )
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 1)
                            .onChanged { _ in
                                onMoveChanged()
                            }
                            .onEnded { _ in
                                onMoveEnded()
                            }
                    )

                // Live visual click-target preview dots / crosshair directly inside NavFrame
                ForEach(targets) { target in
                    let x = target.normalizedPoint.x * geometry.size.width
                    let y = target.normalizedPoint.y * geometry.size.height

                    if target.isCrosshair {
                        NavCrosshairReticle()
                            .position(x: x, y: y)
                            .allowsHitTesting(false)
                    } else {
                        NavNumberTargetDot(label: target.label, compact: targets.count > 12)
                            .position(x: x, y: y)
                            .allowsHitTesting(false)
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                CornerResizeHandle(color: OverlayStyle.navBlue, label: "Resize NavFrame")
                    .padding(4)
                    .contentShape(Rectangle())
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in
                                onResizeChanged()
                            }
                            .onEnded { _ in
                                onResizeEnded()
                            }
                    )
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct NavNumberTargetDot: View {
    let label: String
    let compact: Bool

    var body: some View {
        let size: CGFloat = compact ? 13 : 15
        Text(label)
            .font(.system(size: compact ? 8 : 9, weight: .bold, design: .rounded))
            .foregroundStyle(.black)
            .frame(width: size, height: size)
            .background(Color(red: 0.13, green: 0.83, blue: 0.93).opacity(0.92), in: Circle()) // cyan: a detected question target
            .overlay(
                Circle()
                    .stroke(Color.white.opacity(0.9), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
    }
}

private struct NavCrosshairReticle: View {
    var body: some View {
        ZStack {
            Circle()
                .stroke(OverlayStyle.emeraldGreen, lineWidth: 1.5)
                .frame(width: 18, height: 18)
                .background(OverlayStyle.emeraldGreen.opacity(0.22), in: Circle())

            Path { path in
                path.move(to: CGPoint(x: 11, y: 2))
                path.addLine(to: CGPoint(x: 11, y: 20))
                path.move(to: CGPoint(x: 2, y: 11))
                path.addLine(to: CGPoint(x: 20, y: 11))
            }
            .stroke(OverlayStyle.emeraldGreen, lineWidth: 1.3)
            .frame(width: 22, height: 22)
        }
        .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
    }
}

/// Exterior `NavFrame` title pill placed OUTSIDE the top border so it never overlaps pagination circles.
struct NavHeaderPillView: View {
    var onMoveChanged: () -> Void = {}
    var onMoveEnded: () -> Void = {}

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.right.square")
                .font(.caption2.weight(.semibold))
            Text("NavFrame")
                .font(.caption2.weight(.semibold))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.75), in: Capsule())
        .overlay(
            Capsule()
                .stroke(OverlayStyle.navBlue.opacity(0.75), lineWidth: 1)
        )
        .foregroundStyle(OverlayStyle.navBlue)
        .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
        .fixedSize()
        .contentShape(Capsule())
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { _ in onMoveChanged() }
                .onEnded { _ in onMoveEnded() }
        )
    }
}

/// Exterior real-time framing feedback badge placed OUTSIDE the bottom border of `NavFrame`.
struct NavFeedbackBadgeView: View {
    @ObservedObject var appState: AppState

    private var tintColor: Color {
        appState.navPreviewIsReady ? OverlayStyle.emeraldGreen : OverlayStyle.warningAmber
    }

    var body: some View {
        Text(appState.navPreviewBadgeText)
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.82), in: Capsule())
            .overlay(
                Capsule()
                    .stroke(tintColor.opacity(0.7), lineWidth: 1)
            )
            .foregroundStyle(tintColor)
            .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
            .fixedSize()
    }
}

private struct ProjectedHighlight: Identifiable {
    let index: Int
    let normalizedRect: CGRect
    let rect: CGRect

    var id: String {
        let r = normalizedRect
        return "\(index)-\(r.origin.x)-\(r.origin.y)-\(r.size.width)-\(r.size.height)"
    }
}

private struct HighlightBoxView: View {
    let rect: CGRect
    let tint: Color
    @State private var opacity: Double = 0
    @State private var scale: CGFloat = 1.08
    @State private var ripple = false
    @State private var breathe = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            // One-shot ripple that draws the eye to the answer.
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(tint, lineWidth: 2)
                .scaleEffect(ripple ? 1.18 : 1)
                .opacity(ripple ? 0 : 0.8)

            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tint.opacity(breathe ? 0.22 : 0.14))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(tint, lineWidth: 2)
                )
                .shadow(color: tint.opacity(breathe ? 0.7 : 0.4), radius: breathe ? 10 : 6)
                .shadow(color: .black.opacity(0.35), radius: 3, x: 0, y: 1)
        }
        .frame(width: rect.width, height: rect.height)
        .scaleEffect(scale)
        .position(x: rect.midX, y: rect.midY)
        .opacity(opacity)
        .onAppear {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.7)) {
                opacity = 1
                scale = 1
            }
            guard !reduceMotion else { return }
            withAnimation(.easeOut(duration: 0.75)) {
                ripple = true
            }
            withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true).delay(0.4)) {
                breathe = true
            }
        }
    }
}

private struct PulsingDotView: View {
    let statusText: String?
    @State private var isPulsing = false

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(OC.brandGradient)
                .frame(width: 9, height: 9)
                .scaleEffect(isPulsing ? 1.25 : 0.78)
                .opacity(isPulsing ? 1.0 : 0.5)
                .shadow(color: OC.indigo.opacity(0.8), radius: 4)

            Text((statusText?.isEmpty == false ? statusText : nil) ?? "Thinking…")
                .font(.system(.caption2, design: .rounded).weight(.semibold))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background {
            ZStack {
                Capsule().fill(Color.black.opacity(0.8))
                // Sweeping shimmer so it reads as "working" even in peripheral vision.
                GeometryReader { proxy in
                    LinearGradient(colors: [.clear, OC.cyan.opacity(0.35), OC.violet.opacity(0.35), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: proxy.size.width * 0.6)
                        .offset(x: isPulsing ? proxy.size.width : -proxy.size.width * 0.6)
                }
                .clipShape(Capsule())
            }
        }
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.15), lineWidth: 1))
        .onAppear {
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                isPulsing = true
            }
        }
    }
}

struct CornerResizeHandle: View {
    var color: Color = OverlayStyle.emeraldGreen
    var label: String = "Resize overlay frame"

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Color.clear
                .frame(width: 24, height: 24)

            ResizeGripShape()
                .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .frame(width: 14, height: 14)
                .padding(4)
                .background(
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.black.opacity(0.45))
                )
        }
        .accessibilityLabel(label)
    }
}

private struct ResizeGripShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + 2, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + 2))
        path.move(to: CGPoint(x: rect.midX + 1, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY + 1))
        return path
    }
}
