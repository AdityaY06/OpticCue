import AppKit
import CoreGraphics
import CoreImage
import Foundation
import Vision

enum NavCalibrator {
    static let compactNavFrameMaxWidth: CGFloat = 110.0

    enum NavPlanMode: Sendable, Equatable {
        case numberedBar(coords: [Int: CGPoint])
        case nextButton(point: CGPoint)
        case directCenter(point: CGPoint)
    }

    struct ResolvedTarget: Sendable, Equatable {
        let point: CGPoint
        let modeDescription: String
    }

    struct PreviewTargetDot: Identifiable, Sendable, Equatable {
        let id: String
        let label: String
        /// Normalized `[0, 1]` point in SwiftUI top-left coordinates inside `NavFrame`.
        let normalizedPoint: CGPoint
        let isCrosshair: Bool
    }

    struct QuestionProgress: Sendable, Equatable {
        let currentQuestion: Int?
        let totalQuestions: Int?
    }

    struct NavPlan: Sendable, Equatable {
        let mode: NavPlanMode
        let totalQuestions: Int?
        let calibratedAt: Date
        let detectedNumbers: [Int]
        let barPitchDX: CGFloat?
        let navBounds: CGRect?
        let fallbackNextPoint: CGPoint?
        let inferredProgressTotal: Int?
        let setupHelperText: String
        let isValidSetupFraming: Bool

        var numberedBarMaxQuestion: Int? {
            guard case .numberedBar(let coords) = mode else { return nil }
            return coords.keys.max()
        }

        var modeSummary: String {
            switch mode {
            case .numberedBar(let coords):
                return "NumberedBar(\(coords.count) buttons)"
            case .nextButton:
                return "NextButton(OCR)"
            case .directCenter:
                return "DirectCenter"
            }
        }

        func withTotalQuestions(_ total: Int?) -> NavPlan {
            NavPlan(
                mode: mode,
                totalQuestions: total,
                calibratedAt: calibratedAt,
                detectedNumbers: detectedNumbers,
                barPitchDX: barPitchDX,
                navBounds: navBounds,
                fallbackNextPoint: fallbackNextPoint,
                inferredProgressTotal: inferredProgressTotal,
                setupHelperText: setupHelperText,
                isValidSetupFraming: isValidSetupFraming
            )
        }

        /// The numbered-button coordinate for one question, when the NavFrame is a numbered palette.
        func numberedPoint(for question: Int) -> CGPoint? {
            if case .numberedBar(let coords) = mode { return coords[question] }
            return nil
        }

        func resolveTarget(forNextQuestion nextQuestion: Int) -> ResolvedTarget? {
            switch mode {
            case .numberedBar(let coords):
                if let coord = coords[nextQuestion] {
                    let kind = detectedNumbers.contains(nextQuestion) ? "OCR" : "Interpolated"
                    return ResolvedTarget(point: coord, modeDescription: "NumberedBar(\(kind) #\(nextQuestion))")
                }
                if let fallbackNextPoint {
                    return ResolvedTarget(point: fallbackNextPoint, modeDescription: "NumberedBar->NextFallback")
                }
                return nil

            case .nextButton(let point):
                return ResolvedTarget(point: point, modeDescription: "NextButton(OCR)")

            case .directCenter(let point):
                return ResolvedTarget(point: point, modeDescription: "DirectCenter")
            }
        }

        /// Converts calibrated Quartz targets into normalized `[0, 1]` top-left coordinates for Setup preview dots.
        func previewTargetDots() -> [PreviewTargetDot] {
            guard let bounds = navBounds, bounds.width > 0, bounds.height > 0 else {
                return []
            }

            func normalize(_ pt: CGPoint) -> CGPoint {
                let nx = min(max((pt.x - bounds.minX) / bounds.width, 0.04), 0.96)
                let ny = min(max((pt.y - bounds.minY) / bounds.height, 0.08), 0.92)
                return CGPoint(x: nx, y: ny)
            }

            switch mode {
            case .numberedBar(let coords):
                return coords.keys.sorted().compactMap { num in
                    guard let pt = coords[num] else { return nil }
                    return PreviewTargetDot(
                        id: "dot-\(num)",
                        label: "\(num)",
                        normalizedPoint: normalize(pt),
                        isCrosshair: false
                    )
                }

            case .nextButton(let point):
                return [
                    PreviewTargetDot(
                        id: "next-target",
                        label: ">",
                        normalizedPoint: normalize(point),
                        isCrosshair: true
                    )
                ]

            case .directCenter(let point):
                return [
                    PreviewTargetDot(
                        id: "center-target",
                        label: ">",
                        normalizedPoint: normalize(point),
                        isCrosshair: true
                    )
                ]
            }
        }
    }

    enum CalibrationError: LocalizedError, Sendable {
        case navFrameEmpty

        var errorDescription: String? {
            switch self {
            case .navFrameEmpty:
                return "NavFrame captured an empty image"
            }
        }
    }

    struct DetectedToken: Sendable, Equatable {
        let text: String
        /// Normalized `[0, 1]` bounding box in Vision's bottom-left coordinate space.
        let visionBox: CGRect
    }

    private struct PreprocessTransform: Sendable {
        let scaledWidth: CGFloat
        let scaledHeight: CGFloat
        let padding: CGFloat
        let paddedWidth: CGFloat
        let paddedHeight: CGFloat
    }

    private struct LinearBarFit {
        let pitchDX: CGFloat
        let originX: CGFloat
        let centerY: CGFloat
        let inliers: [(key: Int, value: CGPoint)]
    }

    // MARK: - Destructive Button Guard

    nonisolated static let destructiveKeywords: [String] = [
        "finish session",
        "end session",
        "end exam",
        "end test",
        "sign out",
        "log out",
        "exit",
        "leave",
        "quit",
        "finish",
        "submit",
        "reset",
        "clear"
    ]

