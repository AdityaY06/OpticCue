import CoreGraphics
import CoreImage
import Foundation
import Vision

enum NavCalibrator {
    static let compactNavFrameMaxWidth: CGFloat = 110.0

    enum NavMode: String, Sendable, Equatable {
        case directButtonCompact = "DirectCenter(compact<=110pt)"
        case directButtonFallback = "DirectCenter(fallback)"
        case numberedBar = "NumberedBar(OCR)"
        case numberedBarInterpolated = "NumberedBar(OCR+Interpolated)"
        case explicitNextButton = "ExplicitNext(OCR)"
        case arrowNextButton = "ArrowNext(OCR)"
    }

    struct ResolvedTarget: Sendable, Equatable {
        let point: CGPoint
        let modeDescription: String
    }

    struct CalibrationResult: Sendable, Equatable {
        let navCoords: [Int: CGPoint]
        let nextButtonPoint: CGPoint?
        let detectedTotalQuestions: Int?
        let calibratedAt: Date
        let navMode: NavMode
        let detectedNumbers: [Int]
        let barPitchDX: CGFloat?
        let barOriginX: CGFloat?
        let barCenterY: CGFloat?
        let navBounds: CGRect?

        init(
            navCoords: [Int: CGPoint],
            nextButtonPoint: CGPoint?,
            detectedTotalQuestions: Int?,
            calibratedAt: Date,
            navMode: NavMode = .numberedBar,
            detectedNumbers: [Int] = [],
            barPitchDX: CGFloat? = nil,
            barOriginX: CGFloat? = nil,
            barCenterY: CGFloat? = nil,
            navBounds: CGRect? = nil
        ) {
            self.navCoords = navCoords
            self.nextButtonPoint = nextButtonPoint
            self.detectedTotalQuestions = detectedTotalQuestions
            self.calibratedAt = calibratedAt
            self.navMode = navMode
            self.detectedNumbers = detectedNumbers
            self.barPitchDX = barPitchDX
            self.barOriginX = barOriginX
            self.barCenterY = barCenterY
            self.navBounds = navBounds
        }

        func interpolatedPoint(forQuestion question: Int) -> CGPoint? {
            guard question >= 1,
                  let dx = barPitchDX,
                  let originX = barOriginX,
                  let centerY = barCenterY,
                  let bounds = navBounds
            else {
                return nil
            }
            let predictedX = originX + CGFloat(question) * dx
            guard predictedX >= bounds.minX - 4.0, predictedX <= bounds.maxX + 4.0 else {
                return nil
            }
            let clampedX = min(max(predictedX, bounds.minX + 2.0), bounds.maxX - 2.0)
            let clampedY = min(max(centerY, bounds.minY + 2.0), bounds.maxY - 2.0)
            return CGPoint(x: clampedX, y: clampedY)
        }

