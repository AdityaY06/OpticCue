import AppKit
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Assistance levels

/// How much OpticCue does on its own in a coding sandbox, web editor or exercise.
enum AssistanceLevel: String, CaseIterable, Identifiable, Sendable {
    /// Reads the screen and explains; never touches the mouse or keyboard.
    case hintTutor
    /// Solves and shows the answer / code diff for review; acts only when you press Apply.
    case copilotReview
    /// Runs Observe → Solve → Submit → Verify 100% → Self-Heal → Advance on its own.
    case autoPilotAgent

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .hintTutor: return "Hint & Tutor"
        case .copilotReview: return "Copilot Review"
        case .autoPilotAgent: return "AutoPilot Agent"
        }
    }

    var shortName: String {
        switch self {
        case .hintTutor: return "Tutor"
        case .copilotReview: return "Review"
        case .autoPilotAgent: return "Agent"
        }
    }

    var icon: String {
        switch self {
        case .hintTutor: return "lightbulb"
        case .copilotReview: return "checklist"
        case .autoPilotAgent: return "bolt.horizontal.circle"
        }
    }

    var detail: String {
        switch self {
        case .hintTutor: return "Progressive hints and explanations from the screen and your notes. Never clicks or types."
        case .copilotReview: return "Proposes the answer or a code diff with reasoning; you press Apply."
        case .autoPilotAgent: return "Solves, submits, verifies 100%, self-heals and moves on, narrating each step."
        }
    }

    /// Whether this level may drive the mouse and keyboard without a button press.
    var drivesInputAutomatically: Bool { self == .autoPilotAgent }
}

// MARK: - Routing (pure)

enum CopilotRouting {
    enum Plan: Equatable, Sendable {
        case hint(level: Int)
        case proposeOption
        case proposeCode
        case proposeFix
        case runAgent
    }

    /// What pressing Run does at each level for the task on screen.
    nonisolated static func plan(level: AssistanceLevel, task: ScreenTask, hasFailures: Bool, hintLevel: Int) -> Plan {
        switch level {
        case .hintTutor:
            return .hint(level: min(3, max(1, hintLevel)))
        case .copilotReview:
            if task.isCoding { return hasFailures ? .proposeFix : .proposeCode }
            return .proposeOption
        case .autoPilotAgent:
            return .runAgent
        }
    }
}

// MARK: - Context (pure)

/// Everything the assistant knows about the current exercise, assembled from the screen, the last results,
/// the current code and the user's own notes.
struct CopilotContext: Sendable, Equatable {
    var task: ScreenTask
    var question: String
    var options: [String]
    var screenText: String
    var failures: [String]
    var code: [CodeFile]
    var notesBlock: String?
    var notesLabels: [String]

    nonisolated static func assemble(
        lines: [ScreenLine],
        failures: [String],
        code: [CodeFile],
        notes: KBReferenceBundle?
    ) -> CopilotContext {
        let classification = ScreenTaskClassifier.classify(lines)
        let ordered = OptionRowGrounding.readingOrder(lines)
        let rows = OptionRowGrounding.optionRows(in: lines)
        let question: String
        if classification.task.isCoding {
            question = CodeIDECalibrator.descriptionText(from: lines, splitX: classification.splitX)
        } else {
            question = OptionRowGrounding.stemLines(in: lines).map(\.text).joined(separator: "\n")
        }
        let console = ResultEvaluator.consoleErrors(in: ordered.map(\.text).joined(separator: "\n"))
        let allFailures = failures + console.filter { !failures.contains($0) }
        return CopilotContext(
            task: classification.task,
            question: question.isEmpty ? ordered.map(\.text).prefix(30).joined(separator: "\n") : question,
            options: rows.map { ($0.label.map { "\($0). " } ?? "") + $0.text },
            screenText: ordered.map(\.text).joined(separator: "\n"),
            failures: allFailures,
            code: code,
            notesBlock: notes?.block,
            notesLabels: notes?.labels ?? []
        )
    }

