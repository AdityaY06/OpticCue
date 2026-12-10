import CoreGraphics
import Foundation
import Vision

enum NavCalibrator {
    struct CalibrationResult: Sendable, Equatable {
        let navCoords: [Int: CGPoint]
        let nextButtonPoint: CGPoint?
        let detectedTotalQuestions: Int?
        let calibratedAt: Date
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

    /// Captures `NavFrame` ONCE and runs Apple Vision OCR to build a cached screen-coordinate map.
    static func calibrate(target: ScreenCaptureService.CaptureTarget) async throws -> CalibrationResult {
        let captured = try await ScreenCaptureService.capture(target)
        let quartzNavRect = ScreenCaptureService.quartzRect(
            fromAppKitRect: captured.screenRect,
            primaryDisplayHeight: target.primaryDisplayHeight
        )
        let tokens = try await recognizeNavigationTokens(in: captured.cgImage)
        return buildCalibrationResult(from: tokens, quartzNavRect: quartzNavRect)
    }

    static func buildCalibrationResult(
        from tokens: [DetectedToken],
        quartzNavRect: CGRect,
        calibratedAt: Date = Date()
    ) -> CalibrationResult {
        var navCoords: [Int: CGPoint] = [:]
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
                if navCoords[questionNumber] == nil {
                    navCoords[questionNumber] = screenPoint
                }
            }
        }

        let detectedTotal = [navCoords.keys.max(), inferredProgressTotal].compactMap { $0 }.max()
        return CalibrationResult(
            navCoords: navCoords,
            nextButtonPoint: explicitNextPoint ?? fallbackArrowPoint,
            detectedTotalQuestions: detectedTotal,
            calibratedAt: calibratedAt
        )
    }

    static func recognizeNavigationTokens(in image: CGImage) async throws -> [DetectedToken] {
        guard image.width > 0, image.height > 0 else {
            throw CalibrationError.navFrameEmpty
        }

        return try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            // Disable language correction so short numeric badges ("1", "2", "10") aren't rewritten to letters.
            request.usesLanguageCorrection = false

            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            try handler.perform([request])

            let observations = request.results ?? []
            var tokens: [DetectedToken] = []

            for observation in observations {
                guard let candidate = observation.topCandidates(1).first else { continue }
                let fullText = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !fullText.isEmpty else { continue }

                if isExplicitNextLabel(fullText) || parseProgressTotal(from: fullText) != nil {
                    tokens.append(DetectedToken(text: fullText, visionBox: clampUnitRect(observation.boundingBox)))
                    continue
                }

                // Split multi-token strips (e.g. "1 2 3 4 Next") using exact sub-range bounding boxes.
                let wordRanges = whitespaceSeparatedRanges(in: candidate.string)
                if wordRanges.count <= 1 {
                    tokens.append(DetectedToken(text: fullText, visionBox: clampUnitRect(observation.boundingBox)))
                    continue
                }

                for range in wordRanges {
                    let word = String(candidate.string[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !word.isEmpty else { continue }
                    let subBox = (try? candidate.boundingBox(for: range)?.boundingBox) ?? observation.boundingBox
                    tokens.append(DetectedToken(text: word, visionBox: clampUnitRect(subBox)))
                }
            }

            return tokens
        }.value
    }

    // MARK: - Token Parsing & Coordinate Conversion

    static func screenCenter(ofVisionBox visionBox: CGRect, in quartzNavRect: CGRect) -> CGPoint {
        let clamped = clampUnitRect(visionBox)
        let normX = clamped.midX
        let normYFromTop = 1.0 - clamped.midY
        return CGPoint(
            x: quartzNavRect.minX + normX * quartzNavRect.width,
            y: quartzNavRect.minY + normYFromTop * quartzNavRect.height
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
