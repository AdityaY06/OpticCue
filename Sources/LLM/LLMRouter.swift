import CoreGraphics
import Foundation

enum LLMRouter {
    struct SlotCandidate: Identifiable, Sendable, Equatable {
        let id: UUID
        let name: String
        let provider: AppState.Provider
        let baseURL: String
        let modelName: String
        let fallbackModelName: String
        let apiKey: String
        let isEnabled: Bool
        let dailyRequestCap: Int?
    }

    struct RouteRequestConfig: Sendable {
        let assistanceMode: AppState.AssistanceMode
        let groundingMode: AppState.GroundingMode
        let fullRowHighlight: Bool
        let slots: [SlotCandidate]

        var maxTokens: Int {
            LLMRouter.maxTokens(for: assistanceMode)
        }
    }

    struct RawHTTPResponse: Sendable {
        let data: Data
        let headers: [String: String]
    }

    struct HTTPErrorWithHeaders: Error, Sendable {
        let statusCode: Int
        let message: String
        let body: Data
        let headers: [String: String]
    }

    private struct UnifiedResponsePayload: Decodable {
        let mode: String?
        let selected_options: [String]?
        let answer_text: String?
        let line_ids: [Int]?
        let boxes_2d: [[Int]]?
        let input_text: String?
        let input_box_2d: [Int]?
        let confidence: Double?
    }

    private struct ParsedCompletion: Sendable {
        let text: String
        let inputTokens: Int
        let outputTokens: Int
        let explicitCostUSD: Double?
    }

    private enum PreparedPromptInput: Sendable {
        case localOCR(lines: [OCRLine], userPrompt: String, assistanceMode: AppState.AssistanceMode, ocrHash: String?)
        case visionJPEG(jpegData: Data, userPrompt: String, assistanceMode: AppState.AssistanceMode, ocrLines: [OCRLine], ocrHash: String?)

        var assistanceMode: AppState.AssistanceMode {
            switch self {
            case .localOCR(_, _, let mode, _), .visionJPEG(_, _, let mode, _, _):
                return mode
            }
        }

        var ocrLines: [OCRLine] {
            switch self {
            case .localOCR(let lines, _, _, _):
                return lines
            case .visionJPEG(_, _, _, let lines, _):
                return lines
            }
        }

        var ocrHash: String? {
            switch self {
            case .localOCR(_, _, _, let hash), .visionJPEG(_, _, _, _, let hash):
                return hash
            }
        }
    }

    /// Byte-identical system prompt enforced across every provider and call to trigger server prompt caching.
    nonisolated static let canonicalSystemPrompt = """
    You are OpticCue, a precise on-screen question solver and visual grounder.
    Read the user prompt carefully. The user prompt specifies the requested mode (Highlighter, Auto-MCQ, Auto-Input, or AutoPilot) and provides either numbered OCR lines or an attached screenshot image.
    Return ONLY valid JSON matching this schema:
    {
      "mode": "mcq_single",
      "selected_options": ["B"],
      "line_ids": [4, 5],
      "boxes_2d": [[ymin, xmin, ymax, xmax]],
      "input_text": null,
      "input_box_2d": null,
      "confidence": 0.95
    }
    Rules:
    - Set "mode" to "mcq_single" (one answer choice), "mcq_multi" (select all that apply / multiple choices), or "text_input" (fill-in-the-blank / short-answer text input).
    - For "mcq_single" / "mcq_multi": put winning option label(s) in "selected_options", set "input_text" and "input_box_2d" to null.
    - For "text_input": put the exact answer string to type into "input_text" (and optionally into "selected_options"), and if a screenshot image is attached return [ymin, xmin, ymax, xmax] (0..1000 top-left) of the text field in "input_box_2d".
    - When numbered OCR lines are provided: populate "line_ids" with all line IDs belonging to each selected option (or the input field/prompt line for text_input, else []) and set "boxes_2d" to [].
    - When a screenshot image is provided: populate "boxes_2d" with 0..1000 top-left normalized [ymin, xmin, ymax, xmax] bounding boxes covering each selected option row/card (or [] for text_input) and set "line_ids" to [].
    - Keep JSON compact with no markdown fences or commentary.
    """

    nonisolated static let autoEscalationMinimumOCRCharacters = 15

    nonisolated static func maxTokens(for assistanceMode: AppState.AssistanceMode) -> Int {
        switch assistanceMode {
        case .highlighter, .autoMCQ:
            return 150
        case .autoInput, .autoPilot:
            return 350
        }
    }

    nonisolated static func ocrCharacterCount(in lines: [OCRLine]) -> Int {
        lines
            .map(\.text)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .count
    }

    // MARK: - Public Waterfall Entry Point

