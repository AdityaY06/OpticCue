import AppKit
import CoreGraphics
import Foundation
import SwiftUI

@MainActor
final class AutomationEngine: ObservableObject {
    enum AutomationAbort: Error {
        case manualMouseMove
        case cancelled
    }

    static let minimumConfidenceThreshold: Double = 0.75
    static let manualMoveThresholdPoints: CGFloat = 80.0
    static let pageTurnHammingThreshold: Int = 6
    static let pageTurnPollInterval: Duration = .milliseconds(50)
    static let pageTurnSettleDelay: Duration = .milliseconds(150)
    static let identicalFrameStopDuration: Duration = .seconds(3)
    static let keystrokeCadenceDelay: Duration = .milliseconds(20)
    static let clipboardRestoreDelay: Duration = .milliseconds(150)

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

    @Published private(set) var cachedCalibration: NavCalibrator.CalibrationResult?
    private var expectedCursorPoint: CGPoint?
    private var amberFlashDismissTask: Task<Void, Never>?

    func updateCalibration(_ calibration: NavCalibrator.CalibrationResult?) {
        cachedCalibration = calibration
    }

    func clearCalibration() {
        cachedCalibration = nil
    }

    func cancelAmberFlash() {
        amberFlashDismissTask?.cancel()
        amberFlashDismissTask = nil
    }

    // MARK: - Main Auto Execution Loop

    func runLoop(
        startingQuestion: Int = 1,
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

        expectedCursorPoint = AccessibilityHelper.currentMouseLocationQuartz()
        appState.isAutomationRunning = true
        appState.lowConfidenceFlashActive = false
        cancelAmberFlash()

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
            onShowTransientError("Pro Required", "Pro license required for Auto modes")
            return
        }

        let calibration = cachedCalibration
        let totalQuestions = appState.totalQuestionsOverride ?? calibration?.detectedTotalQuestions
        var currentQ = max(1, startingQuestion)

