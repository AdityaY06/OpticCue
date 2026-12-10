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

        mutating func advanceIndex() -> NavCalibrator.ResolvedTarget? {
            currentQuestionIndex += 1
            return navPlan?.resolveTarget(forNextQuestion: currentQuestionIndex)
        }

        private static func sha256Hex(_ text: String) -> String {
            let digest = SHA256.hash(data: Data(text.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
    }

    struct KillSwitchTracker: Sendable {
        var syntheticDepth: Int = 0
        var graceUntil: ContinuousClock.Instant?
        var expectedCursorPoint: CGPoint?

        mutating func beginSyntheticWindow() {
            syntheticDepth += 1
        }

        mutating func endSyntheticWindow(
            restoredCursor: CGPoint?,
            now: ContinuousClock.Instant = .now,
            graceDuration: Duration = AutomationEngine.syntheticMoveGraceDuration
        ) {
            syntheticDepth = max(0, syntheticDepth - 1)
            if syntheticDepth == 0 {
                if let restoredCursor {
                    expectedCursorPoint = restoredCursor
                }
                graceUntil = now + graceDuration
            }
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
    nonisolated static let manualMoveThresholdPoints: CGFloat = 45.0
    nonisolated static let syntheticMoveGraceDuration: Duration = .milliseconds(150)
    nonisolated static let postAnswerWaitDuration: Duration = .milliseconds(300)
    nonisolated static let multiSelectStaggerDuration: Duration = .milliseconds(180)
    nonisolated static let pageTurnPollInterval: Duration = .milliseconds(150)
    nonisolated static let pageTurnInitialTimeout: Duration = .milliseconds(2500)
    nonisolated static let pageTurnRetryTimeout: Duration = .milliseconds(1500)
    nonisolated static let pageTurnSettleDelay: Duration = .milliseconds(150)
    nonisolated static let pageSettlePollInterval: Duration = .milliseconds(200)
    nonisolated static let pageSettleMaxTimeout: Duration = .milliseconds(3000)
    nonisolated static let pageSettleMinChars: Int = 15
    nonisolated static let pageTurnJaccardThreshold: Double = 0.75
    nonisolated static let pageTurnHammingThreshold: Int = 6
    nonisolated static let continuousSafetyCap: Int = 100
    nonisolated static let keystrokeCadenceDelay: Duration = .milliseconds(20)
    nonisolated static let clipboardRestoreDelay: Duration = .milliseconds(150)

    private struct PasteboardSnapshot {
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

                var captured = try await captureLatest(liveFrameBuffer: liveFrameBuffer, target: target)
                try Task.checkCancellation()
                try checkPauseAndMouseMove()

                // Duplicate / Stuck Loop Breaker: check normalized OCR hash before calling AI API.
                let preSolveText = await recognizePlainText(in: captured.cgImage)
                let preSolveNormalized = AnswerCache.normalizeOCRText(preSolveText)
                if stateMachine.isConsecutiveDuplicate(normalizedText: preSolveNormalized) {
                    DiagnosticLog.shared.record("\(progressLabel): Duplicate question detected — attempting fallback advance")
                    if let fallbackNav = stateMachine.navPlan?.fallbackNextPoint
                        ?? stateMachine.navPlan?.resolveTarget(forNextQuestion: currentIndex + 1)?.point {
                        appState.statusMessage = "\(progressLabel): Duplicate screen — retrying advance..."
                        let preHash = Self.croppedDHash(of: captured.cgImage)
                        try await clickNavigationPoint(
                            fallbackNav,
                            allowSubmitClicks: appState.allowSubmitClicks
                        )
                        let retryTurn = try await waitForDualSignalPageTurn(
                            preOCRText: preSolveText,
                            preCroppedHash: preHash,
                            initialSequence: liveFrameBuffer?.latestFrameSequence(),
                            timeout: Self.pageTurnRetryTimeout,
                            liveFrameBuffer: liveFrameBuffer,
                            captureTargetProvider: captureTargetProvider
                        )
                        if retryTurn.turned {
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

                appState.lastCapture = captured

                let slots = waterfallSlotsProvider()
                let routeConfig = LLMRouter.RouteRequestConfig(
                    assistanceMode: assistanceMode,
                    groundingMode: appState.groundingMode,
                    fullRowHighlight: appState.fullRowHighlight,
                    enableLowConfidenceVerification: appState.accuracyPreset == .maxAccuracy,
                    slots: slots
                )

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
                        latencyMs: result.latencyMs ?? 0
                    )
                )

                // Low-confidence safety guardrail (< 0.70): highlight amber & pause for manual verification.
                if result.confidence < Self.minimumConfidenceThreshold {
                    let pct = Int((result.confidence * 100).rounded())
                    let reason = "Paused: Low confidence (\(pct)%) — verify highlighted answer"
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
                        simulateKeystrokes: appState.simulateKeystrokes,
                        allowSubmitClicks: appState.allowSubmitClicks
                    )
                }

                let solvedNormalized = result.ocrNormalizedText ?? preSolveNormalized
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

                guard let resolvedNav = stateMachine.advanceIndex() else {
                    stateMachine.stopSession()
                    appState.statusMessage = "Quiz complete (reached end of navigation bar)"
                    DiagnosticLog.shared.record("Reached end of navigation bar")
                    onScheduleAnswerDismiss()
                    return
                }

                let nextIndex = stateMachine.currentQuestionIndex
                appState.activeQuestionNumber = nextIndex

                guard let preTurnTarget = captureTargetProvider() else {
                    stateMachine.stopSession()
                    appState.statusMessage = "Overlay hidden — stopped"
                    return
                }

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
                let preHashHex = String(format: "%016llx", preCroppedHash)

                print(
                    "[OpticCue][Auto] Advance \(progressLabel) -> Q\(nextIndex) "
                        + "| navMode=\(resolvedNav.modeDescription) "
                        + "| target=(\(String(format: "%.1f", resolvedNav.point.x)), \(String(format: "%.1f", resolvedNav.point.y))) "
                        + "| preHash=0x\(preHashHex)"
                )

                appState.automationProgressText = "\(progressLabel) → Q\(nextIndex)..."
                appState.statusMessage = "\(progressLabel): Advancing to Q\(nextIndex)..."
                try await clickNavigationPoint(
                    resolvedNav.point,
                    allowSubmitClicks: appState.allowSubmitClicks
                )

                // Poll up to 2.5s (every 150ms) using dual OCR Jaccard + cropped dHash detection.
                var turnResult = try await waitForDualSignalPageTurn(
                    preOCRText: preOCRText,
                    preCroppedHash: preCroppedHash,
                    initialSequence: preClickSnapshot?.sequence,
                    timeout: Self.pageTurnInitialTimeout,
                    liveFrameBuffer: liveFrameBuffer,
                    captureTargetProvider: captureTargetProvider
                )

                if !turnResult.turned {
                    print(
                        "[OpticCue][Auto] PageTurn initial 2.5s unchanged -> performing ONE retry click "
                            + "| jaccard=\(String(format: "%.2f", turnResult.jaccardSimilarity)) "
                            + "| dHashDelta=\(turnResult.hammingDistance)"
                    )
                    appState.statusMessage = "\(progressLabel): Retrying navigation click..."
                    try await clickNavigationPoint(
                        resolvedNav.point,
                        allowSubmitClicks: appState.allowSubmitClicks
                    )

                    turnResult = try await waitForDualSignalPageTurn(
                        preOCRText: preOCRText,
                        preCroppedHash: preCroppedHash,
                        initialSequence: liveFrameBuffer?.latestFrameSequence(),
                        timeout: Self.pageTurnRetryTimeout,
                        liveFrameBuffer: liveFrameBuffer,
                        captureTargetProvider: captureTargetProvider
                    )
                }

                print(
                    "[OpticCue][Auto] PageTurn \(progressLabel) -> Q\(nextIndex) "
                        + "| turned=\(turnResult.turned) "
                        + "| jaccard=\(String(format: "%.2f", turnResult.jaccardSimilarity))(<0.75) "
                        + "| dHashDelta=\(turnResult.hammingDistance)(>=\(Self.pageTurnHammingThreshold))"
                )

                if !turnResult.turned {
                    stateMachine.stopSession()
                    appState.statusMessage = "Quiz complete (page unchanged)"
                    DiagnosticLog.shared.record("Quiz complete (page unchanged at Q\(currentIndex))")
                    onScheduleAnswerDismiss()
                    return
                }

                // Wait for page transition / loading spinners to settle (2 stable frames 200ms apart, >= 15 OCR chars).
                appState.statusMessage = "Q\(nextIndex): Waiting for page to settle..."
                _ = try await waitForPageSettle(
                    liveFrameBuffer: liveFrameBuffer,
                    captureTargetProvider: captureTargetProvider
                )

                if let maxSteps, stepsExecutedThisRun >= maxSteps {
                    let msg = "Step complete — ready for Q\(nextIndex)"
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
                DiagnosticLog.shared.record("Paused (Manual Move > 45pt)")
                return
            } catch AutomationAbort.cancelled, is CancellationError {
                return
            } catch {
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

    private func withSyntheticPointerWindow(
        _ operation: () async throws -> Void
    ) async throws {
        try checkPauseAndMouseMove()
        let savedCursor = AccessibilityHelper.currentMouseLocationQuartz()
        killSwitch.beginSyntheticWindow()
        do {
            try await operation()
            try await restoreSyntheticCursor(to: savedCursor)
            killSwitch.endSyntheticWindow(restoredCursor: savedCursor ?? AccessibilityHelper.currentMouseLocationQuartz())
        } catch {
            if let savedCursor {
                AccessibilityHelper.restoreCursor(to: savedCursor)
            }
            killSwitch.endSyntheticWindow(restoredCursor: savedCursor ?? AccessibilityHelper.currentMouseLocationQuartz())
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
            let point = AccessibilityHelper.quartzScreenPoint(
                forNormalizedTopLeftRect: clamped,
                insideQuartzRect: questionQuartzRect
            )
            try await verifySafeClickTarget(point, allowSubmitClicks: allowSubmitClicks)
            targetPoints.append(point)
        }
        guard !targetPoints.isEmpty else { return }

        try await withSyntheticPointerWindow {
            for (index, point) in targetPoints.enumerated() {
                try Task.checkCancellation()
                try await AccessibilityHelper.postLeftClick(at: point)

                if index + 1 < targetPoints.count {
                    try await Task.sleep(for: Self.multiSelectStaggerDuration)
                }
            }
        }
    }

    private func resolveInputFieldPoint(
        result: LLMClient.GroundingResult,
        inQuartzRect questionQuartzRect: CGRect
    ) -> CGPoint? {
        if let axCenter = AccessibilityHelper.findEditableTextFieldCenter(insideQuartzRect: questionQuartzRect) {
            return axCenter
        }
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
        return nil
    }

    private func performAutoInput(
        text: String,
        fieldPoint: CGPoint,
        simulateKeystrokes: Bool,
        allowSubmitClicks: Bool
    ) async throws {
        try await verifySafeClickTarget(fieldPoint, allowSubmitClicks: allowSubmitClicks)

        try await withSyntheticPointerWindow {
            try await AccessibilityHelper.postLeftClick(at: fieldPoint)
            try await Task.sleep(for: .milliseconds(60))
            try Task.checkCancellation()

            // Clear existing draft text safely (Cmd+A + Backspace ONLY if field is non-empty).
            if AccessibilityHelper.focusedElementHasNonEmptyDraftText() {
                try await AccessibilityHelper.postKeyCombo(virtualKey: 0x00, flags: .maskCommand)
                try await Task.sleep(for: .milliseconds(25))
                try await AccessibilityHelper.postKeyCombo(virtualKey: 0x33)
                try await Task.sleep(for: .milliseconds(25))
            }

            if simulateKeystrokes {
                for character in text {
                    try Task.checkCancellation()
                    if character == "\n" || character == "\r" {
                        try await AccessibilityHelper.postKeyCombo(virtualKey: 0x24)
                    } else {
                        try await AccessibilityHelper.postUnicodeCharacter(String(character))
                    }
                    try await Task.sleep(for: Self.keystrokeCadenceDelay)
                }
            } else {
                let pasteboard = NSPasteboard.general
                let snapshot = PasteboardSnapshot.capture(from: pasteboard)
                var didRestore = false
                defer {
                    if !didRestore {
                        snapshot.restore(to: pasteboard)
                        didRestore = true
                    }
                }

                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
                try await Task.sleep(for: .milliseconds(20))
                try await AccessibilityHelper.postKeyCombo(virtualKey: 0x09, flags: .maskCommand) // Cmd + V
                try await Task.sleep(for: Self.clipboardRestoreDelay)
                snapshot.restore(to: pasteboard)
                didRestore = true
            }
        }
    }

    private func clickNavigationPoint(_ nextPoint: CGPoint, allowSubmitClicks: Bool) async throws {
        try await verifySafeClickTarget(nextPoint, allowSubmitClicks: allowSubmitClicks)
        try await withSyntheticPointerWindow {
            try await AccessibilityHelper.postLeftClick(at: nextPoint)
        }
    }

    private func restoreSyntheticCursor(to savedCursor: CGPoint?) async throws {
        guard let savedCursor else { return }
        AccessibilityHelper.restoreCursor(to: savedCursor)
        try await Task.sleep(for: .milliseconds(20))
    }

    // MARK: - Capture, Page Settle & Dual-Signal Page-Turn Detection

    private func captureLatest(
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

            if cleanCount >= Self.pageSettleMinChars {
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

    private func recognizePlainText(in image: CGImage) async -> String {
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
        let turned = (jaccard < jaccardThreshold) || (hamming >= dHashThreshold)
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

    private nonisolated static func normalizedOCRTokenSet(from raw: String) -> Set<String> {
        let lowered = raw.lowercased()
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

    private func checkPauseAndMouseMove() throws {
        if pauseRequested {
            throw AutomationAbort.userPaused
        }
        if killSwitch.shouldAbort(currentCursor: AccessibilityHelper.currentMouseLocationQuartz()) {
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