    static func solveAndGround(
        image: CGImage,
        config: RouteRequestConfig,
        quotaEngine: QuotaEngine,
        answerCache: AnswerCache = .shared,
        onStatusUpdate: LLMClient.StatusHandler? = nil
    ) async throws -> LLMClient.GroundingResult {
        let prepared = try await preparePromptInput(
            image: image,
            groundingMode: config.groundingMode,
            assistanceMode: config.assistanceMode,
            onStatusUpdate: onStatusUpdate
        )

        // Zero-latency, zero-quota deduplication hit on normalized Vision OCR SHA-256 hash.
        if let ocrHash = prepared.ocrHash,
           let cached = answerCache.resolveGroundingResult(
               forKey: ocrHash,
               currentOCRLines: prepared.ocrLines,
               fullRowHighlight: config.fullRowHighlight
           ) {
            await onStatusUpdate?("Cache hit (0ms)")
            return LLMClient.GroundingResult(
                solvedMode: cached.solvedMode,
                selectedOptions: cached.selectedOptions,
                highlightRects: cached.highlightRects,
                inputText: cached.inputText,
                inputBoxRect: cached.inputBoxRect,
                confidence: cached.confidence,
                mode: cached.mode,
                wasCacheHit: true
            )
        }

        await quotaEngine.syncConfiguredSlots(config.slots)

        let enabledSlots = config.slots.filter { $0.isEnabled }
        guard !enabledSlots.isEmpty else {
            throw LLMClient.LLMError.invalidResponse("No enabled API slots configured in Settings")
        }

        var availableSlots: [SlotCandidate] = []
        var missingKeyCount = 0
        for slot in enabledSlots {
            if !slotHasUsableCredentials(slot) {
                missingKeyCount += 1
                continue
            }
            if await quotaEngine.isSlotAvailable(slot.id) {
                availableSlots.append(slot)
            }
        }

        if availableSlots.isEmpty {
            if missingKeyCount == enabledSlots.count {
                throw LLMClient.LLMError.missingAPIKey
            }
            let waitSeconds = await quotaEngine.earliestCooldownSeconds(for: enabledSlots.map(\.id))
            if let waitSeconds {
                let message = "All active API slots are cooling down (next retry in \(waitSeconds)s)"
                await quotaEngine.setLiveFailoverStatus(message)
                throw LLMClient.LLMError.httpError(429, message)
            }
            let message = "All active API slots reached today's quota limit"
            await quotaEngine.setLiveFailoverStatus(message)
            throw LLMClient.LLMError.httpError(429, message)
        }

        let maxTokens = config.maxTokens
        var lastError: Error?
        var failedSlotSummary: String?

        for (index, slot) in availableSlots.enumerated() {
            try Task.checkCancellation()

            let model = slot.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !model.isEmpty else {
                lastError = LLMClient.LLMError.missingModelName
                continue
            }

            if index > 0 {
                let banner = failedSlotSummary.map { "\($0) → \(slot.name)" }
                    ?? "Failing over to \(slot.name)"
                await quotaEngine.setLiveFailoverStatus(banner)
                await onStatusUpdate?("Failover: \(slot.name) (\(slot.provider.shortName))...")
            } else {
                await onStatusUpdate?(
                    resolvedModeLabel(for: prepared) + " via \(slot.name)..."
                )
            }

            do {
                let completion = try await executeSlotCall(
                    slot: slot,
                    model: model,
                    prepared: prepared,
                    maxTokens: maxTokens
                )
                return try await finalizeSuccess(
                    completion: completion.parsed,
                    headers: completion.headers,
                    slot: slot,
                    usedFailover: index > 0,
                    failedSlotSummary: failedSlotSummary,
                    prepared: prepared,
                    fullRowHighlight: config.fullRowHighlight,
                    quotaEngine: quotaEngine,
                    answerCache: answerCache
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let httpError as HTTPErrorWithHeaders {
                if httpError.statusCode == 429 || httpError.statusCode == 503 {
                    let cooldown = await quotaEngine.recordRateLimitOrBusy(
                        for: slot,
                        statusCode: httpError.statusCode,
                        headers: httpError.headers,
                        errorBody: httpError.body,
                        errorMessage: httpError.message
                    )
                    let reason = "\(slot.name) \(httpError.statusCode) (\(Int(cooldown.rounded()))s cooldown)"
                    failedSlotSummary = reason

                    let hasNextSlot = (index + 1) < availableSlots.count
                    if !hasNextSlot,
                       httpError.statusCode == 503,
                       !slot.fallbackModelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       slot.fallbackModelName.trimmingCharacters(in: .whitespacesAndNewlines) != model {
                        let fallbackModel = slot.fallbackModelName.trimmingCharacters(in: .whitespacesAndNewlines)
                        await onStatusUpdate?("\(slot.name) busy, trying \(fallbackModel)...")
                        do {
                            let fallbackCompletion = try await executeSlotCall(
                                slot: slot,
                                model: fallbackModel,
                                prepared: prepared,
                                maxTokens: maxTokens
                            )
                            return try await finalizeSuccess(
                                completion: fallbackCompletion.parsed,
                                headers: fallbackCompletion.headers,
                                slot: slot,
                                usedFailover: false,
                                failedSlotSummary: nil,
                                prepared: prepared,
                                fullRowHighlight: config.fullRowHighlight,
                                quotaEngine: quotaEngine,
                                answerCache: answerCache
                            )
                        } catch let fallbackHTTP as HTTPErrorWithHeaders {
                            lastError = LLMClient.LLMError.httpError(fallbackHTTP.statusCode, fallbackHTTP.message)
                        } catch {
                            lastError = error
                        }
                    } else {
                        if hasNextSlot {
                            let nextName = availableSlots[index + 1].name
                            await quotaEngine.setLiveFailoverStatus("\(reason) → \(nextName)")
                        } else {
                            await quotaEngine.setLiveFailoverStatus(reason)
                        }
                        lastError = LLMClient.LLMError.httpError(httpError.statusCode, httpError.message)
                    }
                    continue
                }

                // Other HTTP errors (401/402/403/500/502/504): fail over to next enabled slot.
                failedSlotSummary = "\(slot.name) (\(httpError.statusCode))"
                if (index + 1) < availableSlots.count {
                    await quotaEngine.setLiveFailoverStatus("\(failedSlotSummary!) → \(availableSlots[index + 1].name)")
                }
                lastError = LLMClient.LLMError.httpError(httpError.statusCode, httpError.message)
                continue
            } catch {
                failedSlotSummary = "\(slot.name) error"
                if (index + 1) < availableSlots.count {
                    await quotaEngine.setLiveFailoverStatus("\(slot.name) failed → \(availableSlots[index + 1].name)")
                }
                lastError = error
                continue
            }
        }

        throw lastError ?? LLMClient.LLMError.invalidResponse("All API waterfall slots failed")
    }

    // MARK: - Auto-Escalation (OCR First -> Multimodal JPEG < 15 Chars)

    private static func preparePromptInput(
        image: CGImage,
        groundingMode: AppState.GroundingMode,
        assistanceMode: AppState.AssistanceMode,
        onStatusUpdate: LLMClient.StatusHandler?
    ) async throws -> PreparedPromptInput {
        switch groundingMode {
        case .visionBox:
            let ocrLines = (try? await VisionOCRService.recognizeLines(in: image)) ?? []
            let ocrHash = (ocrCharacterCount(in: ocrLines) >= autoEscalationMinimumOCRCharacters)
                ? AnswerCache.questionHash(from: ocrLines)
                : nil
            let jpeg = try await encodeVisionJPEG(image: image)
            return .visionJPEG(
                jpegData: jpeg,
                userPrompt: buildVisionUserPrompt(assistanceMode: assistanceMode),
                assistanceMode: assistanceMode,
                ocrLines: ocrLines,
                ocrHash: ocrHash
            )

        case .localOCR:
            let ocrLines = try await VisionOCRService.recognizeLines(in: image)
            guard !ocrLines.isEmpty else {
                throw LLMClient.LLMError.noTextDetected
            }
            let ocrHash = AnswerCache.questionHash(from: ocrLines)
            return .localOCR(
                lines: ocrLines,
                userPrompt: buildOCRUserPrompt(lines: ocrLines, assistanceMode: assistanceMode),
                assistanceMode: assistanceMode,
                ocrHash: ocrHash
            )

        case .auto:
            await onStatusUpdate?("Running Apple Vision OCR...")
            let ocrLines = try await VisionOCRService.recognizeLines(in: image)
            let charCount = ocrCharacterCount(in: ocrLines)
            if charCount >= autoEscalationMinimumOCRCharacters {
                let ocrHash = AnswerCache.questionHash(from: ocrLines)
                return .localOCR(
                    lines: ocrLines,
                    userPrompt: buildOCRUserPrompt(lines: ocrLines, assistanceMode: assistanceMode),
                    assistanceMode: assistanceMode,
                    ocrHash: ocrHash
                )
            }
            await onStatusUpdate?("OCR < 15 chars (\(charCount)) — escalating to Vision JPEG...")
            let jpeg = try await encodeVisionJPEG(image: image)
            return .visionJPEG(
                jpegData: jpeg,
                userPrompt: buildVisionUserPrompt(assistanceMode: assistanceMode),
                assistanceMode: assistanceMode,
                ocrLines: ocrLines,
                ocrHash: nil
            )
        }
    }

    private static func encodeVisionJPEG(image: CGImage) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            try LLMClient.resizeAndEncodeJPEG(image: image, maxEdge: 1024, quality: 0.82)
        }.value
    }

