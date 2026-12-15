import SwiftUI

/// Settings sections for connecting provider accounts and auto-arranging every discovered model into a waterfall.
struct ConnectionsHubSections: View {
    @ObservedObject var appState: AppState
    let isPro: Bool
    let onPoolChanged: () -> Void
    let onUpgrade: () -> Void

    @State private var showingConnectSheet = false
    @State private var sheetChoiceID: String?
    @State private var refreshingID: UUID?

    var body: some View {
        Section {
            if appState.connections.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Pick a provider to start — all four have free keys, no credit card. OpticCue discovers every model on the key, rates it, and builds the failover order for you.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                        quickConnectCard(id: "gemini", title: "Google Gemini", detail: "Best all-rounder · reads screenshots", icon: "sparkles", tint: OC.indigo)
                        quickConnectCard(id: "groq", title: "Groq", detail: "Fastest answers · ~1,000/day", icon: "bolt.fill", tint: OC.amber)
                        quickConnectCard(id: "openrouter", title: "OpenRouter", detail: "Dozens of “:free” models", icon: "point.3.connected.trianglepath.dotted", tint: OC.violet)
                        quickConnectCard(id: "mistral", title: "Mistral", detail: "Free Experiment tier", icon: "wind", tint: OC.rose)
                    }
                }
                .padding(.vertical, 4)
            } else {
                ForEach(appState.connections) { connection in
                    connectionRow(connection)
                }
            }
            Button {
                sheetChoiceID = nil
                showingConnectSheet = true
            } label: {
                Label(appState.connections.isEmpty ? "Other Provider…" : "Connect Another Provider…", systemImage: "plus.circle.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        } header: {
            Text("Connected Providers")
        }
        .sheet(isPresented: $showingConnectSheet) {
            ConnectProviderSheet(appState: appState, initialChoiceID: sheetChoiceID) {
                onPoolChanged()
            }
        }

        Section {
            if !isPro {
                HStack {
                    Label("Free tier uses the first Gemini slot only. Pro routes across the whole waterfall.", systemImage: "lock.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Upgrade", action: onUpgrade)
                        .controlSize(.small)
                }
            }

            Toggle(isOn: $appState.freeModelsOnly) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Free Mode — use only $0 models")
                    Text("Free-tier keys (Gemini, Groq, Mistral Experiment), OpenRouter “:free” models and on-device Gemma. Your OpticCue plan is the only cost.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Picker("Priority", selection: $appState.waterfallStrategy) {
                ForEach(ModelRanker.Strategy.allCases) { strategy in
                    Text(strategy.displayName).tag(strategy)
                }
            }
            Text(appState.waterfallStrategy.detail)
                .font(.caption)
                .foregroundStyle(.secondary)

            Stepper("Best models per provider: \(appState.modelsPerConnection)", value: $appState.modelsPerConnection, in: 1...6)
            Toggle("Only models that can see screenshots", isOn: $appState.requireVisionModels)
            Toggle("Re-arrange automatically when providers change", isOn: $appState.autoArrangeWaterfall)

            let preview = appState.rankedWaterfallPreview()
            if let active = appState.activeModelSummary(isPro: isPro) {
                Label(active.text, systemImage: active.isHealthy ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(active.isHealthy ? Color.green : Color.orange)
            }
            if !appState.connections.isEmpty {
                Button {
                    Task {
                        for connection in appState.connections where connection.isEnabled {
                            await appState.verifyModels(connectionID: connection.id, force: true)
                        }
                        rearrangeIfAuto()
                    }
                } label: {
                    if appState.verifyingConnectionIDs.isEmpty {
                        Label("Test Models Now", systemImage: "stethoscope")
                    } else {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("Testing which models answer…")
                        }
                    }
                }
                .controlSize(.small)
                .disabled(!appState.verifyingConnectionIDs.isEmpty)
                .help("Sends a tiny request to each top model so only working ones are used")
            }
            if preview.isEmpty {
                Text(appState.connections.isEmpty
                     ? "Connect a provider to see the ranked waterfall."
                     : appState.freeModelsOnly
                        ? "None of these connections has free models — add a free provider below, or turn off Free Mode."
                        : "No chat models match these filters.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(preview.enumerated()), id: \.element.id) { index, item in
                    rankedRow(index: index, item: item)
                }
            }

            Button {
                appState.arrangeWaterfall()
                onPoolChanged()
            } label: {
                Label("Apply This Order to the Waterfall", systemImage: "arrow.down.to.line")
            }
            .disabled(preview.isEmpty)
        } header: {
            Text("Auto-Arranged Waterfall")
        }
        .onChange(of: appState.waterfallStrategy) { _, _ in rearrangeIfAuto() }
        .onChange(of: appState.modelsPerConnection) { _, _ in rearrangeIfAuto() }
        .onChange(of: appState.requireVisionModels) { _, _ in rearrangeIfAuto() }
        .onChange(of: appState.freeModelsOnly) { _, _ in rearrangeIfAuto() }

        if missingFreeProviders.count > 0 {
            Section {
                Text("Each takes about a minute and needs no credit card. More free providers means more free answers per day before anything runs out.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(missingFreeProviders, id: \.name) { provider in
                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(provider.name).font(.subheadline.weight(.medium))
                            Text(provider.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Link("Get Free Key", destination: provider.url)
                            .font(.caption)
                    }
                }
            } header: {
                Text("Add Free Providers")
            }
        }
    }

    private struct FreeProvider {
        let name: String
        let detail: String
        let url: URL
        let isConnected: (AppState) -> Bool
    }

    private static let freeProviders: [FreeProvider] = [
        FreeProvider(
            name: "Google Gemini",
            detail: "Free tier with vision · prompts may be used to improve Google products",
            url: URL(string: "https://aistudio.google.com/apikey")!,
            isConnected: { state in state.connections.contains { $0.provider == .gemini } }
        ),
        FreeProvider(
            name: "Groq",
            detail: "Very fast gpt-oss and Qwen models · about 1,000 requests a day",
            url: URL(string: "https://console.groq.com/keys")!,
            isConnected: { state in state.connections.contains { $0.provider == .groq } }
        ),
        FreeProvider(
            name: "OpenRouter",
            detail: "Dozens of “:free” models · 50 requests a day (1,000 after a one-time $10 top-up)",
            url: URL(string: "https://openrouter.ai/keys")!,
            isConnected: { state in state.connections.contains { $0.provider == .openRouter } }
        ),
        FreeProvider(
            name: "Mistral",
            detail: "Free Experiment tier · requires allowing Mistral to train on prompts",
            url: URL(string: "https://console.mistral.ai/api-keys")!,
            isConnected: { state in state.connections.contains { $0.baseURL.contains("api.mistral.ai") } }
        ),
    ]

    private var missingFreeProviders: [FreeProvider] {
        Self.freeProviders.filter { !$0.isConnected(appState) }
    }

    private func quickConnectCard(id: String, title: String, detail: String, icon: String, tint: Color) -> some View {
        Button {
            sheetChoiceID = id
            showingConnectSheet = true
        } label: {
            HStack(spacing: 10) {
                IconTile(systemName: icon, tint: tint, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(title).font(.system(size: 12.5, weight: .semibold))
                        Chip(text: "FREE", tint: OC.mint)
                    }
                    Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "plus.circle.fill")
                    .foregroundStyle(tint)
            }
            .ocCard(tint: tint, padding: 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func rearrangeIfAuto() {
        guard appState.autoArrangeWaterfall, !appState.connections.isEmpty else { return }
        appState.arrangeWaterfall()
        onPoolChanged()
    }

    private func connectionRow(_ connection: ProviderConnection) -> some View {
        let chatCount = connection.models.filter {
            ModelRanker.capability(for: $0, provider: connection.provider, isLocal: connection.isLocal, baseURL: connection.baseURL).isChatModel
        }.count
        return HStack(spacing: 8) {
            Circle()
                .fill(connection.lastError == nil ? (connection.isEnabled ? Color.green : Color.gray) : Color.orange)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(connection.name)
                    .font(.subheadline.weight(.medium))
                Text(connection.lastError ?? "\(connection.provider.shortName) · \(chatCount) chat models of \(connection.models.count)")
                    .font(.caption)
                    .foregroundStyle(connection.lastError == nil ? Color.secondary : Color.orange)
                    .lineLimit(1)
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { connection.isEnabled },
                set: { enabled in
                    appState.setConnectionEnabled(id: connection.id, enabled: enabled)
                    onPoolChanged()
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            Button {
                refreshingID = connection.id
                Task {
                    await appState.refreshConnection(id: connection.id)
                    refreshingID = nil
                    onPoolChanged()
                }
            } label: {
                if refreshingID == connection.id {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .buttonStyle(.borderless)
            .help("Re-discover models")
            Button(role: .destructive) {
                appState.removeConnection(id: connection.id)
                onPoolChanged()
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Disconnect and delete the stored key")
        }
    }

    private func rankedRow(index: Int, item: ModelRanker.RankedModel) -> some View {
        HStack(spacing: 8) {
            Text("#\(index + 1)")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 26, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(AppState.friendlyModelDisplayName(item.model.id))
                    .font(.callout)
                    .lineLimit(1)
                Text("\(item.connectionName) · \(item.model.id)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            HStack(spacing: 6) {
                if let health = appState.healthRecord(connectionID: item.connectionID, model: item.model.id) {
                    Text(health.status.isUsable ? (health.latencyMs.map { "\($0)ms" } ?? health.status.label) : health.status.label)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background((health.status.isUsable ? Color.green : Color.orange).opacity(0.15), in: Capsule())
                        .foregroundStyle(health.status.isUsable ? Color.green : Color.orange)
                        .help(health.detail.isEmpty ? health.status.label : health.detail)
                }
                Text(String(repeating: "★", count: item.capability.qualityStars))
                    .foregroundStyle(.yellow)
                    .help(String(format: "Accuracy %.1f / 10 (%@)", item.capability.quality, item.capability.source))
                Text(String(repeating: "ϟ", count: item.capability.speedBolts))
                    .foregroundStyle(.blue)
                    .help(String(format: "Speed %.1f / 10", item.capability.speed))
                Image(systemName: item.capability.vision ? "eye.fill" : "eye.slash")
                    .foregroundStyle(item.capability.vision ? .green : .secondary)
                    .help(item.capability.vision ? "Reads screenshots" : "Text only (uses OCR text)")
                if item.capability.isFreeOrLocal {
                    Text("FREE")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.green)
                }
            }
            .font(.caption2)
        }
    }
}

/// Provider picker + key entry; validates the key by listing models before saving anything.
private struct ConnectProviderSheet: View {
    @ObservedObject var appState: AppState
    var initialChoiceID: String? = nil
    let onConnected: () -> Void
    @Environment(\.dismiss) private var dismiss

    private struct Choice: Identifiable, Hashable {
        let id: String
        let title: String
        let provider: AppState.Provider
        let baseURL: String
        let keyURL: String?
        let needsKey: Bool
        let icon: String
    }

    private static let choices: [Choice] = [
        Choice(id: "gemini", title: "Google Gemini", provider: .gemini, baseURL: AppState.Provider.gemini.defaultBaseURL, keyURL: "https://aistudio.google.com/apikey", needsKey: true, icon: "sparkles"),
        Choice(id: "groq", title: "Groq", provider: .groq, baseURL: AppState.Provider.groq.defaultBaseURL, keyURL: "https://console.groq.com/keys", needsKey: true, icon: "bolt.fill"),
        Choice(id: "openrouter", title: "OpenRouter", provider: .openRouter, baseURL: AppState.Provider.openRouter.defaultBaseURL, keyURL: "https://openrouter.ai/keys", needsKey: true, icon: "point.3.connected.trianglepath.dotted"),
        Choice(id: "mistral", title: "Mistral (free tier)", provider: .openAICompatible, baseURL: "https://api.mistral.ai/v1", keyURL: "https://console.mistral.ai/api-keys", needsKey: true, icon: "wind"),
        Choice(id: "openai", title: "OpenAI", provider: .openAICompatible, baseURL: "https://api.openai.com/v1", keyURL: "https://platform.openai.com/api-keys", needsKey: true, icon: "circle.hexagongrid"),
        Choice(id: "anthropic", title: "Anthropic Claude", provider: .anthropic, baseURL: AppState.Provider.anthropic.defaultBaseURL, keyURL: "https://console.anthropic.com/settings/keys", needsKey: true, icon: "a.circle"),
        Choice(id: "custom", title: "Other OpenAI-compatible", provider: .openAICompatible, baseURL: "https://", keyURL: nil, needsKey: false, icon: "server.rack"),
    ]

    @State private var selection: Choice = ConnectProviderSheet.choices[0]
    @State private var name = ""
    @State private var baseURL = AppState.Provider.gemini.defaultBaseURL
    @State private var apiKey = ""
    @State private var isConnecting = false
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect a Provider")
                .font(.title3.weight(.semibold))

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], spacing: 8) {
                ForEach(Self.choices) { choice in
                    Button {
                        selection = choice
                        baseURL = choice.baseURL
                        errorText = nil
                    } label: {
                        Label(choice.title, systemImage: choice.icon)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(selection == choice ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.08))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(selection == choice ? Color.accentColor : Color.clear, lineWidth: 1.5)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            Form {
                TextField("Name", text: $name, prompt: Text(selection.title))
                SecureField("API key", text: $apiKey, prompt: Text(selection.needsKey ? "Paste your key" : "Optional"))
                TextField("Endpoint", text: $baseURL)
                    .font(.callout.monospaced())
                if let keyURL = selection.keyURL, let url = URL(string: keyURL) {
                    Link("Get a \(selection.title) key ↗", destination: url)
                        .font(.caption)
                }
            }
            .formStyle(.columns)

            Text("The key is checked by listing your models, then stored only in this Mac's Keychain. Requests go directly from your Mac to the provider.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let errorText {
                Label(errorText, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    connect()
                } label: {
                    if isConnecting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Connect & Discover Models")
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isConnecting || (selection.needsKey && apiKey.trimmingCharacters(in: .whitespaces).isEmpty))
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            if let initialChoiceID, let choice = Self.choices.first(where: { $0.id == initialChoiceID }) {
                selection = choice
                baseURL = choice.baseURL
            }
        }
    }

    private func connect() {
        isConnecting = true
        errorText = nil
        let choice = selection
        Task {
            do {
                try await appState.connectProvider(
                    provider: choice.provider,
                    name: name.isEmpty ? choice.title : name,
                    baseURL: baseURL,
                    apiKey: apiKey
                )
                onConnected()
                dismiss()
            } catch {
                errorText = error.localizedDescription
            }
            isConnecting = false
        }
    }
}