        func resolveTarget(forNextQuestion nextQuestion: Int) -> ResolvedTarget? {
            if navMode == .directButtonCompact || navMode == .directButtonFallback {
                guard let nextButtonPoint else { return nil }
                return ResolvedTarget(point: nextButtonPoint, modeDescription: navMode.rawValue)
            }

            if let coord = navCoords[nextQuestion] {
                let description = detectedNumbers.contains(nextQuestion)
                    ? "NumberedBar(OCR #\(nextQuestion))"
                    : "NumberedBar(Interpolated #\(nextQuestion))"
                return ResolvedTarget(point: coord, modeDescription: description)
            }

            if let interpolated = interpolatedPoint(forQuestion: nextQuestion) {
                return ResolvedTarget(
                    point: interpolated,
                    modeDescription: "NumberedBar(Interpolated #\(nextQuestion))"
                )
            }

            if let nextButtonPoint {
                return ResolvedTarget(point: nextButtonPoint, modeDescription: navMode.rawValue)
            }

            return nil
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

    /// Captures `NavFrame` ONCE and runs Apple Vision OCR to build a cached screen-coordinate map.
    static func calibrate(
        target: ScreenCaptureService.CaptureTarget,
        totalQuestionsHint: Int? = nil
    ) async throws -> CalibrationResult {
        let captured = try await ScreenCaptureService.capture(target)
        let quartzNavRect = AccessibilityHelper.quartzRect(
            fromAppKitRect: captured.screenRect,
            primaryDisplayHeight: target.primaryDisplayHeight
        )
        let tokens = try await recognizeNavigationTokens(in: captured.cgImage)
        let result = buildCalibrationResult(
            from: tokens,
            quartzNavRect: quartzNavRect,
            totalQuestionsHint: totalQuestionsHint
        )

        let nextDesc = result.nextButtonPoint.map {
            String(format: "(%.1f, %.1f)", $0.x, $0.y)
        } ?? "nil"
        let pitchDesc = result.barPitchDX.map { String(format: "%.1fpt", $0) } ?? "nil"
        print(
            "[OpticCue][NavCalibrator] frame=(\(Int(quartzNavRect.minX)), \(Int(quartzNavRect.minY)), "
                + "\(Int(quartzNavRect.width))x\(Int(quartzNavRect.height))) | mode=\(result.navMode.rawValue) "
                + "| ocrNumbers=\(result.detectedNumbers) | mapped=\(result.navCoords.count) "
                + "| pitchDX=\(pitchDesc) | total=\(result.detectedTotalQuestions.map(String.init) ?? "nil") "
                + "| nextBtn=\(nextDesc)"
        )
        return result
    }

    static func buildCalibrationResult(
        from tokens: [DetectedToken],
        quartzNavRect: CGRect,
        totalQuestionsHint: Int? = nil,
        calibratedAt: Date = Date()
    ) -> CalibrationResult {
        let navCenter = AccessibilityHelper.quartzScreenPoint(
            forNormalizedTopLeftRect: CGRect(x: 0, y: 0, width: 1, height: 1),
            insideQuartzRect: quartzNavRect
        )

        var rawDetectedNumbers: [Int: CGPoint] = [:]
        var explicitNextPoint: CGPoint?
        var fallbackArrowPoint: CGPoint?
        var inferredProgressTotal: Int?

        for token in tokens {
            let trimmed = token.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let screenPoint = screenCenter(ofVisionBox: token.visionBox, in: quartzNavRect)

            if let progressTotal = parseProgressTotal(from: trimmed) {
                inferredProgressTotal = max(inferredProgressTotal ?? 0, progressTotal)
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

            if let questionNumber = parseQuestionNumberToken(trimmed) {
                if rawDetectedNumbers[questionNumber] == nil {
                    rawDetectedNumbers[questionNumber] = screenPoint
                }
            }
        }

        // Direct-button mode when the user sizes NavFrame compactly over an icon-only ">" button.
        if quartzNavRect.width <= compactNavFrameMaxWidth {
            return CalibrationResult(
                navCoords: [:],
                nextButtonPoint: navCenter,
                detectedTotalQuestions: inferredProgressTotal,
                calibratedAt: calibratedAt,
                navMode: .directButtonCompact,
                detectedNumbers: [],
                navBounds: quartzNavRect
            )
        }

        let sortedDetectedKeys = rawDetectedNumbers.keys.sorted()
        let detectedMax = sortedDetectedKeys.max()
        let detectedTotal = [detectedMax, inferredProgressTotal].compactMap { $0 }.max()

        // Horizontal bar linear pitch computation & interpolation when >= 2 numbers are detected.
        if rawDetectedNumbers.count >= 2,
           let fit = fitHorizontalNumberBar(from: rawDetectedNumbers, in: quartzNavRect) {
            var interpolatedCoords = Dictionary(uniqueKeysWithValues: fit.inliers)
            let inlierKeys = fit.inliers.map(\.key)
            let inlierMax = inlierKeys.max()
            let targetTotal = max(inlierMax ?? 0, inferredProgressTotal ?? 0, totalQuestionsHint ?? 0)
            var didInterpolate = false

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

                    if let existing = interpolatedCoords[q] {
                        let expectedTol = max(8.0, fit.pitchDX * 0.45)
                        if abs(existing.x - predictedX) > expectedTol {
                            interpolatedCoords[q] = predictedPoint
                            didInterpolate = true
                        }
                    } else {
                        interpolatedCoords[q] = predictedPoint
                        didInterpolate = true
                    }
                }
            }

            let resolvedTotal = [interpolatedCoords.keys.max(), inferredProgressTotal].compactMap { $0 }.max()
            return CalibrationResult(
                navCoords: interpolatedCoords,
                nextButtonPoint: explicitNextPoint ?? fallbackArrowPoint,
                detectedTotalQuestions: resolvedTotal,
                calibratedAt: calibratedAt,
                navMode: didInterpolate ? .numberedBarInterpolated : .numberedBar,
                detectedNumbers: inlierKeys.sorted(),
                barPitchDX: fit.pitchDX,
                barOriginX: fit.originX,
                barCenterY: fit.centerY,
                navBounds: quartzNavRect
            )
        }

        if rawDetectedNumbers.count >= 2 {
            return CalibrationResult(
                navCoords: rawDetectedNumbers,
                nextButtonPoint: explicitNextPoint ?? fallbackArrowPoint,
                detectedTotalQuestions: detectedTotal,
                calibratedAt: calibratedAt,
                navMode: .numberedBar,
                detectedNumbers: sortedDetectedKeys,
                navBounds: quartzNavRect
            )
        }

        if let explicitNextPoint {
            return CalibrationResult(
                navCoords: rawDetectedNumbers,
                nextButtonPoint: explicitNextPoint,
                detectedTotalQuestions: detectedTotal,
                calibratedAt: calibratedAt,
                navMode: .explicitNextButton,
                detectedNumbers: sortedDetectedKeys,
                navBounds: quartzNavRect
            )
        }

        if let fallbackArrowPoint {
            return CalibrationResult(
                navCoords: rawDetectedNumbers,
                nextButtonPoint: fallbackArrowPoint,
                detectedTotalQuestions: detectedTotal,
                calibratedAt: calibratedAt,
                navMode: .arrowNextButton,
                detectedNumbers: sortedDetectedKeys,
                navBounds: quartzNavRect
            )
        }

        // Direct-button fallback: OCR found no "Next" text and fewer than 2 numbers.
        return CalibrationResult(
            navCoords: [:],
            nextButtonPoint: navCenter,
            detectedTotalQuestions: detectedTotal,
            calibratedAt: calibratedAt,
            navMode: .directButtonFallback,
            detectedNumbers: sortedDetectedKeys,
            navBounds: quartzNavRect
        )
    }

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
            // Disable language correction and height filtering so isolated single digits ("1".."9") are preserved.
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
                if isExplicitNextLabel(fullText) || parseProgressTotal(from: fullText) != nil {
                    tokens.append(DetectedToken(text: fullText, visionBox: obsBox))
                    continue
                }