    nonisolated static func matchDestructiveKeyword(in text: String) -> String? {
        let normalized = text
            .lowercased()
            .replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !normalized.isEmpty else { return nil }

        for keyword in destructiveKeywords {
            let escaped = NSRegularExpression.escapedPattern(for: keyword)
            let pattern = #"(?:^|\b)"# + escaped + #"(?:\b|$)"#
            if normalized.range(of: pattern, options: .regularExpression) != nil {
                return keyword
            }
        }
        return nil
    }

    /// Checks whether a Quartz screen coordinate lands on or within `withinRadius` (40pt)
    /// of a destructive UI button (`Finish`, `Submit`, `End Exam`, `End Test`, `Sign out`, `Reset`, `Clear`).
    nonisolated static func checkDestructiveTarget(
        atQuartzPoint point: CGPoint,
        ocrObservations: [(text: String, quartzRect: CGRect)],
        withinRadius radius: CGFloat = 40.0
    ) -> String? {
        let hasSafeTokenDirectlyUnderPoint = ocrObservations.contains { obs in
            guard matchDestructiveKeyword(in: obs.text) == nil else { return false }
            return obs.quartzRect.insetBy(dx: -3, dy: -3).contains(point)
        }

        for obs in ocrObservations {
            guard let keyword = matchDestructiveKeyword(in: obs.text) else { continue }
            let rect = obs.quartzRect
            let dist = distance(from: point, to: rect)
            guard dist <= radius else { continue }

            // Direct hit or immediate adjacency (< 16pt) always blocks.
            if rect.insetBy(dx: -8, dy: -8).contains(point) || dist <= 16.0 {
                return keyword
            }
            // Within 16..40pt: block unless a separate non-destructive button/option directly contains the click.
            if !hasSafeTokenDirectlyUnderPoint {
                return keyword
            }
        }
        return nil
    }

    /// Captures a tight 160x100pt patch around `point` and inspects OCR text within 40pt for destructive keywords.
    @MainActor
    static func inspectQuartzCoordinateForDestructiveButton(
        _ point: CGPoint
    ) async -> String? {
        let primaryHeight = AccessibilityHelper.primaryDisplayHeight()
        let patchQuartz = CGRect(x: point.x - 80, y: point.y - 50, width: 160, height: 100)
        let patchAppKit = ScreenCaptureService.appKitRect(
            fromQuartzRect: patchQuartz,
            primaryDisplayHeight: primaryHeight
        )
        let target = ScreenCaptureService.CaptureTarget(
            screenRect: patchAppKit,
            primaryDisplayHeight: primaryHeight
        )

        guard let captured = try? await ScreenCaptureService.capture(target) else {
            return nil
        }

        let capturedQuartzRect = AccessibilityHelper.quartzRect(
            fromAppKitRect: captured.screenRect,
            primaryDisplayHeight: primaryHeight
        )
        guard let lines = try? await VisionOCRService.recognizeLines(
            in: captured.cgImage,
            recognitionLevel: .fast,
            usesLanguageCorrection: false
        ) else {
            return nil
        }

        let observations: [(text: String, quartzRect: CGRect)] = lines.map { line in
            let topLeft = AccessibilityHelper.topLeftNormalizedRect(fromVisionNormalizedRect: line.normalizedRect)
            let qRect = CGRect(
                x: capturedQuartzRect.minX + topLeft.minX * capturedQuartzRect.width,
                y: capturedQuartzRect.minY + topLeft.minY * capturedQuartzRect.height,
                width: topLeft.width * capturedQuartzRect.width,
                height: topLeft.height * capturedQuartzRect.height
            )
            return (line.text, qRect)
        }

        return checkDestructiveTarget(atQuartzPoint: point, ocrObservations: observations, withinRadius: 40.0)
    }