    private nonisolated static func buildOCRUserPrompt(
        lines: [OCRLine],
        assistanceMode: AppState.AssistanceMode
    ) -> String {
        let modeDirective: String
        switch assistanceMode {
        case .highlighter, .autoMCQ:
            modeDirective = "Mode: Auto-MCQ. Set mode to mcq_single or mcq_multi, select the correct option(s) in selected_options, and return all matching line_ids for each selected option (including option letter/badge and option text)."
        case .autoInput:
            modeDirective = "Mode: Auto-Input. Set mode to text_input, provide the concise exact answer in input_text (and selected_options), and include the input/question line_ids if applicable (or [])."
        case .autoPilot:
            modeDirective = "Mode: AutoPilot (Smart). Classify the question as mcq_single, mcq_multi, or text_input and populate selected_options, line_ids, and input_text accordingly."
        }
        let formattedLines = VisionOCRService.formatPromptLines(lines)
        return """
        \(modeDirective)

        OCR lines:
        \(formattedLines)
        """
    }

    private nonisolated static func buildVisionUserPrompt(
        assistanceMode: AppState.AssistanceMode
    ) -> String {
        switch assistanceMode {
        case .highlighter, .autoMCQ:
            return "Mode: Auto-MCQ. Analyze the attached screenshot, set mode to mcq_single or mcq_multi, and return selected_options plus 0..1000 top-left boxes_2d covering each correct option's full row/card."
        case .autoInput:
            return "Mode: Auto-Input. Analyze the attached screenshot, set mode to text_input, and return input_text plus 0..1000 top-left input_box_2d [ymin, xmin, ymax, xmax] for the text input field (if visible)."
        case .autoPilot:
            return "Mode: AutoPilot (Smart). Analyze the attached screenshot, classify mode as mcq_single, mcq_multi, or text_input, and return selected_options + boxes_2d (for MCQ) or input_text + input_box_2d (for text_input)."
        }
    }