                // Split multi-token strips (e.g. "1 2 3 4 Next" or "15>") using exact sub-range bounding boxes.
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

        let upscale: CGFloat = 3.0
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

        let sortedYs = sorted.map(\.value.y).sorted()
        let medianY = sortedYs[sortedYs.count / 2]
        let yTolerance = max(14.0, quartzNavRect.height * 0.35)
        let rowEntries = sorted.filter { abs($0.value.y - medianY) <= yTolerance }
        guard rowEntries.count >= 2 else { return nil }

        // Gather positive left-to-right slopes across all pairs to estimate uniform horizontal pitch.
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

        // Retain entries that agree with the horizontal pitch to resist stray outlier digits.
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
        let arrowCharacters = CharacterSet(charactersIn: ">›»→")
        var refined: [Range<String.Index>] = []

        for range in whitespaceSeparatedRanges(in: string) {
            let token = String(string[range])
            if token.count > 1,
               let lastScalar = token.unicodeScalars.last,
               arrowCharacters.contains(lastScalar) {
                let splitIndex = string.index(before: range.upperBound)
                if splitIndex > range.lowerBound {
                    refined.append(range.lowerBound..<splitIndex)
                    refined.append(splitIndex..<range.upperBound)
                    continue
                }
            }
            refined.append(range)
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

    nonisolated static func parseQuestionNumberToken(_ raw: String) -> Int? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }

        // Strip common surrounding badge punctuation like "(1)", "[1]", "1.", "#1", "Q1".
        if cleaned.uppercased().hasPrefix("Q") && cleaned.count > 1 {
            cleaned = String(cleaned.dropFirst())
        }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "()[]{}#.:"))
        guard !cleaned.isEmpty, cleaned.allSatisfy(\.isASCII), cleaned.allSatisfy(\.isNumber),
              let number = Int(cleaned), (1...500).contains(number)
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
              (1...500).contains(total)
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
        return trimmed == ">" || trimmed == "›" || trimmed == "»" || trimmed == "→"
    }

    private nonisolated static func clampUnitRect(_ rect: CGRect) -> CGRect {
        let minX = min(max(rect.minX, 0), 1)
        let minY = min(max(rect.minY, 0), 1)
        let maxX = min(max(rect.maxX, minX), 1)
        let maxY = min(max(rect.maxY, minY), 1)
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
