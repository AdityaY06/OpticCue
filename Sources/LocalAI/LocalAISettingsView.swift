import SwiftUI

/// Settings tab: hardware-aware local model picker with one-click install, and the local/API combination mode.
struct LocalAISettingsView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var runtime: OllamaRuntime
    @State private var system = SystemProfile.current()

    private var recommendation: (option: LocalModelOption, reason: String)? {
        LocalModelCatalog.recommendation(for: system)
    }

    var body: some View {
        Form {
            Section("This Mac") {
                Label(system.summary, systemImage: system.isAppleSilicon ? "cpu.fill" : "cpu")
                    .font(.callout)
                runtimeRow
            }

            Section("Recommended for You") {
                if let recommendation {
                    recommendedCard(recommendation.option, reason: recommendation.reason)
                } else {
                    Text("This Mac doesn't have enough free memory or disk for a local model. The API waterfall keeps working as usual.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let pull = runtime.pull {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("\(pull.tag): \(pull.status)")
                                .font(.caption)
                            Spacer()
                            Button("Cancel") { runtime.cancelPull() }
                                .controlSize(.small)
                        }
                        if let fraction = pull.fraction {
                            ProgressView(value: fraction)
                        } else {
                            ProgressView().progressViewStyle(.linear)
                        }
                    }
                }
                if case .installing(let message) = runtime.state {
                    Label(message, systemImage: "arrow.down.circle")
                        .font(.caption)
                }
                if let error = runtime.lastError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("Use Together With the API") {
                Picker("Mode", selection: $appState.hybridMode) {
                    ForEach(AppState.HybridMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .disabled(appState.localModelName.isEmpty)
                Text(appState.localModelName.isEmpty
                     ? "Install a local model to combine it with your API providers."
                     : appState.hybridMode.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !appState.localModelName.isEmpty {
                    HStack {
                        Label("Active: \(appState.localModelName)", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.callout)
                        Spacer()
                        Button("Stop Using") {
                            appState.localModelName = ""
                            appState.hybridMode = .apiOnly
                        }
                        .controlSize(.small)
                    }
                }
            }

            Section("All Local Models") {
                ForEach(LocalModelCatalog.options) { option in
                    modelRow(option)
                }
                let extras = runtime.installedModels.filter { installed in
                    !LocalModelCatalog.options.contains { installed.name == $0.tag }
                }
                ForEach(extras) { installed in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(installed.name).font(.callout)
                            Text(String(format: "Already in Ollama · %.1f GB", installed.sizeGB))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        useButton(installed.name)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task {
            system = SystemProfile.current()
            await runtime.refresh()
        }
    }

    private var runtimeRow: some View {
        HStack {
            switch runtime.state {
            case .checking:
                Label("Checking local runtime…", systemImage: "hourglass")
            case .notInstalled:
                Label("Ollama runtime not installed (added automatically on first download)", systemImage: "shippingbox")
                    .foregroundStyle(.secondary)
            case .stopped:
                Label("Ollama installed, not running", systemImage: "pause.circle")
                Spacer()
                Button("Start") {
                    Task { try? await runtime.startRuntime() }
                }
                .controlSize(.small)
            case .running(let version):
                Label("Ollama \(version) running on this Mac", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .installing(let message):
                Label(message, systemImage: "arrow.down.circle")
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
        .font(.callout)
    }

    private func recommendedCard(_ option: LocalModelOption, reason: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(option.displayName)
                    .font(.title3.weight(.semibold))
                if option.vision {
                    Label("Reads screenshots", systemImage: "eye.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                Spacer()
                Text(String(format: "%.1f GB download", option.downloadGB))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(reason)
                .font(.caption)
                .foregroundStyle(.secondary)
            if appState.localModelName == option.tag {
                Label("Installed and in use", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
            } else {
                Button {
                    runtime.oneClickSetup(tag: option.tag, appState: appState)
                } label: {
                    Label(runtime.isInstalled(option.tag) ? "Use \(option.displayName)" : "Download & Install (\(String(format: "%.1f", option.downloadGB)) GB)",
                          systemImage: "arrow.down.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(runtime.pull != nil || isBusyInstalling)
            }
        }
        .padding(.vertical, 4)
    }

    private var isBusyInstalling: Bool {
        if case .installing = runtime.state { return true }
        return false
    }

    private func modelRow(_ option: LocalModelOption) -> some View {
        let fit = LocalModelCatalog.fit(of: option, on: system)
        let isRecommended = recommendation?.option == option
        let installed = runtime.isInstalled(option.tag)
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(option.displayName).font(.callout.weight(.medium))
                    if option.vision {
                        Image(systemName: "eye.fill").font(.caption2).foregroundStyle(.green)
                    }
                    Text(isRecommended ? LocalModelCatalog.Fit.recommended.label : fit.label)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(fitColor(fit, recommended: isRecommended))
                }
                Text(option.blurb)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            if installed {
                useButton(option.tag)
                Button(role: .destructive) {
                    Task {
                        try? await runtime.deleteModel(option.tag)
                        if appState.localModelName == option.tag {
                            appState.localModelName = ""
                            appState.hybridMode = .apiOnly
                        }
                    }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Delete from disk")
            } else {
                Button(String(format: "Get · %.1f GB", option.downloadGB)) {
                    runtime.oneClickSetup(tag: option.tag, appState: appState)
                }
                .controlSize(.small)
                .disabled(runtime.pull != nil || isBusyInstalling || { if case .tooLarge = fit { return true }; return false }())
            }
        }
    }

    @ViewBuilder
    private func useButton(_ tag: String) -> some View {
        if appState.localModelName == tag {
            Text("In use").font(.caption.weight(.semibold)).foregroundStyle(.green)
        } else {
            Button("Use") {
                runtime.oneClickSetup(tag: tag, appState: appState)
            }
            .controlSize(.small)
            .disabled(runtime.pull != nil)
        }
    }

    private func fitColor(_ fit: LocalModelCatalog.Fit, recommended: Bool) -> Color {
        if recommended { return .green }
        switch fit {
        case .recommended, .good: return .secondary
        case .tight: return .orange
        case .tooLarge: return .red
        }
    }
}
