import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import SwiftUI

@MainActor
final class AutomationEngine: ObservableObject {
    enum AutomationAbort: Error {
        case manualMouseMove
        case protectedButtonDetected(String)
        case userPaused
        case cancelled
    }

    enum SessionState: String, Sendable, Equatable {
        case idle
        case running
        case paused
    }

    /// Pure, unit-testable state machine tracking cached `NavPlan`, question index, pause/resume, and duplicate loop breaking.
    struct SessionStateMachine: Sendable, Equatable {
        private(set) var navPlan: NavCalibrator.NavPlan?
        private(set) var state: SessionState = .idle
        private(set) var currentQuestionIndex: Int = 1
        private(set) var totalQuestions: Int?
        private(set) var questionsSolved: Int = 0
        private(set) var recentQuestionHashes: [String] = []
        private(set) var pausedReason: String?

        mutating func startSession(
            plan: NavCalibrator.NavPlan?,
            startingQuestion: Int,
            manualOverride: Int?,
            questionFrameTotal: Int?
        ) {
            navPlan = plan
            if let plan {
                let resolved = NavCalibrator.resolveTotalQuestions(
                    manualOverride: manualOverride,
                    questionFrameTotal: questionFrameTotal,
                    navPlan: plan
                )
                navPlan = plan.withTotalQuestions(resolved)
                totalQuestions = resolved
            } else {
                totalQuestions = (manualOverride ?? 0) > 0 ? manualOverride : questionFrameTotal
            }
            currentQuestionIndex = max(1, startingQuestion)
            questionsSolved = 0
            recentQuestionHashes = []
            pausedReason = nil
            state = .running
        }

        /// Adopts an on-screen `X/N` counter (the source of truth in mixed WEB DEV / CODING / QUIZ sessions).
        mutating func syncProgress(current: Int, total: Int, keepManualTotal: Bool) {
            guard current >= 1, total >= current else { return }
            if Self.shouldAdoptCounterPosition(current: current, total: total, tracked: currentQuestionIndex) {
                currentQuestionIndex = current
            }
            if !keepManualTotal {
                totalQuestions = total
                navPlan = navPlan?.withTotalQuestions(total)
            }
        }

        /// An on-screen `X/N` is a position (`< 2/19 >`) or an "answered" counter (`3/3`). Its total N is always
        /// adopted; its X only when it is a plausible position, so `3/3` never ends a run that is on question 1.
        nonisolated static func shouldAdoptCounterPosition(current: Int, total: Int, tracked: Int) -> Bool {
            if abs(current - tracked) <= 1 { return true }
            // Far from where we are and at the very end: almost certainly a completion counter.
            if current == total { return false }
            return current < total
        }

        mutating func resumeSession() {
            guard state == .paused else { return }
            pausedReason = nil
            state = .running
        }

        mutating func pauseSession(reason: String) {
            guard state == .running else { return }
            pausedReason = reason
            state = .paused
        }

        mutating func stopSession() {
            state = .idle
            pausedReason = nil
        }

        mutating func recordSolvedQuestion(normalizedText: String) {
            questionsSolved += 1
            let hash = Self.sha256Hex(normalizedText)
            if !normalizedText.isEmpty {
                recentQuestionHashes.append(hash)
                if recentQuestionHashes.count > 3 {
                    recentQuestionHashes.removeFirst(recentQuestionHashes.count - 3)
                }
            }
        }

        func isConsecutiveDuplicate(normalizedText: String) -> Bool {
            guard !normalizedText.isEmpty, let last = recentQuestionHashes.last else {
                return false
            }
            return Self.sha256Hex(normalizedText) == last
        }

        func shouldStopBeforeAdvancing(continuousCap: Int = AutomationEngine.continuousSafetyCap) -> String? {
            if let total = totalQuestions, currentQuestionIndex >= total {
                return "Quiz complete (\(currentQuestionIndex)/\(total) questions)"
            }
            if totalQuestions == nil && questionsSolved >= continuousCap {
                return "Quiz stopped at safety cap (\(continuousCap) questions)"
            }
            return nil
        }

        /// The index the current advance started from (nil when no advance is in flight).
        private(set) var advancingFromIndex: Int?

        /// Starts one advance. The target is always one past the question number actually visible on screen
        /// (falling back to the tracked index), so a retry can never increment twice.
        mutating func advanceIndex(visibleNumber: Int? = nil) -> NavCalibrator.ResolvedTarget? {
            let from = visibleNumber ?? currentQuestionIndex
            advancingFromIndex = from
            currentQuestionIndex = PageTransitionLock.nextTargetIndex(visibleNumber: visibleNumber, trackedIndex: currentQuestionIndex)
            return navPlan?.resolveTarget(forNextQuestion: currentQuestionIndex)
        }

        /// The page turn was verified; adopt the number shown on screen when there is one.
        mutating func commitAdvance(verifiedNumber: Int?) {
            if let verifiedNumber, verifiedNumber >= 1 {
                currentQuestionIndex = verifiedNumber
            }
            advancingFromIndex = nil
        }

        /// Undo an advance whose click never turned the page, so Resume retries the same question.
        mutating func revertAdvance() {
            currentQuestionIndex = max(1, advancingFromIndex ?? (currentQuestionIndex - 1))
            advancingFromIndex = nil
        }

