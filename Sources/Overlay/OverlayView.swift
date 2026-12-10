import SwiftUI

private enum OverlayStyle {
    static let emeraldGreen = Color(red: 0.08, green: 0.88, blue: 0.48)
    static let navBlue = Color(red: 0.22, green: 0.56, blue: 0.98)
    static let warningAmber = Color(red: 0.98, green: 0.68, blue: 0.12)
    static let errorRed = Color(red: 0.84, green: 0.18, blue: 0.20)
    static let maxAllowedHighlightArea: CGFloat = 0.70
}

struct OverlayView: View {
    @ObservedObject var appState: AppState
    var onStartArmed: () -> Void
    var onMoveChanged: () -> Void = {}
    var onMoveEnded: () -> Void = {}
    var onResizeChanged: () -> Void = {}
    var onResizeEnded: () -> Void = {}

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if appState.mode == .setup {
                    setupLayer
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
                .fill(OverlayStyle.emeraldGreen.opacity(0.08))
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
        .overlay(alignment: .topLeading) {
            Text("QuestionFrame")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.65), in: Capsule())
                .foregroundStyle(OverlayStyle.emeraldGreen)
                .padding(8)
        }
        .overlay(alignment: .topTrailing) {
            Button(action: onStartArmed) {
                Label("Start", systemImage: "play.fill")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(OverlayStyle.emeraldGreen)
            .controlSize(.small)
            .padding(8)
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

        return ZStack(alignment: .bottomTrailing) {
            Color.clear

            if appState.lowConfidenceFlashActive {
                RoundedRectangle(cornerRadius: 8)
                    .fill(OverlayStyle.warningAmber.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(OverlayStyle.warningAmber, lineWidth: 3)
                    )
                    .shadow(color: OverlayStyle.warningAmber.opacity(0.65), radius: 8)
                    .transition(.opacity)
            }

            ForEach(validBoxes) { box in
                HighlightBoxView(rect: box.rect)
            }

            statusPill
                .padding(10)
        }
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var statusPill: some View {
        if appState.isLoading {
            PulsingDotView(statusText: appState.isRetrying ? appState.statusMessage : appState.automationProgressText)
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
            let tint = appState.lowConfidenceFlashActive ? OverlayStyle.warningAmber : OverlayStyle.emeraldGreen
            Text(badge)
                .font(.system(.caption, design: .rounded).weight(.bold))
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.76), in: Capsule())
                .overlay(
                    Capsule()
                        .stroke(tint.opacity(0.65), lineWidth: 1)
                )
                .foregroundStyle(tint)
                .shadow(color: .black.opacity(0.4), radius: 4, x: 0, y: 1)
                .transition(.opacity)
        } else if let progress = appState.automationProgressText, !progress.isEmpty, appState.isAutomationRunning {
            PulsingDotView(statusText: progress)
                .transition(.opacity)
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

struct NavFrameView: View {
    var onMoveChanged: () -> Void = {}
    var onMoveEnded: () -> Void = {}
    var onResizeChanged: () -> Void = {}
    var onResizeEnded: () -> Void = {}

    var body: some View {
        GeometryReader { geometry in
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
            }
            .overlay(alignment: .topLeading) {
                Text(badgeLabel(forWidth: geometry.size.width))
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, geometry.size.width <= 110 ? 5 : 7)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.65), in: Capsule())
                    .foregroundStyle(OverlayStyle.navBlue)
                    .padding(geometry.size.width <= 110 ? 4 : 6)
                    .allowsHitTesting(false)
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

    private func badgeLabel(forWidth width: CGFloat) -> String {
        if width < 72 {
            return "Nav"
        }
        if width <= 150 {
            return "Nav >"
        }
        return "NavFrame (Numbers / Next)"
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
    @State private var opacity: Double = 0

    var body: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(OverlayStyle.emeraldGreen.opacity(0.16))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(OverlayStyle.emeraldGreen, lineWidth: 2)
            )
            .shadow(color: OverlayStyle.emeraldGreen.opacity(0.45), radius: 6, x: 0, y: 0)
            .shadow(color: .black.opacity(0.35), radius: 3, x: 0, y: 1)
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
            .opacity(opacity)
            .onAppear {
                withAnimation(.easeOut(duration: 0.15)) {
                    opacity = 1
                }
            }
    }
}

private struct PulsingDotView: View {
    let statusText: String?
    @State private var isPulsing = false

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(OverlayStyle.emeraldGreen)
                .frame(width: 9, height: 9)
                .scaleEffect(isPulsing ? 1.25 : 0.78)
                .opacity(isPulsing ? 1.0 : 0.42)
                .shadow(color: OverlayStyle.emeraldGreen.opacity(0.7), radius: 4)

            if let statusText, !statusText.isEmpty {
                Text(statusText)
                    .font(.system(.caption2, design: .rounded).weight(.semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.76), in: Capsule())
        .onAppear {
            withAnimation(.easeInOut(duration: 0.65).repeatForever(autoreverses: true)) {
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