    /// The context as prompt text, trimmed to `maxCharacters` (code and failures keep priority over raw screen text).
    nonisolated func promptBlock(maxCharacters: Int = 14_000) -> String {
        var parts: [String] = ["<exercise type=\"\(task.displayName)\">", "QUESTION:", String(question.prefix(5000))]
        if !options.isEmpty {
            parts += ["", "OPTIONS:"] + options
        }
        if !code.isEmpty {
            parts += ["", "<current_code>"] + code.map { "--- \($0.filename) ---\n\(String($0.code.prefix(5000)))" } + ["</current_code>"]
        }
        if !failures.isEmpty {
            parts += ["", "<failing_checks>"] + failures.prefix(40) + ["</failing_checks>"]
        }
        if let notesBlock, !notesBlock.isEmpty {
            parts += ["", notesBlock]
        }
        parts.append("</exercise>")
        var text = parts.joined(separator: "\n")
        if text.count < maxCharacters / 2, !screenText.isEmpty {
            text += "\n\n<screen_text>\n" + String(screenText.prefix(maxCharacters / 2)) + "\n</screen_text>"
        }
        return String(text.prefix(maxCharacters))
    }
}

// MARK: - Line diff (pure)

enum LineDiff {
    enum Line: Equatable, Sendable {
        case same(String)
        case added(String)
        case removed(String)
    }

    /// LCS line diff; inputs over 600 lines fall back to "remove all / add all".
    nonisolated static func diff(old: String, new: String) -> [Line] {
        let a = old.components(separatedBy: "\n"), b = new.components(separatedBy: "\n")
        guard a.count <= 600, b.count <= 600 else { return a.map(Line.removed) + b.map(Line.added) }
        var table = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                table[i][j] = a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var result: [Line] = []
        var i = 0, j = 0
        while i < a.count && j < b.count {
            if a[i] == b[j] { result.append(.same(a[i])); i += 1; j += 1 }
            else if table[i + 1][j] >= table[i][j + 1] { result.append(.removed(a[i])); i += 1 }
            else { result.append(.added(b[j])); j += 1 }
        }
        result += a[i...].map(Line.removed) + b[j...].map(Line.added)
        return result
    }

    nonisolated static func changeCount(_ lines: [Line]) -> Int {
        lines.filter { if case .same = $0 { return false } else { return true } }.count
    }
}

// MARK: - Cards, proposals, chat

struct AgentThought: Identifiable, Equatable, Sendable {
    let id = UUID()
    let date: Date
    let text: String
}

enum AssistantCard: Identifiable, Equatable, Sendable {
    case failingChecks(task: String, score: Int?, reason: String, failures: [String])
    case lowConfidenceAnswer(question: String, picked: String, confidence: Double, reasoning: String)

    enum Action: String, CaseIterable, Sendable {
        case tryStrongerModel = "Try Stronger Model"
        case retryWithHint = "Retry With Hint"
        case applyAndResubmit = "Apply & Re-Submit"

        var icon: String {
            switch self {
            case .tryStrongerModel: return "arrow.up.circle"
            case .retryWithHint: return "lightbulb"
            case .applyAndResubmit: return "arrow.triangle.2.circlepath"
            }
        }
    }

    var id: String {
        switch self {
        case .failingChecks(let task, let score, let reason, let failures):
            return "fail|\(task)|\(score ?? -1)|\(reason)|\(failures.count)"
        case .lowConfidenceAnswer(let question, let picked, let confidence, _):
            return "low|\(question.prefix(40))|\(picked)|\(confidence)"
        }
    }

    var title: String {
        switch self {
        case .failingChecks(_, let score, _, let failures):
            return score.map { "Stopped at \($0)% — \(failures.count) check\(failures.count == 1 ? "" : "s") failing" }
                ?? "Stopped — \(failures.count) check\(failures.count == 1 ? "" : "s") failing"
        case .lowConfidenceAnswer(_, _, let confidence, _):
            return "Not sure about this one (\(Int((confidence * 100).rounded()))%)"
        }
    }

    /// Plain-English diagnosis.
    var diagnosis: String {
        switch self {
        case .failingChecks(let task, _, let reason, let failures):
            let first = failures.first.map { " The first failing check: “\($0)”." } ?? ""
            return "\(task): \(reason.replacingOccurrences(of: "Paused: ", with: "")).\(first) AutoPilot stays on this exercise until it reaches 100%."
        case .lowConfidenceAnswer(_, let picked, _, let reasoning):
            return "The model leaned towards \(picked), but two options looked plausible. \(reasoning)"
        }
    }

    var items: [String] {
        switch self {
        case .failingChecks(_, _, _, let failures): return Array(failures.prefix(12))
        case .lowConfidenceAnswer(let question, _, _, _): return [question]
        }
    }