    private nonisolated static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return hypot(dx, dy)
    }

    // MARK: - One-Shot Calibration

    /// Captures `NavFrame` ONCE at Start and builds a cached `NavPlan` for the entire session.
    static func calibrate(
        target: ScreenCaptureService.CaptureTarget,
        manualTotalQuestions: Int? = nil,
        questionFrameProgress: QuestionProgress? = nil
    ) async throws -> NavPlan {
        let captured = try await ScreenCaptureService.capture(target)
        let quartzNavRect = AccessibilityHelper.quartzRect(
            fromAppKitRect: captured.screenRect,
            primaryDisplayHeight: target.primaryDisplayHeight
        )
        let tokens = try await recognizeNavigationTokens(in: captured.cgImage)
        let circles = detectQuestionCircles(in: captured.cgImage, tokens: tokens)
        let rawPlan = buildNavPlan(
            from: tokens,
            quartzNavRect: quartzNavRect,
            totalQuestionsHint: manualTotalQuestions ?? questionFrameProgress?.totalQuestions,
            circles: circles
        )
        let resolvedTotal = resolveTotalQuestions(
            manualOverride: manualTotalQuestions,
            questionFrameTotal: questionFrameProgress?.totalQuestions,
            navPlan: rawPlan
        )
        let finalPlan = rawPlan.withTotalQuestions(resolvedTotal)

        let pitchDesc = finalPlan.barPitchDX.map { String(format: "%.1fpt", $0) } ?? "nil"
        print(
            "[OpticCue][NavCalibrator] frame=(\(Int(quartzNavRect.minX)), \(Int(quartzNavRect.minY)), "
                + "\(Int(quartzNavRect.width))x\(Int(quartzNavRect.height))) | mode=\(finalPlan.modeSummary) "
                + "| ocrNumbers=\(finalPlan.detectedNumbers) | pitchDX=\(pitchDesc) "
                + "| total=\(finalPlan.totalQuestions.map(String.init) ?? "auto-stop(100)")"
        )
        return finalPlan
    }

    /// Lightweight live preview for Setup Mode feedback badge and target dots.
    static func previewFraming(
        target: ScreenCaptureService.CaptureTarget,
        manualTotalQuestions: Int? = nil
    ) async throws -> NavPlan {
        let captured = try await ScreenCaptureService.capture(target)
        let quartzNavRect = AccessibilityHelper.quartzRect(
            fromAppKitRect: captured.screenRect,
            primaryDisplayHeight: target.primaryDisplayHeight
        )
        let tokens = try await recognizeNavigationTokens(in: captured.cgImage)
        return buildNavPlan(
            from: tokens,
            quartzNavRect: quartzNavRect,
            totalQuestionsHint: manualTotalQuestions,
            circles: detectQuestionCircles(in: captured.cgImage, tokens: tokens)
        )
    }

    /// Visual question buttons (numbered or ticked ✓), excluding chrome text such as section labels,
    /// `3/3` counters, Mark for review, Finish and the prev / next arrows.
    nonisolated static func detectQuestionCircles(in image: CGImage, tokens: [DetectedToken]) -> [NavCircleDetector.Circle] {
        let chrome = tokens.filter { isChromeToken($0.text) }.map {
            CoordinateMapper.topLeftNormalizedRect(fromVisionNormalizedRect: $0.visionBox).insetBy(dx: -0.004, dy: -0.04)
        }
        return NavCircleDetector.detect(in: image, excluding: chrome)
    }

    /// Text that is never a question button. Single glyphs (a digit, or a ✓ read as "v") are kept, except arrows.
    nonisolated static func isChromeToken(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if isArrowNextSymbol(trimmed) || ["<", "‹", "«", "←", "|<", "<<"].contains(trimmed) { return true }
        if trimmed.contains("/") || trimmed.contains(":") { return true }
        if isExplicitNextLabel(trimmed) || matchDestructiveKeyword(in: trimmed) != nil { return true }
        let letters = trimmed.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        return letters >= 2
    }

    /// Section labels in a combined NavFrame ("WEB DEV", "CODING", "QUIZ", "PRACTICE · 3").
    nonisolated static let sectionLabels: Set<String> = [
        "practice", "web dev", "webdev", "web", "dev", "coding", "code", "quiz", "mcq", "dsa", "section",
        "assessment", "aptitude", "technical", "part", "module", "exercise", "exercises", "test"
    ]

    /// `PRACTICE · 3` / `QUIZ: 5` as one token → 3 / 5 (the number of questions in that section).
    nonisolated static func parseSectionCount(_ raw: String) -> Int? {
        let lower = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let labels = sectionLabels.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        let pattern = "^(?:\(labels))\\s*[·•:\\-–(\\[]\\s*(\\d{1,3})\\s*[)\\]]?$"
        guard let groups = firstRegexMatchGroups(pattern: pattern, in: lower), let count = Int(groups[0]), (1...500).contains(count) else {
            return nil
        }
        return count
    }

    /// Resolution priority:
    /// 1. User's manual Total Questions setting (if > 0)
    /// 2. Parsed total from QuestionFrame OCR (or NavFrame progress indicator e.g. `1 of 15`)
    /// 3. Highest detected number in NavFrame (ONLY when in `.numberedBar` mode)
    /// 4. `nil` -> Continuous Auto-Stop Mode (safety cap 100)
    nonisolated static func resolveTotalQuestions(
        manualOverride: Int?,
        questionFrameTotal: Int?,
        navPlan: NavPlan
    ) -> Int? {
        if let manualOverride, manualOverride > 0 {
            return manualOverride
        }
        if let questionFrameTotal, questionFrameTotal > 0 {
            return questionFrameTotal
        }
        // An explicit count in the NavFrame (`PRACTICE · 3`, `< 2/19 >`, the N of `3/3`) beats counting buttons.
        if let navProgress = navPlan.inferredProgressTotal, navProgress > 0 {
            return navProgress
        }
        if let navBarMax = navPlan.numberedBarMaxQuestion, navBarMax > 0 {
            return navBarMax
        }
        return nil
    }

    nonisolated static func buildNavPlan(
        from tokens: [DetectedToken],
        quartzNavRect: CGRect,
        totalQuestionsHint: Int? = nil,
        calibratedAt: Date = Date(),
        circles: [NavCircleDetector.Circle] = []
    ) -> NavPlan {
        let navCenter = AccessibilityHelper.quartzScreenPoint(
            forNormalizedTopLeftRect: CGRect(x: 0, y: 0, width: 1, height: 1),
            insideQuartzRect: quartzNavRect
        )

        var candidateNumbers: [Int: [CGPoint]] = [:]
        var explicitNextPoint: CGPoint?
        var fallbackArrowPoint: CGPoint?
        var inferredProgressTotal: Int?

        // Section counts ("PRACTICE · 3", "WEB DEV · 2") add up to the total; they are never question buttons.
        var sectionTotal = 0
        var digitAnchors: [(number: Int, point: CGPoint)] = []
        let ordered = tokens.sorted { $0.visionBox.minX < $1.visionBox.minX }
        let topLeftBoxes = ordered.map { CoordinateMapper.topLeftNormalizedRect(fromVisionNormalizedRect: $0.visionBox) }
        func insideCircle(_ box: CGRect) -> Bool {
            let point = CGPoint(x: box.midX, y: box.midY)
            return circles.contains { $0.rect.insetBy(dx: -0.004, dy: -0.02).contains(point) }
        }
        var sectionCountIndices = Set<Int>()
        for (index, token) in ordered.enumerated() {
            let trimmed = token.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let count = parseSectionCount(trimmed) {
                sectionTotal += count
                sectionCountIndices.insert(index)
                continue
            }
            guard let number = parseQuestionNumberToken(trimmed) else { continue }
            if insideCircle(topLeftBoxes[index]) {
                digitAnchors.append((number, CGPoint(x: topLeftBoxes[index].midX, y: topLeftBoxes[index].midY)))
                continue
            }
            // "PRACTICE" "·" "3" split into tokens: a number right after a bullet / section label on the same row.
            guard index > 0 else { continue }
            let previous = ordered[index - 1].text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let sameRow = abs(topLeftBoxes[index - 1].midY - topLeftBoxes[index].midY) < max(0.15, topLeftBoxes[index].height)
            let afterBullet = ["·", "•", "-", "–", ":"].contains(previous)
                && index > 1 && sectionLabels.contains(ordered[index - 2].text.lowercased().trimmingCharacters(in: .whitespaces))
            let afterLabel = sectionLabels.contains(previous) && !circles.isEmpty
            if sameRow && (afterBullet || afterLabel) {
                sectionTotal += number
                sectionCountIndices.insert(index)
            }
        }
        if sectionTotal > 0 {
            inferredProgressTotal = sectionTotal
        }

        for (index, token) in ordered.enumerated() {
            let trimmed = token.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !sectionCountIndices.contains(index) else { continue }

            let screenPoint = screenCenter(ofVisionBox: token.visionBox, in: quartzNavRect)

            // `X/N` counters give the total N only — `3/3` never means "nothing left to do".
            if let progressTotal = parseProgressTotal(from: trimmed) {
                if sectionTotal == 0 {
                    inferredProgressTotal = max(inferredProgressTotal ?? 0, progressTotal)
                }
                continue
            }

            if matchDestructiveKeyword(in: trimmed) != nil {
                continue
            }

            if isExplicitNextLabel(trimmed) {
                if explicitNextPoint == nil {
                    explicitNextPoint = screenPoint
                }
                continue
            }

            if isArrowNextSymbol(trimmed) {
                if fallbackArrowPoint == nil {
                    fallbackArrowPoint = screenPoint
                }
                continue
            }

            if isIgnoredControlToken(trimmed) {
                continue
            }

            if let questionNumber = parseQuestionNumberToken(trimmed) {
                // With buttons found by shape, a digit outside every button is a label, not a question.
                if circles.count >= 2 && !insideCircle(topLeftBoxes[index]) { continue }
                candidateNumbers[questionNumber, default: []].append(screenPoint)
            }
        }

        // Disambiguate repeated numbers (e.g. "ASSESSMENT · 15" on left + circle "15" on right)
        // by preferring the rightmost monotonic coordinate for higher numbers when multiple exist.
        var rawDetectedNumbers: [Int: CGPoint] = [:]
        for (num, points) in candidateNumbers {
            if points.count == 1, let only = points.first {
                rawDetectedNumbers[num] = only
            } else if let rightmost = points.max(by: { $0.x < $1.x }) {
                rawDetectedNumbers[num] = rightmost
            }
        }

        // Compact NavFrame placed tightly over ">" / Next icon always uses directCenter
        // and never triggers single-digit total=1 stops.
        if quartzNavRect.width <= compactNavFrameMaxWidth {
            return NavPlan(
                mode: .directCenter(point: navCenter),
                totalQuestions: inferredProgressTotal,
                calibratedAt: calibratedAt,
                detectedNumbers: [],
                barPitchDX: nil,
                navBounds: quartzNavRect,
                fallbackNextPoint: navCenter,
                inferredProgressTotal: inferredProgressTotal,
                setupHelperText: "✓ Next button mode (will click center)",
                isValidSetupFraming: true
            )
        }

        let nextFallback = explicitNextPoint ?? fallbackArrowPoint

        // Question buttons found by shape — numbered AND ticked ✓ — numbered left to right as 1…N.
        if circles.count >= 2, circles.count >= Set(candidateNumbers.keys).count {
            let slots = NavCircleDetector.slots(for: circles, digitAnchors: digitAnchors)
            var coords: [Int: CGPoint] = [:]
            for (number, circle) in slots {
                coords[number] = CoordinateMapper.quartzPoint(normalized: circle.center, inQuartzFrame: quartzNavRect)
            }
            let ticked = max(0, circles.count - digitAnchors.count)
            let explicitTotal = inferredProgressTotal
            let resolvedTotal = explicitTotal ?? coords.keys.max()
            let pitch: CGFloat? = circles.count >= 2
                ? (circles.last!.center.x - circles.first!.center.x) / CGFloat(circles.count - 1) * quartzNavRect.width
                : nil
            return NavPlan(
                mode: .numberedBar(coords: coords),
                totalQuestions: resolvedTotal,
                calibratedAt: calibratedAt,
                detectedNumbers: coords.keys.sorted(),
                barPitchDX: pitch,
                navBounds: quartzNavRect,
                fallbackNextPoint: nextFallback,
                inferredProgressTotal: inferredProgressTotal,
                setupHelperText: "✓ \(coords.count) question buttons detected" + (ticked > 0 ? " (\(ticked) answered ✓)" : ""),
                isValidSetupFraming: true
            )
        }

        // Numbered bar calibration (requires >= 2 distinct numbered buttons so stray digits like "1" never misclassify).
        if rawDetectedNumbers.count >= 2,
           let fit = fitHorizontalNumberBar(from: rawDetectedNumbers, in: quartzNavRect) {
            var coords = Dictionary(uniqueKeysWithValues: fit.inliers)
            let inlierKeys = fit.inliers.map(\.key).sorted()
            let inlierMax = inlierKeys.max() ?? 0
            let targetTotal = max(inlierMax, inferredProgressTotal ?? 0, totalQuestionsHint ?? 0)

            if targetTotal >= 1 {
                for q in 1...targetTotal {
                    let predictedX = fit.originX + CGFloat(q) * fit.pitchDX
                    guard predictedX >= quartzNavRect.minX - 4.0,
                          predictedX <= quartzNavRect.maxX + 4.0
                    else {
                        continue
                    }
                    let clampedX = min(max(predictedX, quartzNavRect.minX + 2.0), quartzNavRect.maxX - 2.0)
                    let clampedY = min(max(fit.centerY, quartzNavRect.minY + 2.0), quartzNavRect.maxY - 2.0)
                    let predictedPoint = CGPoint(x: clampedX, y: clampedY)

                    if let existing = coords[q] {
                        let expectedTol = max(8.0, fit.pitchDX * 0.45)
                        if abs(existing.x - predictedX) > expectedTol {
                            coords[q] = predictedPoint
                        }
                    } else {
                        coords[q] = predictedPoint
                    }
                }
            }

            let barMax = coords.keys.max()
            let resolvedTotal = [barMax, inferredProgressTotal].compactMap { $0 }.max()
            return NavPlan(
                mode: .numberedBar(coords: coords),
                totalQuestions: resolvedTotal,
                calibratedAt: calibratedAt,
                detectedNumbers: inlierKeys,
                barPitchDX: fit.pitchDX,
                navBounds: quartzNavRect,
                fallbackNextPoint: nextFallback,
                inferredProgressTotal: inferredProgressTotal,
                setupHelperText: "✓ \(coords.count) numbered buttons detected",
                isValidSetupFraming: true
            )
        }

        if rawDetectedNumbers.count >= 2 {
            let sortedKeys = rawDetectedNumbers.keys.sorted()
            let resolvedTotal = [sortedKeys.max(), inferredProgressTotal].compactMap { $0 }.max()
            return NavPlan(
                mode: .numberedBar(coords: rawDetectedNumbers),
                totalQuestions: resolvedTotal,
                calibratedAt: calibratedAt,
                detectedNumbers: sortedKeys,
                barPitchDX: nil,
                navBounds: quartzNavRect,
                fallbackNextPoint: nextFallback,
                inferredProgressTotal: inferredProgressTotal,
                setupHelperText: "✓ \(rawDetectedNumbers.count) numbered buttons detected",
                isValidSetupFraming: true
            )
        }

        if let nextPoint = explicitNextPoint ?? fallbackArrowPoint {
            return NavPlan(
                mode: .nextButton(point: nextPoint),
                totalQuestions: inferredProgressTotal,
                calibratedAt: calibratedAt,
                detectedNumbers: [],
                barPitchDX: nil,
                navBounds: quartzNavRect,
                fallbackNextPoint: nextPoint,
                inferredProgressTotal: inferredProgressTotal,
                setupHelperText: "✓ Next button mode (will click center)",
                isValidSetupFraming: true
            )
        }

        // Wide frame (> 110pt) with no numbered bar and no recognized Next / '>' token.
        return NavPlan(
            mode: .directCenter(point: navCenter),
            totalQuestions: inferredProgressTotal,
            calibratedAt: calibratedAt,
            detectedNumbers: [],
            barPitchDX: nil,
            navBounds: quartzNavRect,
            fallbackNextPoint: navCenter,
            inferredProgressTotal: inferredProgressTotal,
            setupHelperText: "Tip: Shrink tightly around numbers 1..15 OR only around the '>' button",
            isValidSetupFraming: false
        )
    }

    // MARK: - QuestionFrame Progress Parsing

    /// Parses QuestionFrame OCR once at Start to extract `(startingQuestionIndex, totalQuestions)`
    /// from headers like `QUESTION 1 OF 15`, `QUESTION 6 OF 15 · CHOOSE ONE ANSWER`, `1 / 15`, or `Q1 of 15`.
    nonisolated static func parseQuestionFrameProgress(from lines: [OCRLine]) -> QuestionProgress {
        guard !lines.isEmpty else {
            return QuestionProgress(currentQuestion: nil, totalQuestions: nil)
        }

        let visualRows = VisionOCRService.extractVisualRows(from: lines)
        var candidates: [(text: String, isTopHalf: Bool)] = visualRows.map { row in
            (row.fullText, row.topLeftRect.midY <= 0.50)
        }
        for line in lines {
            let isTop = (1.0 - line.normalizedRect.midY) <= 0.50
            candidates.append((line.text, isTop))
        }

        var bestCurrent: Int?
        var bestTotal: Int?

        // Pass 1: Explicit "QUESTION N OF M" / "Q1 of 15" headers.
        for candidate in candidates {
            if let match = parseExplicitQuestionProgress(candidate.text) {
                bestCurrent = bestCurrent ?? match.currentQuestion
                bestTotal = bestTotal ?? match.totalQuestions
                if bestCurrent != nil && bestTotal != nil {
                    return QuestionProgress(currentQuestion: bestCurrent, totalQuestions: bestTotal)
                }
            }
        }

        // Pass 2: Standalone "1 / 15" or "1 of 15" header lines (prefer top half, exclude math/dates).
        let sortedByTop = candidates.sorted { lhs, rhs in
            lhs.isTopHalf && !rhs.isTopHalf
        }
        for candidate in sortedByTop {
            if let match = parseStandaloneRatioProgress(candidate.text) {
                bestCurrent = bestCurrent ?? match.currentQuestion
                bestTotal = bestTotal ?? match.totalQuestions
                if bestCurrent != nil && bestTotal != nil {
                    return QuestionProgress(currentQuestion: bestCurrent, totalQuestions: bestTotal)
                }
            }
        }

        // Pass 3: Partial headers ("Question 3" without total, or "OF 15" without current).
        for candidate in sortedByTop {
            if bestCurrent == nil, let onlyCurrent = parseCurrentOnlyHeader(candidate.text) {
                bestCurrent = onlyCurrent
            }
            if bestTotal == nil, let onlyTotal = parseTotalOnlyHeader(candidate.text) {
                bestTotal = onlyTotal
            }
            if bestCurrent != nil && bestTotal != nil {
                break
            }
        }

        return QuestionProgress(currentQuestion: bestCurrent, totalQuestions: bestTotal)
    }

    private nonisolated static func parseExplicitQuestionProgress(_ raw: String) -> QuestionProgress? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !containsMathOrDateMarkers(trimmed) else { return nil }

        let pattern = #"(?i)\b(?:question|q\.?|item|problem)\s*#?\s*(\d{1,3})\s*(?:of|/)\s*(\d{1,3})\b"#
        guard let groups = firstRegexMatchGroups(pattern: pattern, in: trimmed),
              groups.count == 2,
              let current = Int(groups[0]),
              let total = Int(groups[1]),
              (1...500).contains(current),
              (1...500).contains(total),
              current <= total
        else {
            return nil
        }
        return QuestionProgress(currentQuestion: current, totalQuestions: total)
    }

    private nonisolated static func parseStandaloneRatioProgress(_ raw: String) -> QuestionProgress? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !containsMathOrDateMarkers(trimmed) else { return nil }

        let pattern = #"(?i)^(?:#|page\s*)?(\d{1,3})\s*(?:of|/)\s*(\d{1,3})\s*[:.\-]*$"#
        guard let groups = firstRegexMatchGroups(pattern: pattern, in: trimmed),
              groups.count == 2,
              let current = Int(groups[0]),
              let total = Int(groups[1]),
              (1...500).contains(current),
              (2...500).contains(total),
              current <= total
        else {
            return nil
        }
        return QuestionProgress(currentQuestion: current, totalQuestions: total)
    }

    private nonisolated static func parseCurrentOnlyHeader(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !containsMathOrDateMarkers(trimmed) else { return nil }

        let pattern = #"(?i)^(?:question|q\.?)\s*#?\s*(\d{1,3})(?:\s*[:.\-)]|\s+|$)"#
        guard let groups = firstRegexMatchGroups(pattern: pattern, in: trimmed),
              groups.count == 1,
              let current = Int(groups[0]),
              (1...500).contains(current)
        else {
            return nil
        }
        return current
    }

    private nonisolated static func parseTotalOnlyHeader(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !containsMathOrDateMarkers(trimmed) else { return nil }

        let pattern = #"(?i)^(?:question\s+of|of)\s+(\d{1,3})\b"#
        guard let groups = firstRegexMatchGroups(pattern: pattern, in: trimmed),
              groups.count == 1,
              let total = Int(groups[0]),
              (2...500).contains(total)
        else {
            return nil
        }
        return total
    }

    private nonisolated static func containsMathOrDateMarkers(_ text: String) -> Bool {
        if text.contains("=") || text.contains("+") || text.contains("*") || text.contains("%") || text.contains("?") {
            return true
        }
        let slashCount = text.filter { $0 == "/" }.count
        return slashCount > 1
    }

    private nonisolated static func firstRegexMatchGroups(pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)),
              match.numberOfRanges >= 2
        else {
            return nil
        }
        var results: [String] = []
        for idx in 1..<match.numberOfRanges {
            guard let range = Range(match.range(at: idx), in: text) else { return nil }
            results.append(String(text[range]))
        }
        return results
    }

    // MARK: - Vision Navigation OCR

    static func recognizeNavigationTokens(in image: CGImage) async throws -> [DetectedToken] {
        guard image.width > 0, image.height > 0 else {
            throw CalibrationError.navFrameEmpty
        }

        return try await Task.detached(priority: .userInitiated) {
            let preprocessed = preprocessForOCR(image)
            let ocrImage = preprocessed?.image ?? image
            let transform = preprocessed?.transform

            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            request.minimumTextHeight = 0

            let handler = VNImageRequestHandler(cgImage: ocrImage, options: [:])
            try handler.perform([request])

            let observations = request.results ?? []
            var tokens: [DetectedToken] = []

            for observation in observations {
                guard let candidate = observation.topCandidates(1).first else { continue }
                let fullText = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !fullText.isEmpty else { continue }

                let obsBox = mapToOriginalVisionBox(observation.boundingBox, transform: transform)
                let lowerFull = fullText.lowercased()

                // Skip metadata prefixes like "ASSESSMENT · 15" so the header count never shadows circle #15.
                if lowerFull.contains("assessment") && !isExplicitNextLabel(fullText) {
                    continue
                }

                if isExplicitNextLabel(fullText)
                    || parseProgressTotal(from: fullText) != nil
                    || matchDestructiveKeyword(in: fullText) != nil {
                    tokens.append(DetectedToken(text: fullText, visionBox: obsBox))
                    continue
                }

                // Split multi-token strips (e.g. "< 1 2 3 4 Next" or "15>") using exact sub-range bounding boxes.
                let tokenRanges = navigationTokenRanges(in: candidate.string)
                if tokenRanges.count <= 1 {
                    tokens.append(DetectedToken(text: fullText, visionBox: obsBox))
                    continue
                }

                let totalChars = max(1, candidate.string.count)
                for range in tokenRanges {
                    let word = String(candidate.string[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !word.isEmpty else { continue }

                    let rawSubBox: CGRect
                    if let exact = try? candidate.boundingBox(for: range)?.boundingBox {
                        rawSubBox = exact
                    } else {
                        rawSubBox = proportionalSubBox(
                            of: observation.boundingBox,
                            range: range,
                            in: candidate.string,
                            totalCharacterCount: totalChars
                        )
                    }
                    let mappedBox = mapToOriginalVisionBox(rawSubBox, transform: transform)
                    tokens.append(DetectedToken(text: word, visionBox: mappedBox))
                }
            }

            return tokens
        }.value
    }

    // MARK: - CoreImage Preprocessing

    private nonisolated static func preprocessForOCR(_ image: CGImage) -> (image: CGImage, transform: PreprocessTransform)? {
        let origWidth = CGFloat(image.width)
        let origHeight = CGFloat(image.height)
        guard origWidth > 0, origHeight > 0 else { return nil }

        let upscale: CGFloat = origWidth <= 1200 ? 3.0 : max(1.5, 3600.0 / origWidth)
        let scaledWidth = origWidth * upscale
        let scaledHeight = origHeight * upscale
        let padding: CGFloat = 48.0
        let paddedWidth = scaledWidth + 2.0 * padding
        let paddedHeight = scaledHeight + 2.0 * padding
        let scaledExtent = CGRect(x: 0, y: 0, width: scaledWidth, height: scaledHeight)
        let paddedExtent = CGRect(x: 0, y: 0, width: paddedWidth, height: paddedHeight)

        let isDarkCrop = estimateBorderLuminance(of: image) < 0.5
        let padColor = isDarkCrop ? CIColor.black : CIColor.white

        let ciInput = CIImage(cgImage: image)

        guard let lanczos = CIFilter(name: "CILanczosScaleTransform") else { return nil }
        lanczos.setValue(ciInput, forKey: kCIInputImageKey)
        lanczos.setValue(upscale, forKey: kCIInputScaleKey)
        lanczos.setValue(1.0, forKey: kCIInputAspectRatioKey)
        guard let upscaled = lanczos.outputImage?.cropped(to: scaledExtent) else { return nil }

        guard let contrastFilter = CIFilter(name: "CIColorControls") else { return nil }
        contrastFilter.setValue(upscaled, forKey: kCIInputImageKey)
        contrastFilter.setValue(0.0, forKey: kCIInputSaturationKey)
        contrastFilter.setValue(1.65, forKey: kCIInputContrastKey)
        contrastFilter.setValue(isDarkCrop ? 0.06 : 0.0, forKey: kCIInputBrightnessKey)
        guard let enhanced = contrastFilter.outputImage?.cropped(to: scaledExtent) else { return nil }

        let marginBackground = CIImage(color: padColor).cropped(to: paddedExtent)
        let shifted = enhanced.transformed(by: CGAffineTransform(translationX: padding, y: padding))
        let composited = shifted.composited(over: marginBackground).cropped(to: paddedExtent)

        let ciContext = CIContext()
        guard let rendered = ciContext.createCGImage(composited, from: paddedExtent) else { return nil }

        let transform = PreprocessTransform(
            scaledWidth: scaledWidth,
            scaledHeight: scaledHeight,
            padding: padding,
            paddedWidth: paddedWidth,
            paddedHeight: paddedHeight
        )
        return (rendered, transform)
    }

    private nonisolated static func estimateBorderLuminance(of image: CGImage) -> Double {
        let sampleSize = 16
        var pixels = [UInt8](repeating: 0, count: sampleSize * sampleSize * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &pixels,
            width: sampleSize,
            height: sampleSize,
            bitsPerComponent: 8,
            bytesPerRow: sampleSize * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return 0.0
        }

        context.draw(image, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))
        var sumLuminance = 0.0
        var count = 0

        for y in 0..<sampleSize {
            for x in 0..<sampleSize where x == 0 || x == sampleSize - 1 || y == 0 || y == sampleSize - 1 {
                let idx = (y * sampleSize + x) * 4
                let r = Double(pixels[idx]) / 255.0
                let g = Double(pixels[idx + 1]) / 255.0
                let b = Double(pixels[idx + 2]) / 255.0
                sumLuminance += 0.2126 * r + 0.7152 * g + 0.0722 * b
                count += 1
            }
        }
        return count > 0 ? (sumLuminance / Double(count)) : 0.0
    }

    private nonisolated static func mapToOriginalVisionBox(
        _ rawBox: CGRect,
        transform: PreprocessTransform?
    ) -> CGRect {
        guard let transform else {
            return clampUnitRect(rawBox)
        }
        let minX = (rawBox.minX * transform.paddedWidth - transform.padding) / transform.scaledWidth
        let minY = (rawBox.minY * transform.paddedHeight - transform.padding) / transform.scaledHeight
        let width = (rawBox.width * transform.paddedWidth) / transform.scaledWidth
        let height = (rawBox.height * transform.paddedHeight) / transform.scaledHeight
        return clampUnitRect(CGRect(x: minX, y: minY, width: width, height: height))
    }

    // MARK: - Horizontal Bar Pitch & Linear Interpolation

    private nonisolated static func fitHorizontalNumberBar(
        from detected: [Int: CGPoint],
        in quartzNavRect: CGRect
    ) -> LinearBarFit? {
        let sorted = detected.sorted { $0.key < $1.key }
        guard sorted.count >= 2 else { return nil }

        // Select the horizontal Y-band containing the largest cluster of numbered circles.
        let yTolerance = max(14.0, quartzNavRect.height * 0.35)
        var bestRowEntries: [(key: Int, value: CGPoint)] = []
        for anchor in sorted {
            let band = sorted.filter { abs($0.value.y - anchor.value.y) <= yTolerance }
            if band.count > bestRowEntries.count {
                bestRowEntries = band
            }
        }
        let rowEntries = bestRowEntries
        guard rowEntries.count >= 2 else { return nil }

        var allSlopes: [CGFloat] = []
        for i in 0..<rowEntries.count {
            for j in (i + 1)..<rowEntries.count {
                let dn = rowEntries[j].key - rowEntries[i].key
                let dx = rowEntries[j].value.x - rowEntries[i].value.x
                guard dn > 0 else { continue }
                let slope = dx / CGFloat(dn)
                guard slope >= 6.0, slope <= quartzNavRect.width else { continue }
                allSlopes.append(slope)
            }
        }

        guard !allSlopes.isEmpty else { return nil }
        let sortedPool = allSlopes.sorted()
        let referencePitch = sortedPool[sortedPool.count / 2]
        let pitchTolerance = max(4.0, referencePitch * 0.25)

        let inliers = rowEntries.filter { entry in
            rowEntries.contains { peer in
                guard peer.key != entry.key else { return false }
                let slope = (peer.value.x - entry.value.x) / CGFloat(peer.key - entry.key)
                return abs(slope - referencePitch) <= pitchTolerance
            }
        }

        let fitPoints = inliers.count >= 2 ? inliers : rowEntries
        let count = CGFloat(fitPoints.count)
        let meanQ = fitPoints.reduce(CGFloat(0)) { $0 + CGFloat($1.key) } / count
        let meanX = fitPoints.reduce(CGFloat(0)) { $0 + $1.value.x } / count

        var numerator: CGFloat = 0
        var denominator: CGFloat = 0
        for item in fitPoints {
            let dq = CGFloat(item.key) - meanQ
            numerator += dq * (item.value.x - meanX)
            denominator += dq * dq
        }

        let fittedDX = denominator > 0 ? (numerator / denominator) : referencePitch
        guard fittedDX >= 6.0, fittedDX <= quartzNavRect.width else {
            return nil
        }

        let originX = meanX - fittedDX * meanQ
        let inlierYs = fitPoints.map(\.value.y).sorted()
        let barY = inlierYs[inlierYs.count / 2]
        return LinearBarFit(pitchDX: fittedDX, originX: originX, centerY: barY, inliers: fitPoints)
    }

    // MARK: - Token Parsing & Coordinate Conversion

    static func screenCenter(ofVisionBox visionBox: CGRect, in quartzNavRect: CGRect) -> CGPoint {
        AccessibilityHelper.quartzScreenPoint(
            forVisionNormalizedRect: clampUnitRect(visionBox),
            insideQuartzRect: quartzNavRect
        )
    }

    private nonisolated static func navigationTokenRanges(in string: String) -> [Range<String.Index>] {
        let leadingArrowChars = CharacterSet(charactersIn: "<‹«←|")
        let trailingArrowChars = CharacterSet(charactersIn: ">›»→|")
        var refined: [Range<String.Index>] = []

        for range in whitespaceSeparatedRanges(in: string) {
            var workingRange = range
            var trailingArrowRange: Range<String.Index>?

            let token = String(string[workingRange])
            if token.count > 1,
               let firstScalar = token.unicodeScalars.first,
               leadingArrowChars.contains(firstScalar) {
                let splitIndex = string.index(after: workingRange.lowerBound)
                if splitIndex < workingRange.upperBound {
                    refined.append(workingRange.lowerBound..<splitIndex)
                    workingRange = splitIndex..<workingRange.upperBound
                }
            }

            let remainder = String(string[workingRange])
            if remainder.count > 1,
               let lastScalar = remainder.unicodeScalars.last,
               trailingArrowChars.contains(lastScalar) {
                let splitIndex = string.index(before: workingRange.upperBound)
                if splitIndex > workingRange.lowerBound {
                    trailingArrowRange = splitIndex..<workingRange.upperBound
                    workingRange = workingRange.lowerBound..<splitIndex
                }
            }

            refined.append(workingRange)
            if let trailingArrowRange {
                refined.append(trailingArrowRange)
            }
        }
        return refined
    }

    private nonisolated static func proportionalSubBox(
        of parentBox: CGRect,
        range: Range<String.Index>,
        in string: String,
        totalCharacterCount: Int
    ) -> CGRect {
        let startOffset = string.distance(from: string.startIndex, to: range.lowerBound)
        let length = max(1, string.distance(from: range.lowerBound, to: range.upperBound))
        let startFrac = CGFloat(startOffset) / CGFloat(totalCharacterCount)
        let widthFrac = CGFloat(length) / CGFloat(totalCharacterCount)
        return CGRect(
            x: parentBox.minX + startFrac * parentBox.width,
            y: parentBox.minY,
            width: max(0.001, widthFrac * parentBox.width),
            height: parentBox.height
        )
    }

    private nonisolated static func whitespaceSeparatedRanges(in string: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var tokenStart: String.Index?

        for index in string.indices {
            if string[index].isWhitespace {
                if let start = tokenStart {
                    ranges.append(start..<index)
                    tokenStart = nil
                }
            } else if tokenStart == nil {
                tokenStart = index
            }
        }
        if let start = tokenStart {
            ranges.append(start..<string.endIndex)
        }
        return ranges
    }

    nonisolated static func isIgnoredControlToken(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        let lower = trimmed.lowercased()
        let prevArrows: Set<String> = ["<", "‹", "«", "←", "|<", "<<", "|"]
        if prevArrows.contains(trimmed) {
            return true
        }

        let ignoredLabels: Set<String> = [
            "quiz", "assessment", "mark", "for", "review", "mark for review", "flag", "flagged",
            "practice", "web dev", "web", "dev", "coding", "mcq", "dsa", "section", "aptitude", "technical",
            "prev", "previous", "back", "submit", "finish", "done", "skip", "save",
            "question", "questions", "nav", "menu", "of", "·", "•"
        ]
        if ignoredLabels.contains(lower) {
            return true
        }

        if trimmed.contains(":") || trimmed.contains("/") || trimmed.contains("%") || trimmed.contains("$") {
            return true
        }
        return false
    }

    nonisolated static func parseQuestionNumberToken(_ raw: String) -> Int? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !isIgnoredControlToken(cleaned) else { return nil }

        if (cleaned.hasPrefix("Q") || cleaned.hasPrefix("q")) && cleaned.count > 1 {
            cleaned = String(cleaned.dropFirst())
        }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "()[]{}#.:"))
        guard !cleaned.isEmpty,
              cleaned.allSatisfy(\.isASCII),
              cleaned.allSatisfy(\.isNumber),
              let number = Int(cleaned),
              (1...500).contains(number)
        else {
            return nil
        }
        return number
    }

    nonisolated static func parseProgressTotal(from raw: String) -> Int? {
        let pattern = #"(?i)^(?:question\s*|q\s*)?\d+\s*(?:of|/)\s*(\d+)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..<raw.endIndex, in: raw)),
              match.numberOfRanges == 2,
              let totalRange = Range(match.range(at: 1), in: raw),
              let total = Int(raw[totalRange]),
              (2...500).contains(total)
        else {
            return nil
        }
        return total
    }

    nonisolated static func isExplicitNextLabel(_ raw: String) -> Bool {
        let lower = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "  ", with: " ")
        let normalized = lower.trimmingCharacters(in: CharacterSet(charactersIn: " >›»→-"))
        return normalized == "next" || normalized == "next question" || normalized == "continue"
    }

    nonisolated static func isArrowNextSymbol(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == ">" || trimmed == "›" || trimmed == "»" || trimmed == "→" || trimmed == ">|" || trimmed == ">>"
    }

    private nonisolated static func clampUnitRect(_ rect: CGRect) -> CGRect {
        let minX = min(max(rect.minX, 0), 1)
        let minY = min(max(rect.minY, 0), 1)
        let maxX = min(max(rect.maxX, minX), 1)
        let maxY = min(max(rect.maxY, minY), 1)
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
