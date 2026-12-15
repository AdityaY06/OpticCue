import AppKit
import CoreGraphics
import Foundation

/// Smart AutoPilot for coding IDEs: read the full problem and starter code, write the solution into every
/// file, then (opt-in) Run / Submit, read the results and repair failing code up to `maxSelfHealRetries` times.
extension AutomationEngine {
    struct CodingOutcome: Sendable {
        var summary: String
        var passed: Bool?
        var skipped: Bool
        var solution: CodeSolution?
        var bestFraction: Double?
        var repairs: Int
        /// True when a per-question Submit / Check button was found, so the 100% gate applies.
        var gateApplies: Bool = false
        /// Set when AutoPilot must stop on this exercise (not 100%, or no result to read).
        var pauseReason: String?
        /// Checks still failing when the run paused, for the Copilot drawer.
        var remainingFailures: [String] = []
        var percent: Int?
        /// Score after each submission ("9/23", "23/23").
        var scoreProgression: [String] = []
        /// Failing checks that later passed after a repair.
        var fixesApplied: [String] = []
    }

    struct CodingRunContext {
        let target: ScreenCaptureService.CaptureTarget
        let progressLabel: String
        let appState: AppState
        let quotaEngine: QuotaEngine
        let slots: [LLMRouter.SlotCandidate]
        let liveFrameBuffer: LiveFrameBuffer?
        let captureTargetProvider: @MainActor () -> ScreenCaptureService.CaptureTarget?
    }

    nonisolated static let descriptionTabSettle: Duration = .milliseconds(250)
    nonisolated static let tabSwitchSettle: Duration = .milliseconds(250)
    /// Wait after Submit before checking whether the Results pane is showing.
    nonisolated static let postSubmitDelay: Duration = .milliseconds(1500)
    nonisolated static let resultsTabSettle: Duration = .milliseconds(400)
    nonisolated static let dsaRunTimeout: Duration = .seconds(6)
    nonisolated static let dsaSubmitTimeout: Duration = .seconds(8)
    nonisolated static let webSubmitTimeout: Duration = .seconds(8)

    struct ScreenSnapshot {
        let capture: ScreenCaptureService.CapturedImage
        let lines: [ScreenLine]
        let classification: ScreenClassification
        let hash: UInt64
        /// The captured frame in Quartz (top-left origin) screen points.
        let quartzRect: CGRect

        func quartzPoint(_ framePoint: CGPoint) -> CGPoint {
            CoordinateMapper.quartzPoint(framePoint: framePoint, inQuartzFrame: quartzRect)
        }

        func quartzCenter(of line: ScreenLine) -> CGPoint {
            quartzPoint(CodeIDECalibrator.center(of: line.rect, frameSize: quartzRect.size))
        }
    }

    static func screenLines(in image: CGImage) async -> [ScreenLine] {
        let lines = (try? await VisionOCRService.recognizeLines(in: image, recognitionLevel: .accurate, usesLanguageCorrection: false)) ?? []
        return lines.map(ScreenLine.init)
    }

    func snapshot(_ context: CodingRunContext) async throws -> ScreenSnapshot {
        let target = context.captureTargetProvider() ?? context.target
        let capture = try await captureLatest(liveFrameBuffer: context.liveFrameBuffer, target: target)
        let lines = await Self.screenLines(in: capture.cgImage)
        return ScreenSnapshot(
            capture: capture,
            lines: lines,
            classification: ScreenTaskClassifier.classify(lines),
            hash: Self.croppedDHash(of: capture.cgImage),
            quartzRect: AccessibilityHelper.quartzRect(
                fromAppKitRect: capture.screenRect,
                primaryDisplayHeight: target.primaryDisplayHeight
            )
        )
    }

    // MARK: Main workflow