    var actions: [Action] {
        switch self {
        case .failingChecks: return [.applyAndResubmit, .tryStrongerModel, .retryWithHint]
        case .lowConfidenceAnswer: return [.tryStrongerModel, .retryWithHint]
        }
    }
}

struct ReviewProposal: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case option(labels: [String], highlightRects: [CGRect])
        case code(files: [CodeFile], diffs: [String: [LineDiff.Line]])
    }

    let id = UUID()
    let kind: Kind
    let summary: String
    let reasoning: String
    let citations: [String]
    let confidence: Double
    let modelName: String
}

struct CopilotMessage: Identifiable, Equatable, Sendable {
    enum Role: Sendable { case user, assistant }
    let id = UUID()
    let role: Role
    let text: String
    var citations: [String] = []
    var suggestedFix: [CodeFile]? = nil
}

/// What the Copilot can ask the app to do on screen. Provided by the coordinator.
struct CopilotActions {
    var applyCode: @MainActor ([CodeFile]) async throws -> Void
    var selectOptions: @MainActor ([CGRect]) async throws -> Void
    var resubmitWithFix: @MainActor ([CodeFile]) async throws -> String
    var resumeAgent: @MainActor () -> Void
}

// MARK: - Engine

@MainActor
final class CopilotEngine: ObservableObject {
    static let shared = CopilotEngine()

    private static let levelKey = "opticcue.assistanceLevel"

    @Published var level: AssistanceLevel {
        didSet { UserDefaults.standard.set(level.rawValue, forKey: Self.levelKey) }
    }
    @Published private(set) var thoughts: [AgentThought] = []
    @Published private(set) var cards: [AssistantCard] = []
    @Published private(set) var messages: [CopilotMessage] = []
    @Published private(set) var proposal: ReviewProposal?
    @Published private(set) var isThinking = false
    @Published var draft = ""
    @Published private(set) var hintLevel = 1
    /// Set by the coordinator when the drawer opens or closes.
    @Published var isDrawerOpen = false

    /// Latest failing checks and code from the coding workflow (feeds chat context and "Fix Failing Checks").
    var lastFailures: [String] = []
    var lastCode: [CodeFile] = []
    /// One-shot instructions for the next AutoPilot attempt.
    var pendingHint: String?
    var preferStrongModelOnce = false

    private weak var appState: AppState?
    private var quotaEngine: QuotaEngine?
    private var slotsProvider: (@MainActor () -> [LLMRouter.SlotCandidate])?
    private var captureProvider: (@MainActor () -> ScreenCaptureService.CaptureTarget?)?
    private var actions: CopilotActions?
    private var lastHintScreen = ""

    nonisolated static let maxThoughts = 40

    init() {
        level = AssistanceLevel(rawValue: UserDefaults.standard.string(forKey: Self.levelKey) ?? "") ?? .autoPilotAgent
    }

    func configure(
        appState: AppState,
        quotaEngine: QuotaEngine,
        slots: @escaping @MainActor () -> [LLMRouter.SlotCandidate],
        capture: @escaping @MainActor () -> ScreenCaptureService.CaptureTarget?,
        actions: CopilotActions
    ) {
        self.appState = appState
        self.quotaEngine = quotaEngine
        self.slotsProvider = slots
        self.captureProvider = capture
        self.actions = actions
    }

    // MARK: Agent narration

    func think(_ text: String) {
        thoughts.append(AgentThought(date: Date(), text: text))
        if thoughts.count > Self.maxThoughts { thoughts.removeFirst(thoughts.count - Self.maxThoughts) }
        appState?.agentThought = text
    }

    func clearThoughts() {
        thoughts.removeAll()
        appState?.agentThought = nil
    }

    func presentCard(_ card: AssistantCard) {
        cards.removeAll { $0.id == card.id }
        cards.insert(card, at: 0)
        if cards.count > 4 { cards.removeLast(cards.count - 4) }
        NotificationCenter.default.post(name: Self.openDrawerNotification, object: nil)
    }

    func dismissCard(_ card: AssistantCard) {
        cards.removeAll { $0.id == card.id }
    }

    func dismissProposal() {
        proposal = nil
    }

    nonisolated static let openDrawerNotification = Notification.Name("OpticCueOpenCopilotDrawer")

    // MARK: Context

