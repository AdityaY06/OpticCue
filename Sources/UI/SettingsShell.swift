import AppKit
import SwiftUI

/// Settings sections, in sidebar order. Persisted so the popover can deep-link ("Connect a provider" → Connections).
enum SettingsPane: String, CaseIterable, Identifiable {
    case overview
    case connections
    case localAI
    case knowledgeBase
    case automation
    case model
    case license

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return "Overview"
        case .connections: return "AI Providers"
        case .localAI: return "On-Device AI"
        case .knowledgeBase: return "Knowledge Base"
        case .automation: return "Automation"
        case .model: return "Model & Accuracy"
        case .license: return "Plan & Shortcuts"
        }
    }

    var subtitle: String {
        switch self {
        case .overview: return "Setup progress and the switches that matter most"
        case .connections: return "Connect free AI keys once — OpticCue ranks every model and builds the failover order"
        case .localAI: return "Run a free Gemma model on this Mac, alone or alongside the cloud"
        case .knowledgeBase: return "Ground answers in your own PDFs, slides and notes"
        case .automation: return "How Auto-MCQ and Auto-Input click, type and move between questions"
        case .model: return "Accuracy presets and the primary model, for fine control"
        case .license: return "Your plan, license key, hotkeys and diagnostics"
        }
    }

    var icon: String {
        switch self {
        case .overview: return "square.grid.2x2.fill"
        case .connections: return "point.3.connected.trianglepath.dotted"
        case .localAI: return "cpu.fill"
        case .knowledgeBase: return "books.vertical.fill"
        case .automation: return "bolt.fill"
        case .model: return "slider.horizontal.3"
        case .license: return "checkmark.seal.fill"
        }
    }

    var tint: Color {
        switch self {
        case .overview: return OC.indigo
        case .connections: return OC.mint
        case .localAI: return OC.cyan
        case .knowledgeBase: return OC.violet
        case .automation: return OC.amber
        case .model: return Color(hex: 0x64748B)
        case .license: return OC.rose
        }
    }

    var group: String {
        switch self {
        case .overview: return ""
        case .connections, .localAI, .knowledgeBase: return "Intelligence"
        case .automation, .model: return "Behaviour"
        case .license: return "Account"
        }
    }
}

struct SettingsSidebar: View {
    @Binding var selection: SettingsPane
    @ObservedObject var licenseManager: LicenseManager
    @Namespace private var namespace

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 9) {
                BrandMark(size: 30)
                VStack(alignment: .leading, spacing: 0) {
                    Text(AppBrand.name)
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                    Text("v\(AppBrand.version)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 14)
            .padding(.bottom, 12)

            ForEach(Array(SettingsPane.allCases.enumerated()), id: \.element.id) { index, pane in
                if index > 0, pane.group != SettingsPane.allCases[index - 1].group, !pane.group.isEmpty {
                    Text(pane.group.uppercased())
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .tracking(0.6)
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 12)
                        .padding(.top, 12)
                        .padding(.bottom, 3)
                }
                SidebarRow(pane: pane, isSelected: selection == pane, namespace: namespace) {
                    withAnimation(OC.spring) { selection = pane }
                }
            }

            Spacer()

            PlanBadgeView(licenseManager: licenseManager)
                .padding(.horizontal, 10)
                .padding(.bottom, 14)
        }
        .padding(.horizontal, 8)
        .frame(width: 208)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.ultraThinMaterial)
    }
}

