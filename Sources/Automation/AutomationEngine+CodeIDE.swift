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
    nonisolated static let tabSwitchSettle: Duration = .milliseconds(300)
    nonisolated static let dsaRunTimeout: Duration = .seconds(6)
    nonisolated static let dsaSubmitTimeout: Duration = .seconds(8)
    nonisolated static let webSubmitTimeout: Duration = .seconds(6)

    struct ScreenSnapshot {
        let capture: ScreenCaptureService.CapturedImage
        let lines: [ScreenLine]
        let classification: ScreenClassification
        let hash: UInt64
        /// The captured frame in Quartz (top-left origin) screen points.
        let quartzRect: CGRect

        func quartzPoint(_ framePoint: CGPoint) -> CGPoint {
            CGPoint(x: quartzRect.minX + framePoint.x, y: quartzRect.minY + framePoint.y)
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
        let description = try await ScrollStitchCapture.captureFullDescription(
            initialLines: screen.lines,
            splitX: screen.classification.splitX,
            frameQuartzRect: frameRect
        ) { [unowned self] in
            let frame = try await self.snapshot(context)
            return (frame.lines, frame.hash)
        }

        // 3. Starter code: copy each editor exactly (indentation included) before replacing it.
        appState.automationProgressText = "\(label) · Reading starter code..."
        let tabNames = screen.classification.fileTabs.map(\.text)
        var starterFiles: [CodeFile] = []
        if task == .webDevIDE, !screen.classification.fileTabs.isEmpty {
            for tab in screen.classification.fileTabs {
                try await guardedClick(screen.quartzCenter(of: tab), label: tab, frame: screen, allowRepeatable: false)
                try await Task.sleep(for: Self.tabSwitchSettle)
                let code = try await copyEditorContents(screen: screen)
                starterFiles.append(CodeFile(filename: tab.text, code: code ?? ""))
            }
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
            slots: context.slots,
            quotaEngine: context.quotaEngine,
            onStatusUpdate: status
        )
        try checkPauseAndMouseMove()

        // 6. Write it into the editor(s).
        appState.automationProgressText = "\(label) · Entering code..."
        try await inject(solution.files, task: task, tabNames: tabNames, screen: screen)

        guard appState.autoRunSelfHeal else {
            return CodingOutcome(summary: "Code entered (Auto-Run off)", passed: nil, skipped: false, solution: solution, bestFraction: nil, repairs: 0)
        }

        // 7. Test → read results → repair.
        var best: TestReport?
        var repairs = 0
        let maxRepairs = max(0, min(5, appState.maxSelfHealRetries))
        while true {
            try checkPauseAndMouseMove()
            appState.automationProgressText = "\(label) · Testing\(repairs > 0 ? " (fix \(repairs))" : "")..."
            let report = try await runTests(task: task, context: context)
            if best == nil || (report.fraction ?? 0) > (best?.fraction ?? -1) { best = report }

            if report.status == .passed {
                let suffix = repairs > 0 ? " after \(repairs) fix\(repairs == 1 ? "" : "es")" : ""
                return CodingOutcome(summary: "Passed \(report.summary)\(suffix)", passed: true, skipped: false, solution: solution, bestFraction: report.fraction ?? 1, repairs: repairs)
            }
            if report.status != .failed || repairs >= maxRepairs {
                let bestSummary = best.map { "best \($0.summary)" } ?? "no result read"
                let verdict = report.status == .failed ? "Not passed" : "Result unclear"
                return CodingOutcome(summary: "\(verdict) — \(bestSummary)", passed: report.status == .failed ? false : nil, skipped: false, solution: solution, bestFraction: best?.fraction, repairs: repairs)
            }

            repairs += 1
            appState.automationProgressText = "\(label) · Self-healing (\(repairs)/\(maxRepairs))..."
            appState.statusMessage = "\(label): \(report.failureKind ?? "Checks failed") — repairing..."
            DiagnosticLog.shared.record("\(label): self-heal \(repairs) — \(report.failureReport.prefix(300))")
            solution = try await CodingSolver.repair(
                codingContext,
                current: solution.files,
                failureReport: report.failureReport,
                attempt: repairs,
                slots: context.slots,
                quotaEngine: context.quotaEngine,
                onStatusUpdate: status
            )
            let current = try await snapshot(context)
            try await inject(solution.files, task: task, tabNames: tabNames, screen: current)
        }
    }

    // MARK: Editor I/O

    /// Focuses the editor, selects all and copies it with the user's clipboard preserved. Nil when nothing came back.
    func copyEditorContents(screen: ScreenSnapshot) async throws -> String? {
        guard let focus = CodeIDECalibrator.editorFocusPoint(for: screen.classification, frameSize: screen.quartzRect.size) else {
            return nil
        }
        let pasteboard = NSPasteboard.general
        let saved = PasteboardSnapshot.capture(from: pasteboard)
        defer { saved.restore(to: pasteboard) }
        pasteboard.clearContents()
        let changeCount = pasteboard.changeCount

        try await withSyntheticPointerWindow {
            try await AccessibilityHelper.postActivatedLeftClick(at: screen.quartzPoint(focus))
            try await Task.sleep(for: .milliseconds(60))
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
    func inject(_ files: [CodeFile], task: ScreenTask, tabNames: [String], screen: ScreenSnapshot) async throws {
        guard let focus = CodeIDECalibrator.editorFocusPoint(for: screen.classification, frameSize: screen.quartzRect.size) else {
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

        for target in targets {
            try checkPauseAndMouseMove()
            if let tab = target.tab {
                try await guardedClick(screen.quartzCenter(of: tab), label: tab, frame: screen, allowRepeatable: false)
                try await Task.sleep(for: Self.tabSwitchSettle)
            }
            try await withSyntheticPointerWindow {
                try await AccessibilityHelper.postActivatedLeftClick(at: screen.quartzPoint(focus))
                try await Task.sleep(for: .milliseconds(60))
                try await self.clearFocusedField()
                try await self.pastePreservingClipboard(target.file.code)
            }
        }
    }

    // MARK: Testing

    func runTests(task: ScreenTask, context: CodingRunContext) async throws -> TestReport {
        let appState = context.appState
        var screen = try await snapshot(context)

        if task == .dsaCodeIDE, let run = CodeIDECalibrator.actionButton(.run, in: screen.lines, classification: screen.classification) {
            let before = resultText(screen)
            try await guardedClick(screen.quartzCenter(of: run), label: run, frame: screen, allowRepeatable: appState.autoRunSelfHeal)
            let runReport = try await waitForResult(changedFrom: before, timeout: Self.dsaRunTimeout, context: context)
            if runReport.status == .failed { return runReport }
            screen = try await snapshot(context)
        }

        guard let submit = CodeIDECalibrator.actionButton(.submit, in: screen.lines, classification: screen.classification) else {
            return TestReport(status: .unknown, failures: ["No per-question Submit button found"])
        }
        let before = resultText(screen)
        try await guardedClick(screen.quartzCenter(of: submit), label: submit, frame: screen, allowRepeatable: appState.autoRunSelfHeal)
        return try await waitForResult(
            changedFrom: before,
            timeout: task == .dsaCodeIDE ? Self.dsaSubmitTimeout : Self.webSubmitTimeout,
            context: context
        )
    }

    /// Text outside the editor (so code that mentions "error" is not read as a verdict).
    func resultText(_ screen: ScreenSnapshot) -> String {
        let editor = CodeIDECalibrator.editorRegion(for: screen.classification).insetBy(dx: 0.004, dy: 0.004)
        return screen.lines
            .filter { !editor.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }
            .sorted(by: CodeIDECalibrator.readingOrder)
            .map(\.text)
            .joined(separator: "\n")
    }

    func waitForResult(changedFrom before: String, timeout: Duration, context: CodingRunContext) async throws -> TestReport {
        let deadline = ContinuousClock.now + timeout
        var latest = TestReport(status: .unknown, failures: [])
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(500))
            try checkPauseAndMouseMove()
            let screen = try await snapshot(context)
            let text = resultText(screen)
            guard text != before else { continue }
            latest = TestResultParser.parse(text)
            if latest.status == .passed || latest.status == .failed { return latest }
        }
        return latest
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
