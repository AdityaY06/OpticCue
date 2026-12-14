import AppKit
import SwiftUI

// MARK: - Palette

/// OpticCue's visual language: one brand gradient, one tint per assistance mode, soft layered cards,
/// springy motion. Liquid Glass is used only on the floating primary controls (macOS 26+), per Apple's guidance.
enum OC {
    static let cyan = Color(hex: 0x22D3EE)
    static let indigo = Color(hex: 0x6366F1)
    static let violet = Color(hex: 0xA855F7)
    static let mint = Color(hex: 0x10B981)
    static let amber = Color(hex: 0xF59E0B)
    static let rose = Color(hex: 0xF43F5E)

    static let brandGradient = LinearGradient(
        colors: [cyan, indigo, violet],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static func gradient(_ tint: Color) -> LinearGradient {
        LinearGradient(colors: [tint.opacity(0.95), tint.mix(with: .black, by: 0.18)], startPoint: .top, endPoint: .bottom)
    }

    static func tint(for mode: AppState.AssistanceMode) -> Color {
        switch mode {
        case .highlighter: return cyan
        case .autoMCQ: return mint
        case .autoInput: return violet
        case .autoPilot: return amber
        }
    }

    static func icon(for mode: AppState.AssistanceMode) -> String {
        switch mode {
        case .highlighter: return "highlighter"
        case .autoMCQ: return "checklist.checked"
        case .autoInput: return "character.cursor.ibeam"
        case .autoPilot: return "airplane"
        }
    }

    static func blurb(for mode: AppState.AssistanceMode) -> String {
        switch mode {
        case .highlighter: return "Highlights the answer"
        case .autoMCQ: return "Clicks answers & advances"
        case .autoInput: return "Types answers for you"
        case .autoPilot: return "Detects & does both"
        }
    }

    static func confidenceColor(_ confidence: Double) -> Color {
        if confidence >= 0.85 { return mint }
        if confidence >= LLMRouter.lowConfidenceThreshold { return cyan }
        return amber
    }

    static let spring = Animation.spring(response: 0.38, dampingFraction: 0.82)
    static let snappy = Animation.spring(response: 0.26, dampingFraction: 0.86)
    static let cornerRadius: CGFloat = 12
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }

    /// Linear blend that works on macOS 14 (Color.mix is macOS 15+).
    func mix(with other: Color, by amount: Double) -> Color {
        let a = NSColor(self).usingColorSpace(.sRGB) ?? .gray
        let b = NSColor(other).usingColorSpace(.sRGB) ?? .gray
        let t = CGFloat(min(max(amount, 0), 1))
        return Color(
            .sRGB,
            red: Double(a.redComponent + (b.redComponent - a.redComponent) * t),
            green: Double(a.greenComponent + (b.greenComponent - a.greenComponent) * t),
            blue: Double(a.blueComponent + (b.blueComponent - a.blueComponent) * t),
            opacity: Double(a.alphaComponent)
        )
    }
}

// MARK: - Cards

struct OCCard: ViewModifier {
    var tint: Color? = nil
    var padding: CGFloat = 12
    var cornerRadius: CGFloat = OC.cornerRadius

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                ZStack {
                    shape.fill(Color.primary.opacity(0.045))
                    if let tint {
                        shape.fill(
                            LinearGradient(
                                colors: [tint.opacity(0.16), tint.opacity(0.04)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    }
                }
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: [(tint ?? .primary).opacity(tint == nil ? 0.10 : 0.35), (tint ?? .primary).opacity(0.05)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
            }
    }
}

extension View {
    func ocCard(tint: Color? = nil, padding: CGFloat = 12, cornerRadius: CGFloat = OC.cornerRadius) -> some View {
        modifier(OCCard(tint: tint, padding: padding, cornerRadius: cornerRadius))
    }

    /// Fades and lifts a view in on first appearance, delayed by `index` for a staggered cascade.
    func ocAppear(_ index: Int = 0) -> some View {
        modifier(StaggeredAppear(index: index))
    }

    /// Liquid Glass on macOS 26+, a vibrant material elsewhere.
    @ViewBuilder
    func ocGlass(cornerRadius: CGFloat = OC.cornerRadius, tint: Color? = nil) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(
                tint.map { Glass.regular.tint($0.opacity(0.35)).interactive() } ?? Glass.regular.interactive(),
                in: .rect(cornerRadius: cornerRadius)
            )
        } else {
            self.background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }
}

private struct StaggeredAppear: ViewModifier {
    let index: Int
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(y: shown || reduceMotion ? 0 : 8)
            .onAppear {
                withAnimation(OC.spring.delay(reduceMotion ? 0 : Double(index) * 0.035)) {
                    shown = true
                }
            }
    }
}

// MARK: - Buttons

/// Big, colourful call-to-action: gradient fill, soft glow, press squish.
struct OCPrimaryButtonStyle: ButtonStyle {
    var tint: Color = OC.indigo
    var height: CGFloat = 40
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: height)
            .background {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(OC.gradient(tint))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(.white.opacity(0.22), lineWidth: 1)
                    )
                    .shadow(color: tint.opacity(isEnabled ? 0.45 : 0), radius: configuration.isPressed ? 3 : 9, y: configuration.isPressed ? 1 : 4)
            }
            .opacity(isEnabled ? 1 : 0.45)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(OC.snappy, value: configuration.isPressed)
    }
}

/// Quiet tile button with hover highlight; used for secondary actions.
struct OCTileButtonStyle: ButtonStyle {
    var tint: Color = .primary
    var isProminent = false

    func makeBody(configuration: Configuration) -> some View {
        TileBody(configuration: configuration, tint: tint, isProminent: isProminent)
    }