        while !Task.isCancelled {
            do {
                try checkManualMouseMove()

                guard AccessibilityHelper.isTrusted() else {
                    appState.accessibilityBannerVisible = true
                    onShowTransientError("Accessibility", "Accessibility permission required for Auto modes")
                    return
                }

                guard let target = captureTargetProvider() else {
                    appState.statusMessage = "Overlay hidden — open Setup Frame first"
                    return
                }

                let progressLabel = totalQuestions.map { "Q\(currentQ)/\($0)" } ?? "Q\(currentQ)"
                appState.automationProgressText = "\(progressLabel) · Solving..."
                appState.isCapturing = true
                appState.isLoading = true
                appState.isRetrying = false
                appState.highlightRects = []
                appState.answerBadgeText = nil
                appState.errorBadgeText = nil
                appState.lowConfidenceFlashActive = false
                appState.statusMessage = "\(progressLabel): Capturing QuestionFrame..."

                let captured: ScreenCaptureService.CapturedImage
                if let liveFrameBuffer, liveFrameBuffer.isActive {
                    captured = try await liveFrameBuffer.captureFrame(fallbackTarget: target)
                } else {
                    captured = try await ScreenCaptureService.capture(target)
                }
                try Task.checkCancellation()
                try checkManualMouseMove()
                appState.lastCapture = captured

                let routeConfig = LLMRouter.RouteRequestConfig(
                    assistanceMode: assistanceMode,
                    groundingMode: appState.groundingMode,
                    fullRowHighlight: appState.fullRowHighlight,
                    slots: waterfallSlotsProvider()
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
                        appState.statusMessage = "\(progressLabel): \(message)"
                    }
                }
                try Task.checkCancellation()
                try checkManualMouseMove()

                appState.isCapturing = false
                appState.isLoading = false
                appState.isRetrying = false

                // Low-confidence safety guardrail: never click if confidence < 0.75.
                if result.confidence < Self.minimumConfidenceThreshold {
                    triggerLowConfidenceFlash(
                        result: result,
                        progressLabel: progressLabel,
                        appState: appState,
                        onScheduleAnswerDismiss: onScheduleAnswerDismiss
                    )
                    return
                }

                withAnimation(.easeOut(duration: 0.15)) {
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
                        triggerManualReviewFlash(
                            result: result,
                            status: "\(progressLabel): No option box grounded — review manually",
                            appState: appState,
                            onScheduleAnswerDismiss: onScheduleAnswerDismiss
                        )
                        return
                    }
                    appState.automationProgressText = "\(progressLabel) · Clicking..."
                    appState.statusMessage = "\(progressLabel): Selecting \(result.optionsSummary ?? "option")"
                    try await performAutoMCQClicks(
                        highlightRects: result.highlightRects,
                        inQuartzRect: questionQuartzRect
                    )

                case .textInput:
                    let textToEnter = (result.inputText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                        ? result.inputText!.trimmingCharacters(in: .whitespacesAndNewlines)
                        : (result.optionsSummary ?? "")
                    guard !textToEnter.isEmpty else {
                        triggerManualReviewFlash(
                            result: result,
                            status: "\(progressLabel): Empty input answer — review manually",
                            appState: appState,
                            onScheduleAnswerDismiss: onScheduleAnswerDismiss
                        )
                        return
                    }

                    guard let fieldPoint = resolveInputFieldPoint(
                        result: result,
                        inQuartzRect: questionQuartzRect
                    ) else {
                        triggerManualReviewFlash(
                            result: result,
                            status: "\(progressLabel): Input field not found — review manually",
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
                        simulateKeystrokes: appState.simulateKeystrokes
                    )
                }

                try Task.checkCancellation()
                try checkManualMouseMove()

                // Check totalQuestions stop condition before turning the page.
                if let total = totalQuestions, currentQ >= total {
                    appState.statusMessage = "Completed \(currentQ)/\(total) questions"
                    onScheduleAnswerDismiss()
                    return
                }

                guard let resolvedNav = calibration?.resolveTarget(forNextQuestion: currentQ + 1) else {
                    print(
                        "[OpticCue][Auto] Advance \(progressLabel) -> Q\(currentQ + 1) ABORTED "
                            + "| navMode=\(calibration?.navMode.rawValue ?? "none") | target=nil"
                    )
                    appState.statusMessage = "\(progressLabel) answered (no Next target calibrated)"
                    onScheduleAnswerDismiss()
                    return
                }

                // Allow UI to register the selection/input before computing pre-click dHash.
                try await Task.sleep(for: .milliseconds(120))
                try Task.checkCancellation()
                try checkManualMouseMove()

                guard let preTurnTarget = captureTargetProvider() else {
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
                let preClickHash = Self.computeDHash(of: preClickCapture.cgImage)
                let preHashHex = String(format: "%016llx", preClickHash)

                print(
                    "[OpticCue][Auto] Advance \(progressLabel) -> Q\(currentQ + 1) "
                        + "| navMode=\(resolvedNav.modeDescription) "
                        + "| target=(\(String(format: "%.1f", resolvedNav.point.x)), \(String(format: "%.1f", resolvedNav.point.y))) "
                        + "| preHash=0x\(preHashHex)"
                )

                appState.automationProgressText = "\(progressLabel) → Next..."
                appState.statusMessage = "\(progressLabel): Advancing to Q\(currentQ + 1)..."
                try await clickNavigationPoint(resolvedNav.point)

                let turnResult = try await waitForSmartPageTurn(
                    preClickHash: preClickHash,
                    initialSequence: preClickSnapshot?.sequence,
                    liveFrameBuffer: liveFrameBuffer,
                    captureTargetProvider: captureTargetProvider
                )
                let postHashHex = String(format: "%016llx", turnResult.postHash)
                print(
                    "[OpticCue][Auto] PageTurn \(progressLabel) -> Q\(currentQ + 1) "
                        + "| turned=\(turnResult.turned) "
                        + "| preHash=0x\(preHashHex) "
                        + "| postHash=0x\(postHashHex) "
                        + "| dHashDelta=\(turnResult.delta) (threshold>\(Self.pageTurnHammingThreshold))"
                )

                if !turnResult.turned {
                    appState.statusMessage = "Auto mode stopped (page unchanged for 3s)"
                    onScheduleAnswerDismiss()
                    return
                }

                currentQ += 1
            } catch AutomationAbort.manualMouseMove {
                appState.isCapturing = false
                appState.isLoading = false
                appState.isRetrying = false
                onShowTransientError("Paused (Manual Move)", "Paused (Manual Move)")
                return
            } catch AutomationAbort.cancelled, is CancellationError {
                return
            } catch {
                appState.isCapturing = false
                appState.isLoading = false
                appState.isRetrying = false
                onShowTransientError("Auto Error", error.localizedDescription)
                return
            }
        }
    }

