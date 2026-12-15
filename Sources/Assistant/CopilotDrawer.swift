import AppKit
import SwiftUI

/// The floating "Ask OpticCue" Copilot drawer: assistance level, live agent steps, proactive cards,
/// review proposals with 1-click actions, and a chat that knows the current exercise.
struct CopilotDrawerView: View {
    @ObservedObject var copilot: CopilotEngine
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.4)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(copilot.cards) { card in
                            cardView(card)
                        }
                        if let proposal = copilot.proposal {
                            proposalView(proposal)
                        }
                        if !copilot.thoughts.isEmpty {
                            thoughtsView
                        }
                        ForEach(copilot.messages) { message in
                            messageView(message)
                                .id(message.id)
                        }
                        if copilot.isThinking {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("Thinking…").font(.system(size: 11.5)).foregroundStyle(.secondary)
                            }
                        }
                        if copilot.cards.isEmpty && copilot.proposal == nil && copilot.messages.isEmpty && copilot.thoughts.isEmpty {
                            emptyState
                        }
                    }
                    .padding(12)
                }
                .onChange(of: copilot.messages.count) { _, _ in
                    if let last = copilot.messages.last {
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(last.id, anchor: .bottom) }
                    }
                }
            }
            Divider().opacity(0.4)
            inputBar
        }
        .frame(minWidth: 360, idealWidth: 400, minHeight: 420, idealHeight: 560)
        .background(.regularMaterial)
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                IconTile(systemName: "sparkles", tint: OC.violet, size: 24)
                Text("Ask OpticCue")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                Spacer()
                Button {
                    copilot.resetConversation()
                    copilot.clearThoughts()
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Clear the conversation")
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Close (⌘⇧A)")
            }
            Picker("", selection: $copilot.level) {
                ForEach(AssistanceLevel.allCases) { level in
                    Label(level.shortName, systemImage: level.icon).tag(level)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(copilot.level.detail)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button { copilot.requestHint() } label: {
                    Label("Hint \(copilot.hintLevel)/3", systemImage: "lightbulb")
                }
                Button { copilot.review() } label: {
                    Label("Review", systemImage: "checklist")
                }
            }
            .controlSize(.small)
            .disabled(copilot.isThinking)
        }
        .padding(12)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Ask about the exercise on screen")
                .font(.system(size: 12.5, weight: .semibold))
            Text("OpticCue reads the QuestionFrame, your current code, the last failing checks and your notes. Try “Why is justify-content failing?” or “Explain this recursion base case”.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .ocCard(padding: 10)
    }

    // MARK: Cards

    private func cardView(_ card: AssistantCard) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(OC.amber)
                Text(card.title).font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Button { copilot.dismissCard(card) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
            }
            Text(card.diagnosis)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !card.items.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(card.items.enumerated()), id: \.offset) { _, item in
                        Text("• " + item)
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(3)
                            .textSelection(.enabled)
                    }
                }
            }
            HStack(spacing: 6) {
                ForEach(card.actions, id: \.self) { action in
                    Button { copilot.perform(action, on: card) } label: {
                        Label(action.rawValue, systemImage: action.icon)
                    }
                    .controlSize(.small)
                }
            }
            .disabled(copilot.isThinking)
        }
        .ocCard(tint: OC.amber, padding: 10)
    }

    // MARK: Proposal

    private func proposalView(_ proposal: ReviewProposal) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "checklist").foregroundStyle(OC.indigo)
                Text("Proposed: \(proposal.summary)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(2)
                Spacer()
                Text("\(Int((proposal.confidence * 100).rounded()))%")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if !proposal.reasoning.isEmpty {
                Text(proposal.reasoning)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if case .code(let files, let diffs) = proposal.kind {
                ForEach(files, id: \.filename) { file in
                    diffView(file.filename, lines: diffs[file.filename] ?? [])
                }
            }
            if !proposal.citations.isEmpty {
                Text("Notes: " + proposal.citations.joined(separator: " · "))
                    .font(.system(size: 10.5))
                    .foregroundStyle(OC.violet)
            }
            HStack(spacing: 6) {
                switch proposal.kind {
                case .option:
                    Button { copilot.applyProposal() } label: { Label("Select Option", systemImage: "hand.tap") }
                        .buttonStyle(OCPrimaryButtonStyle(tint: OC.indigo, height: 26))
                case .code(let files, _):
                    Button { copilot.applyProposal() } label: { Label("Apply to Editor", systemImage: "square.and.pencil") }
                        .buttonStyle(OCPrimaryButtonStyle(tint: OC.indigo, height: 26))
                    Button { copilot.applyAndResubmit(files) } label: { Label("Re-Submit", systemImage: "paperplane") }
                        .controlSize(.small)
                    Button { copilot.copyPatch(proposal) } label: { Label("Copy Patch", systemImage: "doc.on.doc") }
                        .controlSize(.small)
                    if !copilot.lastFailures.isEmpty, let card = copilot.cards.first {
                        Button { copilot.perform(.applyAndResubmit, on: card) } label: {
                            Label("Fix Failing Checks", systemImage: "wrench.adjustable")
                        }
                        .controlSize(.small)
                    }
                }
                Button("Dismiss") { copilot.dismissProposal() }
                    .controlSize(.small)
            }
        }
        .ocCard(tint: OC.indigo, padding: 10)
    }

    private func diffView(_ filename: String, lines: [LineDiff.Line]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(filename) · \(LineDiff.changeCount(lines)) changed line\(LineDiff.changeCount(lines) == 1 ? "" : "s")")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
            ScrollView([.vertical, .horizontal]) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        diffLine(line)
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 180)
            .background(Color.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 6))
        }
    }

    @ViewBuilder
    private func diffLine(_ line: LineDiff.Line) -> some View {
        switch line {
        case .same(let text):
            Text("  " + text).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary)
        case .added(let text):
            Text("+ " + text).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(OC.mint)
        case .removed(let text):
            Text("- " + text).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(OC.rose)
        }
    }

    // MARK: Agent steps and chat

    private var thoughtsView: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("AGENT STEPS").font(.system(size: 9.5, weight: .bold)).foregroundStyle(.tertiary)
            ForEach(copilot.thoughts.suffix(8)) { thought in
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(.tertiary)
                    Text(thought.text).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
        }
        .ocCard(padding: 8)
    }

    private func messageView(_ message: CopilotMessage) -> some View {
        VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 4) {
            Text(LocalizedStringKey(message.text))
                .font(.system(size: 12))
                .textSelection(.enabled)
                .padding(8)
                .background(
                    message.role == .user ? AnyShapeStyle(OC.indigo.opacity(0.22)) : AnyShapeStyle(Color.primary.opacity(0.06)),
                    in: RoundedRectangle(cornerRadius: 10)
                )
            if !message.citations.isEmpty {
                Text("Notes: " + message.citations.joined(separator: " · "))
                    .font(.system(size: 10))
                    .foregroundStyle(OC.violet)
            }
            if let files = message.suggestedFix {
                HStack(spacing: 6) {
                    Button { copilot.applySuggestedFix(files) } label: {
                        Label("Apply to Editor (\(files.map(\.filename).joined(separator: ", ")))", systemImage: "square.and.pencil")
                    }
                    Button { copilot.applyAndResubmit(files) } label: {
                        Label("Re-Submit", systemImage: "paperplane")
                    }
                    Button {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        pasteboard.setString(CopilotEngine.patchText(files: files, diffs: [:]), forType: .string)
                    } label: {
                        Label("Copy Patch", systemImage: "doc.on.doc")
                    }
                }
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
    }

    private var inputBar: some View {
        HStack(spacing: 6) {
            TextField("Ask about this exercise…", text: $copilot.draft, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...4)
                .font(.system(size: 12.5))
                .onSubmit { copilot.send() }
            Button { copilot.send() } label: {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 20))
            }
            .buttonStyle(.borderless)
            .disabled(copilot.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || copilot.isThinking)
            .keyboardShortcut(.return, modifiers: [.command])
        }
        .padding(10)
    }
}

/// Floating panel hosting the drawer. It can become key (so you can type) but does not activate OpticCue's
/// other windows; it sits on the right edge of the screen the QuestionFrame is on.
final class CopilotPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(copilot: CopilotEngine, onClose: @escaping () -> Void) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 560),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        title = "Ask OpticCue"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isMovableByWindowBackground = true
        contentView = NSHostingView(rootView: CopilotDrawerView(copilot: copilot, onClose: onClose))
        setFrameAutosaveName("OpticCueCopilotDrawer")
        if frame.origin == .zero, let screen = NSScreen.main {
            let visible = screen.visibleFrame
            setFrameOrigin(NSPoint(x: visible.maxX - frame.width - 16, y: visible.maxY - frame.height - 16))
        }
    }
}