    func runCodingTask(initial: ScreenSnapshot, context: CodingRunContext) async throws -> CodingOutcome {
        let appState = context.appState
        let label = context.progressLabel
        var screen = initial

        // 1. Make sure the left pane shows the problem, not Results / Submits / Solutions.
        if let descriptionTab = CodeIDECalibrator.descriptionTabToRestore(in: screen.lines, splitX: screen.classification.splitX) {
            appState.statusMessage = "\(label): Opening the Description tab..."
            try await guardedClick(screen.quartzCenter(of: descriptionTab), label: descriptionTab, frame: screen, allowRepeatable: false)
            try await Task.sleep(for: Self.descriptionTabSettle)
            screen = try await snapshot(context)
        }
        let task = screen.classification.task == .webDevIDE || screen.classification.task == .dsaCodeIDE
            ? screen.classification.task
            : initial.classification.task

        if appState.skipCompletedQuestions, ScreenTaskClassifier.isAlreadyCompleted(screen.lines, task: task) {
            return CodingOutcome(summary: "Already completed — skipped", passed: true, skipped: true, solution: nil, bestFraction: 1, repairs: 0)
        }

        // 2. Read the whole problem statement, scrolling the description column if it overflows.
        appState.automationProgressText = "\(label) · Reading problem..."
        let frameRect = screen.quartzRect
        // Hover warp, scroll ticks and the scroll-back all run inside the synthetic-pointer guard.
        let description = try await withSyntheticPointerWindow(returning: {
            try await ScrollStitchCapture.captureFullDescription(
                initialLines: screen.lines,
                splitX: screen.classification.splitX,
                frameQuartzRect: frameRect
            ) { [unowned self] in
                let frame = try await self.snapshot(context)
                return (frame.lines, frame.hash)
            }
        })

        // 3. Starter code: copy each editor exactly (indentation included) before replacing it.
        appState.automationProgressText = "\(label) · Reading starter code..."
        let tabNames = screen.classification.fileTabs.map(\.text)
        var starterFiles: [CodeFile] = []
        if task == .webDevIDE, !screen.classification.fileTabs.isEmpty {
            var shown = CodeIDECalibrator.visibleEditorCode(from: screen.lines, classification: screen.classification)
            for tab in screen.classification.fileTabs {
                shown = try await switchToTab(tab, filename: tab.text, previousBuffer: shown, screen: screen, context: context)
                let code = try await copyEditorContents(screen: screen)
                starterFiles.append(CodeFile(filename: tab.text, code: code ?? ""))
            }
            let summary = starterFiles.map { "\($0.filename) \($0.code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "empty" : "\($0.code.count) chars")" }
            CopilotEngine.shared.think("Read tabs: " + summary.joined(separator: ", "))
        } else {
            let code = try await copyEditorContents(screen: screen)
                ?? CodeIDECalibrator.visibleEditorCode(from: screen.lines, classification: screen.classification)
            starterFiles.append(CodeFile(filename: screen.classification.language ?? "solution", code: code))
        }

        // 4. Ground in the user's notes (code snippets, required APIs) when relevant.
        var codingContext = CodingContext(
            task: task,
            language: screen.classification.language,
            description: description,
            starterFiles: starterFiles,
            testcases: CodeIDECalibrator.visibleTestcases(from: screen.lines, classification: screen.classification)
        )
        if let reference = await KnowledgeBase.shared.referenceContext(forQuestion: String(description.prefix(1500)), slots: context.slots) {
            codingContext.referenceBlock = reference.block
            codingContext.referenceLabels = reference.labels
        }

        if let hint = CopilotEngine.shared.pendingHint, !hint.isEmpty {
            codingContext.referenceBlock = (codingContext.referenceBlock.map { $0 + "\n\n" } ?? "") + "<user_hint>\n\(hint)\n</user_hint>"
            CopilotEngine.shared.pendingHint = nil
        }
        CopilotEngine.shared.preferStrongModelOnce = false

        // The strongest healthy coding models write and repair the code.
        // Multi-file and DSA work always goes to the strongest healthy coding / reasoning models first.
        let codingSlots = TaskModelRouter.route(context.slots, tier: .coding)
        let copilot = CopilotEngine.shared
        copilot.think("Read the problem (\(description.count) characters) and \(starterFiles.count) file\(starterFiles.count == 1 ? "" : "s")")

        // 5. Solve.
        appState.automationProgressText = "\(label) · Writing code..."
        let jpeg = try? await Task.detached(priority: .userInitiated) { [image = screen.capture.cgImage] in
            try LLMClient.resizeAndEncodeJPEG(image: image, maxEdge: 1600, quality: 0.8)
        }.value
        let status: LLMClient.StatusHandler = { message in
            await MainActor.run { appState.statusMessage = "\(label): \(message)" }
        }
        var solution = try await CodingSolver.solve(
            codingContext,
            screenshotJPEG: jpeg,
            slots: codingSlots,
            quotaEngine: context.quotaEngine,
            onStatusUpdate: status
        )
        try checkPauseAndMouseMove()

        // 6. Write it into the editor(s).
        appState.automationProgressText = "\(label) · Entering code..."
        try await inject(solution.files, task: task, tabNames: tabNames, screen: screen, context: context)

        copilot.think("Wrote \(solution.files.map(\.filename).joined(separator: ", "))")
        copilot.lastCode = solution.files

        guard appState.autoRunSelfHeal else {
            let hasSubmit = CodeIDECalibrator.actionButton(.submit, in: screen.lines, classification: screen.classification) != nil
            return CodingOutcome(
                summary: "Code entered (Auto-Run off)", passed: nil, skipped: false, solution: solution, bestFraction: nil, repairs: 0,
                gateApplies: hasSubmit,
                pauseReason: hasSubmit ? "Code entered — review it and press Submit (Auto-Run is off)" : nil
            )
        }

        // 7. Submit → read the WHOLE Results pane → 100% gate → targeted repair, until 100% or the limit.
        var best: ResultEvaluator.Evaluation?
        var signatures: [String] = []
        var repairs = 0
        var progression: [String] = []
        var everFailing: [String] = []
        defer { appState.selfHealBadge = nil }
        let maxRepairs = max(0, min(6, appState.maxSelfHealRetries))
        while true {
            try checkPauseAndMouseMove()
            appState.automationProgressText = "\(label) · \(repairs > 0 ? "Re-submitting (fix \(repairs))" : "Submitting")..."
            let attempt = try await submitAndEvaluate(task: task, context: context)
            guard attempt.hadSubmit else {
                copilot.think("No per-question Submit / Check button — code left in the editor")
                return CodingOutcome(summary: "Code entered — no Submit button found", passed: nil, skipped: false, solution: solution, bestFraction: nil, repairs: repairs)
            }
            let evaluation = attempt.evaluation
            if best == nil || (evaluation.percent ?? -1) > (best?.percent ?? -1) { best = evaluation }
            let failures = attempt.failures
            progression.append(ResultEvaluator.scoreLabel(evaluation))
            for failure in failures where !everFailing.contains(failure) { everFailing.append(failure) }
            let fixed = everFailing.filter { old in !failures.contains(old) }
            let checks = evaluation.report.totalCount ?? evaluation.report.maxScore
            copilot.think("Reading \(checks.map { "\($0) checks" } ?? "results")... \(evaluation.isPerfect ? "all passed" : "\(failures.count) failing") → \(evaluation.percent.map { "\($0)%" } ?? evaluation.report.summary)")

            let decision = ResultEvaluator.gate(evaluation, failures: failures, repairsDone: repairs, maxRepairs: maxRepairs, previousSignatures: signatures)
            signatures.append(ResultEvaluator.failureSignature(failures))
            switch decision {
            case .advance:
                let suffix = repairs > 0 ? " after \(repairs) fix\(repairs == 1 ? "" : "es")" : ""
                copilot.think("\(evaluation.report.summary) (100%)\(suffix) — moving on")
                appState.passPulse = true
                Task { @MainActor [weak appState] in
                    try? await Task.sleep(for: .seconds(1.6))
                    appState?.passPulse = false
                }
                return CodingOutcome(summary: "Passed \(evaluation.report.summary) (100%)\(suffix)", passed: true, skipped: false, solution: solution,
                                     bestFraction: 1, repairs: repairs, gateApplies: true, percent: 100,
                                     scoreProgression: progression, fixesApplied: fixed)
            case .waitForResult:
                return CodingOutcome(summary: "Result unclear", passed: nil, skipped: false, solution: solution, bestFraction: best?.report.fraction,
                                     repairs: repairs, gateApplies: true, pauseReason: "Submitted, but no score appeared within 8 s",
                                     remainingFailures: failures, percent: best?.percent,
                                     scoreProgression: progression, fixesApplied: fixed)
            case .pause(let reason):
                copilot.think("Paused: \(reason)")
                return CodingOutcome(summary: "Not 100% — \(reason)", passed: false, skipped: false, solution: solution,
                                     bestFraction: best?.report.fraction, repairs: repairs, gateApplies: true,
                                     pauseReason: "Paused: \(reason)", remainingFailures: failures, percent: evaluation.percent,
                                     scoreProgression: progression, fixesApplied: fixed)
            case .repair(let attemptNumber):
                repairs = attemptNumber
                appState.selfHealBadge = "fix \(repairs)/\(maxRepairs)"
                appState.automationProgressText = "\(label) · Self-healing (\(repairs)/\(maxRepairs))..."
                appState.statusMessage = "\(label): \(failures.count) failing check\(failures.count == 1 ? "" : "s") — repairing..."
                DiagnosticLog.shared.record("\(label): self-heal \(repairs) — \(failures.prefix(6).joined(separator: " | ").prefix(400))")
                let report = ([evaluation.report.failureKind.map { "Verdict: \($0)" }, "Result: \(evaluation.percent.map { "\($0)%" } ?? evaluation.report.summary)"]
                    .compactMap { $0 } + failures).joined(separator: "\n")
                let previous = solution.files
                // The solver sees every tab as it is now: files it wrote plus untouched starter tabs.
                let currentState = CodingSolver.currentFiles(starter: starterFiles, written: previous)
                solution = try await CodingSolver.repair(
                    codingContext,
                    current: currentState,
                    failureReport: report,
                    attempt: repairs,
                    passedChecks: evaluation.passedChecks,
                    slots: codingSlots,
                    quotaEngine: context.quotaEngine,
                    onStatusUpdate: status
                )
                // Re-inject only the tabs the fix changed.
                let changed = solution.files.filter { file in
                    previous.first { $0.filename.lowercased() == file.filename.lowercased() }?.code != file.code
                }
                copilot.lastCode = solution.files
                copilot.think("Patching \(changed.isEmpty ? "code" : changed.map(\.filename).joined(separator: ", "))... re-submitting")
                let current = try await snapshot(context)
                try await inject(changed.isEmpty ? solution.files : changed, task: task, tabNames: tabNames, screen: current, context: context)
            }
        }
    }