    private func currentLines() async -> [ScreenLine] {
        guard let target = captureProvider?(), let capture = try? await ScreenCaptureService.capture(target) else {
            if let last = appState?.lastCapture {
                return await AutomationEngine.screenLines(in: last.cgImage)
            }
            return []
        }
        appState?.lastCapture = capture
        return await AutomationEngine.screenLines(in: capture.cgImage)
    }

    func buildContext() async -> CopilotContext {
        let lines = await currentLines()
        let slots = slotsProvider?() ?? []
        let probe = OptionRowGrounding.stemLines(in: lines).map(\.text).joined(separator: " ")
        let notes = probe.isEmpty ? nil : await KnowledgeBase.shared.referenceBundle(forQuestion: String(probe.prefix(1500)), slots: slots)
        return CopilotContext.assemble(lines: lines, failures: lastFailures, code: lastCode, notes: notes)
    }

    private func strongSlots() -> [LLMRouter.SlotCandidate] {
        TaskModelRouter.route(slotsProvider?() ?? [], tier: .coding)
    }

    // MARK: Chat

    nonisolated static let chatSystemPrompt = """
    You are OpticCue, a friendly study assistant for interactive workspaces: coding sandboxes, web editors and
    practice exercises. You see the current exercise (question, options, the user's code, failing checks) and
    passages from the user's own notes. Answer the user's question clearly and briefly, explain the why, and cite
    note labels you used. If a concrete code change would fix the problem, include it.
    Return ONLY JSON: {"answer": "markdown text", "suggested_files": [{"filename": "styles.css", "code": "full file"}] or [], "citations": []}
    """