private struct SidebarRow: View {
    let pane: SettingsPane
    let isSelected: Bool
    let namespace: Namespace.ID
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                IconTile(systemName: pane.icon, tint: pane.tint, size: 22)
                Text(pane.title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(pane.tint.opacity(0.18))
                        .matchedGeometryEffect(id: "sidebarSelection", in: namespace)
                } else if hovering {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

struct PaneHeader: View {
    let pane: SettingsPane

    var body: some View {
        HStack(spacing: 12) {
            IconTile(systemName: pane.icon, tint: pane.tint, size: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(pane.title)
                    .font(.system(size: 19, weight: .bold, design: .rounded))
                Text(pane.subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 6)
    }
}

// MARK: - Overview pane

struct OverviewPane: View {
    @ObservedObject var appState: AppState
    @ObservedObject var coordinator: AppCoordinator
    @ObservedObject var knowledgeBase: KnowledgeBase
    @ObservedObject var runtime: OllamaRuntime

    private struct Step: Identifiable {
        let id: String
        let title: String
        let detail: String
        let icon: String
        let done: Bool
        let optional: Bool
        let actionTitle: String
        let action: () -> Void
    }

    private var hasCloudAI: Bool {
        !appState.connections.isEmpty || appState.hasSavedAPIKey
    }

    private var steps: [Step] {
        [
            Step(id: "screen", title: "Screen Recording", detail: "Lets OpticCue read the question inside your frame.",
                 icon: "rectangle.dashed.badge.record", done: appState.hasScreenRecordingPermission, optional: false,
                 actionTitle: "Grant") { coordinator.openScreenRecordingSettings() },
            Step(id: "ax", title: "Accessibility", detail: "Lets auto modes click answers and type into boxes.",
                 icon: "hand.point.up.left.fill", done: appState.hasAccessibilityPermission, optional: false,
                 actionTitle: "Grant") { coordinator.openAccessibilitySettings() },
            Step(id: "ai", title: "Connect a free AI provider", detail: "Gemini, Groq, OpenRouter or Mistral — free keys, no card.",
                 icon: "sparkles", done: hasCloudAI, optional: false,
                 actionTitle: "Connect") { withAnimation(OC.spring) { appState.settingsPane = .connections } },
            Step(id: "local", title: "Add on-device AI", detail: "A free Gemma model that works offline and saves API quota.",
                 icon: "cpu", done: !appState.localModelName.isEmpty, optional: true,
                 actionTitle: "Set Up") { withAnimation(OC.spring) { appState.settingsPane = .localAI } },
            Step(id: "notes", title: "Add your notes", detail: "PDFs, slides or Markdown make answers match your course.",
                 icon: "books.vertical", done: !knowledgeBase.documents.isEmpty, optional: true,
                 actionTitle: "Add") { withAnimation(OC.spring) { appState.settingsPane = .knowledgeBase } },
        ]
    }

    var body: some View {
        let all = steps
        let doneCount = all.filter(\.done).count
        let required = all.filter { !$0.optional }
        let ready = required.allSatisfy(\.done)

        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 16) {
                    RingGauge(fraction: Double(doneCount) / Double(all.count), tint: ready ? OC.mint : OC.indigo, lineWidth: 7, size: 74) {
                        VStack(spacing: -2) {
                            Text("\(doneCount)/\(all.count)")
                                .font(.system(size: 17, weight: .bold, design: .rounded))
                                .contentTransition(.numericText())
                            Text("set up")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(ready ? "You're ready to go" : "A few steps to get going")
                            .font(.system(size: 17, weight: .bold, design: .rounded))
                        Text(ready
                             ? "Open the menu bar icon, pick a mode, and press Arm. Optional extras below make answers faster and free-er."
                             : "Finish the required steps below — each takes under a minute.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .ocCard(tint: ready ? OC.mint : OC.indigo, padding: 16)
                .ocAppear(0)

                VStack(spacing: 8) {
                    ForEach(Array(all.enumerated()), id: \.element.id) { index, step in
                        stepRow(step)
                            .ocAppear(index + 1)
                    }
                }

                SectionCaption(title: "Quick switches", systemImage: "switch.2")
                    .padding(.top, 4)
                VStack(spacing: 0) {
                    switchRow(
                        title: "Free Mode",
                        detail: "Only use $0 models — free-tier keys, “:free” models and on-device AI.",
                        icon: "leaf.fill", tint: OC.mint,
                        isOn: Binding(
                            get: { appState.freeModelsOnly },
                            set: { value in
                                appState.freeModelsOnly = value
                                if appState.autoArrangeWaterfall && !appState.connections.isEmpty {
                                    appState.arrangeWaterfall()
                                    coordinator.syncQuotaEngine()
                                }
                            }
                        )
                    )
                    Divider().padding(.leading, 44)
                    switchRow(
                        title: "Use my notes",
                        detail: knowledgeBase.documents.isEmpty ? "Add documents in Knowledge Base first." : "\(knowledgeBase.activeDocumentCount) document(s) ground every answer.",
                        icon: "books.vertical.fill", tint: OC.violet,
                        isOn: $knowledgeBase.isEnabled
                    )
                    Divider().padding(.leading, 44)
                    HStack(spacing: 10) {
                        IconTile(systemName: "cpu.fill", tint: OC.cyan, size: 26)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Cloud + on-device").font(.system(size: 12.5, weight: .medium))
                            Text(appState.localModelName.isEmpty ? "Install an on-device model to combine it with the cloud." : appState.hybridMode.detail)
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer()
                        Picker("", selection: $appState.hybridMode) {
                            ForEach(AppState.HybridMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 170)
                        .disabled(appState.localModelName.isEmpty)
                    }
                    .padding(.vertical, 9)
                }
                .padding(.horizontal, 12)
                .ocCard(padding: 0)
                .ocAppear(7)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
        }
    }

    private func stepRow(_ step: Step) -> some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(step.done ? AnyShapeStyle(OC.gradient(OC.mint)) : AnyShapeStyle(Color.primary.opacity(0.07)))
                Image(systemName: step.done ? "checkmark" : step.icon)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(step.done ? .white : .secondary)
                    .contentTransition(.symbolEffect(.replace))
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(step.title)
                        .font(.system(size: 13, weight: .semibold))
                        .strikethrough(step.done, color: .secondary.opacity(0.5))
                        .foregroundStyle(step.done ? .secondary : .primary)
                    if step.optional {
                        Chip(text: "Optional", tint: .secondary)
                    }
                }
                Text(step.detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !step.done {
                Button(step.actionTitle, action: step.action)
                    .buttonStyle(OCPrimaryButtonStyle(tint: step.optional ? OC.indigo : OC.mint, height: 26))
                    .frame(width: 86)
            }
        }
        .ocCard(tint: step.done ? OC.mint : nil, padding: 11)
        .animation(OC.spring, value: step.done)
    }

    private func switchRow(title: String, detail: String, icon: String, tint: Color, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            IconTile(systemName: icon, tint: tint, size: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12.5, weight: .medium))
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            Toggle("", isOn: isOn)
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(tint)
        }
        .padding(.vertical, 9)
    }
}