    struct SubmitAttempt {
        var hadSubmit: Bool
        var evaluation: ResultEvaluator.Evaluation
        var failures: [String]
    }

    /// Run (DSA) → Submit → wait up to 8 s for a stable score → scroll the whole Results pane for every failure.
    func submitAndEvaluate(task: ScreenTask, context: CodingRunContext) async throws -> SubmitAttempt {
        let appState = context.appState
        var screen = try await snapshot(context)

        if task == .dsaCodeIDE, let run = CodeIDECalibrator.actionButton(.run, in: screen.lines, classification: screen.classification) {
            let before = resultText(screen)
            try await guardedClick(screen.quartzCenter(of: run), label: run, frame: screen, allowRepeatable: appState.autoRunSelfHeal)
            let runText = try await waitForStableResult(changedFrom: before, timeout: Self.dsaRunTimeout, context: context)
            let runEvaluation = ResultEvaluator.evaluate(runText)
            if runEvaluation.report.status == .failed {
                // Sample tests already fail: repair before spending a submission.
                let failures = try await stitchedFailures(context: context, fallbackText: runText)
                return SubmitAttempt(hadSubmit: true, evaluation: runEvaluation, failures: failures)
            }
            screen = try await snapshot(context)
        }

        guard let submit = CodeIDECalibrator.actionButton(.submit, in: screen.lines, classification: screen.classification) else {
            return SubmitAttempt(hadSubmit: false, evaluation: ResultEvaluator.evaluate(""), failures: [])
        }
        let before = resultText(screen)
        try await guardedClick(screen.quartzCenter(of: submit), label: submit, frame: screen, allowRepeatable: appState.autoRunSelfHeal)
        let revealed = try await revealResultsAfterSubmit(context: context)
        let text = try await waitForStableResult(changedFrom: revealed ? "" : before, timeout: Self.dsaSubmitTimeout, context: context)
        let evaluation = ResultEvaluator.evaluate(text)
        CopilotEngine.shared.think("Results: \(ResultEvaluator.scoreLabel(evaluation))\(evaluation.isPerfect ? " ✓" : "")")
        guard !evaluation.isPerfect else { return SubmitAttempt(hadSubmit: true, evaluation: evaluation, failures: []) }
        let failures = try await stitchedFailures(context: context, fallbackText: text)
        // Re-evaluate over everything that was scrolled into view (a score may sit below the first viewport).
        return SubmitAttempt(hadSubmit: true, evaluation: evaluation, failures: failures)
    }