    func send(_ text: String? = nil) {
        let question = (text ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isThinking else { return }
        draft = ""
        messages.append(CopilotMessage(role: .user, text: question))
        Task { await answer(question) }
    }

    private func answer(_ question: String) async {
        guard let quotaEngine else { return }
        isThinking = true
        defer { isThinking = false }
        let context = await buildContext()
        let history = messages.suffix(6).map { "\($0.role == .user ? "User" : "OpticCue"): \($0.text.prefix(800))" }.joined(separator: "\n")
        let prompt = """
        \(context.promptBlock())

        <conversation>
        \(history)
        </conversation>

        User question: \(question)
        """
        do {
            let completion = try await LLMRouter.completeStructured(
                slots: strongSlots(), systemPrompt: Self.chatSystemPrompt, userPrompt: prompt, jpegData: nil,
                maxTokens: 2048, geminiSchema: .none, quotaEngine: quotaEngine
            )
            let parsed = Self.parseChat(completion.text)
            messages.append(CopilotMessage(
                role: .assistant,
                text: parsed.answer,
                citations: parsed.citations.isEmpty ? context.notesLabels.prefix(3).map { $0 } : parsed.citations,
                suggestedFix: parsed.files.isEmpty ? nil : parsed.files
            ))
        } catch {
            messages.append(CopilotMessage(role: .assistant, text: "I couldn't reach a model: \(error.localizedDescription)"))
        }
    }

    struct ChatReply: Decodable {
        let answer: String?
        let suggested_files: [CodeFile]?
        let citations: [String]?
    }

    nonisolated static func parseChat(_ raw: String) -> (answer: String, files: [CodeFile], citations: [String]) {
        if let reply = try? LLMClient.decodeJSON(ChatReply.self, from: raw) {
            return (reply.answer ?? raw, (reply.suggested_files ?? []).filter { !$0.code.isEmpty }, reply.citations ?? [])
        }
        return (CodingSolver.stripFences(raw), [], [])
    }

    func applySuggestedFix(_ files: [CodeFile]) {
        guard let actions else { return }
        Task {
            do {
                try await actions.applyCode(files)
                think("Applied suggested fix to \(files.map(\.filename).joined(separator: ", "))")
            } catch {
                messages.append(CopilotMessage(role: .assistant, text: "Couldn't apply the fix: \(error.localizedDescription)"))
            }
        }
    }

    // MARK: Hint & Tutor

    nonisolated static let tutorSystemPrompt = """
    You are OpticCue in Hint & Tutor mode, helping someone learn while they work on an exercise in a coding
    sandbox, web editor or practice set. Give hint number N of 3: hint 1 points at the key concept, hint 2 narrows
    down the approach or the mistake, hint 3 walks through the reasoning step by step (still letting the learner
    make the final move). For failing checks, explain in plain English what each one expects. Use the user's
    notes when relevant and name the note label. Plain text, at most 8 short lines.
    """

    func requestHint() {
        guard !isThinking else { return }
        Task { await runHint() }
    }

    private func runHint() async {
        guard let quotaEngine else { return }
        isThinking = true
        defer { isThinking = false }
        let context = await buildContext()
        if context.question != lastHintScreen { hintLevel = 1 }
        lastHintScreen = context.question
        let level = hintLevel
        do {
            let completion = try await LLMRouter.completeStructured(
                slots: strongSlots(), systemPrompt: Self.tutorSystemPrompt,
                userPrompt: context.promptBlock() + "\n\nGive hint \(level) of 3.", jpegData: nil,
                maxTokens: 900, geminiSchema: .none, quotaEngine: quotaEngine
            )
            messages.append(CopilotMessage(role: .assistant, text: "Hint \(level)/3 — " + CodingSolver.stripFences(completion.text), citations: Array(context.notesLabels.prefix(3))))
            hintLevel = min(3, level + 1)
        } catch {
            messages.append(CopilotMessage(role: .assistant, text: "No hint available: \(error.localizedDescription)"))
        }
    }

    // MARK: Copilot Review

    func review() {
        guard !isThinking else { return }
        Task { await runReview() }
    }

    private func runReview() async {
        guard let appState, let quotaEngine else { return }
        isThinking = true
        defer { isThinking = false }
        let context = await buildContext()
        let plan = CopilotRouting.plan(level: .copilotReview, task: context.task, hasFailures: !context.failures.isEmpty, hintLevel: hintLevel)
        do {
            switch plan {
            case .proposeOption:
                guard let image = appState.lastCapture?.cgImage else { return }
                let config = LLMRouter.RouteRequestConfig(
                    assistanceMode: .autoMCQ,
                    groundingMode: appState.groundingMode,
                    fullRowHighlight: true,
                    enableLowConfidenceVerification: true,
                    slots: slotsProvider?() ?? [],
                    hybridMode: appState.hybridMode,
                    localSlot: appState.localSlotCandidate
                )
                let result = try await LLMRouter.solveAndGround(image: image, config: config, quotaEngine: quotaEngine)
                appState.highlightRects = result.highlightRects
                appState.answerBadgeText = result.badgeText
                proposal = ReviewProposal(
                    kind: .option(labels: result.selectedOptions, highlightRects: result.highlightRects),
                    summary: result.optionsSummary ?? "—",
                    reasoning: result.reasoning ?? "",
                    citations: result.citations,
                    confidence: result.confidence,
                    modelName: result.servedModelName ?? ""
                )
            case .proposeCode, .proposeFix:
                let codingContext = CodingContext(
                    task: context.task,
                    language: nil,
                    description: context.question,
                    starterFiles: context.code,
                    testcases: nil,
                    referenceBlock: context.notesBlock,
                    referenceLabels: context.notesLabels
                )
                let solution: CodeSolution
                if plan == .proposeFix, !context.code.isEmpty {
                    solution = try await CodingSolver.repair(
                        codingContext, current: context.code,
                        failureReport: context.failures.joined(separator: "\n"), attempt: 1,
                        slots: strongSlots(), quotaEngine: quotaEngine, onStatusUpdate: nil
                    )
                } else {
                    solution = try await CodingSolver.solve(codingContext, screenshotJPEG: nil, slots: strongSlots(), quotaEngine: quotaEngine, onStatusUpdate: nil)
                }
                var diffs: [String: [LineDiff.Line]] = [:]
                for file in solution.files {
                    let old = context.code.first { $0.filename.lowercased() == file.filename.lowercased() }?.code ?? ""
                    diffs[file.filename] = LineDiff.diff(old: old, new: file.code)
                }
                proposal = ReviewProposal(
                    kind: .code(files: solution.files, diffs: diffs),
                    summary: solution.files.map(\.filename).joined(separator: ", "),
                    reasoning: solution.reasoning,
                    citations: solution.citations,
                    confidence: 0.8,
                    modelName: solution.modelName
                )
            case .hint, .runAgent:
                break
            }
        } catch {
            messages.append(CopilotMessage(role: .assistant, text: "Review failed: \(error.localizedDescription)"))
        }
    }

    /// The proposal's 1-click button ("Apply to Editor" / "Select Option").
    func applyProposal() {
        guard let proposal, let actions else { return }
        Task {
            do {
                switch proposal.kind {
                case .option(_, let rects):
                    try await actions.selectOptions(rects)
                    think("Selected \(proposal.summary)")
                case .code(let files, _):
                    try await actions.applyCode(files)
                    lastCode = files
                    think("Applied \(files.map(\.filename).joined(separator: ", ")) to the editor")
                }
                self.proposal = nil
            } catch {
                messages.append(CopilotMessage(role: .assistant, text: "Couldn't apply: \(error.localizedDescription)"))
            }
        }
    }

    // MARK: Patch helpers

    /// Unified-style patch text for the proposal's files (for "Copy Patch").
    nonisolated static func patchText(files: [CodeFile], diffs: [String: [LineDiff.Line]]) -> String {
        files.map { file in
            let lines = (diffs[file.filename] ?? LineDiff.diff(old: "", new: file.code)).map { line -> String in
                switch line {
                case .same(let text): return " " + text
                case .added(let text): return "+" + text
                case .removed(let text): return "-" + text
                }
            }
            return (["--- a/\(file.filename)", "+++ b/\(file.filename)"] + lines).joined(separator: "\n")
        }.joined(separator: "\n")
    }

    func copyPatch(_ proposal: ReviewProposal) {
        guard case .code(let files, let diffs) = proposal.kind else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(Self.patchText(files: files, diffs: diffs), forType: .string)
        think("Copied the patch for \(files.map(\.filename).joined(separator: ", "))")
    }

    /// Applies code (a proposal or a chat suggestion), submits, and reports the new score.
    func applyAndResubmit(_ files: [CodeFile]) {
        guard let actions, !isThinking else { return }
        isThinking = true
        Task {
            defer { isThinking = false }
            do {
                let result = try await actions.resubmitWithFix(files)
                lastCode = files
                proposal = nil
                think(result)
                messages.append(CopilotMessage(role: .assistant, text: result))
            } catch {
                messages.append(CopilotMessage(role: .assistant, text: "Re-submit failed: \(error.localizedDescription)"))
            }
        }
    }

    // MARK: Card actions

    func perform(_ action: AssistantCard.Action, on card: AssistantCard) {
        switch action {
        case .tryStrongerModel:
            preferStrongModelOnce = true
            dismissCard(card)
            think("Retrying with the strongest available model")
            actions?.resumeAgent()
        case .retryWithHint:
            let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            pendingHint = typed.isEmpty ? Self.defaultRetryHint(for: card) : typed
            draft = ""
            dismissCard(card)
            think("Retrying with hint: \(pendingHint ?? "")")
            actions?.resumeAgent()
        case .applyAndResubmit:
            guard !isThinking else { return }
            dismissCard(card)
            Task { await fixAndResubmit() }
        }
    }

    nonisolated static func defaultRetryHint(for card: AssistantCard) -> String {
        switch card {
        case .failingChecks(_, _, _, let failures):
            return "Fix these exact failing checks first, without changing passing behaviour: " + failures.prefix(6).joined(separator: "; ")
        case .lowConfidenceAnswer:
            return "Re-read the question carefully (watch for NOT / EXCEPT and multi-select wording) and evaluate every option."
        }
    }

    private func fixAndResubmit() async {
        guard let quotaEngine, let actions, !lastCode.isEmpty else {
            messages.append(CopilotMessage(role: .assistant, text: "No code from this exercise yet — run AutoPilot or Review first."))
            return
        }
        isThinking = true
        defer { isThinking = false }
        let context = await buildContext()
        think("Reading \(lastFailures.count) failing checks... patching")
        do {
            let codingContext = CodingContext(task: context.task, language: nil, description: context.question, starterFiles: [], testcases: nil,
                                              referenceBlock: context.notesBlock, referenceLabels: context.notesLabels)
            let fixed = try await CodingSolver.repair(codingContext, current: lastCode, failureReport: lastFailures.joined(separator: "\n"),
                                                      attempt: 1, slots: strongSlots(), quotaEngine: quotaEngine, onStatusUpdate: nil)
            lastCode = fixed.files
            let result = try await actions.resubmitWithFix(fixed.files)
            think(result)
        } catch {
            messages.append(CopilotMessage(role: .assistant, text: "Fix failed: \(error.localizedDescription)"))
        }
    }

    func resetConversation() {
        messages.removeAll()
        proposal = nil
        hintLevel = 1
    }
}