    private nonisolated static func resolvedModeLabel(for prepared: PreparedPromptInput) -> String {
        switch prepared {
        case .localOCR:
            return "Solving (OCR text)"
        case .visionJPEG:
            return "Solving (Vision JPEG)"
        }
    }

    // MARK: - Finalize Success & Grounding

    private static func finalizeSuccess(
        completion: ParsedCompletion,
        headers: [String: String],
        slot: SlotCandidate,
        usedFailover: Bool,
        failedSlotSummary: String?,
        prepared: PreparedPromptInput,
        fullRowHighlight: Bool,
        quotaEngine: QuotaEngine,
        answerCache: AnswerCache
    ) async throws -> LLMClient.GroundingResult {
        await quotaEngine.recordSuccess(
            for: slot,
            headers: headers,
            inputTokens: completion.inputTokens,
            outputTokens: completion.outputTokens,
            explicitCostUSD: completion.explicitCostUSD
        )

        if usedFailover, let failedSlotSummary {
            await quotaEngine.setLiveFailoverStatus("Failover active: \(slot.name) (after \(failedSlotSummary))")
        } else {
            await quotaEngine.setLiveFailoverStatus(nil)
        }

        if slot.provider == .openRouter {
            Task { @MainActor in
                await quotaEngine.refreshOpenRouterKeys(for: [slot])
            }
        }

        let payload = try LLMClient.decodeJSON(UnifiedResponsePayload.self, from: completion.text)
        var selectedOptions = (payload.selected_options ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let rawInputText = payload.input_text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackAnswer = payload.answer_text?.trimmingCharacters(in: .whitespacesAndNewlines)

        let resolvedMode: LLMClient.SolvedQuestionMode
        if let modeString = payload.mode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let parsedMode = LLMClient.SolvedQuestionMode(rawValue: modeString) {
            resolvedMode = parsedMode
        } else if prepared.assistanceMode == .autoInput || (rawInputText?.isEmpty == false) {
            resolvedMode = .textInput
        } else if selectedOptions.count > 1 {
            resolvedMode = .mcqMulti
        } else {
            resolvedMode = .mcqSingle
        }

        let finalInputText: String?
        if let rawInputText, !rawInputText.isEmpty {
            finalInputText = rawInputText
        } else if resolvedMode == .textInput {
            finalInputText = selectedOptions.first ?? ((fallbackAnswer?.isEmpty == false) ? fallbackAnswer : nil)
        } else {
            finalInputText = nil
        }

        if selectedOptions.isEmpty {
            if let fallbackAnswer, !fallbackAnswer.isEmpty {
                selectedOptions = [fallbackAnswer]
            } else if let finalInputText, !finalInputText.isEmpty {
                selectedOptions = [finalInputText]
            }
        }

        let inputBoxRect = payload.input_box_2d.flatMap(normalizedRect(fromBox2D:))
        let confidence = LLMClient.normalizeConfidence(payload.confidence ?? 0.9)

        switch prepared {
        case .localOCR(let ocrLines, _, _, let ocrHash):
            let selectedLineIDs = payload.line_ids ?? []
            let rects = LLMClient.buildTopLeftHighlightRects(
                from: ocrLines,
                selectedLineIDs: selectedLineIDs,
                selectedOptions: selectedOptions,
                fullRowHighlight: fullRowHighlight
            )
            let result = LLMClient.GroundingResult(
                solvedMode: resolvedMode,
                selectedOptions: selectedOptions,
                highlightRects: rects,
                inputText: finalInputText,
                inputBoxRect: inputBoxRect,
                confidence: confidence,
                mode: .localOCR
            )
            if let ocrHash {
                answerCache.set(
                    AnswerCache.CachedAnswer(
                        solvedMode: result.solvedMode,
                        selectedOptions: result.selectedOptions,
                        selectedLineIDs: selectedLineIDs,
                        fallbackHighlightRects: result.highlightRects,
                        inputText: result.inputText,
                        inputBoxRect: result.inputBoxRect,
                        confidence: result.confidence,
                        mode: result.mode
                    ),
                    forKey: ocrHash
                )
            }
            return result

        case .visionJPEG(_, _, _, _, let ocrHash):
            let rects = (payload.boxes_2d ?? []).compactMap(normalizedRect(fromBox2D:))
            let result = LLMClient.GroundingResult(
                solvedMode: resolvedMode,
                selectedOptions: selectedOptions,
                highlightRects: rects,
                inputText: finalInputText,
                inputBoxRect: inputBoxRect,
                confidence: confidence,
                mode: .visionBox
            )
            if let ocrHash {
                answerCache.set(
                    AnswerCache.CachedAnswer(
                        solvedMode: result.solvedMode,
                        selectedOptions: result.selectedOptions,
                        selectedLineIDs: [],
                        fallbackHighlightRects: result.highlightRects,
                        inputText: result.inputText,
                        inputBoxRect: result.inputBoxRect,
                        confidence: result.confidence,
                        mode: result.mode
                    ),
                    forKey: ocrHash
                )
            }
            return result
        }
    }

    private nonisolated static func normalizedRect(fromBox2D box: [Int]) -> CGRect? {
        guard box.count == 4 else { return nil }
        let y0 = LLMClient.clampUnit(Double(min(box[0], box[2])) / 1000.0)
        let x0 = LLMClient.clampUnit(Double(min(box[1], box[3])) / 1000.0)
        let y1 = LLMClient.clampUnit(Double(max(box[0], box[2])) / 1000.0)
        let x1 = LLMClient.clampUnit(Double(max(box[1], box[3])) / 1000.0)
        let width = x1 - x0
        let height = y1 - y0
        guard width > 0.002, height > 0.002 else { return nil }
        return CGRect(x: x0, y: y0, width: width, height: height)
    }

    // MARK: - Provider Wire Calls

    private static func executeSlotCall(
        slot: SlotCandidate,
        model: String,
        prepared: PreparedPromptInput,
        maxTokens: Int
    ) async throws -> (parsed: ParsedCompletion, headers: [String: String]) {
        let userPrompt: String
        let jpegData: Data?
        switch prepared {
        case .localOCR(_, let prompt, _, _):
            userPrompt = prompt
            jpegData = nil
        case .visionJPEG(let data, let prompt, _, _, _):
            userPrompt = prompt
            jpegData = data
        }

        if isAnthropicRequest(slot: slot) {
            let response = try await postAnthropic(
                baseURL: slot.baseURL,
                model: model,
                apiKey: slot.apiKey,
                systemPrompt: canonicalSystemPrompt,
                userPrompt: userPrompt,
                jpegData: jpegData,
                maxTokens: maxTokens
            )
            let parsed = try extractAnthropicCompletion(from: response.data)
            return (parsed, response.headers)
        }

        switch slot.provider {
        case .gemini:
            let response = try await postGemini(
                baseURL: slot.baseURL,
                model: model,
                apiKey: slot.apiKey,
                systemPrompt: canonicalSystemPrompt,
                userPrompt: userPrompt,
                jpegData: jpegData,
                maxTokens: maxTokens
            )
            let parsed = try extractGeminiCompletion(from: response.data)
            return (parsed, response.headers)

        case .groq, .openRouter, .openAICompatible:
            let response = try await postOpenAICompatible(
                provider: slot.provider,
                baseURL: slot.baseURL,
                model: model,
                apiKey: slot.apiKey,
                systemPrompt: canonicalSystemPrompt,
                userPrompt: userPrompt,
                jpegData: jpegData,
                maxTokens: maxTokens
            )
            let parsed = try extractOpenAICompletion(from: response.data)
            return (parsed, response.headers)

        case .anthropic:
            let response = try await postAnthropic(
                baseURL: slot.baseURL,
                model: model,
                apiKey: slot.apiKey,
                systemPrompt: canonicalSystemPrompt,
                userPrompt: userPrompt,
                jpegData: jpegData,
                maxTokens: maxTokens
            )
            let parsed = try extractAnthropicCompletion(from: response.data)
            return (parsed, response.headers)
        }
    }

    private nonisolated static func slotHasUsableCredentials(_ slot: SlotCandidate) -> Bool {
        let trimmedKey = slot.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty {
            return true
        }
        if slot.provider == .openAICompatible,
           let url = try? buildOpenAIEndpointURL(baseURL: slot.baseURL),
           isLocalHostURL(url) {
            return true
        }
        return false
    }

    private nonisolated static func isAnthropicRequest(slot: SlotCandidate) -> Bool {
        if slot.provider == .anthropic {
            return true
        }
        return slot.baseURL.lowercased().contains("anthropic.com")
    }

    // MARK: - Gemini Wire Protocol

    private nonisolated static func postGemini(
        baseURL: String,
        model: String,
        apiKey: String,
        systemPrompt: String,
        userPrompt: String,
        jpegData: Data?,
        maxTokens: Int
    ) async throws -> RawHTTPResponse {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw LLMClient.LLMError.missingAPIKey
        }

        let endpointURL = try buildGeminiEndpointURL(baseURL: baseURL, model: model)
        var parts: [[String: Any]] = [["text": userPrompt]]
        if let jpegData {
            parts.append([
                "inline_data": [
                    "mime_type": "image/jpeg",
                    "data": jpegData.base64EncodedString()
                ]
            ])
        }

        let body: [String: Any] = [
            "systemInstruction": [
                "parts": [
                    ["text": systemPrompt]
                ]
            ],
            "contents": [
                [
                    "role": "user",
                    "parts": parts
                ]
            ],
            "generationConfig": [
                "temperature": 0.1,
                "maxOutputTokens": maxTokens,
                "responseMimeType": "application/json",
                "responseSchema": geminiUnifiedSchema()
            ]
        ]

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 35
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(trimmedKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        return try await performRawHTTPRequest(request)
    }

    private nonisolated static func geminiUnifiedSchema() -> [String: Any] {
        [
            "type": "OBJECT",
            "properties": [
                "mode": [
                    "type": "STRING"
                ],
                "selected_options": [
                    "type": "ARRAY",
                    "items": ["type": "STRING"]
                ],
                "line_ids": [
                    "type": "ARRAY",
                    "items": ["type": "INTEGER"]
                ],
                "boxes_2d": [
                    "type": "ARRAY",
                    "items": [
                        "type": "ARRAY",
                        "items": ["type": "INTEGER"]
                    ]
                ],
                "input_text": [
                    "type": "STRING",
                    "nullable": true
                ],
                "input_box_2d": [
                    "type": "ARRAY",
                    "items": ["type": "INTEGER"],
                    "nullable": true
                ],
                "confidence": [
                    "type": "NUMBER"
                ]
            ],
            "required": ["mode", "selected_options", "line_ids", "confidence"]
        ]
    }

    private nonisolated static func buildGeminiEndpointURL(baseURL: String, model: String) throws -> URL {
        var trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmedBase.hasSuffix("/") {
            trimmedBase.removeLast()
        }
        if trimmedBase.isEmpty || trimmedBase.contains("api.openai.com") {
            trimmedBase = AppState.Provider.gemini.defaultBaseURL
        }
        if trimmedBase.contains(":generateContent") {
            guard let url = URL(string: trimmedBase) else {
                throw LLMClient.LLMError.invalidURL(trimmedBase)
            }
            return url
        }

        let cleanModel = model.hasPrefix("models/") ? String(model.dropFirst("models/".count)) : model
        let encodedModel = cleanModel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanModel

        guard var components = URLComponents(string: trimmedBase) else {
            throw LLMClient.LLMError.invalidURL(trimmedBase)
        }
        if components.path.isEmpty || components.path == "/" {
            components.path = "/v1beta"
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = "\(basePath)/models/\(encodedModel):generateContent"
        guard let finalURL = components.url else {
            throw LLMClient.LLMError.invalidURL(trimmedBase)
        }
        return finalURL
    }

    private nonisolated static func extractGeminiCompletion(from data: Data) throws -> ParsedCompletion {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = root["candidates"] as? [[String: Any]],
              let firstCandidate = candidates.first,
              let content = firstCandidate["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]]
        else {
            throw LLMClient.LLMError.invalidResponse("Missing Gemini candidate content")
        }

        let textChunks = parts.compactMap { part -> String? in
            if let isThought = part["thought"] as? Bool, isThought {
                return nil
            }
            return part["text"] as? String
        }
        let joined = textChunks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else {
            throw LLMClient.LLMError.invalidResponse("Empty text returned by Gemini")
        }

        let usage = root["usageMetadata"] as? [String: Any]
        let inputTokens = (usage?["promptTokenCount"] as? Int) ?? 0
        let outputTokens = (usage?["candidatesTokenCount"] as? Int) ?? 0
        return ParsedCompletion(
            text: joined,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            explicitCostUSD: nil
        )
    }

    // MARK: - OpenAI / Groq / OpenRouter / Ollama Wire Protocol

    private nonisolated static func postOpenAICompatible(
        provider: AppState.Provider,
        baseURL: String,
        model: String,
        apiKey: String,
        systemPrompt: String,
        userPrompt: String,
        jpegData: Data?,
        maxTokens: Int
    ) async throws -> RawHTTPResponse {
        let effectiveBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? provider.defaultBaseURL
            : baseURL
        let endpointURL = try buildOpenAIEndpointURL(baseURL: effectiveBase)
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedKey.isEmpty && !isLocalHostURL(endpointURL) {
            throw LLMClient.LLMError.missingAPIKey
        }

        let userContent: Any
        if let jpegData {
            let dataURI = "data:image/jpeg;base64,\(jpegData.base64EncodedString())"
            userContent = [
                ["type": "text", "text": userPrompt],
                ["type": "image_url", "image_url": ["url": dataURI]]
            ]
        } else {
            userContent = userPrompt
        }

        let messages: [[String: Any]] = [
            ["role": "system", "content": systemPrompt],
            ["role": "user", "content": userContent]
        ]

        do {
            return try await sendOpenAIChatRequest(
                url: endpointURL,
                provider: provider,
                model: model,
                apiKey: trimmedKey,
                messages: messages,
                maxTokens: maxTokens,
                useMaxCompletionTokens: false,
                includeResponseFormat: true
            )
        } catch let httpError as HTTPErrorWithHeaders where httpError.statusCode == 400 {
            let lower = httpError.message.lowercased()
            let needsCompletionTokens = lower.contains("max_completion_tokens")
            let rejectResponseFormat = lower.contains("response_format")
            guard needsCompletionTokens || rejectResponseFormat else {
                throw httpError
            }
            return try await sendOpenAIChatRequest(
                url: endpointURL,
                provider: provider,
                model: model,
                apiKey: trimmedKey,
                messages: messages,
                maxTokens: maxTokens,
                useMaxCompletionTokens: needsCompletionTokens,
                includeResponseFormat: !rejectResponseFormat
            )
        }
    }

    private nonisolated static func sendOpenAIChatRequest(
        url: URL,
        provider: AppState.Provider,
        model: String,
        apiKey: String,
        messages: [[String: Any]],
        maxTokens: Int,
        useMaxCompletionTokens: Bool,
        includeResponseFormat: Bool
    ) async throws -> RawHTTPResponse {
        var body: [String: Any] = [
            "model": model,
            "temperature": 0.1,
            "messages": messages
        ]
        if useMaxCompletionTokens {
            body["max_completion_tokens"] = maxTokens
        } else {
            body["max_tokens"] = maxTokens
        }
        if includeResponseFormat {
            body["response_format"] = ["type": "json_object"]
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 35
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        if provider == .openRouter {
            request.setValue("https://github.com/AdityaY06/OpticCue", forHTTPHeaderField: "HTTP-Referer")
            request.setValue("OpticCue", forHTTPHeaderField: "X-Title")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        return try await performRawHTTPRequest(request)
    }

    private nonisolated static func buildOpenAIEndpointURL(baseURL: String) throws -> URL {
        var trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if trimmed.isEmpty {
            trimmed = AppState.Provider.openAICompatible.defaultBaseURL
        }
        if !trimmed.hasSuffix("/chat/completions") {
            trimmed += "/chat/completions"
        }
        guard let url = URL(string: trimmed), url.scheme != nil, url.host != nil else {
            throw LLMClient.LLMError.invalidURL(trimmed)
        }
        return url
    }

    private nonisolated static func extractOpenAICompletion(from data: Data) throws -> ParsedCompletion {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let firstChoice = choices.first,
              let message = firstChoice["message"] as? [String: Any]
        else {
            throw LLMClient.LLMError.invalidResponse("Missing OpenAI-compatible choice message")
        }

        var extractedText: String?
        if let text = message["content"] as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                extractedText = trimmed
            }
        } else if let contentArray = message["content"] as? [[String: Any]] {
            let joined = contentArray
                .compactMap { $0["text"] as? String }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                extractedText = joined
            }
        }

        guard let text = extractedText else {
            throw LLMClient.LLMError.invalidResponse("Empty content returned by model")
        }

        let usage = root["usage"] as? [String: Any]
        let inputTokens = (usage?["prompt_tokens"] as? Int) ?? (usage?["input_tokens"] as? Int) ?? 0
        let outputTokens = (usage?["completion_tokens"] as? Int) ?? (usage?["output_tokens"] as? Int) ?? 0
        let explicitCost = usage?["cost"] as? Double
        return ParsedCompletion(
            text: text,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            explicitCostUSD: explicitCost
        )
    }

    // MARK: - Anthropic Wire Protocol

    private nonisolated static func postAnthropic(
        baseURL: String,
        model: String,
        apiKey: String,
        systemPrompt: String,
        userPrompt: String,
        jpegData: Data?,
        maxTokens: Int
    ) async throws -> RawHTTPResponse {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw LLMClient.LLMError.missingAPIKey
        }

        let endpointURL = try buildAnthropicEndpointURL(baseURL: baseURL)
        var userContent: [[String: Any]] = []
        if let jpegData {
            userContent.append([
                "type": "image",
                "source": [
                    "type": "base64",
                    "media_type": "image/jpeg",
                    "data": jpegData.base64EncodedString()
                ]
            ])
        }
        userContent.append([
            "type": "text",
            "text": userPrompt
        ])

        let body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "temperature": 0.1,
            "system": [
                [
                    "type": "text",
                    "text": systemPrompt,
                    "cache_control": ["type": "ephemeral"]
                ]
            ],
            "messages": [
                [
                    "role": "user",
                    "content": userContent
                ]
            ]
        ]

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 35
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(trimmedKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        return try await performRawHTTPRequest(request)
    }

    private nonisolated static func buildAnthropicEndpointURL(baseURL: String) throws -> URL {
        var trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if trimmed.isEmpty {
            trimmed = AppState.Provider.anthropic.defaultBaseURL
        }
        if !trimmed.hasSuffix("/messages") {
            trimmed += "/messages"
        }
        guard let url = URL(string: trimmed), url.scheme != nil, url.host != nil else {
            throw LLMClient.LLMError.invalidURL(trimmed)
        }
        return url
    }

    private nonisolated static func extractAnthropicCompletion(from data: Data) throws -> ParsedCompletion {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = root["content"] as? [[String: Any]]
        else {
            throw LLMClient.LLMError.invalidResponse("Missing Anthropic content blocks")
        }

        let joined = content
            .compactMap { block -> String? in
                guard (block["type"] as? String) == "text" else { return nil }
                return block["text"] as? String
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !joined.isEmpty else {
            throw LLMClient.LLMError.invalidResponse("Empty content returned by Anthropic")
        }

        let usage = root["usage"] as? [String: Any]
        let inputTokens = (usage?["input_tokens"] as? Int) ?? 0
        let outputTokens = (usage?["output_tokens"] as? Int) ?? 0
        return ParsedCompletion(
            text: joined,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            explicitCostUSD: nil
        )
    }

    // MARK: - HTTP Transport Helpers

    private nonisolated static func performRawHTTPRequest(_ request: URLRequest) async throws -> RawHTTPResponse {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw LLMClient.LLMError.invalidResponse("Non-HTTP response")
        }
        let headers = stringifyHeaders(httpResponse.allHeaderFields)
        guard (200..<300).contains(httpResponse.statusCode) else {
            let message = LLMClient.extractAPIErrorMessage(from: data)
                ?? HTTPURLResponse.localizedString(forStatusCode: httpResponse.statusCode)
            throw HTTPErrorWithHeaders(
                statusCode: httpResponse.statusCode,
                message: message,
                body: data,
                headers: headers
            )
        }
        return RawHTTPResponse(data: data, headers: headers)
    }

    private nonisolated static func stringifyHeaders(_ rawHeaders: [AnyHashable: Any]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in rawHeaders {
            result[String(describing: key).lowercased()] = String(describing: value)
        }
        return result
    }

    private nonisolated static func isLocalHostURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }
}