    // MARK: Copilot actions

    /// Copilot "Apply to Editor": writes the files into the matching editor tabs (popup guard included).
    func copilotApplyCode(_ files: [CodeFile], context: CodingRunContext) async throws {
        prepareForManualAction()
        let screen = try await snapshot(context)
        let task: ScreenTask = screen.classification.task.isCoding ? screen.classification.task
            : (screen.classification.fileTabs.isEmpty ? .dsaCodeIDE : .webDevIDE)
        try await inject(files, task: task, tabNames: screen.classification.fileTabs.map(\.text), screen: screen, context: context)
    }

    /// Copilot "Apply & Re-Submit": apply, submit, read the full results, report the score.
    func copilotResubmit(_ files: [CodeFile], context: CodingRunContext) async throws -> String {
        try await copilotApplyCode(files, context: context)
        let screen = try await snapshot(context)
        let task: ScreenTask = screen.classification.task.isCoding ? screen.classification.task : .webDevIDE
        let attempt = try await submitAndEvaluate(task: task, context: context)
        guard attempt.hadSubmit else { return "Applied — no per-question Submit / Check button found" }
        CopilotEngine.shared.lastFailures = attempt.failures
        if attempt.evaluation.isPerfect { return "Re-submitted: \(attempt.evaluation.report.summary) (100%) ✓" }
        let score = attempt.evaluation.percent.map { "\($0)%" } ?? attempt.evaluation.report.summary
        if !attempt.failures.isEmpty {
            CopilotEngine.shared.presentCard(.failingChecks(task: task.displayName, score: attempt.evaluation.percent,
                                                            reason: "Still \(score) after the fix", failures: attempt.failures))
        }
        return "Re-submitted: \(score) — \(attempt.failures.count) check\(attempt.failures.count == 1 ? "" : "s") still failing"
    }