        private static func sha256Hex(_ text: String) -> String {
            let digest = SHA256.hash(data: Data(text.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
    }

    /// Detects a real (hardware) mouse move during a run, ignoring OpticCue's own synthetic pointer actions.
    ///
    /// - Reference-counted: nested synthetic actions keep detection off until the outermost one ends.
    /// - After the last one ends, a grace window (400 ms) covers late-delivered events, and the baseline is
    ///   re-set to where the cursor actually is, so the synthetic jump reads as a 0 pt move.
    /// - A pause needs a move above 65 pt on two polls in a row (debounce against jitter).
    struct KillSwitchTracker: Sendable {
        var syntheticDepth: Int = 0
        var graceUntil: ContinuousClock.Instant?
        var expectedCursorPoint: CGPoint?
        /// Polls in a row that saw the cursor beyond the threshold.
        var consecutiveExceedances: Int = 0
        /// Settings › Automation › Pause on Mouse Move. Esc and ⌘⇧K always stop a run regardless.
        var isEnabled: Bool = true

        nonisolated static let requiredConsecutiveSamples = 2

        mutating func beginSyntheticWindow() {
            syntheticDepth += 1
            consecutiveExceedances = 0
        }

        mutating func endSyntheticWindow(
            restoredCursor: CGPoint?,
            now: ContinuousClock.Instant = .now,
            graceDuration: Duration = AutomationEngine.syntheticMoveGraceDuration
        ) {
            syntheticDepth = max(0, syntheticDepth - 1)
            if syntheticDepth == 0 {
                if let restoredCursor {
                    rebaseline(to: restoredCursor)
                }
                graceUntil = now + graceDuration
            }
        }

        /// Accept `point` as where the cursor is meant to be (no movement counted from here).
        mutating func rebaseline(to point: CGPoint?) {
            if let point { expectedCursorPoint = point }
            consecutiveExceedances = 0
        }

        /// Call on every poll. True only when the user moved the mouse: outside any synthetic window or grace,
        /// beyond the threshold, on `requiredConsecutiveSamples` polls in a row.
        mutating func evaluate(
            currentCursor: CGPoint?,
            now: ContinuousClock.Instant = .now,
            threshold: CGFloat = AutomationEngine.manualMoveThresholdPoints
        ) -> Bool {
            guard isEnabled, let current = currentCursor else { return false }
            if isSuppressed(at: now) {
                consecutiveExceedances = 0
                return false
            }
            guard let expected = expectedCursorPoint else {
                expectedCursorPoint = current
                return false
            }
            if hypot(current.x - expected.x, current.y - expected.y) > threshold {
                consecutiveExceedances += 1
                return consecutiveExceedances >= Self.requiredConsecutiveSamples
            }
            consecutiveExceedances = 0
            return false
        }

        func isSuppressed(at now: ContinuousClock.Instant = .now) -> Bool {
            if syntheticDepth > 0 {
                return true
            }
            if let graceUntil, now < graceUntil {
                return true
            }
            return false
        }

        func shouldAbort(
            currentCursor: CGPoint?,
            now: ContinuousClock.Instant = .now,
            threshold: CGFloat = AutomationEngine.manualMoveThresholdPoints
        ) -> Bool {
            guard !isSuppressed(at: now),
                  let expected = expectedCursorPoint,
                  let current = currentCursor
            else {
                return false
            }
            return hypot(current.x - expected.x, current.y - expected.y) > threshold
        }
    }

    struct PageTurnCheck: Sendable, Equatable {
        let turned: Bool
        let jaccardSimilarity: Double
        let hammingDistance: Int
    }

    nonisolated static let minimumConfidenceThreshold: Double = 0.70
    nonisolated static let manualMoveThresholdPoints: CGFloat = 65.0
    nonisolated static let syntheticMoveGraceDuration: Duration = .milliseconds(400)
    nonisolated static let postAnswerWaitDuration: Duration = .milliseconds(350)
    nonisolated static let multiSelectStaggerDuration: Duration = .milliseconds(180)
    nonisolated static let pageTurnPollInterval: Duration = .milliseconds(150)
    nonisolated static let pageTurnInitialTimeout: Duration = .milliseconds(2200)
    nonisolated static let pageTurnRetryTimeout: Duration = .milliseconds(1500)
    nonisolated static let pageTurnSettleDelay: Duration = .milliseconds(150)
    nonisolated static let pageSettlePollInterval: Duration = .milliseconds(200)
    nonisolated static let pageSettleMaxTimeout: Duration = .milliseconds(4000)
    nonisolated static let pageSettleMinChars: Int = 15
    nonisolated static let pageTurnJaccardThreshold: Double = 0.78
    nonisolated static let pageTurnHammingThreshold: Int = 6
    nonisolated static let continuousSafetyCap: Int = 100
    nonisolated static let clipboardRestoreDelay: Duration = .milliseconds(260)

    struct PasteboardSnapshot {
        let items: [[NSPasteboard.PasteboardType: Data]]

        static func capture(from pasteboard: NSPasteboard) -> PasteboardSnapshot {
            let capturedItems: [[NSPasteboard.PasteboardType: Data]] = (pasteboard.pasteboardItems ?? []).map { item in
                var dict: [NSPasteboard.PasteboardType: Data] = [:]
                for type in item.types {
                    if let data = item.data(forType: type) {
                        dict[type] = data
                    }
                }
                return dict
            }
            return PasteboardSnapshot(items: capturedItems)
        }

        func restore(to pasteboard: NSPasteboard) {
            pasteboard.clearContents()
            guard !items.isEmpty else { return }
            let restoredObjects: [NSPasteboardItem] = items.compactMap { entry in
                guard !entry.isEmpty else { return nil }
                let item = NSPasteboardItem()
                for (type, data) in entry {
                    item.setData(data, forType: type)
                }
                return item
            }
            if !restoredObjects.isEmpty {
                pasteboard.writeObjects(restoredObjects)
            }
        }
    }

    @Published private(set) var cachedNavPlan: NavCalibrator.NavPlan?
    @Published private(set) var stateMachine = SessionStateMachine()
    private var killSwitch = KillSwitchTracker()
    private var amberFlashDismissTask: Task<Void, Never>?
    private var pauseRequested = false

    /// Copilot "Apply" actions run outside the AutoPilot loop: start from a clean pause / kill-switch state.
    func prepareForManualAction() {
        pauseRequested = false
        killSwitch = KillSwitchTracker(
            syntheticDepth: 0,
            graceUntil: nil,
            expectedCursorPoint: AccessibilityHelper.currentMouseLocationQuartz()
        )
    }

    /// Copilot "Select Option": clicks the reviewed option row(s), with the same safety guard as AutoPilot.
    func copilotSelectOptions(_ highlightRects: [CGRect], questionQuartzRect: CGRect, allowSubmitClicks: Bool) async throws {
        prepareForManualAction()
        try await performAutoMCQClicks(highlightRects: highlightRects, inQuartzRect: questionQuartzRect, allowSubmitClicks: allowSubmitClicks)
    }

    func updateNavPlan(_ plan: NavCalibrator.NavPlan?) {
        cachedNavPlan = plan
    }

    func clearNavPlan() {
        cachedNavPlan = nil
        stateMachine.stopSession()
        pauseRequested = false
    }

    func requestPause(appState: AppState, reason: String = "Paused by user") {
        pauseRequested = true
        stateMachine.pauseSession(reason: reason)
        appState.isAutomationPaused = true
        appState.pausedReason = reason
        appState.isAutomationRunning = false
        appState.statusMessage = reason
        DiagnosticLog.shared.record(reason)
    }

    func cancelAmberFlash() {
        amberFlashDismissTask?.cancel()
        amberFlashDismissTask = nil
    }

    // MARK: - Main Auto Execution Loop

    func runLoop(
        startingQuestion: Int = 1,
        questionFrameTotal: Int? = nil,
        isResuming: Bool = false,
        maxSteps: Int? = nil,
        assistanceMode: AppState.AssistanceMode,
        appState: AppState,
        licenseManager: LicenseManager,
        quotaEngine: QuotaEngine,
        liveFrameBuffer: LiveFrameBuffer? = nil,
        answerCache: AnswerCache = .shared,
        captureTargetProvider: @escaping @MainActor () -> ScreenCaptureService.CaptureTarget?,
        waterfallSlotsProvider: @escaping @MainActor () -> [LLMRouter.SlotCandidate],
        onRequireRevalidation: @escaping @MainActor () async -> Bool,
        onShowTransientError: @escaping @MainActor (_ pill: String, _ status: String) -> Void,
        onScheduleAnswerDismiss: @escaping @MainActor () -> Void
    ) async {
        guard assistanceMode.isAutoMode else { return }

        pauseRequested = false
        killSwitch = KillSwitchTracker(
            syntheticDepth: 0,
            graceUntil: nil,
            expectedCursorPoint: AccessibilityHelper.currentMouseLocationQuartz()
        )
        killSwitch.isEnabled = appState.pauseOnMouseMove

        if isResuming && stateMachine.state == .paused {
            stateMachine.resumeSession()
        } else {
            stateMachine.startSession(
                plan: cachedNavPlan,
                startingQuestion: startingQuestion,
                manualOverride: appState.totalQuestionsOverride,
                questionFrameTotal: questionFrameTotal
            )
            if let updatedPlan = stateMachine.navPlan {
                cachedNavPlan = updatedPlan
            }
        }

        appState.isAutomationRunning = true
        appState.isAutomationPaused = false
        appState.pausedReason = nil
        appState.lowConfidenceFlashActive = false
        cancelAmberFlash()

        var stepsExecutedThisRun = 0

        appState.activeQuestionNumber = stateMachine.currentQuestionIndex
        appState.activeTotalQuestions = stateMachine.totalQuestions
        appState.activeModelDisplayName = AppState.friendlyModelDisplayName(
            waterfallSlotsProvider().first(where: { $0.isEnabled })?.modelName ?? appState.modelName
        )

        defer {
            appState.isAutomationRunning = false
            appState.isCapturing = false
            appState.isLoading = false
            appState.isRetrying = false
            appState.automationProgressText = nil
        }

        let allowed = await onRequireRevalidation()
        guard !Task.isCancelled else { return }
        guard allowed else {
            stateMachine.stopSession()
            onShowTransientError("Pro Required", "Pro license required for Auto modes")
            return
        }

        DiagnosticLog.shared.record(
            "\(isResuming ? "Resumed" : "Started") \(assistanceMode.displayName) at Q\(stateMachine.currentQuestionIndex)"
                + " (total=\(stateMachine.totalQuestions.map(String.init) ?? "auto"), maxSteps=\(maxSteps.map(String.init) ?? "all"))"
        )

        var circuitBreaker = RunCircuitBreaker()

        while !Task.isCancelled {
            do {
                try checkPauseAndMouseMove()

                guard AccessibilityHelper.isTrusted() else {
                    appState.accessibilityBannerVisible = true
                    stateMachine.stopSession()
                    onShowTransientError("Accessibility", "Accessibility permission required for Auto modes")
                    return
                }

                guard let target = captureTargetProvider() else {
                    appState.statusMessage = "Overlay hidden — open Setup Frame first"
                    stateMachine.stopSession()
                    return
                }

                let currentIndex = stateMachine.currentQuestionIndex
                let totalQuestions = stateMachine.totalQuestions
                appState.activeQuestionNumber = currentIndex
                appState.activeTotalQuestions = totalQuestions
                let progressLabel = totalQuestions.map { "Q\(currentIndex) / \($0)" } ?? "Q\(currentIndex)"

                appState.automationProgressText = "\(progressLabel) · Solving..."
                appState.isCapturing = true
                appState.isLoading = true
                appState.isRetrying = false
                appState.highlightRects = []
                appState.answerBadgeText = nil
                appState.errorBadgeText = nil
                appState.lowConfidenceFlashActive = false
                appState.statusMessage = "\(progressLabel): Capturing QuestionFrame..."

                // Never read a page that is still loading (first step, or after a resume).
                if stepsExecutedThisRun == 0 {
                    _ = try await waitForPageSettle(liveFrameBuffer: liveFrameBuffer, captureTargetProvider: captureTargetProvider)
                }
                var captured = try await captureLatest(liveFrameBuffer: liveFrameBuffer, target: target)
                try Task.checkCancellation()
                try checkPauseAndMouseMove()

                // Duplicate / Stuck Loop Breaker: check normalized OCR hash before calling AI API.
                let preSolveText = await recognizePlainText(in: captured.cgImage)
                let preSolveNormalized = AnswerCache.normalizeOCRText(preSolveText)
                if let trip = circuitBreaker.recordScreen(QuestionFingerprint.hash(preSolveNormalized)) {
                    pauseForLoopBreaker(reason: "Paused: \(trip.reason)", appState: appState)
                    DiagnosticLog.shared.record("Circuit breaker: \(trip.reason)")
                    return
                }
                if stateMachine.isConsecutiveDuplicate(normalizedText: preSolveNormalized) {
                    DiagnosticLog.shared.record("\(progressLabel): Duplicate question detected — attempting fallback advance")
                    // The page is still on the question we just answered. Aim at the one right after the number
                    // that is actually visible — never `tracked index + 1`, which skipped a question when the
                    // tracked index had already moved on.
                    let duplicatePrint = await transitionFingerprint(of: captured.cgImage)
                    let intendedNext = duplicatePrint.headerNumber.map { $0 + 1 } ?? currentIndex
                    if let fallbackNav = stateMachine.navPlan?.numberedPoint(for: intendedNext)
                        ?? stateMachine.navPlan?.fallbackNextPoint
                        ?? stateMachine.navPlan?.resolveTarget(forNextQuestion: intendedNext)?.point {
                        appState.statusMessage = "\(progressLabel): Duplicate screen — retrying advance..."
                        let lock = PageTransitionLock(advancingFromIndex: duplicatePrint.headerNumber ?? max(1, intendedNext - 1), before: duplicatePrint)
                        try await clickNavigationPoint(
                            fallbackNav,
                            allowSubmitClicks: appState.allowSubmitClicks
                        )
                        let retryVerdict = try await waitForLockedTransition(
                            lock,
                            preCroppedHash: Self.croppedDHash(of: captured.cgImage),
                            timeout: PageTransitionLock.timeout,
                            liveFrameBuffer: liveFrameBuffer,
                            captureTargetProvider: captureTargetProvider
                        )
                        if case .advanced(let verified) = retryVerdict {
                            stateMachine.commitAdvance(verifiedNumber: verified)
                            appState.activeQuestionNumber = stateMachine.currentQuestionIndex
                            _ = try await waitForPageSettle(
                                liveFrameBuffer: liveFrameBuffer,
                                captureTargetProvider: captureTargetProvider
                            )
                            captured = try await captureLatest(liveFrameBuffer: liveFrameBuffer, target: target)
                            let settledNormalized = AnswerCache.normalizeOCRText(
                                await recognizePlainText(in: captured.cgImage)
                            )
                            if stateMachine.isConsecutiveDuplicate(normalizedText: settledNormalized) {
                                pauseForLoopBreaker(
                                    reason: "Paused: Duplicate question detected",
                                    appState: appState
                                )
                                return
                            }
                        } else {
                            pauseForLoopBreaker(
                                reason: "Paused: Duplicate question detected",
                                appState: appState
                            )
                            return
                        }
                    } else {
                        pauseForLoopBreaker(
                            reason: "Paused: Duplicate question detected",
                            appState: appState
                        )
                        return
                    }
                }

                // Smart AutoPilot: classify the screen, follow the on-screen X/N counter, and route coding IDEs
                // to the read → write → run → self-heal workflow.
                let screenLines = await Self.screenLines(in: captured.cgImage)
                let classification = ScreenTaskClassifier.classify(screenLines)
                if let progress = ScreenTaskClassifier.parseSlashProgress(preSolveText),
                   progress.current != stateMachine.currentQuestionIndex || progress.total != stateMachine.totalQuestions {
                    stateMachine.syncProgress(
                        current: progress.current,
                        total: progress.total,
                        keepManualTotal: appState.totalQuestionsOverride != nil
                    )
                    appState.activeQuestionNumber = stateMachine.currentQuestionIndex
                    appState.activeTotalQuestions = stateMachine.totalQuestions
                }
                appState.activeTaskLabel = classification.task.displayName

                var solvedNormalized = preSolveNormalized
                var handledOutsideRouter = false

                if WorkflowEscalation.shouldEscalate(mode: assistanceMode, task: classification.task) {
                    handledOutsideRouter = true
                    // Auto-Input on a code workspace runs the full multi-file / DSA workflow, never a single paste.
                    appState.activeTaskLabel = WorkflowEscalation.pipelineLabel(mode: assistanceMode, task: classification.task)
                    if assistanceMode != .autoPilot {
                        CopilotEngine.shared.think("\(WorkflowEscalation.pipelineLabel(mode: assistanceMode, task: classification.task)) — using the full code workflow")
                    }
                    appState.lastCapture = captured
                    let snapshot = ScreenSnapshot(
                        capture: captured,
                        lines: screenLines,
                        classification: classification,
                        hash: Self.croppedDHash(of: captured.cgImage),
                        quartzRect: AccessibilityHelper.quartzRect(fromAppKitRect: captured.screenRect, primaryDisplayHeight: target.primaryDisplayHeight)
                    )
                    let outcome = try await runCodingTask(
                        initial: snapshot,
                        context: CodingRunContext(
                            target: target,
                            progressLabel: progressLabel,
                            appState: appState,
                            quotaEngine: quotaEngine,
                            slots: waterfallSlotsProvider(),
                            liveFrameBuffer: liveFrameBuffer,
                            captureTargetProvider: captureTargetProvider
                        )
                    )
                    try Task.checkCancellation()
                    appState.isCapturing = false
                    appState.isLoading = false
                    appState.isRetrying = false
                    let fileNames = outcome.solution?.files.map(\.filename).joined(separator: ", ") ?? "—"
                    appState.lastAnswerSummary = outcome.skipped ? outcome.summary : "\(classification.task.displayName) · \(outcome.summary)"
                    appState.lastReasoning = outcome.solution?.reasoning
                    appState.lastCitations = outcome.solution?.citations ?? []
                    appState.lastConfidence = outcome.bestFraction ?? (outcome.passed == true ? 1 : 0.7)
                    appState.lastLatencyMs = outcome.solution?.latencyMs
                    if let model = outcome.solution?.modelName, !model.isEmpty {
                        appState.activeModelDisplayName = AppState.friendlyModelDisplayName(model)
                    }
                    appState.appendSessionEntry(
                        AppState.SessionLogEntry(
                            questionNumber: stateMachine.currentQuestionIndex,
                            questionSnippet: String(classification.task.displayName + " · " + (screenLines.first?.text ?? "Question")).prefix(120).description,
                            pickedAnswers: outcome.skipped ? outcome.summary : "\(fileNames) · \(outcome.summary)",
                            reasoning: outcome.solution?.reasoning ?? outcome.summary,
                            confidence: outcome.bestFraction ?? 0.7,
                            providerName: outcome.solution?.providerName ?? "—",
                            modelName: outcome.solution?.modelName ?? "—",
                            latencyMs: outcome.solution?.latencyMs ?? 0,
                            citations: outcome.solution?.citations ?? [],
                            scoreProgression: outcome.scoreProgression,
                            fixesApplied: outcome.fixesApplied,
                            solutionExcerpt: outcome.solution?.files.map { "// \($0.filename)\n\($0.code)" }.joined(separator: "\n\n") ?? ""
                        )
                    )
                    DiagnosticLog.shared.record("\(progressLabel): \(classification.task.rawValue) → \(outcome.summary)")

                    // 100% gate: never move on from an exercise that is not fully passing.
                    if let pauseReason = outcome.pauseReason {
                        stateMachine.pauseSession(reason: pauseReason)
                        appState.isAutomationPaused = true
                        appState.pausedReason = pauseReason
                        appState.statusMessage = pauseReason
                        appState.automationProgressText = "\(progressLabel) · \(outcome.percent.map { "\($0)%" } ?? "paused")"
                        CopilotEngine.shared.presentCard(.failingChecks(
                            task: classification.task.displayName,
                            score: outcome.percent,
                            reason: pauseReason,
                            failures: outcome.remainingFailures
                        ))
                        return
                    }
                } else if appState.skipCompletedQuestions,
                          ScreenTaskClassifier.isAlreadyCompleted(screenLines, task: classification.task) {
                    handledOutsideRouter = true
                    appState.isCapturing = false
                    appState.isLoading = false
                    appState.statusMessage = "\(progressLabel): Already answered — skipping"
                    DiagnosticLog.shared.record("\(progressLabel): already completed — skipped without an AI call")
                }

                if !handledOutsideRouter {
                    appState.lastCapture = captured

                    let baseSlots = waterfallSlotsProvider()
                    // "Try Stronger Model" from the Copilot: one question on the strongest tier with verification.
                    let preferStrong = CopilotEngine.shared.preferStrongModelOnce
                    CopilotEngine.shared.preferStrongModelOnce = false
                    let slots: [LLMRouter.SlotCandidate]
                    if preferStrong {
                        slots = TaskModelRouter.route(baseSlots, tier: .coding)
                    } else if appState.smartTaskRouting && appState.accuracyPreset != .maxAccuracy {
                        slots = TaskModelRouter.route(baseSlots, tier: .fast)
                    } else {
                        slots = baseSlots
                    }
                    var routeConfig = LLMRouter.RouteRequestConfig(
                        assistanceMode: assistanceMode,
                        groundingMode: appState.groundingMode,
                        fullRowHighlight: appState.fullRowHighlight,
                        enableLowConfidenceVerification: preferStrong || appState.accuracyPreset == .maxAccuracy,
                        slots: slots,
                        hybridMode: appState.hybridMode,
                        localSlot: appState.localSlotCandidate
                    )
                    routeConfig.extraHint = CopilotEngine.shared.pendingHint
                    CopilotEngine.shared.pendingHint = nil
                    CopilotEngine.shared.think("\(progressLabel): reading the question\(preferStrong ? " (strongest model)" : "")...")

                    let result = try await LLMRouter.solveAndGround(
                        image: captured.cgImage,
                        config: routeConfig,
                        quotaEngine: quotaEngine,
                        answerCache: answerCache
                    ) { message in
                        await MainActor.run {
                            guard !Task.isCancelled else { return }
                            appState.isRetrying = true
                            appState.lastFailoverNotice = message.contains("Failover") ? message : appState.lastFailoverNotice
                            appState.statusMessage = "\(progressLabel): \(message)"
                        }
                    }
                    try Task.checkCancellation()
                    try checkPauseAndMouseMove()

                    appState.isCapturing = false
                    appState.isLoading = false
                    appState.isRetrying = false
                    appState.lastReasoning = result.reasoning
                    appState.lastCitations = result.citations
                    appState.lastAnswerSummary = result.optionsSummary
                    appState.lastConfidence = result.confidence
                    appState.lastLatencyMs = result.latencyMs
                    appState.lastFailoverNotice = result.failoverNotice
                    if let servedModel = result.servedModelName, !servedModel.isEmpty {
                        appState.activeModelDisplayName = AppState.friendlyModelDisplayName(servedModel)
                    }

                    appState.appendSessionEntry(
                        AppState.SessionLogEntry(
                            questionNumber: currentIndex,
                            questionSnippet: result.questionSnippet ?? "Question \(currentIndex)",
                            pickedAnswers: result.optionsSummary ?? "—",
                            reasoning: result.reasoning ?? "No reasoning provided",
                            confidence: result.confidence,
                            providerName: result.servedProviderName ?? appState.provider.shortName,
                            modelName: result.servedModelName ?? appState.modelName,
                            latencyMs: result.latencyMs ?? 0,
                            citations: result.citations
                        )
                    )

                    // Low-confidence safety guardrail (< 0.70): highlight amber & pause for manual verification.
                    if result.confidence < Self.minimumConfidenceThreshold {
                        let pct = Int((result.confidence * 100).rounded())
                        let reason = "Paused: Low confidence (\(pct)%) — verify highlighted answer"
                        CopilotEngine.shared.presentCard(.lowConfidenceAnswer(
                            question: result.questionSnippet ?? "Question \(currentIndex)",
                            picked: result.optionsSummary ?? "—",
                            confidence: result.confidence,
                            reasoning: result.reasoning ?? ""
                        ))
                        triggerManualReviewPause(
                            result: result,
                            reason: reason,
                            appState: appState,
                            onScheduleAnswerDismiss: onScheduleAnswerDismiss
                        )
                        return
                    }

                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        appState.highlightRects = result.highlightRects
                        appState.answerBadgeText = result.badgeText
                    }

                    let questionQuartzRect = AccessibilityHelper.quartzRect(
                        fromAppKitRect: captured.screenRect,
                        primaryDisplayHeight: target.primaryDisplayHeight
                    )

                    let effectiveExecution = resolveExecutionAction(
                        assistanceMode: assistanceMode,
                        solvedMode: result.solvedMode
                    )

                    switch effectiveExecution {
                    case .mcq:
                        guard !result.highlightRects.isEmpty else {
                            triggerManualReviewPause(
                                result: result,
                                reason: "Paused: No option box grounded",
                                appState: appState,
                                onScheduleAnswerDismiss: onScheduleAnswerDismiss
                            )
                            return
                        }
                        appState.automationProgressText = "\(progressLabel) · Clicking..."
                        appState.statusMessage = "\(progressLabel): Selecting \(result.optionsSummary ?? "option")"
                        try await performAutoMCQClicks(
                            highlightRects: result.highlightRects,
                            inQuartzRect: questionQuartzRect,
                            allowSubmitClicks: appState.allowSubmitClicks
                        )
                        // Confirm the click registered (the row's pixels changed) before anything advances.
                        try await verifyOptionSelection(
                            highlightRects: result.highlightRects,
                            before: captured.cgImage,
                            inQuartzRect: questionQuartzRect,
                            progressLabel: progressLabel,
                            appState: appState,
                            liveFrameBuffer: liveFrameBuffer,
                            target: target
                        )

                    case .textInput:
                        let textToEnter = (result.inputText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                            ? result.inputText!.trimmingCharacters(in: .whitespacesAndNewlines)
                            : (result.optionsSummary ?? "")
                        guard !textToEnter.isEmpty else {
                            triggerManualReviewPause(
                                result: result,
                                reason: "Paused: Empty input answer",
                                appState: appState,
                                onScheduleAnswerDismiss: onScheduleAnswerDismiss
                            )
                            return
                        }

                        guard let fieldPoint = resolveInputFieldPoint(
                            result: result,
                            pin: appState.inputPinNormalized,
                            inQuartzRect: questionQuartzRect
                        ) else {
                            triggerManualReviewPause(
                                result: result,
                                reason: "Paused: Input field not found",
                                appState: appState,
                                onScheduleAnswerDismiss: onScheduleAnswerDismiss
                            )
                            return
                        }

                        appState.automationProgressText = "\(progressLabel) · Typing..."
                        appState.statusMessage = "\(progressLabel): Entering answer"
                        try await performAutoInput(
                            text: textToEnter,
                            fieldPoint: fieldPoint,
                            isUserPinned: appState.inputPinNormalized != nil,
                            simulateKeystrokes: appState.simulateKeystrokes,
                            allowSubmitClicks: appState.allowSubmitClicks
                        )

                        // 100% gate for input exercises that have their own Check / Submit button.
                        if assistanceMode == .autoPilot, classification.task == .singleInput, appState.autoRunSelfHeal {
                            let check = try await checkSingleInputSubmission(context: CodingRunContext(
                                target: target,
                                progressLabel: progressLabel,
                                appState: appState,
                                quotaEngine: quotaEngine,
                                slots: waterfallSlotsProvider(),
                                liveFrameBuffer: liveFrameBuffer,
                                captureTargetProvider: captureTargetProvider
                            ))
                            if check.applies, let evaluation = check.evaluation, !evaluation.isPerfect {
                                let score = evaluation.percent.map { "\($0)%" } ?? evaluation.report.failureKind ?? "not passed"
                                let reason = "Paused: answer checked as \(score) — not moving on"
                                CopilotEngine.shared.presentCard(.failingChecks(
                                    task: classification.task.displayName,
                                    score: evaluation.percent,
                                    reason: reason,
                                    failures: check.failures
                                ))
                                stateMachine.pauseSession(reason: reason)
                                appState.isAutomationPaused = true
                                appState.pausedReason = reason
                                appState.statusMessage = reason
                                return
                            }
                        }
                    }
                    solvedNormalized = result.ocrNormalizedText ?? preSolveNormalized
                }

                stateMachine.recordSolvedQuestion(normalizedText: solvedNormalized)
                stepsExecutedThisRun += 1

                try Task.checkCancellation()
                try await Task.sleep(for: Self.postAnswerWaitDuration)
                try Task.checkCancellation()
                try checkPauseAndMouseMove()

                if let completionStatus = stateMachine.shouldStopBeforeAdvancing() {
                    stateMachine.stopSession()
                    appState.statusMessage = completionStatus
                    DiagnosticLog.shared.record(completionStatus)
                    onScheduleAnswerDismiss()
                    return
                }

                guard let preTurnTarget = captureTargetProvider() else {
                    stateMachine.stopSession()
                    appState.statusMessage = "Overlay hidden — stopped"
                    return
                }

                // Snapshot (question number, stem, stem hash) BEFORE clicking Next / a number.
                let preClickSnapshot: LiveFrameBuffer.StreamSnapshot?
                let preClickCapture: ScreenCaptureService.CapturedImage
                if let liveFrameBuffer, liveFrameBuffer.isActive,
                   let snapshot = liveFrameBuffer.latestFrameSnapshot() {
                    preClickSnapshot = snapshot
                    preClickCapture = snapshot.capturedImage
                } else {
                    preClickSnapshot = nil
                    preClickCapture = try await ScreenCaptureService.capture(preTurnTarget)
                }
                let preCroppedHash = Self.croppedDHash(of: preClickCapture.cgImage)
                let preOCRText = await recognizePlainText(in: preClickCapture.cgImage)
                let preFingerprint = await transitionFingerprint(of: preClickCapture.cgImage)

                guard let resolvedNav = stateMachine.advanceIndex(visibleNumber: preFingerprint.headerNumber) else {
                    stateMachine.stopSession()
                    appState.statusMessage = "Quiz complete (reached end of navigation bar)"
                    DiagnosticLog.shared.record("Reached end of navigation bar")
                    onScheduleAnswerDismiss()
                    return
                }

                let nextIndex = stateMachine.currentQuestionIndex
                let advancingFrom = stateMachine.advancingFromIndex ?? currentIndex
                appState.activeQuestionNumber = nextIndex
                let lock = PageTransitionLock(advancingFromIndex: advancingFrom, before: preFingerprint)

                print(
                    "[OpticCue][Auto] Advance Q\(advancingFrom) -> Q\(nextIndex) "
                        + "| navMode=\(resolvedNav.modeDescription) "
                        + "| target=(\(String(format: "%.1f", resolvedNav.point.x)), \(String(format: "%.1f", resolvedNav.point.y))) "
                        + "| header=\(preFingerprint.headerNumber.map(String.init) ?? "-") stem=\(preFingerprint.stemHash)"
                )

                appState.automationProgressText = "\(progressLabel) → Q\(nextIndex)..."
                appState.statusMessage = "\(progressLabel): Advancing to Q\(nextIndex)..."
                // Escalation ladder: activated click -> re-activated click -> AXPress -> '>' chevron.
                // One lock covers the whole ladder: every retry first re-checks a fresh frame, so a slow page
                // that already turned is never clicked again.
                let verdict = try await advanceWithEscalation(
                    lock: lock,
                    primaryPoint: resolvedNav.point,
                    chevronPoint: stateMachine.navPlan?.fallbackNextPoint,
                    preOCRText: preOCRText,
                    preCroppedHash: preCroppedHash,
                    initialSequence: preClickSnapshot?.sequence,
                    progressLabel: progressLabel,
                    appState: appState,
                    liveFrameBuffer: liveFrameBuffer,
                    captureTargetProvider: captureTargetProvider
                )
                print("[OpticCue][Auto] PageTurn Q\(advancingFrom) -> Q\(nextIndex) | verdict=\(verdict)")

                switch verdict {
                case .advanced(let verified):
                    stateMachine.commitAdvance(verifiedNumber: verified)
                    appState.activeQuestionNumber = stateMachine.currentQuestionIndex

                case .skippedAhead(let from, let to):
                    DiagnosticLog.shared.record("Warning: question number jumped \(from) → \(to) (expected \(from + 1))")
                    let recovered = try await recoverSkippedQuestion(
                        intended: from + 1,
                        landedOn: to,
                        progressLabel: progressLabel,
                        appState: appState,
                        liveFrameBuffer: liveFrameBuffer,
                        captureTargetProvider: captureTargetProvider
                    )
                    if !recovered {
                        stateMachine.commitAdvance(verifiedNumber: to)
                        appState.activeQuestionNumber = to
                        let reason = "Paused: jumped from Q\(from) to Q\(to) — Q\(from + 1) may be unanswered"
                        stateMachine.pauseSession(reason: reason)
                        appState.isAutomationPaused = true
                        appState.pausedReason = reason
                        appState.statusMessage = reason
                        return
                    }
                    stateMachine.commitAdvance(verifiedNumber: from + 1)
                    appState.activeQuestionNumber = from + 1

                case .wentBack(let to):
                    stateMachine.commitAdvance(verifiedNumber: to)
                    appState.activeQuestionNumber = to
                    let reason = "Paused: page moved back to Q\(to) — check the NavFrame"
                    stateMachine.pauseSession(reason: reason)
                    appState.isAutomationPaused = true
                    appState.pausedReason = reason
                    appState.statusMessage = reason
                    DiagnosticLog.shared.record(reason)
                    return

                case .unchanged:
                    // Never claim "complete" when the click simply failed: pause with the exact reason and target.
                    let target = String(format: "(%.0f, %.0f)", resolvedNav.point.x, resolvedNav.point.y)
                    let reason = "Paused: Q\(advancingFrom) did not advance after all retries — check NavFrame target \(target)"
                    stateMachine.revertAdvance()
                    appState.activeQuestionNumber = stateMachine.currentQuestionIndex
                    stateMachine.pauseSession(reason: reason)
                    appState.isAutomationPaused = true
                    appState.pausedReason = reason
                    appState.statusMessage = reason
                    appState.automationProgressText = "\(progressLabel) · stuck at \(target)"
                    DiagnosticLog.shared.record(reason + " | mode=\(resolvedNav.modeDescription)")
                    return
                }

                // Wait for page transition / loading spinners to settle (2 stable frames 200ms apart, >= 15 OCR chars).
                appState.statusMessage = "Q\(stateMachine.currentQuestionIndex): Waiting for page to settle..."
                _ = try await waitForPageSettle(
                    liveFrameBuffer: liveFrameBuffer,
                    captureTargetProvider: captureTargetProvider
                )

                circuitBreaker.recordSuccess()

                if let maxSteps, stepsExecutedThisRun >= maxSteps {
                    let msg = "Step complete — ready for Q\(stateMachine.currentQuestionIndex)"
                    stateMachine.pauseSession(reason: msg)
                    appState.isAutomationPaused = true
                    appState.pausedReason = msg
                    appState.statusMessage = msg
                    DiagnosticLog.shared.record(msg)
                    return
                }
            } catch AutomationAbort.protectedButtonDetected(let keyword) {
                let reason = "Paused: Protected button detected (\(keyword))"
                stateMachine.pauseSession(reason: reason)
                appState.isAutomationPaused = true
                appState.pausedReason = reason
                appState.statusMessage = reason
                DiagnosticLog.shared.record(reason)
                return
            } catch AutomationAbort.userPaused {
                let reason = appState.pausedReason ?? "Paused by user"
                stateMachine.pauseSession(reason: reason)
                appState.isAutomationPaused = true
                appState.pausedReason = reason
                appState.statusMessage = reason
                return
            } catch AutomationAbort.manualMouseMove {
                stateMachine.pauseSession(reason: "Paused (Manual Move)")
                appState.isAutomationPaused = true
                appState.pausedReason = "Paused (Manual Move)"
                appState.statusMessage = "Paused (Manual Move)"
                DiagnosticLog.shared.record("Paused (Manual Move > \(Int(Self.manualMoveThresholdPoints))pt on 2 polls)")
                return
            } catch AutomationAbort.cancelled, is CancellationError {
                return
            } catch {
                // Transient failures (network, a slow model, an editor popup) get up to 3 tries in a row.
                if circuitBreaker.recordFailure() == nil, !Task.isCancelled {
                    let attempt = circuitBreaker.consecutiveFailures
                    appState.statusMessage = "Retrying after an error (\(attempt)/\(RunCircuitBreaker.limit)): \(error.localizedDescription)"
                    CopilotEngine.shared.think("Error: \(error.localizedDescription) — retrying (\(attempt)/\(RunCircuitBreaker.limit))")
                    DiagnosticLog.shared.record("Auto Error (retrying \(attempt)/\(RunCircuitBreaker.limit)): \(error.localizedDescription)")
                    try? await Task.sleep(for: .seconds(Double(attempt)))
                    continue
                }
                stateMachine.pauseSession(reason: "Paused: \(error.localizedDescription)")
                appState.isAutomationPaused = true
                appState.pausedReason = "Paused: \(error.localizedDescription)"
                onShowTransientError("Auto Error", error.localizedDescription)
                DiagnosticLog.shared.record("Auto Error: \(error.localizedDescription)")
                return
            }
        }
    }

    // MARK: - Execution Primitives, Destructive Guard & Synthetic Pointer Window

    private enum ExecutionKind {
        case mcq
        case textInput
    }

    private func resolveExecutionAction(
        assistanceMode: AppState.AssistanceMode,
        solvedMode: LLMClient.SolvedQuestionMode
    ) -> ExecutionKind {
        switch assistanceMode {
        case .highlighter, .autoMCQ:
            return .mcq
        case .autoInput:
            return .textInput
        case .autoPilot:
            return solvedMode == .textInput ? .textInput : .mcq
        }
    }

    private func verifySafeClickTarget(_ point: CGPoint, allowSubmitClicks: Bool) async throws {
        guard !allowSubmitClicks else { return }
        if let protectedKeyword = await NavCalibrator.inspectQuartzCoordinateForDestructiveButton(point) {
            throw AutomationAbort.protectedButtonDetected(protectedKeyword)
        }
    }

    /// Same as `withSyntheticPointerWindow(_:)`, returning the operation's value.
    func withSyntheticPointerWindow<T>(returning operation: () async throws -> T) async throws -> T {
        var value: T?
        try await withSyntheticPointerWindow {
            value = try await operation()
        }
        guard let value else { throw CancellationError() }
        return value
    }

    func withSyntheticPointerWindow(
        _ operation: () async throws -> Void
    ) async throws {
        try await withSyntheticPointerAction(graceMs: 400, operation)
    }

    /// Wraps every synthetic pointer operation (clicks, hover warps, scroll-wheel ticks, cursor restore).
    /// Manual-move detection is off inside it and for `graceMs` after the outermost one ends; on exit the
    /// baseline is re-set to the cursor's actual position so the synthetic jump never reads as a user move.
    func withSyntheticPointerAction(
        graceMs: Int = 400,
        _ operation: () async throws -> Void
    ) async throws {
        try checkPauseAndMouseMove()
        let savedCursor = AccessibilityHelper.currentMouseLocationQuartz()
        killSwitch.beginSyntheticWindow()
        let restoreOwnWindows = AccessibilityHelper.makeOwnWindowsClickThrough()
        defer { restoreOwnWindows() }
        do {
            try await operation()
            try await restoreSyntheticCursor(to: savedCursor)
            killSwitch.endSyntheticWindow(
                restoredCursor: AccessibilityHelper.currentMouseLocationQuartz() ?? savedCursor,
                graceDuration: .milliseconds(graceMs)
            )
        } catch {
            if let savedCursor {
                AccessibilityHelper.restoreCursor(to: savedCursor)
            }
            killSwitch.endSyntheticWindow(
                restoredCursor: AccessibilityHelper.currentMouseLocationQuartz() ?? savedCursor,
                graceDuration: .milliseconds(graceMs)
            )
            throw error
        }
    }

    private func performAutoMCQClicks(
        highlightRects: [CGRect],
        inQuartzRect questionQuartzRect: CGRect,
        allowSubmitClicks: Bool
    ) async throws {
        // Pre-validate every option target against the destructive button guard before moving cursor.
        var targetPoints: [CGPoint] = []
        for normRect in highlightRects {
            guard let clamped = OverlayView.validNormalizedRect(normRect) else { continue }
            // Safe interior of the option row (left part of the text), away from edges, scrollbars and links.
            let safe = OptionRowGrounding.safeClickPoint(for: .init(label: nil, text: "", rect: clamped))
            let point = CGPoint(
                x: questionQuartzRect.minX + questionQuartzRect.width * min(max(safe.x, clamped.minX + 0.005), clamped.maxX - 0.005),
                y: questionQuartzRect.minY + questionQuartzRect.height * safe.y
            )
            try await verifySafeClickTarget(point, allowSubmitClicks: allowSubmitClicks)
            targetPoints.append(point)
        }
        guard !targetPoints.isEmpty else { return }

        try await withSyntheticPointerWindow {
            for (index, point) in targetPoints.enumerated() {
                try Task.checkCancellation()
                if index == 0 {
                    try await AccessibilityHelper.postActivatedLeftClick(at: point)
                } else {
                    try await AccessibilityHelper.postLeftClick(at: point)
                }

                if index + 1 < targetPoints.count {
                    try await Task.sleep(for: Self.multiSelectStaggerDuration)
                }
            }
        }
    }

    private func resolveInputFieldPoint(
        result: LLMClient.GroundingResult,
        pin: CGPoint?,
        inQuartzRect questionQuartzRect: CGRect
    ) -> CGPoint? {
        // 1. User-placed purple InputPin always wins.
        if let pin {
            return CGPoint(
                x: questionQuartzRect.minX + questionQuartzRect.width * pin.x,
                y: questionQuartzRect.minY + questionQuartzRect.height * pin.y
            )
        }
        // 2. Accessibility discovery of AXTextField / AXTextArea inside QuestionFrame.
        if let axCenter = AccessibilityHelper.findEditableTextFieldCenter(insideQuartzRect: questionQuartzRect) {
            return axCenter
        }
        // 3. Model-grounded input box, then first highlight.
        if let inputBox = result.inputBoxRect,
           let clamped = OverlayView.validNormalizedRect(inputBox) {
            return AccessibilityHelper.quartzScreenPoint(
                forNormalizedTopLeftRect: clamped,
                insideQuartzRect: questionQuartzRect
            )
        }
        if let firstHighlight = result.highlightRects.first,
           let clamped = OverlayView.validNormalizedRect(firstHighlight) {
            return AccessibilityHelper.quartzScreenPoint(
                forNormalizedTopLeftRect: clamped,
                insideQuartzRect: questionQuartzRect
            )
        }
        // 4. Last resort: answer boxes sit below the stem, so aim at the lower-centre of QuestionFrame.
        //    performAutoInput still refuses to type unless an editable field actually takes focus there.
        return Self.lowerCenterFallbackPoint(in: questionQuartzRect)
    }

    nonisolated static func lowerCenterFallbackPoint(in quartzRect: CGRect) -> CGPoint? {
        guard quartzRect.width > 0, quartzRect.height > 0 else { return nil }
        return CGPoint(x: quartzRect.midX, y: quartzRect.minY + quartzRect.height * 0.78)
    }

    /// One step of simulated typing. Kept pure so the chunking rules are unit-testable.
    enum KeystrokeStep: Equatable, Sendable {
        case text(String)
        case key(virtualKey: CGKeyCode, shift: Bool)
    }

    /// Splits an answer into per-character Unicode steps; newline → Return (Shift+Return in multi-line fields so
    /// chat-style boxes don't submit, a space in single-line fields), tab → Tab key.
    nonisolated static func keystrokePlan(for text: String, singleLine: Bool) -> [KeystrokeStep] {
        var steps: [KeystrokeStep] = []
        for character in text {
            switch character {
            case "\n", "\r", "\r\n":
                steps.append(singleLine ? .text(" ") : .key(virtualKey: 0x24, shift: true))
            case "\t":
                steps.append(.key(virtualKey: 0x30, shift: false))
            default:
                steps.append(.text(String(character)))
            }
        }
        return steps
    }

    struct AutoInputError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private func performAutoInput(
        text: String,
        fieldPoint: CGPoint,
        isUserPinned: Bool,
        simulateKeystrokes: Bool,
        allowSubmitClicks: Bool
    ) async throws {
        try await verifySafeClickTarget(fieldPoint, allowSubmitClicks: allowSubmitClicks)

        try await withSyntheticPointerWindow {
            // Activate the owning app first: editors ignore keystrokes sent to a background window.
            try await AccessibilityHelper.postActivatedLeftClick(at: fieldPoint)
            try await Task.sleep(for: .milliseconds(80))
            try Task.checkCancellation()

            if !AccessibilityHelper.focusedElementIsEditable() {
                if let element = AccessibilityHelper.editableElement(atQuartzPoint: fieldPoint) {
                    AccessibilityHelper.focus(element)
                    try await Task.sleep(for: .milliseconds(50))
                }
                if !AccessibilityHelper.focusedElementIsEditable() {
                    try await AccessibilityHelper.postLeftClick(at: fieldPoint)
                    try await Task.sleep(for: .milliseconds(80))
                }
            }
            // Without a confirmed text focus, Cmd+A / Backspace would act on the page itself.
            // A user-placed pin is trusted even when the app exposes no AX text role.
            guard isUserPinned || AccessibilityHelper.focusedElementIsEditable() else {
                throw AutoInputError(message: "Input field did not take focus — place the purple Input Pin on it in Setup Mode")
            }

            try await clearFocusedField()

            if simulateKeystrokes {
                try await typeUnicode(text)
            } else {
                try await pastePreservingClipboard(text)
                if !Self.focusedValueContains(text) {
                    DiagnosticLog.shared.record("Auto-Input: paste not reflected in field — falling back to keystrokes")
                    try await clearFocusedField()
                    try await typeUnicode(text)
                }
            }

            if !Self.focusedValueContains(text) {
                DiagnosticLog.shared.record("Auto-Input: could not read back the entered text (field may hide its value)")
            }
        }
    }

    func clearFocusedField() async throws {
        try await AccessibilityHelper.postKeyCombo(virtualKey: 0x00, flags: .maskCommand) // Cmd+A
        try await Task.sleep(for: .milliseconds(30))
        try await AccessibilityHelper.postKeyCombo(virtualKey: 0x33) // Backspace
        try await Task.sleep(for: .milliseconds(30))
    }

    /// Layout-independent typing via `keyboardSetUnicodeString`, one grapheme per event.
    private func typeUnicode(_ text: String) async throws {
        let isSingleLine = !AccessibilityHelper.focusedElementIsMultiline()
        for step in Self.keystrokePlan(for: text, singleLine: isSingleLine) {
            try Task.checkCancellation()
            switch step {
            case .text(let chunk):
                try await AccessibilityHelper.postUnicodeCharacter(chunk)
            case .key(let virtualKey, let shift):
                try await AccessibilityHelper.postKeyCombo(virtualKey: virtualKey, flags: shift ? .maskShift : [])
            }
            // 15–30ms human-like jitter keeps rate-limited editors (Monaco, CodeMirror) from dropping characters.
            try await Task.sleep(for: .milliseconds(Int.random(in: 15...30)))
        }
    }

    func pastePreservingClipboard(_ text: String) async throws {
        let pasteboard = NSPasteboard.general
        let snapshot = PasteboardSnapshot.capture(from: pasteboard)
        defer { snapshot.restore(to: pasteboard) }

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        try await Task.sleep(for: .milliseconds(50))
        try await AccessibilityHelper.postKeyCombo(virtualKey: 0x09, flags: .maskCommand) // Cmd+V
        // Electron/Chromium read the pasteboard asynchronously; restore only after it has been consumed.
        try await Task.sleep(for: Self.clipboardRestoreDelay)
    }

    /// True when the focused field's value is unreadable (cannot verify) or contains the answer.
    private static func focusedValueContains(_ text: String) -> Bool {
        guard let value = AccessibilityHelper.focusedElementValue() else { return true }
        func squash(_ s: String) -> String {
            s.lowercased().filter { !$0.isWhitespace }
        }
        let needle = String(squash(text).prefix(24))
        return needle.isEmpty || squash(value).contains(needle)
    }

    private enum AdvanceRung: String {
        case activatedClick = "activated click"
        case reactivatedClick = "re-activated click"
        case accessibilityPress = "AXPress"
        case chevronClick = "'>' chevron click"
    }

    /// Fast OCR fingerprint of the question on screen (same OCR level before and after, so stems compare fairly).
    func transitionFingerprint(of image: CGImage) async -> QuestionFingerprint {
        let lines = (try? await VisionOCRService.recognizeLines(in: image, recognitionLevel: .fast, usesLanguageCorrection: false)) ?? []
        return QuestionFingerprint(lines: lines.map(ScreenLine.init))
    }

    private func freshImage(
        liveFrameBuffer: LiveFrameBuffer?,
        captureTargetProvider: @escaping @MainActor () -> ScreenCaptureService.CaptureTarget?
    ) async throws -> CGImage? {
        if let liveFrameBuffer, liveFrameBuffer.isActive, let snapshot = liveFrameBuffer.latestFrameSnapshot() {
            return snapshot.capturedImage.cgImage
        }
        guard let target = captureTargetProvider() else { return nil }
        return try await ScreenCaptureService.capture(target).cgImage
    }

    /// Polls every 150 ms (up to `timeout`) and returns as soon as the question number goes up or the stem
    /// changes. Screens with no readable stem or number fall back to the visual (dHash) signal.
    func waitForLockedTransition(
        _ lock: PageTransitionLock,
        preCroppedHash: UInt64,
        timeout: Duration,
        liveFrameBuffer: LiveFrameBuffer?,
        captureTargetProvider: @escaping @MainActor () -> ScreenCaptureService.CaptureTarget?
    ) async throws -> PageTransitionLock.Verdict {
        let textless = lock.before.normalizedStem.isEmpty && lock.before.headerNumber == nil
        let deadline = ContinuousClock.now + timeout
        var lastHash: UInt64?
        while !Task.isCancelled {
            try await Task.sleep(for: PageTransitionLock.pollInterval)
            try Task.checkCancellation()
            try checkPauseAndMouseMove()
            let isFinal = ContinuousClock.now >= deadline
            guard let image = try await freshImage(liveFrameBuffer: liveFrameBuffer, captureTargetProvider: captureTargetProvider) else {
                return .unchanged
            }
            let hash = Self.croppedDHash(of: image)
            if textless {
                if Self.hammingDistance(preCroppedHash, hash) >= Self.pageTurnHammingThreshold {
                    try await Task.sleep(for: Self.pageTurnSettleDelay)
                    return .advanced(verifiedNumber: nil)
                }
            } else if lastHash != hash || isFinal {
                // OCR only when the frame actually changed (or on the final poll).
                lastHash = hash
                let verdict = lock.evaluate(await transitionFingerprint(of: image))
                if verdict != .unchanged {
                    try await Task.sleep(for: Self.pageTurnSettleDelay)
                    return verdict
                }
            }
            if isFinal { return .unchanged }
        }
        throw CancellationError()
    }

    private func advanceWithEscalation(
        lock: PageTransitionLock,
        primaryPoint: CGPoint,
        chevronPoint: CGPoint?,
        preOCRText: String,
        preCroppedHash: UInt64,
        initialSequence: UInt64?,
        progressLabel: String,
        appState: AppState,
        liveFrameBuffer: LiveFrameBuffer?,
        captureTargetProvider: @escaping @MainActor () -> ScreenCaptureService.CaptureTarget?
    ) async throws -> PageTransitionLock.Verdict {
        var rungs: [AdvanceRung] = [.activatedClick, .reactivatedClick, .accessibilityPress]
        if let chevronPoint, hypot(chevronPoint.x - primaryPoint.x, chevronPoint.y - primaryPoint.y) > 6 {
            rungs.append(.chevronClick)
        }

        for (attempt, rung) in rungs.enumerated() {
            try Task.checkCancellation()
            try checkPauseAndMouseMove()
            if attempt > 0 {
                // Never fire a blind retry: a slow page may have turned after the wait window closed.
                if let image = try await freshImage(liveFrameBuffer: liveFrameBuffer, captureTargetProvider: captureTargetProvider) {
                    let late: PageTransitionLock.Verdict
                    if lock.before.normalizedStem.isEmpty && lock.before.headerNumber == nil {
                        late = Self.hammingDistance(preCroppedHash, Self.croppedDHash(of: image)) >= Self.pageTurnHammingThreshold
                            ? .advanced(verifiedNumber: nil) : .unchanged
                    } else {
                        late = lock.evaluate(await transitionFingerprint(of: image))
                    }
                    if late != .unchanged {
                        DiagnosticLog.shared.record("\(progressLabel): page turned late — retry cancelled")
                        return late
                    }
                }
                appState.statusMessage = "\(progressLabel): Page unchanged — retrying (\(rung.rawValue))..."
            }

            switch rung {
            case .activatedClick, .reactivatedClick:
                try await clickNavigationPoint(primaryPoint, allowSubmitClicks: appState.allowSubmitClicks)
            case .accessibilityPress:
                try await verifySafeClickTarget(primaryPoint, allowSubmitClicks: appState.allowSubmitClicks)
                await AccessibilityHelper.activateOwningApplication(atQuartzPoint: primaryPoint)
                if !AccessibilityHelper.pressAccessibilityElement(atQuartzPoint: primaryPoint) {
                    DiagnosticLog.shared.record("\(progressLabel): AXPress unavailable at nav target")
                    continue
                }
            case .chevronClick:
                guard let chevronPoint else { continue }
                try await clickNavigationPoint(chevronPoint, allowSubmitClicks: appState.allowSubmitClicks)
            }

            let verdict = try await waitForLockedTransition(
                lock,
                preCroppedHash: preCroppedHash,
                timeout: attempt == 0 ? PageTransitionLock.timeout : Self.pageTurnRetryTimeout,
                liveFrameBuffer: liveFrameBuffer,
                captureTargetProvider: captureTargetProvider
            )
            print("[OpticCue][Auto] Advance rung \(attempt + 1)/\(rungs.count) (\(rung.rawValue)) | verdict=\(verdict)")
            if verdict != .unchanged {
                if attempt > 0 {
                    DiagnosticLog.shared.record("\(progressLabel): advanced via \(rung.rawValue)")
                }
                return verdict
            }
        }
        DiagnosticLog.shared.record("\(progressLabel): page unchanged after \(rungs.count) advance attempts")
        return .unchanged
    }

    /// The number jumped by 2+: with a numbered palette, step back to the intended question and confirm it.
    private func recoverSkippedQuestion(
        intended: Int,
        landedOn: Int,
        progressLabel: String,
        appState: AppState,
        liveFrameBuffer: LiveFrameBuffer?,
        captureTargetProvider: @escaping @MainActor () -> ScreenCaptureService.CaptureTarget?
    ) async throws -> Bool {
        guard let point = stateMachine.navPlan?.numberedPoint(for: intended),
              let image = try await freshImage(liveFrameBuffer: liveFrameBuffer, captureTargetProvider: captureTargetProvider)
        else { return false }
        appState.statusMessage = "\(progressLabel): Landed on Q\(landedOn) — going back to Q\(intended)"
        let landedPrint = await transitionFingerprint(of: image)
        try await clickNavigationPoint(point, allowSubmitClicks: appState.allowSubmitClicks)
        let lock = PageTransitionLock(advancingFromIndex: landedOn, before: landedPrint)
        let verdict = try await waitForLockedTransition(
            lock,
            preCroppedHash: Self.croppedDHash(of: image),
            timeout: PageTransitionLock.timeout,
            liveFrameBuffer: liveFrameBuffer,
            captureTargetProvider: captureTargetProvider
        )
        if case .wentBack(let number) = verdict, number == intended {
            DiagnosticLog.shared.record("\(progressLabel): recovered skipped Q\(intended)")
            return true
        }
        return false
    }

    /// After clicking an option, waits 250 ms and checks the option's own region changed (radio filled, card
    /// highlighted). If not, clicks its centre once more; if it still did not change, pauses instead of advancing.
    private func verifyOptionSelection(
        highlightRects: [CGRect],
        before: CGImage,
        inQuartzRect questionQuartzRect: CGRect,
        progressLabel: String,
        appState: AppState,
        liveFrameBuffer: LiveFrameBuffer?,
        target: ScreenCaptureService.CaptureTarget
    ) async throws {
        guard let rect = highlightRects.first.flatMap({ OverlayView.validNormalizedRect($0) }),
              let beforeHash = OptionSelectionCheck.regionHash(of: before, normalizedRect: rect)
        else { return }
        for attempt in 0..<2 {
            try await Task.sleep(for: OptionSelectionCheck.verifyDelay)
            let after = try await captureLatest(liveFrameBuffer: liveFrameBuffer, target: target)
            if let afterHash = OptionSelectionCheck.regionHash(of: after.cgImage, normalizedRect: rect),
               OptionSelectionCheck.regionChanged(beforeHash: beforeHash, afterHash: afterHash) {
                return
            }
            guard attempt == 0 else { break }
            DiagnosticLog.shared.record("\(progressLabel): option click not reflected — clicking its centre again")
            let center = AccessibilityHelper.quartzScreenPoint(forNormalizedTopLeftRect: rect, insideQuartzRect: questionQuartzRect)
            try await verifySafeClickTarget(center, allowSubmitClicks: appState.allowSubmitClicks)
            try await withSyntheticPointerWindow {
                try await AccessibilityHelper.postActivatedLeftClick(at: center)
            }
        }
        // Some sites show no visual change on selection; don't block them, but record it.
        DiagnosticLog.shared.record("\(progressLabel): could not confirm the selection visually")
    }

    private func clickNavigationPoint(_ nextPoint: CGPoint, allowSubmitClicks: Bool) async throws {
        try await verifySafeClickTarget(nextPoint, allowSubmitClicks: allowSubmitClicks)
        try await withSyntheticPointerWindow {
            try await AccessibilityHelper.postActivatedLeftClick(at: nextPoint)
        }
    }

    private func restoreSyntheticCursor(to savedCursor: CGPoint?) async throws {
        guard let savedCursor else { return }
        AccessibilityHelper.restoreCursor(to: savedCursor)
        try await Task.sleep(for: .milliseconds(40))
    }

    // MARK: - Capture, Page Settle & Dual-Signal Page-Turn Detection

    func captureLatest(
        liveFrameBuffer: LiveFrameBuffer?,
        target: ScreenCaptureService.CaptureTarget
    ) async throws -> ScreenCaptureService.CapturedImage {
        if let liveFrameBuffer, liveFrameBuffer.isActive {
            return try await liveFrameBuffer.captureFrame(fallbackTarget: target)
        }
        return try await ScreenCaptureService.capture(target)
    }

    /// Waits until 2 consecutive frames 200ms apart show stable OCR text (`Jaccard >= 0.90`)
    /// with at least 15 readable characters, preventing wasted vision calls on loading spinners.
    private func waitForPageSettle(
        liveFrameBuffer: LiveFrameBuffer?,
        captureTargetProvider: @escaping @MainActor () -> ScreenCaptureService.CaptureTarget?
    ) async throws -> Bool {
        let deadline = ContinuousClock.now + Self.pageSettleMaxTimeout
        var previousStableText: String?

        while !Task.isCancelled {
            try checkPauseAndMouseMove()
            guard let target = captureTargetProvider() else { return false }

            let captured = try await captureLatest(liveFrameBuffer: liveFrameBuffer, target: target)
            let plainText = await recognizePlainText(in: captured.cgImage)
            let cleanCount = plainText.trimmingCharacters(in: .whitespacesAndNewlines).count
            // A spinner / skeleton / lone "Loading…" never counts as settled.
            let settleLines = plainText.components(separatedBy: .newlines).map { ScreenLine(text: $0, rect: .zero) }
            let unsettled = ScreenSettleGuard.looksUnsettled(settleLines)

            if cleanCount >= Self.pageSettleMinChars && !unsettled {
                if let prev = previousStableText {
                    let sim = Self.ocrJaccardSimilarity(between: prev, and: plainText)
                    if sim >= 0.90 {
                        return true
                    }
                }
                previousStableText = plainText
            } else {
                previousStableText = nil
            }

            if ContinuousClock.now >= deadline {
                return cleanCount >= Self.pageSettleMinChars
            }
            try await Task.sleep(for: Self.pageSettlePollInterval)
        }
        throw CancellationError()
    }

    private func waitForDualSignalPageTurn(
        preOCRText: String,
        preCroppedHash: UInt64,
        initialSequence: UInt64?,
        timeout: Duration,
        liveFrameBuffer: LiveFrameBuffer?,
        captureTargetProvider: @escaping @MainActor () -> ScreenCaptureService.CaptureTarget?
    ) async throws -> PageTurnCheck {
        var lastObservedSequence = initialSequence
        var latestCheck = PageTurnCheck(turned: false, jaccardSimilarity: 1.0, hammingDistance: 0)
        var pollIndex = 0
        let deadline = ContinuousClock.now + timeout

        while !Task.isCancelled {
            try await Task.sleep(for: Self.pageTurnPollInterval)
            try Task.checkCancellation()
            try checkPauseAndMouseMove()

            pollIndex += 1
            let now = ContinuousClock.now
            let isFinalPoll = now >= deadline

            var latestImage: CGImage?
            var frameChanged = true

            if let liveFrameBuffer, liveFrameBuffer.isActive {
                let seq = liveFrameBuffer.latestFrameSequence()
                if let seq, seq == lastObservedSequence {
                    frameChanged = false
                } else if let snapshot = liveFrameBuffer.latestFrameSnapshot() {
                    lastObservedSequence = snapshot.sequence
                    latestImage = snapshot.capturedImage.cgImage
                }
            } else {
                guard let target = captureTargetProvider() else {
                    return latestCheck
                }
                let captured = try await ScreenCaptureService.capture(target)
                latestImage = captured.cgImage
            }

            if let image = latestImage {
                let postHash = Self.croppedDHash(of: image)
                let hamming = Self.hammingDistance(preCroppedHash, postHash)
                if hamming >= Self.pageTurnHammingThreshold {
                    try await Task.sleep(for: Self.pageTurnSettleDelay)
                    try Task.checkCancellation()
                    try checkPauseAndMouseMove()
                    return PageTurnCheck(
                        turned: true,
                        jaccardSimilarity: latestCheck.jaccardSimilarity,
                        hammingDistance: hamming
                    )
                }

                let shouldRunOCR = frameChanged || (pollIndex % 2 == 0) || isFinalPoll
                if shouldRunOCR {
                    let postOCRText = await recognizePlainText(in: image)
                    let check = Self.evaluatePageTurn(
                        preOCRText: preOCRText,
                        postOCRText: postOCRText,
                        preCroppedHash: preCroppedHash,
                        postCroppedHash: postHash
                    )
                    latestCheck = check
                    if check.turned {
                        try await Task.sleep(for: Self.pageTurnSettleDelay)
                        try Task.checkCancellation()
                        try checkPauseAndMouseMove()
                        return check
                    }
                } else {
                    latestCheck = PageTurnCheck(
                        turned: false,
                        jaccardSimilarity: latestCheck.jaccardSimilarity,
                        hammingDistance: hamming
                    )
                }
            } else if isFinalPoll, let target = captureTargetProvider() {
                let captured = try await ScreenCaptureService.capture(target)
                let postHash = Self.croppedDHash(of: captured.cgImage)
                let postOCRText = await recognizePlainText(in: captured.cgImage)
                let check = Self.evaluatePageTurn(
                    preOCRText: preOCRText,
                    postOCRText: postOCRText,
                    preCroppedHash: preCroppedHash,
                    postCroppedHash: postHash
                )
                if check.turned {
                    try await Task.sleep(for: Self.pageTurnSettleDelay)
                    try Task.checkCancellation()
                    try checkPauseAndMouseMove()
                }
                return check
            }

            if isFinalPoll {
                return latestCheck
            }
        }

        throw CancellationError()
    }

    func recognizePlainText(in image: CGImage) async -> String {
        let lines = (try? await VisionOCRService.recognizeLines(
            in: image,
            recognitionLevel: .fast,
            usesLanguageCorrection: false
        )) ?? []
        return lines.map(\.text).joined(separator: " ")
    }

    nonisolated static func evaluatePageTurn(
        preOCRText: String,
        postOCRText: String,
        preCroppedHash: UInt64,
        postCroppedHash: UInt64,
        jaccardThreshold: Double = AutomationEngine.pageTurnJaccardThreshold,
        dHashThreshold: Int = AutomationEngine.pageTurnHammingThreshold
    ) -> PageTurnCheck {
        let jaccard = ocrJaccardSimilarity(between: preOCRText, and: postOCRText)
        let hamming = hammingDistance(preCroppedHash, postCroppedHash)
        // A changed "QUESTION X OF Y" header is the strongest signal that the page advanced.
        let headerChanged: Bool = {
            guard let before = questionHeaderNumber(in: preOCRText),
                  let after = questionHeaderNumber(in: postOCRText)
            else { return false }
            return before != after
        }()
        let turned = headerChanged || (jaccard < jaccardThreshold) || (hamming >= dHashThreshold)
        return PageTurnCheck(
            turned: turned,
            jaccardSimilarity: jaccard,
            hammingDistance: hamming
        )
    }

    nonisolated static func ocrJaccardSimilarity(between lhsText: String, and rhsText: String) -> Double {
        let tokensA = normalizedOCRTokenSet(from: lhsText)
        let tokensB = normalizedOCRTokenSet(from: rhsText)
        if tokensA.isEmpty && tokensB.isEmpty {
            return 1.0
        }
        if tokensA.isEmpty || tokensB.isEmpty {
            return 0.0
        }
        let intersection = tokensA.intersection(tokensB).count
        let union = tokensA.union(tokensB).count
        guard union > 0 else { return 1.0 }
        return Double(intersection) / Double(union)
    }

    /// Parses "Question 3 of 15", "Q 3/15", "Question 3" style headers.
    nonisolated static func questionHeaderNumber(in text: String) -> Int? {
        let pattern = #"(?i)\bq(?:uestion|ues\.?|n)?\.?\s*#?\s*(\d{1,3})\s*(?:of|/|out\s+of)\s*\d{1,3}\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text)
        else {
            return nil
        }
        return Int(text[range])
    }

    /// Countdown timers ("12:34", "00:05:09", "Time left 5 min") change every second; drop them so a ticking
    /// clock never looks like a page turn (or hides a missing one).
    nonisolated static func stripTimers(from text: String) -> String {
        let patterns = [
            #"\b\d{1,2}:\d{2}(?::\d{2})?\b"#,
            #"(?i)\b(?:time\s+(?:left|remaining)|remaining\s+time)\b[^\n]*"#,
        ]
        var result = text
        for pattern in patterns {
            result = result.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return result
    }

    private nonisolated static func normalizedOCRTokenSet(from raw: String) -> Set<String> {
        let lowered = stripTimers(from: raw).lowercased()
        var tokens = Set<String>()
        var current = ""

        for scalar in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else {
                if !current.isEmpty {
                    tokens.insert(current)
                    current.removeAll(keepingCapacity: true)
                }
                if scalar == "+" || scalar == "-" || scalar == "*" || scalar == "/" || scalar == "=" {
                    tokens.insert(String(scalar))
                }
            }
        }
        if !current.isEmpty {
            tokens.insert(current)
        }
        return tokens
    }

    nonisolated static func croppedDHash(of image: CGImage, insetFraction: CGFloat = 0.08) -> UInt64 {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return 0 }

        let targetImage: CGImage
        if width >= 32 && height >= 32 && insetFraction > 0 && insetFraction < 0.4 {
            let dx = Int((CGFloat(width) * insetFraction).rounded(.down))
            let dy = Int((CGFloat(height) * insetFraction).rounded(.down))
            let cropRect = CGRect(
                x: dx,
                y: dy,
                width: max(16, width - 2 * dx),
                height: max(16, height - 2 * dy)
            )
            targetImage = image.cropping(to: cropRect) ?? image
        } else {
            targetImage = image
        }
        return computeDHash(of: targetImage)
    }

    nonisolated static func computeDHash(of image: CGImage) -> UInt64 {
        let width = 9
        let height = 8
        var pixels = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()

        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return 0
        }

        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var hash: UInt64 = 0
        var bitIndex: UInt64 = 0
        for row in 0..<height {
            let rowOffset = row * width
            for col in 0..<8 {
                if pixels[rowOffset + col] > pixels[rowOffset + col + 1] {
                    hash |= (1 << bitIndex)
                }
                bitIndex += 1
            }
        }
        return hash
    }