    private struct TileBody: View {
        let configuration: Configuration
        let tint: Color
        let isProminent: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isProminent ? tint : Color.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(tint.opacity(hovering ? 0.16 : (isProminent ? 0.11 : 0.06)))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(tint.opacity(hovering ? 0.30 : 0.10), lineWidth: 1)
                )
                .opacity(isEnabled ? 1 : 0.4)
                .scaleEffect(configuration.isPressed ? 0.96 : 1)
                .animation(OC.snappy, value: configuration.isPressed)
                .animation(.easeOut(duration: 0.15), value: hovering)
                .onHover { hovering = $0 }
                .contentShape(Rectangle())
        }
    }
}

/// Round icon-only button with hover circle.
struct OCIconButtonStyle: ButtonStyle {
    var size: CGFloat = 28

    func makeBody(configuration: Configuration) -> some View {
        IconBody(configuration: configuration, size: size)
    }

    private struct IconBody: View {
        let configuration: Configuration
        let size: CGFloat
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(hovering ? Color.primary : Color.secondary)
                .frame(width: size, height: size)
                .background(Circle().fill(Color.primary.opacity(hovering ? 0.10 : 0)))
                .scaleEffect(configuration.isPressed ? 0.9 : 1)
                .animation(OC.snappy, value: configuration.isPressed)
                .animation(.easeOut(duration: 0.15), value: hovering)
                .onHover { hovering = $0 }
                .contentShape(Circle())
        }
    }
}

// MARK: - Small components

/// Rounded square with a white SF Symbol on a tinted gradient — the System Settings look.
struct IconTile: View {
    let systemName: String
    var tint: Color = OC.indigo
    var size: CGFloat = 26

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .fill(OC.gradient(tint))
                    .shadow(color: tint.opacity(0.35), radius: 2, y: 1)
            )
    }
}

/// The OpticCue mark: viewfinder on the brand gradient, with an optional breathing glow.
struct BrandMark: View {
    var size: CGFloat = 30
    var glowing = false
    @State private var breathe = false

    var body: some View {
        Image(systemName: "viewfinder")
            .font(.system(size: size * 0.52, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                    .fill(OC.brandGradient)
            )
            .shadow(color: OC.indigo.opacity(glowing ? (breathe ? 0.75 : 0.25) : 0.3), radius: glowing ? (breathe ? 12 : 5) : 3)
            .onAppear {
                guard glowing else { return }
                withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) {
                    breathe = true
                }
            }
    }
}

/// Status dot that pulses with a ripple while `isActive`.
struct PulseDot: View {
    var color: Color
    var isActive: Bool
    @State private var ripple = false

    var body: some View {
        ZStack {
            if isActive {
                Circle()
                    .stroke(color.opacity(ripple ? 0 : 0.6), lineWidth: 2)
                    .scaleEffect(ripple ? 2.4 : 1)
            }
            Circle().fill(color)
        }
        .frame(width: 7, height: 7)
        .onAppear { startIfNeeded() }
        .onChange(of: isActive) { _, _ in startIfNeeded() }
    }

    private func startIfNeeded() {
        ripple = false
        guard isActive else { return }
        withAnimation(.easeOut(duration: 1.3).repeatForever(autoreverses: false)) {
            ripple = true
        }
    }
}

/// Small capsule label.
struct Chip: View {
    let text: String
    var systemImage: String? = nil
    var tint: Color = .secondary
    var filled = false

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 9, weight: .bold))
            }
            Text(text)
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .foregroundStyle(filled ? .white : tint)
        .background(
            Capsule().fill(filled ? AnyShapeStyle(OC.gradient(tint)) : AnyShapeStyle(tint.opacity(0.14)))
        )
    }
}

/// Animated circular gauge (0...1) with a centred label.
struct RingGauge<Label: View>: View {
    let fraction: Double
    var tint: Color = OC.mint
    var lineWidth: CGFloat = 5
    var size: CGFloat = 44
    @ViewBuilder var label: () -> Label
    @State private var shown: Double = 0

    var body: some View {
        ZStack {
            Circle()
                .stroke(tint.opacity(0.16), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: shown)
                .stroke(
                    AngularGradient(colors: [tint.opacity(0.6), tint], center: .center),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
            label()
        }
        .frame(width: size, height: size)
        .onAppear {
            withAnimation(.spring(response: 0.9, dampingFraction: 0.85)) { shown = clamped }
        }
        .onChange(of: fraction) { _, _ in
            withAnimation(OC.spring) { shown = clamped }
        }
    }

    private var clamped: Double { min(max(fraction, 0), 1) }
}

/// Thin animated bar (0...1).
struct ProgressPill: View {
    let fraction: Double
    var tint: Color = OC.mint
    var height: CGFloat = 5
    @State private var shown: Double = 0

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.09))
                Capsule()
                    .fill(LinearGradient(colors: [tint.opacity(0.75), tint], startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(height, proxy.size.width * shown))
                    .opacity(shown > 0 ? 1 : 0)
            }
        }
        .frame(height: height)
        .onAppear { withAnimation(.spring(response: 0.8, dampingFraction: 0.85)) { shown = clamped } }
        .onChange(of: fraction) { _, _ in withAnimation(OC.spring) { shown = clamped } }
    }

    private var clamped: Double { min(max(fraction, 0), 1) }
}

/// Section caption used inside cards and panes.
struct SectionCaption: View {
    let title: String
    var systemImage: String? = nil
    var trailing: AnyView? = nil

    var body: some View {
        HStack(spacing: 5) {
            if let systemImage {
                Image(systemName: systemImage)
            }
            Text(title.uppercased())
                .tracking(0.6)
            Spacer()
            trailing
        }
        .font(.system(size: 10, weight: .bold, design: .rounded))
        .foregroundStyle(.secondary)
    }
}