    /// Single-answer input exercises with their own Check / Submit button: press it and read the verdict.
    /// `applies` is false when there is no such button (then the old advance rules hold).
    func checkSingleInputSubmission(context: CodingRunContext) async throws -> (applies: Bool, evaluation: ResultEvaluator.Evaluation?, failures: [String]) {
        let screen = try await snapshot(context)
        guard let submit = CodeIDECalibrator.actionButton(.submit, in: screen.lines, classification: screen.classification) else {
            return (false, nil, [])
        }
        let before = resultText(screen)
        try await guardedClick(screen.quartzCenter(of: submit), label: submit, frame: screen, allowRepeatable: context.appState.autoRunSelfHeal)
        let revealed = try await revealResultsAfterSubmit(context: context)
        let text = try await waitForStableResult(changedFrom: revealed ? "" : before, timeout: Self.webSubmitTimeout, context: context)
        let evaluation = ResultEvaluator.evaluate(text)
        return (true, evaluation, evaluation.isPerfect ? [] : TestResultParser.failureLines(in: text))
    }

    /// 1.5 s after Submit: if no score / check list is visible (the left pane still shows Description or
    /// Submits), clicks the Results tab and waits 400 ms. Returns true when it opened the tab.
    func revealResultsAfterSubmit(context: CodingRunContext) async throws -> Bool {
        try await Task.sleep(for: Self.postSubmitDelay)
        try checkPauseAndMouseMove()
        let screen = try await snapshot(context)
        let tab = CodeIDECalibrator.resultsTab(in: screen.lines, splitX: screen.classification.splitX)
        switch CodeIDECalibrator.postSubmitStep(visibleText: resultText(screen), resultsTabVisible: tab != nil) {
        case .readResults, .keepWaiting:
            return false
        case .openResultsTab:
            guard let tab else { return false }
            CopilotEngine.shared.think("Opening the \(tab.text) tab to read the score")
            try await guardedClick(screen.quartzCenter(of: tab), label: tab, frame: screen, allowRepeatable: false)
            try await Task.sleep(for: Self.resultsTabSettle)
            return true
        }
    }