    nonisolated static func hammingDistance(_ lhs: UInt64, _ rhs: UInt64) -> Int {
        (lhs ^ rhs).nonzeroBitCount
    }

    // MARK: - Guardrails

    func checkPauseAndMouseMove() throws {
        if pauseRequested {
            throw AutomationAbort.userPaused
        }
        killSwitch.isEnabled = UserDefaults.standard.object(forKey: AppState.DefaultsKey.pauseOnMouseMove) as? Bool ?? true
        if killSwitch.evaluate(currentCursor: AccessibilityHelper.currentMouseLocationQuartz()) {
            throw AutomationAbort.manualMouseMove
        }
    }

    private func pauseForLoopBreaker(reason: String, appState: AppState) {
        stateMachine.pauseSession(reason: reason)
        appState.isAutomationPaused = true
        appState.pausedReason = reason
        appState.statusMessage = reason
        DiagnosticLog.shared.record(reason)
    }

    private func triggerManualReviewPause(
        result: LLMClient.GroundingResult,
        reason: String,
        appState: AppState,
        onScheduleAnswerDismiss: @escaping @MainActor () -> Void
    ) {
        stateMachine.pauseSession(reason: reason)
        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
            appState.lowConfidenceFlashActive = true
            appState.highlightRects = result.highlightRects
            appState.answerBadgeText = result.badgeText ?? "Review"
            appState.isAutomationPaused = true
            appState.pausedReason = reason
        }
        appState.statusMessage = reason
        DiagnosticLog.shared.record(reason)
        scheduleAmberFlashReset(appState: appState)
        onScheduleAnswerDismiss()
    }

    private func scheduleAmberFlashReset(appState: AppState) {
        amberFlashDismissTask?.cancel()
        amberFlashDismissTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(2.5))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                appState.lowConfidenceFlashActive = false
            }
            self.amberFlashDismissTask = nil
        }
    }
}