    // MARK: - Execution Primitives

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

    private func performAutoMCQClicks(
        highlightRects: [CGRect],
        inQuartzRect questionQuartzRect: CGRect
    ) async throws {
        try checkManualMouseMove()
        let savedCursor = AccessibilityHelper.currentMouseLocationQuartz()

        for (index, normRect) in highlightRects.enumerated() {
            guard let clamped = OverlayView.validNormalizedRect(normRect) else { continue }
            try Task.checkCancellation()
            try checkManualMouseMove()

            let point = AccessibilityHelper.quartzScreenPoint(
                forNormalizedTopLeftRect: clamped,
                insideQuartzRect: questionQuartzRect
            )
            try await performSyntheticClick(at: point)

            if index + 1 < highlightRects.count {
                try await Task.sleep(for: .milliseconds(45))
            }
        }

        try await restoreSyntheticCursor(to: savedCursor)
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
        simulateKeystrokes: Bool
    ) async throws {
        try checkManualMouseMove()
        let savedCursor = AccessibilityHelper.currentMouseLocationQuartz()

        try await performSyntheticClick(at: fieldPoint)
        try await Task.sleep(for: .milliseconds(50))
        try Task.checkCancellation()
        try checkManualMouseMove()

        // Select existing text (Cmd + A) and clear (Backspace).
        try await AccessibilityHelper.postKeyCombo(virtualKey: 0x00, flags: .maskCommand)
        try await Task.sleep(for: .milliseconds(25))
        try await AccessibilityHelper.postKeyCombo(virtualKey: 0x33)
        try await Task.sleep(for: .milliseconds(25))

        if simulateKeystrokes {
            for character in text {
                try Task.checkCancellation()
                try checkManualMouseMove()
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

        try await restoreSyntheticCursor(to: savedCursor)
    }

    private func clickNavigationPoint(_ nextPoint: CGPoint) async throws {
        try checkManualMouseMove()
        let savedCursor = AccessibilityHelper.currentMouseLocationQuartz()
        try await performSyntheticClick(at: nextPoint)
        try await restoreSyntheticCursor(to: savedCursor)
    }

    private func performSyntheticClick(at point: CGPoint) async throws {
        // Update expectedCursorPoint BEFORE warping/clicking so the kill-switch never trips on our own movement.
        expectedCursorPoint = point
        try await AccessibilityHelper.postLeftClick(at: point)
    }

    private func restoreSyntheticCursor(to savedCursor: CGPoint?) async throws {
        guard let savedCursor else { return }
        expectedCursorPoint = savedCursor
        AccessibilityHelper.restoreCursor(to: savedCursor)
        try await Task.sleep(for: .milliseconds(15))
    }

    // MARK: - Smart Page-Turn Detection (8x8 dHash)

    private struct PageTurnResult {
        let turned: Bool
        let postHash: UInt64
        let delta: Int
    }

    private func waitForSmartPageTurn(
        preClickHash: UInt64,
        initialSequence: UInt64?,
        liveFrameBuffer: LiveFrameBuffer?,
        captureTargetProvider: @escaping @MainActor () -> ScreenCaptureService.CaptureTarget?
    ) async throws -> PageTurnResult {
        var lastPostHash: UInt64?
        var lastObservedSequence: UInt64? = initialSequence
        var identicalSince: ContinuousClock.Instant?
        var latestPostHash: UInt64 = preClickHash
        var latestDelta = 0
        let maxWaitDeadline = ContinuousClock.now + .seconds(12)

        while !Task.isCancelled {
            try await Task.sleep(for: Self.pageTurnPollInterval)
            try Task.checkCancellation()
            try checkManualMouseMove()

            let postHash: UInt64
            if let liveFrameBuffer, liveFrameBuffer.isActive {
                let currentSequence = liveFrameBuffer.latestFrameSequence()
                if let currentSequence, currentSequence == lastObservedSequence {
                    postHash = lastPostHash ?? preClickHash
                } else if let snapshot = liveFrameBuffer.latestFrameSnapshot() {
                    lastObservedSequence = snapshot.sequence
                    postHash = Self.computeDHash(of: snapshot.capturedImage.cgImage)
                } else {
                    postHash = lastPostHash ?? preClickHash
                }
            } else {
                guard let target = captureTargetProvider() else {
                    return PageTurnResult(turned: false, postHash: latestPostHash, delta: latestDelta)
                }
                let pollCapture = try await ScreenCaptureService.capture(target)
                postHash = Self.computeDHash(of: pollCapture.cgImage)
            }

            let delta = Self.hammingDistance(preClickHash, postHash)
            latestPostHash = postHash
            latestDelta = delta

            if delta > Self.pageTurnHammingThreshold {
                try await Task.sleep(for: Self.pageTurnSettleDelay)
                try Task.checkCancellation()
                try checkManualMouseMove()
                return PageTurnResult(turned: true, postHash: postHash, delta: delta)
            }

            let now = ContinuousClock.now
            if let previous = lastPostHash, Self.hammingDistance(previous, postHash) == 0 {
                if let since = identicalSince, now - since >= Self.identicalFrameStopDuration {
                    return PageTurnResult(turned: false, postHash: latestPostHash, delta: latestDelta)
                }
            } else {
                lastPostHash = postHash
                identicalSince = now
            }

            if now >= maxWaitDeadline {
                return PageTurnResult(turned: false, postHash: latestPostHash, delta: latestDelta)
            }
        }
        throw CancellationError()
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

    private func checkManualMouseMove() throws {
        guard let expected = expectedCursorPoint,
              let current = AccessibilityHelper.currentMouseLocationQuartz()
        else {
            return
        }
        let distance = hypot(current.x - expected.x, current.y - expected.y)
        if distance > Self.manualMoveThresholdPoints {
            throw AutomationAbort.manualMouseMove
        }
    }

    private func triggerLowConfidenceFlash(
        result: LLMClient.GroundingResult,
        progressLabel: String,
        appState: AppState,
        onScheduleAnswerDismiss: @escaping @MainActor () -> Void
    ) {
        let pct = Int((result.confidence * 100).rounded())
        triggerManualReviewFlash(
            result: result,
            status: "\(progressLabel): Low confidence (\(pct)%) — review manually",
            appState: appState,
            onScheduleAnswerDismiss: onScheduleAnswerDismiss
        )
    }

    private func triggerManualReviewFlash(
        result: LLMClient.GroundingResult,
        status: String,
        appState: AppState,
        onScheduleAnswerDismiss: @escaping @MainActor () -> Void
    ) {
        withAnimation(.easeOut(duration: 0.15)) {
            appState.lowConfidenceFlashActive = true
            appState.highlightRects = result.highlightRects
            appState.answerBadgeText = result.badgeText ?? "Review"
        }
        appState.statusMessage = status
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