    /// Scroll-stitches the Results / Test Result pane top → bottom and returns every distinct failing check.
    func stitchedFailures(context: CodingRunContext, fallbackText: String) async throws -> [String] {
        let screen = try await snapshot(context)
        let hoverNormalized = ScrollStitchCapture.resultsHoverPoint(classification: screen.classification)
        let hover = CGPoint(
            x: screen.quartzRect.minX + screen.quartzRect.width * hoverNormalized.x,
            y: screen.quartzRect.minY + screen.quartzRect.height * hoverNormalized.y
        )
        let pages = try await withSyntheticPointerWindow(returning: {
            try await ScrollStitchCapture.captureFullResults(initialText: self.resultText(screen), hover: hover) { [unowned self] in
                let frame = try await self.snapshot(context)
                return (self.resultText(frame), frame.hash)
            }
        })
        // Console / Output pane errors (uncaught exceptions, tracebacks) belong in the repair too.
        let console = ResultEvaluator.consoleErrors(in: screen.lines.map(\.text).joined(separator: "\n"))
        let failures = ResultEvaluator.aggregateFailures(pages: pages + [fallbackText]) + console
        CopilotEngine.shared.lastFailures = failures
        return failures
    }

    /// Polls every 500 ms (up to `timeout`) until the results text changed and two reads in a row agree on
    /// a pass / fail / score, so a half-rendered Results pane is never judged.
    func waitForStableResult(changedFrom before: String, timeout: Duration, context: CodingRunContext) async throws -> String {
        let deadline = ContinuousClock.now + timeout
        var previous: ResultEvaluator.Evaluation?
        var latestText = before
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(500))
            try checkPauseAndMouseMove()
            let screen = try await snapshot(context)
            let text = resultText(screen)
            guard text != before else { continue }
            latestText = text
            let evaluation = ResultEvaluator.evaluate(text)
            let decided = evaluation.isPerfect || evaluation.report.status == .failed || evaluation.percent != nil
            if decided, let previous, previous.percent == evaluation.percent, previous.isPerfect == evaluation.isPerfect,
               previous.report.status == evaluation.report.status {
                return text
            }
            previous = decided ? evaluation : nil
        }
        return latestText
    }

    // MARK: Editor I/O

    /// Focuses the editor, selects all and copies it with the user's clipboard preserved. Nil when nothing came back.
    func copyEditorContents(screen: ScreenSnapshot) async throws -> String? {
        guard CodeIDECalibrator.editorFocusPoint(for: screen.classification, frameSize: screen.quartzRect.size) != nil else {
            return nil
        }
        let pasteboard = NSPasteboard.general
        let saved = PasteboardSnapshot.capture(from: pasteboard)
        defer { saved.restore(to: pasteboard) }
        pasteboard.clearContents()
        let changeCount = pasteboard.changeCount

        try await focusEditorSafely(screen: screen)
        try await withSyntheticPointerWindow {
            try await AccessibilityHelper.postKeyCombo(virtualKey: 0x00, flags: .maskCommand) // Cmd+A
            try await Task.sleep(for: .milliseconds(40))
            try await AccessibilityHelper.postKeyCombo(virtualKey: 0x08, flags: .maskCommand) // Cmd+C
            try await Task.sleep(for: .milliseconds(160))
            try await AccessibilityHelper.postKeyCombo(virtualKey: 0x7B) // Left arrow: collapse the selection
        }
        guard pasteboard.changeCount != changeCount, let text = pasteboard.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// Replaces each file's editor contents: Cmd+A → Backspace → clipboard-preserving Cmd+V (never typed).
    func inject(_ files: [CodeFile], task: ScreenTask, tabNames: [String], screen: ScreenSnapshot, context: CodingRunContext) async throws {
        guard CodeIDECalibrator.editorFocusPoint(for: screen.classification, frameSize: screen.quartzRect.size) != nil else {
            throw CodingWorkflowError("Could not locate the code editor inside the QuestionFrame")
        }
        let tabs = screen.classification.fileTabs
        let targets: [(tab: ScreenLine?, file: CodeFile)]
        if task == .webDevIDE, !tabs.isEmpty {
            targets = files.compactMap { file in
                guard let index = CodingSolver.tabIndex(for: file, tabs: tabNames), index < tabs.count else {
                    DiagnosticLog.shared.record("Code: no editor tab for \(file.filename) — skipped")
                    return nil
                }
                return (tabs[index], file)
            }
        } else {
            targets = files.first.map { [(nil, $0)] } ?? []
        }
        guard !targets.isEmpty else { throw CodingWorkflowError("The answer had no file matching the editor tabs") }

        var shown = CodeIDECalibrator.visibleEditorCode(from: screen.lines, classification: screen.classification)
        for target in targets {
            try checkPauseAndMouseMove()
            if let tab = target.tab {
                shown = try await switchToTab(tab, filename: target.file.filename, previousBuffer: shown, screen: screen, context: context)
                // Cross-language guard: never paste CSS over `<!DOCTYPE html>` (or the reverse) after a missed switch.
                if EditorBufferGuard.wouldPasteIntoWrongBuffer(filename: target.file.filename, bufferText: shown) {
                    DiagnosticLog.shared.record("Code: editor still shows another language before pasting \(target.file.filename) — clicking the tab again")
                    shown = try await switchToTab(tab, filename: target.file.filename, previousBuffer: "", screen: screen, context: context, forceActivate: true)
                    if EditorBufferGuard.wouldPasteIntoWrongBuffer(filename: target.file.filename, bufferText: shown) {
                        throw CodingWorkflowError("The editor did not switch to \(target.file.filename) — not pasting into the wrong file")
                    }
                }
            }
            try await focusEditorSafely(screen: screen)
            try await withSyntheticPointerWindow {
                try await self.clearFocusedField()
                try await self.pastePreservingClipboard(target.file.code)
            }
        }
    }

    /// Clicks a file tab, waits 250 ms and checks the editor actually switched (its text changed or matches
    /// the file's language). If not, re-activates the window and clicks the tab center once more.
    /// Returns the editor text now visible.
    func switchToTab(
        _ tab: ScreenLine,
        filename: String,
        previousBuffer: String,
        screen: ScreenSnapshot,
        context: CodingRunContext,
        forceActivate: Bool = false
    ) async throws -> String {
        try await guardedClick(screen.quartzCenter(of: tab), label: tab, frame: screen, allowRepeatable: false)
        try await Task.sleep(for: Self.tabSwitchSettle)
        var after = try await snapshot(context)
        var text = CodeIDECalibrator.visibleEditorCode(from: after.lines, classification: after.classification)
        let switched = EditorBufferGuard.tabSwitched(beforeText: previousBuffer, afterText: text, activeTabAfter: nil, target: filename)
            && !EditorBufferGuard.wouldPasteIntoWrongBuffer(filename: filename, bufferText: text)
        if !switched || forceActivate {
            try await withSyntheticPointerWindow {
                AccessibilityHelper.releaseAllModifiers()
                try await AccessibilityHelper.postActivatedLeftClick(at: screen.quartzCenter(of: tab))
            }
            try await Task.sleep(for: Self.tabSwitchSettle)
            after = try await snapshot(context)
            text = CodeIDECalibrator.visibleEditorCode(from: after.lines, classification: after.classification)
        }
        return text
    }

    /// Click a neutral editor spot → Esc ×2 → confirm by OCR that no References / Peek widget is open.
    /// Only then may Cmd+A / Backspace / Cmd+V run (inside a peek widget they would edit the wrong buffer).
    func focusEditorSafely(screen: ScreenSnapshot) async throws {
        guard let point = CodeIDECalibrator.neutralEditorPoint(
            for: screen.classification,
            lines: screen.lines,
            frameSize: screen.quartzRect.size
        ) ?? CodeIDECalibrator.editorFocusPoint(for: screen.classification, frameSize: screen.quartzRect.size) else {
            throw CodingWorkflowError("Could not locate the code editor inside the QuestionFrame")
        }
        let target = ScreenCaptureService.CaptureTarget(
            screenRect: screen.capture.screenRect,
            primaryDisplayHeight: AccessibilityHelper.primaryDisplayHeight()
        )
        for attempt in 0..<3 {
            try checkPauseAndMouseMove()
            try await withSyntheticPointerWindow {
                AccessibilityHelper.releaseAllModifiers()
                if attempt == 0 {
                    try await AccessibilityHelper.postActivatedLeftClick(at: screen.quartzPoint(point))
                } else {
                    try await AccessibilityHelper.postLeftClick(at: screen.quartzPoint(point))
                }
                try await Task.sleep(for: .milliseconds(60))
                try await AccessibilityHelper.dismissEditorPopups()
            }
            guard let check = try? await ScreenCaptureService.capture(target) else { return }
            let lines = await Self.screenLines(in: check.cgImage)
            if !CodeIDECalibrator.peekWidgetVisible(in: lines, classification: screen.classification) {
                return
            }
            DiagnosticLog.shared.record("Code: a References/Peek widget is still open — dismissing again (\(attempt + 1))")
        }
        throw CodingWorkflowError("A code-editor popup (References / Peek) would not close — not editing")
    }

    // MARK: Testing

    /// Text outside the editor (so code that mentions "error" is not read as a verdict).
    func resultText(_ screen: ScreenSnapshot) -> String {
        let editor = CodeIDECalibrator.editorRegion(for: screen.classification).insetBy(dx: 0.004, dy: 0.004)
        return screen.lines
            .filter { !editor.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }
            .sorted(by: CodeIDECalibrator.readingOrder)
            .map(\.text)
            .joined(separator: "\n")
    }

    // MARK: Safety

    /// Clicks only after the two-tier guard approves both the OCR label we aimed at and what is under the point now.
    func guardedClick(_ point: CGPoint, label: ScreenLine?, frame: ScreenSnapshot, allowRepeatable: Bool) async throws {
        if let label {
            if case .blocked(let keyword) = ButtonSafetyGuard.decision(forButtonText: label.text, buttonTopY: label.rect.minY, allowRepeatable: allowRepeatable) {
                throw AutomationAbort.protectedButtonDetected(keyword)
            }
        }
        if let underPoint = await Self.labelUnder(point) {
            let topY = (underPoint.quartzRect.minY - frame.quartzRect.minY) / max(1, frame.quartzRect.height)
            if case .blocked(let keyword) = ButtonSafetyGuard.decision(forButtonText: underPoint.text, buttonTopY: topY, allowRepeatable: allowRepeatable) {
                throw AutomationAbort.protectedButtonDetected(keyword)
            }
        }
        try await withSyntheticPointerWindow {
            try await AccessibilityHelper.postActivatedLeftClick(at: point)
        }
    }

    /// OCR of a small patch around a Quartz point; returns the short label directly under it, if any.
    static func labelUnder(_ point: CGPoint) async -> (text: String, quartzRect: CGRect)? {
        let primaryHeight = AccessibilityHelper.primaryDisplayHeight()
        let patch = CGRect(x: point.x - 90, y: point.y - 24, width: 180, height: 48)
        let target = ScreenCaptureService.CaptureTarget(
            screenRect: ScreenCaptureService.appKitRect(fromQuartzRect: patch, primaryDisplayHeight: primaryHeight),
            primaryDisplayHeight: primaryHeight
        )
        guard let captured = try? await ScreenCaptureService.capture(target),
              let lines = try? await VisionOCRService.recognizeLines(in: captured.cgImage, recognitionLevel: .fast, usesLanguageCorrection: false) else {
            return nil
        }
        let capturedQuartz = AccessibilityHelper.quartzRect(fromAppKitRect: captured.screenRect, primaryDisplayHeight: primaryHeight)
        for line in lines {
            let normalized = AccessibilityHelper.topLeftNormalizedRect(fromVisionNormalizedRect: line.normalizedRect)
            let rect = CGRect(
                x: capturedQuartz.minX + normalized.minX * capturedQuartz.width,
                y: capturedQuartz.minY + normalized.minY * capturedQuartz.height,
                width: normalized.width * capturedQuartz.width,
                height: normalized.height * capturedQuartz.height
            )
            if rect.insetBy(dx: -6, dy: -6).contains(point), line.text.count <= 28 {
                return (line.text, rect)
            }
        }
        return nil
    }
}

struct CodingWorkflowError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
