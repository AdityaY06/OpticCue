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
        let enableLowConfidenceVerification: Bool
        let slots: [SlotCandidate]
        let hybridMode: AppState.HybridMode
        let localSlot: SlotCandidate?
        /// A one-off instruction from the Copilot ("Retry With Hint"), added to the prompt.
        var extraHint: String?

        init(
            assistanceMode: AppState.AssistanceMode,
            groundingMode: AppState.GroundingMode,
            fullRowHighlight: Bool,
            enableLowConfidenceVerification: Bool = false,
            slots: [SlotCandidate],
            hybridMode: AppState.HybridMode = .apiOnly,
            localSlot: SlotCandidate? = nil
        ) {
            self.assistanceMode = assistanceMode
            self.groundingMode = groundingMode
            self.fullRowHighlight = fullRowHighlight
            self.enableLowConfidenceVerification = enableLowConfidenceVerification
            self.slots = slots
            self.hybridMode = localSlot == nil ? .apiOnly : hybridMode
            self.localSlot = localSlot
        }

        var maxTokens: Int {
            LLMRouter.maxTokens(for: assistanceMode)
        }
    }

    struct ConnectionTestResult: Sendable, Equatable {
        let isSuccess: Bool
        let latencyMs: Int?
        let message: String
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

    struct UnifiedAnswerPayload: Decodable, Sendable {
        let label: String?
        let text: String?
        let row_id: Int?
        let box_2d: [Int]?
    }

    struct UnifiedResponsePayload: Decodable, Sendable {
        let reasoning: String?
        let answers: [UnifiedAnswerPayload]?
        let is_multi_select: Bool?
        let confidence: Double?
        let mode: String?
        let input_text: String?
        let input_answer: String?
        let citations: [String]?
        let input_box_2d: [Int]?
        let selected_options: [String]?
        let answer_text: String?
        let line_ids: [Int]?
        let boxes_2d: [[Int]]?
        // Two-step reasoning (v2.5): stem analysis, a verdict per option, then the selection.
        let stem_analysis: String?
        let option_analysis: [OptionAnalysisPayload]?
        let selected_labels: [String]?
        let selected_texts: [String]?
    }

    struct OptionAnalysisPayload: Decodable, Sendable {
        let label: String?
        let verdict: String?
    }

    private struct ParsedCompletion: Sendable {
        let text: String
        let inputTokens: Int
        let outputTokens: Int
        let explicitCostUSD: Double?
    }

    private enum PreparedPromptInput: Sendable {
        case localOCR(
            lines: [OCRLine],
            rows: [OCRVisualRow],
            userPrompt: String,
            assistanceMode: AppState.AssistanceMode,
            cacheKey: String?
        )
        case hybridVisionOCR(
            jpegData: Data,
            lines: [OCRLine],
            rows: [OCRVisualRow],
            userPrompt: String,
            ocrFallbackPrompt: String,
            assistanceMode: AppState.AssistanceMode,
            cacheKey: String?
        )
        case visionBox(
            jpegData: Data,
            lines: [OCRLine],
            rows: [OCRVisualRow],
            userPrompt: String,
            assistanceMode: AppState.AssistanceMode,
            cacheKey: String?
        )

        var assistanceMode: AppState.AssistanceMode {
            switch self {
            case .localOCR(_, _, _, let mode, _),
                 .hybridVisionOCR(_, _, _, _, _, let mode, _),
                 .visionBox(_, _, _, _, let mode, _):
                return mode
            }
        }

        var ocrLines: [OCRLine] {
            switch self {
            case .localOCR(let lines, _, _, _, _),
                 .hybridVisionOCR(_, let lines, _, _, _, _, _),
                 .visionBox(_, let lines, _, _, _, _):
                return lines
            }
        }

        var visualRows: [OCRVisualRow] {
            switch self {
            case .localOCR(_, let rows, _, _, _),
                 .hybridVisionOCR(_, _, let rows, _, _, _, _),
                 .visionBox(_, _, let rows, _, _, _):
                return rows
            }
        }

        var cacheKey: String? {
            switch self {
            case .localOCR(_, _, _, _, let key),
                 .hybridVisionOCR(_, _, _, _, _, _, let key),
                 .visionBox(_, _, _, _, _, let key):
                return key
            }
        }

        var resolvedGroundingMode: LLMClient.ResolvedGroundingMode {
            switch self {
            case .localOCR:
                return .localOCR
            case .hybridVisionOCR:
                return .hybridVisionOCR
            case .visionBox:
                return .visionBox
            }
        }

        func withVerificationHint(_ hint: String) -> PreparedPromptInput {
            switch self {
            case .localOCR(let lines, let rows, let prompt, let mode, let key):
                return .localOCR(lines: lines, rows: rows, userPrompt: prompt + "\n\n" + hint, assistanceMode: mode, cacheKey: key)
            case .hybridVisionOCR(let jpeg, let lines, let rows, let prompt, let fallback, let mode, let key):
                return .hybridVisionOCR(
                    jpegData: jpeg,
                    lines: lines,
                    rows: rows,
                    userPrompt: prompt + "\n\n" + hint,
                    ocrFallbackPrompt: fallback + "\n\n" + hint,
                    assistanceMode: mode,
                    cacheKey: key
                )
            case .visionBox(let jpeg, let lines, let rows, let prompt, let mode, let key):
                return .visionBox(jpegData: jpeg, lines: lines, rows: rows, userPrompt: prompt + "\n\n" + hint, assistanceMode: mode, cacheKey: key)
            }
        }
    }

    nonisolated static let requestTimeoutSeconds: TimeInterval = 12.0
    /// Whole-request watchdogs: a hung socket can never freeze a run.
    nonisolated static let fastTierDeadline: Duration = .seconds(15)
    nonisolated static let reasoningTierDeadline: Duration = .seconds(35)
    nonisolated static let localDeadline: Duration = .seconds(120)

    /// Long answers (code, reasoning) get the longer watchdog; short structured answers the fast one.
    nonisolated static func requestDeadline(maxTokens: Int, isLocal: Bool) -> Duration {
        if isLocal { return localDeadline }
        return maxTokens >= 2048 ? reasoningTierDeadline : fastTierDeadline
    }

    struct DeadlineExceeded: LocalizedError {
        let seconds: Int
        var errorDescription: String? { "No answer within \(seconds) s" }
    }

    /// Runs `operation`, throwing `DeadlineExceeded` (and cancelling it) once `deadline` passes.
    nonisolated static func withDeadline<T: Sendable>(
        _ deadline: Duration,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: deadline)
                throw DeadlineExceeded(seconds: Int(deadline.components.seconds))
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }
    /// On-device models may need to load into memory first; CPU-only Macs are slower still.
    nonisolated static let localRequestTimeoutSeconds: TimeInterval = 120.0
    nonisolated static let lowConfidenceThreshold: Double = 0.70

    /// Byte-identical system prompt enforced across every provider and call for prompt caching.
    nonisolated static let canonicalSystemPrompt = """
    You are OpticCue, a precise on-screen quiz and coding question solver.
    You receive a crisp screenshot of the question area and/or numbered OCR rows extracted from it.
    Inspect BOTH the visual screenshot (for code indentation, symbols, math notation, diagrams, tables, and option layout) AND the extracted OCR rows (for exact option text and row IDs).

    Work in two steps and return ONLY valid JSON matching this schema:
    Step 1 — "stem_analysis": restate exactly what the QUESTION asks. Flag negations (NOT / EXCEPT / FALSE / LEAST),
    multi-select cues ("choose all that apply"), and trace any code or arithmetic step by step.
    Step 2 — "option_analysis": judge EVERY visible option (A, B, C, D…) in a few words each, then select.
    {
      "stem_analysis": "Asks which statement is NOT true (negation). Single answer.",
      "option_analysis": [{"label": "A", "verdict": "true — stack is LIFO"}, {"label": "B", "verdict": "FALSE — queue is FIFO, not LIFO"}],
      "selected_labels": ["B"],
      "selected_texts": ["A queue is LIFO"],
      "reasoning": "Concise 1-2 sentence verification of the logic, code, or math before selecting.",
      "answers": [
        {"label": "B", "text": "Runtime error", "row_id": 3, "box_2d": [420, 80, 490, 920]}
      ],
      "is_multi_select": false,
      "mode": "mcq_single",
      "input_text": null,
      "input_answer": null,
      "input_box_2d": null,
      "citations": [],
      "confidence": 0.95
    }

    Rules:
    - Always fill "stem_analysis" and "option_analysis" before "selected_labels" / "answers"; with a negation, select the option that is NOT true.
    - "selected_labels" / "selected_texts" and "answers" must name the same option(s); copy option text exactly as shown under OPTIONS.
    - "confidence": your honest probability (0..1) that the selection is right; use < 0.75 when two options seem plausible.
    - Always compute and write "reasoning" (1-2 crisp sentences verifying your solution).
    - Single-select MCQ: set "is_multi_select": false, "mode": "mcq_single", and include 1 item in "answers".
    - Multi-select MCQ ("Choose all that apply", "Select all", checkboxes): set "is_multi_select": true, "mode": "mcq_multi", and include EVERY correct choice in "answers".
    - For each item in "answers": set "label" to the option letter/number (e.g. "A", "B", "1") or "" if unbadged, "text" to the exact option text from the screen, "row_id" to the matching [id] from OCR rows (or null), and "box_2d" to [ymin, xmin, ymax, xmax] (0..1000 top-left) when a screenshot is attached.
    - For text-input / fill-in-the-blank ("text_input"): set "mode": "text_input", "is_multi_select": false, put the exact answer string to type in "input_text" (and in "answers": [{"label": "", "text": "<answer>"}]), and set "input_box_2d" to [ymin, xmin, ymax, xmax] (0..1000 top-left) if visible.
    - "input_answer" (text_input only): the final ready-to-paste text exactly as it should appear in the box. No markdown fences, no quotes around it, no "The answer is" prefix, no explanation unless the question asks for one. For code answers keep real newlines and indentation.
    - If <reference_notes> are provided and you used one, list its source label(s) in "citations" (e.g. "notes.pdf › p.12"); otherwise return [].
    - Output raw JSON only, with no markdown fences or extra prose.
    """

    nonisolated static let autoMinimumOCRCharactersForCache = 15

    nonisolated static func maxTokens(for assistanceMode: AppState.AssistanceMode, modelName: String = "") -> Int {
        let base: Int
        switch assistanceMode {
        case .highlighter, .autoMCQ:
            base = 1280
        case .autoInput, .autoPilot:
            base = 1536
        }
        if modelName.lowercased().contains("pro") {
            return max(base, 2048)
        }
        return base
    }

    nonisolated static func ocrCharacterCount(in lines: [OCRLine]) -> Int {
        lines
            .map(\.text)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .count
    }

    // MARK: - Live Connection Ping

    static func testConnection(
        provider: AppState.Provider,
        baseURL: String,
        modelName: String,
        apiKey: String
    ) async -> ConnectionTestResult {
        let cleanModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanModel.isEmpty else {
            return ConnectionTestResult(isSuccess: false, latencyMs: nil, message: "Enter a model name first")
        }
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? provider.defaultBaseURL
            : baseURL.trimmingCharacters(in: .whitespacesAndNewlines)

        let start = ContinuousClock.now
        do {
            switch provider {
            case .gemini:
                guard !cleanKey.isEmpty else {
                    return ConnectionTestResult(isSuccess: false, latencyMs: nil, message: "401 Missing API Key")
                }
                let url = try buildGeminiEndpointURL(baseURL: effectiveBase, model: cleanModel)
                let body: [String: Any] = [
                    "contents": [
                        ["role": "user", "parts": [["text": "Reply with OK."]]]
                    ],
                    "generationConfig": [
                        "temperature": 0.0,
                        "maxOutputTokens": 16
                    ]
                ]
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.timeoutInterval = requestTimeoutSeconds
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue(cleanKey, forHTTPHeaderField: "x-goog-api-key")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
                _ = try await performRawHTTPRequest(request)

            case .groq, .openRouter, .openAICompatible:
                let url = try buildOpenAIEndpointURL(baseURL: effectiveBase)
                if cleanKey.isEmpty && !isLocalHostURL(url) {
                    return ConnectionTestResult(isSuccess: false, latencyMs: nil, message: "401 Missing API Key")
                }
                let messages: [[String: Any]] = [
                    ["role": "user", "content": "Reply with OK."]
                ]
                _ = try await sendOpenAIChatRequest(
                    url: url,
                    provider: provider,
                    model: cleanModel,
                    apiKey: cleanKey,
                    messages: messages,
                    maxTokens: 16,
                    useMaxCompletionTokens: false,
                    includeResponseFormat: false
                )

            case .anthropic:
                guard !cleanKey.isEmpty else {
                    return ConnectionTestResult(isSuccess: false, latencyMs: nil, message: "401 Missing API Key")
                }
                let url = try buildAnthropicEndpointURL(baseURL: effectiveBase)
                let body: [String: Any] = [
                    "model": cleanModel,
                    "max_tokens": 16,
                    "temperature": 0.0,
                    "messages": [
                        ["role": "user", "content": [["type": "text", "text": "Reply with OK."]]]
                    ]
                ]
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.timeoutInterval = requestTimeoutSeconds
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue(cleanKey, forHTTPHeaderField: "x-api-key")
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
                _ = try await performRawHTTPRequest(request)
            }

            let ms = elapsedMilliseconds(since: start)
            return ConnectionTestResult(isSuccess: true, latencyMs: ms, message: "✓ Ready · \(ms)ms")
        } catch let httpError as HTTPErrorWithHeaders {
            return ConnectionTestResult(
                isSuccess: false,
                latencyMs: nil,
                message: formatConnectionHTTPError(status: httpError.statusCode, message: httpError.message)
            )
        } catch {
            return ConnectionTestResult(
                isSuccess: false,
                latencyMs: nil,
                message: error.localizedDescription
            )
        }
    }

    private nonisolated static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return max(1, Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000))
    }

    private nonisolated static func formatConnectionHTTPError(status: Int, message: String) -> String {
        switch status {
        case 401:
            return "401 Invalid Key"
        case 403:
            return "403 Access Denied"
        case 404:
            return "404 Model not found"
        case 429:
            return "429 Rate Limited"
        default:
            let short = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if short.isEmpty {
                return "HTTP \(status)"
            }
            return "\(status) \(String(short.prefix(64)))"
        }
    }

    // MARK: - Public Waterfall Entry Point

    static func solveAndGround(
        image: CGImage,
        config: RouteRequestConfig,
        quotaEngine: QuotaEngine,
        answerCache: AnswerCache = .shared,
        onStatusUpdate: LLMClient.StatusHandler? = nil
    ) async throws -> LLMClient.GroundingResult {
        var prepared = try await preparePromptInput(
            image: image,
            groundingMode: config.groundingMode,
            assistanceMode: config.assistanceMode,
            onStatusUpdate: onStatusUpdate
        )

        if let cacheKey = prepared.cacheKey,
           let cached = answerCache.resolveGroundingResult(
               forKey: cacheKey,
               currentOCRLines: prepared.ocrLines,
               currentVisualRows: prepared.visualRows,
               fullRowHighlight: config.fullRowHighlight
           ) {
            await onStatusUpdate?("Cache hit (0ms)")
            return LLMClient.GroundingResult(
                solvedMode: cached.solvedMode,
                selectedOptions: cached.selectedOptions,
                highlightRects: cached.highlightRects,
                inputText: cached.inputText,
                inputBoxRect: cached.inputBoxRect,
                reasoning: cached.reasoning,
                servedProviderName: cached.servedProviderName,
                servedModelName: cached.servedModelName,
                latencyMs: 0,
                questionSnippet: cached.questionSnippet ?? buildQuestionSnippet(from: prepared.visualRows),
                ocrNormalizedText: cached.ocrNormalizedText ?? AnswerCache.normalizeOCRText(prepared.ocrLines),
                failoverNotice: nil,
                confidence: cached.confidence,
                mode: cached.mode,
                wasCacheHit: true
            )
        }

        if let hint = config.extraHint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty {
            prepared = prepared.withVerificationHint("User hint for this question: \(hint)")
        }

        // Local RAG: ground the prompt in the user's own PDF / Markdown notes when relevant.
        let questionText = prepared.visualRows.map(\.fullText).joined(separator: "\n")
        var referenceLabels: [String] = []
        var passages: [String] = []
        if !questionText.isEmpty,
           let reference = await KnowledgeBase.shared.referenceBundle(forQuestion: questionText, slots: config.slots) {
            await onStatusUpdate?("Grounding with your notes...")
            prepared = prepared.withVerificationHint(reference.block)
            referenceLabels = reference.labels
            passages = reference.passages
        }

        var result = try await dispatchHybrid(
            prepared: prepared,
            passages: passages,
            config: config,
            quotaEngine: quotaEngine,
            answerCache: answerCache,
            onStatusUpdate: onStatusUpdate
        )
        result.citations = resolveCitations(
            modelCitations: result.citations,
            reasoning: result.reasoning,
            labels: referenceLabels
        )
        return result
    }

    private static func dispatchHybrid(
        prepared: PreparedPromptInput,
        passages: [String] = [],
        config: RouteRequestConfig,
        quotaEngine: QuotaEngine,
        answerCache: AnswerCache,
        onStatusUpdate: LLMClient.StatusHandler?
    ) async throws -> LLMClient.GroundingResult {

        // Every slot the request may touch is synced once, so quota history of unused slots is never pruned.
        let allSlots = config.slots + (config.localSlot.map { [$0] } ?? [])
        await quotaEngine.syncConfiguredSlots(allSlots)

        let apiSlots = config.slots
        guard let localSlot = config.localSlot else {
            let result = try await runWaterfall(prepared: prepared, slots: apiSlots, config: config, quotaEngine: quotaEngine, answerCache: answerCache, onStatusUpdate: onStatusUpdate)
            return checkedAgainstNotes(result, passages: passages)
        }

        switch config.hybridMode {
        case .smartFusion:
            return try await runFusion(
                prepared: prepared,
                passages: passages,
                apiSlots: apiSlots,
                localSlot: localSlot,
                config: config,
                quotaEngine: quotaEngine,
                answerCache: answerCache,
                onStatusUpdate: onStatusUpdate
            )
        case .apiOnly:
            return try await runWaterfall(prepared: prepared, slots: apiSlots, config: config, quotaEngine: quotaEngine, answerCache: answerCache, onStatusUpdate: onStatusUpdate)
        case .localOnly:
            return try await runWaterfall(prepared: prepared, slots: [localSlot], config: config, quotaEngine: quotaEngine, answerCache: answerCache, onStatusUpdate: onStatusUpdate)
        case .localFirst:
            return try await runWaterfall(prepared: prepared, slots: [localSlot] + apiSlots, config: config, quotaEngine: quotaEngine, answerCache: answerCache, onStatusUpdate: onStatusUpdate)
        case .apiFirst:
            return try await runWaterfall(prepared: prepared, slots: apiSlots + [localSlot], config: config, quotaEngine: quotaEngine, answerCache: answerCache, onStatusUpdate: onStatusUpdate)
        case .race, .crossCheck:
            return try await runParallel(
                prepared: prepared,
                apiSlots: apiSlots,
                localSlot: localSlot,
                crossCheck: config.hybridMode == .crossCheck,
                config: config,
                quotaEngine: quotaEngine,
                answerCache: answerCache,
                onStatusUpdate: onStatusUpdate
            )
        }
    }

    // MARK: - Hybrid Local + API Execution

    private enum ParallelOutcome: Sendable {
        case api(Result<LLMClient.GroundingResult, Error>)
        case local(Result<LLMClient.GroundingResult, Error>)
    }

    /// Runs the API waterfall and the on-device model concurrently.
    /// Race: the first valid answer wins. Cross-check: waits for both, agreement boosts confidence,
    /// disagreement keeps the more competent (API) answer unless the local one is clearly more confident.
    private static func runParallel(
        prepared: PreparedPromptInput,
        apiSlots: [SlotCandidate],
        localSlot: SlotCandidate,
        crossCheck: Bool,
        config: RouteRequestConfig,
        quotaEngine: QuotaEngine,
        answerCache: AnswerCache,
        onStatusUpdate: LLMClient.StatusHandler?
    ) async throws -> LLMClient.GroundingResult {
        await onStatusUpdate?(crossCheck ? "Cross-checking on-device + API..." : "Racing on-device vs API...")
        return try await withThrowingTaskGroup(of: ParallelOutcome.self) { group in
            group.addTask {
                do {
                    return .api(.success(try await runWaterfall(prepared: prepared, slots: apiSlots, config: config, quotaEngine: quotaEngine, answerCache: answerCache, onStatusUpdate: nil)))
                } catch {
                    return .api(.failure(error))
                }
            }
            group.addTask {
                do {
                    return .local(.success(try await runWaterfall(prepared: prepared, slots: [localSlot], config: config, quotaEngine: quotaEngine, answerCache: answerCache, onStatusUpdate: nil)))
                } catch {
                    return .local(.failure(error))
                }
            }

            var apiResult: Result<LLMClient.GroundingResult, Error>?
            var localResult: Result<LLMClient.GroundingResult, Error>?
            for try await outcome in group {
                switch outcome {
                case .api(let result): apiResult = result
                case .local(let result): localResult = result
                }
                if !crossCheck {
                    switch outcome {
                    case .api(.success(let winner)):
                        group.cancelAll()
                        return annotate(winner, notice: "Race won by API")
                    case .local(.success(let winner)):
                        group.cancelAll()
                        return annotate(winner, notice: "Race won by on-device model")
                    default:
                        break
                    }
                }
            }

            let api = try? apiResult?.get()
            let local = try? localResult?.get()
            switch (api, local) {
            case let (api?, local?):
                if answersAgree(api, local) {
                    let boosted = min(1.0, max(api.confidence, local.confidence) + 0.1)
                    return annotate(api, notice: "On-device model agrees", confidence: boosted)
                }
                if local.confidence >= api.confidence + 0.25 {
                    return annotate(local, notice: "Models disagreed — on-device was more confident", confidence: local.confidence * 0.9)
                }
                return annotate(api, notice: "Models disagreed — kept API answer", confidence: min(api.confidence, 0.75))
            case let (api?, nil):
                return annotate(api, notice: "On-device model unavailable")
            case let (nil, local?):
                return annotate(local, notice: "API unavailable — answered on-device")
            case (nil, nil):
                if case .failure(let error)? = apiResult { throw error }
                if case .failure(let error)? = localResult { throw error }
                throw LLMClient.LLMError.invalidResponse("Neither the API nor the on-device model answered")
            }
        }
    }

    nonisolated static func answersAgree(_ lhs: LLMClient.GroundingResult, _ rhs: LLMClient.GroundingResult) -> Bool {
        func norm(_ text: String) -> String {
            text.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        if lhs.solvedMode == .textInput || rhs.solvedMode == .textInput {
            let a = norm(lhs.inputText ?? lhs.selectedOptions.joined())
            let b = norm(rhs.inputText ?? rhs.selectedOptions.joined())
            guard !a.isEmpty, !b.isEmpty else { return false }
            return a == b || a.contains(b) || b.contains(a)
        }
        let a = Set(lhs.selectedOptions.map(norm).filter { !$0.isEmpty })
        let b = Set(rhs.selectedOptions.map(norm).filter { !$0.isEmpty })
        guard !a.isEmpty, !b.isEmpty else { return false }
        return a == b
    }

    private nonisolated static func annotate(
        _ result: LLMClient.GroundingResult,
        notice: String,
        confidence: Double? = nil
    ) -> LLMClient.GroundingResult {
        var annotated = LLMClient.GroundingResult(
            solvedMode: result.solvedMode,
            selectedOptions: result.selectedOptions,
            highlightRects: result.highlightRects,
            inputText: result.inputText,
            inputBoxRect: result.inputBoxRect,
            reasoning: result.reasoning,
            servedProviderName: result.servedProviderName,
            servedModelName: result.servedModelName,
            latencyMs: result.latencyMs,
            questionSnippet: result.questionSnippet,
            ocrNormalizedText: result.ocrNormalizedText,
            failoverNotice: [result.failoverNotice, notice].compactMap { $0 }.joined(separator: " · "),
            confidence: confidence ?? result.confidence,
            mode: result.mode,
            wasCacheHit: result.wasCacheHit
        )
        annotated.citations = result.citations
        return annotated
    }

    private static func runWaterfall(
        prepared: PreparedPromptInput,
        slots: [SlotCandidate],
        config: RouteRequestConfig,
        quotaEngine: QuotaEngine,
        answerCache: AnswerCache,
        onStatusUpdate: LLMClient.StatusHandler?
    ) async throws -> LLMClient.GroundingResult {
        let enabledSlots = slots.filter { $0.isEnabled }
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

        // Skip models that recently failed for this key (no free quota, removed, overloaded, timed out),
        // unless that would leave nothing to try.
        let healthySlots = availableSlots.filter { ModelHealthStore.shared.isUsable($0) }
        if !healthySlots.isEmpty && healthySlots.count < availableSlots.count {
            availableSlots = healthySlots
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

        var lastError: Error?
        var failoverNotice: String?

        for (index, slot) in availableSlots.enumerated() {
            try Task.checkCancellation()

            let model = slot.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !model.isEmpty else {
                lastError = LLMClient.LLMError.missingModelName
                continue
            }

            if index > 0 {
                let notice = "Failover -> \(slot.name)"
                failoverNotice = notice
                await quotaEngine.setLiveFailoverStatus(notice)
                await onStatusUpdate?(notice)
                await MainActor.run {
                    DiagnosticLog.shared.record("\(notice) (\(slot.provider.shortName) · \(model))")
                }
            } else {
                await onStatusUpdate?(
                    resolvedModeLabel(for: prepared) + " via \(slot.name)..."
                )
            }

            let callStart = ContinuousClock.now
            do {
                let completion = try await executeSlotCall(
                    slot: slot,
                    model: model,
                    prepared: prepared,
                    maxTokens: maxTokens(for: config.assistanceMode, modelName: model)
                )
                let primaryLatencyMs = elapsedMilliseconds(since: callStart)
                ModelHealthStore.shared.recordSuccess(apiKey: slot.apiKey, baseURL: slot.baseURL, model: model, latencyMs: primaryLatencyMs)

                // Parse & ground BEFORE recording quota success so malformed JSON fails over cleanly.
                var result = try parseAndFinalizeResult(
                    completion: completion.parsed,
                    headers: completion.headers,
                    slot: slot,
                    servedModelName: model,
                    latencyMs: primaryLatencyMs,
                    failoverNotice: failoverNotice,
                    prepared: prepared,
                    fullRowHighlight: config.fullRowHighlight
                )

                await quotaEngine.recordSuccess(
                    for: slot,
                    headers: completion.headers,
                    inputTokens: completion.parsed.inputTokens,
                    outputTokens: completion.parsed.outputTokens,
                    explicitCostUSD: completion.parsed.explicitCostUSD
                )

                // Max Accuracy verification pass when primary returns low confidence (< 0.70).
                if config.enableLowConfidenceVerification && result.confidence < lowConfidenceThreshold {
                    if let verified = await runLowConfidenceVerificationPass(
                        initialResult: result,
                        slot: slot,
                        primaryModel: model,
                        nextSlots: Array(availableSlots.dropFirst(index + 1)),
                        prepared: prepared,
                        config: config,
                        quotaEngine: quotaEngine,
                        onStatusUpdate: onStatusUpdate
                    ) {
                        result = verified
                    }
                } else if result.confidence < secondOpinionThreshold,
                          !isLocalModelSlot(slot),
                          let stronger = strongerSecondOpinionSlot(than: model, among: config.slots) {
                    // Unsure answer and a stronger healthy model exists: get a second opinion before anything is clicked.
                    if let verified = await runLowConfidenceVerificationPass(
                        initialResult: result,
                        slot: stronger,
                        primaryModel: "",
                        nextSlots: [],
                        prepared: prepared,
                        config: config,
                        quotaEngine: quotaEngine,
                        onStatusUpdate: onStatusUpdate,
                        forcedModel: stronger.modelName
                    ) {
                        result = verified
                    }
                }

                await finalizeQuotaAndCache(
                    result: result,
                    slot: slot,
                    failoverNotice: failoverNotice,
                    prepared: prepared,
                    completionText: completion.parsed.text,
                    quotaEngine: quotaEngine,
                    answerCache: answerCache
                )
                return result
            } catch is CancellationError {
                throw CancellationError()
            } catch let httpError as HTTPErrorWithHeaders {
                ModelHealthStore.shared.recordFailure(apiKey: slot.apiKey, baseURL: slot.baseURL, model: model, statusCode: httpError.statusCode, message: httpError.message)
                let fallbackModel = slot.fallbackModelName.trimmingCharacters(in: .whitespacesAndNewlines)
                let hasValidFallback = !fallbackModel.isEmpty && fallbackModel != model
                let hasNextSlot = (index + 1) < availableSlots.count

                if httpError.statusCode == 429 || httpError.statusCode == 503 {
                    let cooldown = await quotaEngine.recordRateLimitOrBusy(
                        for: slot,
                        statusCode: httpError.statusCode,
                        headers: httpError.headers,
                        errorBody: httpError.body,
                        errorMessage: httpError.message
                    )
                    let reason = "\(slot.name) \(httpError.statusCode) (\(Int(cooldown.rounded()))s)"

                    if hasValidFallback && (!hasNextSlot || httpError.statusCode == 503) {
                        let fallbackBanner = "Failover -> \(fallbackModel)"
                        await onStatusUpdate?(fallbackBanner)
                        do {
                            let fbStart = ContinuousClock.now
                            let fbCompletion = try await executeSlotCall(
                                slot: slot,
                                model: fallbackModel,
                                prepared: prepared,
                                maxTokens: maxTokens(for: config.assistanceMode, modelName: fallbackModel)
                            )
                            let fbLatency = elapsedMilliseconds(since: fbStart)
                            let fbResult = try parseAndFinalizeResult(
                                completion: fbCompletion.parsed,
                                headers: fbCompletion.headers,
                                slot: slot,
                                servedModelName: fallbackModel,
                                latencyMs: fbLatency,
                                failoverNotice: fallbackBanner,
                                prepared: prepared,
                                fullRowHighlight: config.fullRowHighlight
                            )
                            await quotaEngine.recordSuccess(
                                for: slot,
                                headers: fbCompletion.headers,
                                inputTokens: fbCompletion.parsed.inputTokens,
                                outputTokens: fbCompletion.parsed.outputTokens,
                                explicitCostUSD: fbCompletion.parsed.explicitCostUSD
                            )
                            await finalizeQuotaAndCache(
                                result: fbResult,
                                slot: slot,
                                failoverNotice: fallbackBanner,
                                prepared: prepared,
                                completionText: fbCompletion.parsed.text,
                                quotaEngine: quotaEngine,
                                answerCache: answerCache
                            )
                            return fbResult
                        } catch let fallbackHTTP as HTTPErrorWithHeaders {
                            lastError = LLMClient.LLMError.httpError(fallbackHTTP.statusCode, fallbackHTTP.message)
                        } catch {
                            lastError = error
                        }
                    } else {
                        if hasNextSlot {
                            let banner = "Failover -> \(availableSlots[index + 1].name)"
                            failoverNotice = banner
                            await quotaEngine.setLiveFailoverStatus(banner)
                        } else {
                            await quotaEngine.setLiveFailoverStatus(reason)
                        }
                        lastError = LLMClient.LLMError.httpError(httpError.statusCode, httpError.message)
                    }
                    continue
                }

                if httpError.statusCode == 404 {
                    // Retired / unknown model: walk the slot's fallback, then the catalog's
                    // known-good model for this provider, before failing over to the next slot.
                    var rescueModels: [String] = []
                    if hasValidFallback { rescueModels.append(fallbackModel) }
                    if let rescue = ModelCatalog.rescueModel(for: slot.provider),
                       rescue != model, !rescueModels.contains(rescue) {
                        rescueModels.append(rescue)
                    }
                    await MainActor.run {
                        DiagnosticLog.shared.record("\(slot.name) 404 for \(model) -> trying \(rescueModels.joined(separator: ", "))")
                    }
                    for rescueModel in rescueModels {
                        try Task.checkCancellation()
                        let fallbackBanner = "Failover -> \(rescueModel)"
                        await onStatusUpdate?(fallbackBanner)
                        do {
                            let fbStart = ContinuousClock.now
                            let fbCompletion = try await executeSlotCall(
                                slot: slot,
                                model: rescueModel,
                                prepared: prepared,
                                maxTokens: maxTokens(for: config.assistanceMode, modelName: rescueModel)
                            )
                            let fbLatency = elapsedMilliseconds(since: fbStart)
                            let fbResult = try parseAndFinalizeResult(
                                completion: fbCompletion.parsed,
                                headers: fbCompletion.headers,
                                slot: slot,
                                servedModelName: rescueModel,
                                latencyMs: fbLatency,
                                failoverNotice: fallbackBanner,
                                prepared: prepared,
                                fullRowHighlight: config.fullRowHighlight
                            )
                            await quotaEngine.recordSuccess(
                                for: slot,
                                headers: fbCompletion.headers,
                                inputTokens: fbCompletion.parsed.inputTokens,
                                outputTokens: fbCompletion.parsed.outputTokens,
                                explicitCostUSD: fbCompletion.parsed.explicitCostUSD
                            )
                            await finalizeQuotaAndCache(
                                result: fbResult,
                                slot: slot,
                                failoverNotice: fallbackBanner,
                                prepared: prepared,
                                completionText: fbCompletion.parsed.text,
                                quotaEngine: quotaEngine,
                                answerCache: answerCache
                            )
                            return fbResult
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch let fallbackHTTP as HTTPErrorWithHeaders {
                            lastError = LLMClient.LLMError.httpError(fallbackHTTP.statusCode, fallbackHTTP.message)
                            if fallbackHTTP.statusCode != 404 { break }
                        } catch {
                            lastError = error
                            break
                        }
                    }
                }

                if hasNextSlot {
                    let banner = "Failover -> \(availableSlots[index + 1].name)"
                    failoverNotice = banner
                    await quotaEngine.setLiveFailoverStatus(banner)
                }
                lastError = LLMClient.LLMError.httpError(httpError.statusCode, httpError.message)
                continue
            } catch {
                if (error as? URLError)?.code == .timedOut {
                    ModelHealthStore.shared.recordFailure(apiKey: slot.apiKey, baseURL: slot.baseURL, model: model, statusCode: nil, message: "Timed out", timedOut: true)
                }
                // Malformed JSON, URL timeout (>12s), or network failure -> self-heal via next healthy slot.
                let hasNextSlot = (index + 1) < availableSlots.count
                if hasNextSlot {
                    let banner = "Failover -> \(availableSlots[index + 1].name)"
                    failoverNotice = banner
                    await quotaEngine.setLiveFailoverStatus(banner)
                    await MainActor.run {
                        DiagnosticLog.shared.record("\(slot.name) failed (\(error.localizedDescription)) -> \(banner)")
                    }
                }
                lastError = error
                continue
            }
        }

        throw lastError ?? LLMClient.LLMError.invalidResponse("All API waterfall slots failed")
    }

    /// Answers below this confidence get a second opinion from a stronger model, when one is available.
    nonisolated static let secondOpinionThreshold = 0.78

    private nonisolated static func isLocalModelSlot(_ slot: SlotCandidate) -> Bool {
        guard let url = URL(string: slot.baseURL) else { return false }
        return isLocalHostURL(url)
    }

    /// The healthy, keyed cloud slot whose model ranks above `model` for reasoning, if any.
    nonisolated static func strongerSecondOpinionSlot(than model: String, among slots: [SlotCandidate]) -> SlotCandidate? {
        let current = TaskModelRouter.codingScore(model)
        return slots
            .filter { $0.isEnabled && !$0.apiKey.isEmpty && !isLocalModelSlot($0) && $0.modelName != model }
            .filter { ModelHealthStore.shared.isUsable($0) }
            .filter { TaskModelRouter.codingScore($0.modelName) > current }
            .max { TaskModelRouter.codingScore($0.modelName) < TaskModelRouter.codingScore($1.modelName) }
    }

    private static func runLowConfidenceVerificationPass(
        initialResult: LLMClient.GroundingResult,
        slot: SlotCandidate,
        primaryModel: String,
        nextSlots: [SlotCandidate],
        prepared: PreparedPromptInput,
        config: RouteRequestConfig,
        quotaEngine: QuotaEngine,
        onStatusUpdate: LLMClient.StatusHandler?,
        forcedModel: String? = nil
    ) async -> LLMClient.GroundingResult? {
        let verificationHint = "Verification pass: an earlier pass had low confidence and proposed [\(initialResult.optionsSummary ?? "none")] (\(initialResult.reasoning ?? "")). Carefully re-check the screenshot and OCR rows and return your definitive JSON."
        let verifyPrepared = prepared.withVerificationHint(verificationHint)

        let verifySlot: SlotCandidate
        let verifyModel: String
        let fb = slot.fallbackModelName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let forcedModel, !forcedModel.isEmpty {
            verifySlot = slot
            verifyModel = forcedModel
        } else if !fb.isEmpty && fb != primaryModel {
            verifySlot = slot
            verifyModel = fb
        } else if let backup = nextSlots.first(where: { !$0.modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            verifySlot = backup
            verifyModel = backup.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            return nil
        }

        await onStatusUpdate?("Verifying low confidence via \(verifyModel)...")
        let start = ContinuousClock.now
        do {
            let completion = try await executeSlotCall(
                slot: verifySlot,
                model: verifyModel,
                prepared: verifyPrepared,
                maxTokens: maxTokens(for: config.assistanceMode, modelName: verifyModel)
            )
            let latency = elapsedMilliseconds(since: start)
            let verified = try parseAndFinalizeResult(
                completion: completion.parsed,
                headers: completion.headers,
                slot: verifySlot,
                servedModelName: verifyModel,
                latencyMs: latency,
                failoverNotice: "Verified via \(AppState.friendlyModelDisplayName(verifyModel))",
                prepared: prepared,
                fullRowHighlight: config.fullRowHighlight
            )
            await quotaEngine.recordSuccess(
                for: verifySlot,
                headers: completion.headers,
                inputTokens: completion.parsed.inputTokens,
                outputTokens: completion.parsed.outputTokens,
                explicitCostUSD: completion.parsed.explicitCostUSD
            )
            return verified.confidence >= initialResult.confidence ? verified : initialResult
        } catch {
            return nil
        }
    }

    private static func parseAndFinalizeResult(
        completion: ParsedCompletion,
        headers: [String: String],
        slot: SlotCandidate,
        servedModelName: String,
        latencyMs: Int,
        failoverNotice: String?,
        prepared: PreparedPromptInput,
        fullRowHighlight: Bool
    ) throws -> LLMClient.GroundingResult {
        try parseUnifiedResponse(
            from: completion.text,
            visualRows: prepared.visualRows,
            ocrLines: prepared.ocrLines,
            assistanceMode: prepared.assistanceMode,
            groundingMode: prepared.resolvedGroundingMode,
            fullRowHighlight: fullRowHighlight,
            servedProviderName: slot.provider.shortName,
            servedModelName: servedModelName,
            latencyMs: latencyMs,
            failoverNotice: failoverNotice
        )
    }

    private static func finalizeQuotaAndCache(
        result: LLMClient.GroundingResult,
        slot: SlotCandidate,
        failoverNotice: String?,
        prepared: PreparedPromptInput,
        completionText: String,
        quotaEngine: QuotaEngine,
        answerCache: AnswerCache
    ) async {
        await quotaEngine.setLiveFailoverStatus(failoverNotice)

        if slot.provider == .openRouter {
            Task { @MainActor in
                await quotaEngine.refreshOpenRouterKeys(for: [slot])
            }
        }

        if let cacheKey = prepared.cacheKey {
            let decoded = try? LLMClient.decodeJSON(UnifiedResponsePayload.self, from: completionText)
            let cachedChoices = buildAnswerChoices(from: decoded)
            answerCache.set(
                AnswerCache.CachedAnswer(
                    solvedMode: result.solvedMode,
                    selectedOptions: result.selectedOptions,
                    selectedLineIDs: decoded?.line_ids ?? [],
                    answerItems: cachedChoices,
                    fallbackHighlightRects: result.highlightRects,
                    inputText: result.inputText,
                    inputBoxRect: result.inputBoxRect,
                    reasoning: result.reasoning,
                    servedProviderName: result.servedProviderName,
                    servedModelName: result.servedModelName,
                    questionSnippet: result.questionSnippet,
                    confidence: result.confidence,
                    mode: result.mode
                ),
                forKey: cacheKey
            )
        }
    }

    // MARK: - Hybrid Vision + Structured OCR Preparation

    private static func preparePromptInput(
        image: CGImage,
        groundingMode: AppState.GroundingMode,
        assistanceMode: AppState.AssistanceMode,
        onStatusUpdate: LLMClient.StatusHandler?
    ) async throws -> PreparedPromptInput {
        switch groundingMode {
        case .localOCR:
            await onStatusUpdate?("Running Apple Vision OCR...")
            let ocrLines = try await VisionOCRService.recognizeLines(in: image)
            guard !ocrLines.isEmpty else {
                throw LLMClient.LLMError.noTextDetected
            }
            let visualRows = VisionOCRService.extractVisualRows(from: ocrLines)
            let cacheKey = AnswerCache.questionHash(from: ocrLines)
            return .localOCR(
                lines: ocrLines,
                rows: visualRows,
                userPrompt: buildOCRUserPrompt(rows: visualRows, assistanceMode: assistanceMode),
                assistanceMode: assistanceMode,
                cacheKey: cacheKey
            )

        case .visionBox:
            await onStatusUpdate?("Preparing high-res vision crop...")
            let ocrLines = (try? await VisionOCRService.recognizeLines(in: image)) ?? []
            let visualRows = VisionOCRService.extractVisualRows(from: ocrLines)
            let jpeg = try await encodeVisionJPEG(image: image)
            let visualHash = AutomationEngine.croppedDHash(of: image)
            let cacheKey = (ocrCharacterCount(in: ocrLines) >= autoMinimumOCRCharactersForCache)
                ? AnswerCache.questionHash(from: ocrLines, visualDHash: visualHash)
                : nil
            return .visionBox(
                jpegData: jpeg,
                lines: ocrLines,
                rows: visualRows,
                userPrompt: buildHybridUserPrompt(rows: visualRows, assistanceMode: assistanceMode),
                assistanceMode: assistanceMode,
                cacheKey: cacheKey
            )

        case .auto:
            await onStatusUpdate?("Extracting OCR & crisp vision crop...")
            let ocrLines = (try? await VisionOCRService.recognizeLines(in: image)) ?? []
            let visualRows = VisionOCRService.extractVisualRows(from: ocrLines)
            let jpeg = try await encodeVisionJPEG(image: image)
            let visualHash = AutomationEngine.croppedDHash(of: image)
            let cacheKey = (ocrCharacterCount(in: ocrLines) >= autoMinimumOCRCharactersForCache)
                ? AnswerCache.questionHash(from: ocrLines, visualDHash: visualHash)
                : nil
            return .hybridVisionOCR(
                jpegData: jpeg,
                lines: ocrLines,
                rows: visualRows,
                userPrompt: buildHybridUserPrompt(rows: visualRows, assistanceMode: assistanceMode),
                ocrFallbackPrompt: buildOCRUserPrompt(rows: visualRows, assistanceMode: assistanceMode),
                assistanceMode: assistanceMode,
                cacheKey: cacheKey
            )
        }
    }

    private static func encodeVisionJPEG(image: CGImage) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            try LLMClient.resizeAndEncodeJPEG(image: LLMClient.enhancedForReading(image), maxEdge: 1600, quality: 0.88)
        }.value
    }

    private nonisolated static func buildOCRUserPrompt(
        rows: [OCRVisualRow],
        assistanceMode: AppState.AssistanceMode
    ) -> String {
        let modeDirective = directiveHeader(for: assistanceMode)
        let formattedRows = VisionOCRService.formatPromptRows(rows)
        return """
        \(modeDirective)

        \(structuredQuestionBlock(rows: rows))

        Detected OCR rows (top to bottom):
        \(formattedRows)
        """
    }

    private nonisolated static func buildHybridUserPrompt(
        rows: [OCRVisualRow],
        assistanceMode: AppState.AssistanceMode
    ) -> String {
        let modeDirective = directiveHeader(for: assistanceMode)
        if rows.isEmpty {
            return """
            \(modeDirective)
            No OCR text lines were detected; rely carefully on the attached high-resolution screenshot and return 0..1000 top-left box_2d coordinates.
            """
        }
        let formattedRows = VisionOCRService.formatPromptRows(rows)
        return """
        \(modeDirective)

        \(structuredQuestionBlock(rows: rows))

        Use BOTH the attached high-resolution screenshot (verify code syntax, subscripts, symbols, and diagrams) AND the detected OCR rows below (use row_id, label, and exact text):

        Detected OCR rows (top to bottom):
        \(formattedRows)
        """
    }

    /// Splits the OCR rows into a clean QUESTION block and an OPTIONS block (rows from the first labelled
    /// option on). Falls back to QUESTION only when no option label is visible.
    nonisolated static func structuredQuestionBlock(rows: [OCRVisualRow]) -> String {
        let texts = rows.map { $0.fullText.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let firstOption = texts.firstIndex { OptionRowGrounding.optionLabel(of: $0) != nil || ScreenTaskClassifier.isOptionLabelLine($0) }
        guard let firstOption, firstOption > 0 else {
            return "QUESTION:\n" + texts.joined(separator: "\n")
        }
        let stem = texts[..<firstOption].filter { AutomationEngine.questionHeaderNumber(in: $0) == nil }
        return "QUESTION:\n" + stem.joined(separator: "\n") + "\n\nOPTIONS:\n" + texts[firstOption...].joined(separator: "\n")
    }

    private nonisolated static func directiveHeader(for assistanceMode: AppState.AssistanceMode) -> String {
        switch assistanceMode {
        case .highlighter, .autoMCQ:
            return "Mode: Auto-MCQ. Verify the correct answer(s) in \"reasoning\" first. Set \"is_multi_select\" to true if multiple choices apply, else false, and populate \"answers\" with every winning choice."
        case .autoInput:
            return "Mode: Auto-Input. Verify the exact answer in \"reasoning\" first, set \"mode\": \"text_input\", put the concise answer string to type in \"input_text\" (and \"answers\"), and include \"input_box_2d\" if visible."
        case .autoPilot:
            return "Mode: AutoPilot (Smart). Verify the answer in \"reasoning\" first. Classify \"mode\" as \"mcq_single\", \"mcq_multi\", or \"text_input\", and return \"answers\" (plus \"input_text\" and \"input_box_2d\" if text_input)."
        }
    }

    private nonisolated static func resolvedModeLabel(for prepared: PreparedPromptInput) -> String {
        switch prepared {
        case .localOCR:
            return "Solving (OCR text)"
        case .hybridVisionOCR:
            return "Solving (Vision + OCR)"
        case .visionBox:
            return "Solving (Vision crop)"
        }
    }

    nonisolated static func buildQuestionSnippet(from rows: [OCRVisualRow]) -> String {
        let candidates = rows
            .map { $0.fullText.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .filter { $0.range(of: #"(?i)^question\s+\d+\s+of\s+\d+"#, options: .regularExpression) == nil }
        let joined = (candidates.isEmpty ? rows.map(\.fullText) : candidates)
            .prefix(2)
            .joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        if joined.count <= 110 {
            return joined.isEmpty ? "Visual Question" : joined
        }
        return String(joined.prefix(107)) + "..."
    }

    // MARK: - Unified JSON Parser & Grounding

    nonisolated static func parseUnifiedResponse(
        from rawText: String,
        visualRows: [OCRVisualRow],
        ocrLines: [OCRLine],
        assistanceMode: AppState.AssistanceMode,
        groundingMode: LLMClient.ResolvedGroundingMode,
        fullRowHighlight: Bool,
        servedProviderName: String? = nil,
        servedModelName: String? = nil,
        latencyMs: Int? = nil,
        failoverNotice: String? = nil
    ) throws -> LLMClient.GroundingResult {
        let payload = try LLMClient.decodeJSON(UnifiedResponsePayload.self, from: rawText)
        let answerChoices = buildAnswerChoices(from: payload)

        let rawInputText = sanitizeInputAnswer(payload.input_answer) ?? sanitizeInputAnswer(payload.input_text)
        let fallbackAnswer = payload.answer_text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reasoningText = payload.reasoning?
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanReasoning = (reasoningText?.isEmpty == false) ? reasoningText : nil

        let isMultiFlag = payload.is_multi_select ?? false
        let modeLower = payload.mode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let resolvedMode: LLMClient.SolvedQuestionMode
        if modeLower == LLMClient.SolvedQuestionMode.textInput.rawValue
            || (assistanceMode == .autoInput && (rawInputText?.isEmpty == false || !answerChoices.isEmpty)) {
            resolvedMode = .textInput
        } else if isMultiFlag || modeLower == LLMClient.SolvedQuestionMode.mcqMulti.rawValue || answerChoices.count > 1 {
            resolvedMode = .mcqMulti
        } else if let modeLower, let parsed = LLMClient.SolvedQuestionMode(rawValue: modeLower) {
            resolvedMode = parsed
        } else if rawInputText?.isEmpty == false {
            resolvedMode = .textInput
        } else {
            resolvedMode = .mcqSingle
        }

        let finalInputText: String?
        if let rawInputText, !rawInputText.isEmpty {
            finalInputText = rawInputText
        } else if resolvedMode == .textInput {
            let firstChoiceText = answerChoices.first?.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let firstChoiceText, !firstChoiceText.isEmpty {
                finalInputText = firstChoiceText
            } else if let fallbackAnswer, !fallbackAnswer.isEmpty {
                finalInputText = fallbackAnswer
            } else {
                finalInputText = nil
            }
        } else {
            finalInputText = nil
        }

        let inputBoxRect = payload.input_box_2d.flatMap(LLMClient.normalizedTopLeftRect(fromBox2D:))
        let confidence = LLMClient.normalizeConfidence(payload.confidence ?? 0.9)

        let grounded = LLMClient.groundAnswers(
            answerChoices,
            isMultiSelect: resolvedMode == .mcqMulti,
            against: visualRows,
            fullRowHighlight: fullRowHighlight,
            fallbackBoxes2D: payload.boxes_2d ?? []
        )

        var finalRects = grounded.rects
        if finalRects.isEmpty, let lineIDs = payload.line_ids, !lineIDs.isEmpty, !ocrLines.isEmpty {
            finalRects = LLMClient.buildTopLeftHighlightRects(
                from: ocrLines,
                selectedLineIDs: lineIDs,
                selectedOptions: grounded.displayOptions,
                fullRowHighlight: fullRowHighlight
            )
        }
        if resolvedMode != .textInput, !ocrLines.isEmpty {
            finalRects = optionRowGrounded(rects: finalRects, choices: answerChoices, ocrLines: ocrLines)
        }

        var selectedOptions = grounded.displayOptions
        if selectedOptions.isEmpty {
            selectedOptions = answerChoices
                .map { !$0.label.isEmpty ? $0.label : $0.text }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        if selectedOptions.isEmpty, let finalInputText, !finalInputText.isEmpty {
            selectedOptions = [finalInputText]
        }
        if selectedOptions.isEmpty, let fallbackAnswer, !fallbackAnswer.isEmpty {
            selectedOptions = [fallbackAnswer]
        }

        let normalizedOCR = ocrLines.isEmpty ? nil : AnswerCache.normalizeOCRText(ocrLines)
        let snippet = buildQuestionSnippet(from: visualRows)

        var parsedResult = LLMClient.GroundingResult(
            solvedMode: resolvedMode,
            selectedOptions: selectedOptions,
            highlightRects: finalRects,
            inputText: finalInputText,
            inputBoxRect: inputBoxRect,
            reasoning: cleanReasoning,
            servedProviderName: servedProviderName,
            servedModelName: servedModelName,
            latencyMs: latencyMs,
            questionSnippet: snippet,
            ocrNormalizedText: normalizedOCR,
            failoverNotice: failoverNotice,
            confidence: confidence,
            mode: groundingMode,
            wasCacheHit: false
        )
        parsedResult.citations = (payload.citations ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parsedResult
    }

    /// Strict option-row grounding: match the chosen labels + texts against the option rows found BELOW the
    /// question stem, and never return a rect inside the stem. Falls back to the model's own rects (minus any
    /// that sit in the stem) when the rows can't be read.
    nonisolated static func optionRowGrounded(rects: [CGRect], choices: [LLMClient.AnswerChoice], ocrLines: [OCRLine]) -> [CGRect] {
        let lines = ocrLines.map(ScreenLine.init)
        let rows = OptionRowGrounding.optionRows(in: lines)
        if rows.count >= 2 {
            let matches = OptionRowGrounding.match(labels: choices.map(\.label), texts: choices.map(\.text), rows: rows)
            if !matches.isEmpty {
                return matches.map { OptionRowGrounding.highlightRect(for: $0.row) }
            }
        }
        guard let boundary = OptionRowGrounding.stemBoundary(in: lines) else { return rects }
        return rects.filter { $0.midY >= boundary }
    }

    /// Turns a model's text answer into exactly what should be typed: drops ``` fences, wrapping quotes and
    /// "The answer is:" style prefixes, while keeping inner newlines and indentation for code.
    nonisolated static func sanitizeInputAnswer(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if text.lowercased() == "null" { return nil }

        if text.hasPrefix("```") {
            var lines = text.components(separatedBy: "\n")
            lines.removeFirst()
            if let last = lines.last, last.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                lines.removeLast()
            }
            text = lines.joined(separator: "\n")
        }

        let prefixPattern = #"^(?i)(?:the\s+)?(?:final\s+|correct\s+)?answer(?:\s+is)?\s*[:\-–]\s*"#
        text = text.replacingOccurrences(of: prefixPattern, with: "", options: .regularExpression)

        let quotePairs: [(Character, Character)] = [("\"", "\""), ("“", "”"), ("'", "'"), ("`", "`")]
        for (open, close) in quotePairs where text.count >= 2 && text.first == open && text.last == close {
            let inner = text.dropFirst().dropLast()
            if !inner.contains(open) && !inner.contains(close) {
                text = String(inner)
            }
            break
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Maps what the model cited ("[2]", "notes.pdf (p. 12)", a full label) onto the labels actually retrieved,
    /// so a hallucinated source can never be shown. Also honours "[n]" references written in the reasoning.
    nonisolated static func resolveCitations(modelCitations: [String], reasoning: String?, labels: [String]) -> [String] {
        guard !labels.isEmpty else { return [] }
        var resolved: [String] = []
        func add(_ label: String) {
            if !resolved.contains(label) { resolved.append(label) }
        }
        func indexRefs(in text: String) -> [Int] {
            guard let regex = try? NSRegularExpression(pattern: #"\[(\d{1,2})\]"#) else { return [] }
            return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
                Range(match.range(at: 1), in: text).flatMap { Int(text[$0]) }
            }
        }

        for citation in modelCitations {
            let refs = indexRefs(in: citation) + (Int(citation).map { [$0] } ?? [])
            if !refs.isEmpty {
                refs.filter { (1...labels.count).contains($0) }.forEach { add(labels[$0 - 1]) }
                continue
            }
            let lowered = citation.lowercased()
            if let match = labels.first(where: { label in
                let lowerLabel = label.lowercased()
                let documentName = lowerLabel.components(separatedBy: " › ").first ?? lowerLabel
                return lowerLabel == lowered || lowered.contains(documentName) || lowerLabel.contains(lowered)
            }) {
                add(match)
            }
        }
        if let reasoning {
            indexRefs(in: reasoning).filter { (1...labels.count).contains($0) }.forEach { add(labels[$0 - 1]) }
        }
        return resolved
    }

    private nonisolated static func buildAnswerChoices(from payload: UnifiedResponsePayload?) -> [LLMClient.AnswerChoice] {
        guard let payload else { return [] }
        if let answers = payload.answers, !answers.isEmpty {
            return answers.compactMap { item in
                let label = item.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let text = item.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if label.isEmpty && text.isEmpty && item.box_2d == nil && item.row_id == nil {
                    return nil
                }
                return LLMClient.AnswerChoice(
                    label: label,
                    text: text,
                    rowID: item.row_id,
                    box2D: item.box_2d
                )
            }
        }

        let labels = (payload.selected_labels ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let texts = (payload.selected_texts ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if !labels.isEmpty || !texts.isEmpty {
            return (0..<max(labels.count, texts.count)).map { index in
                LLMClient.AnswerChoice(
                    label: index < labels.count ? labels[index] : "",
                    text: index < texts.count ? texts[index] : ""
                )
            }.filter { !$0.label.isEmpty || !$0.text.isEmpty }
        }

        let legacyOptions = (payload.selected_options ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !legacyOptions.isEmpty {
            return legacyOptions.enumerated().map { idx, opt in
                let box = (payload.boxes_2d != nil && idx < payload.boxes_2d!.count) ? payload.boxes_2d![idx] : nil
                if opt.count <= 3 {
                    return LLMClient.AnswerChoice(label: opt, text: "", box2D: box)
                }
                return LLMClient.AnswerChoice(label: "", text: opt, box2D: box)
            }
        }

        if let fallback = payload.answer_text?.trimmingCharacters(in: .whitespacesAndNewlines), !fallback.isEmpty {
            return [LLMClient.AnswerChoice(label: fallback.count <= 3 ? fallback : "", text: fallback)]
        }

        return []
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
        let ocrFallbackPrompt: String?

        switch prepared {
        case .localOCR(_, _, let prompt, _, _):
            userPrompt = prompt
            jpegData = nil
            ocrFallbackPrompt = nil
        case .hybridVisionOCR(let data, _, _, let prompt, let fallbackPrompt, _, _):
            userPrompt = prompt
            jpegData = data
            ocrFallbackPrompt = fallbackPrompt
        case .visionBox(let data, _, _, let prompt, _, _):
            userPrompt = prompt
            jpegData = data
            ocrFallbackPrompt = nil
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
            do {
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
            } catch let httpError as HTTPErrorWithHeaders where httpError.statusCode == 400 && jpegData != nil {
                let lower = httpError.message.lowercased()
                let isImageRejection = lower.contains("image") || lower.contains("vision") || lower.contains("multimodal") || lower.contains("content")
                if isImageRejection, let ocrFallbackPrompt, !prepared.visualRows.isEmpty {
                    let response = try await postOpenAICompatible(
                        provider: slot.provider,
                        baseURL: slot.baseURL,
                        model: model,
                        apiKey: slot.apiKey,
                        systemPrompt: canonicalSystemPrompt,
                        userPrompt: ocrFallbackPrompt,
                        jpegData: nil,
                        maxTokens: maxTokens
                    )
                    let parsed = try extractOpenAICompletion(from: response.data)
                    return (parsed, response.headers)
                }
                throw httpError
            }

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
        maxTokens: Int,
        schema: GeminiSchemaKind = .unified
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

        do {
            return try await sendGeminiRequest(
                endpointURL: endpointURL,
                apiKey: trimmedKey,
                systemPrompt: systemPrompt,
                model: model,
                parts: parts,
                maxTokens: maxTokens,
                schema: schema
            )
        } catch let httpError as HTTPErrorWithHeaders where httpError.statusCode == 400 {
            let lower = httpError.message.lowercased()
            if lower.contains("schema") || lower.contains("responseschema") {
                return try await sendGeminiRequest(
                    endpointURL: endpointURL,
                    apiKey: trimmedKey,
                    systemPrompt: systemPrompt,
                    model: model,
                    parts: parts,
                    maxTokens: maxTokens,
                    schema: .none
                )
            }
            throw httpError
        }
    }

    private nonisolated static func sendGeminiRequest(
        endpointURL: URL,
        apiKey: String,
        systemPrompt: String,
        model: String,
        parts: [[String: Any]],
        maxTokens: Int,
        schema: GeminiSchemaKind
    ) async throws -> RawHTTPResponse {
        let generationConfig = geminiGenerationConfig(model: model, maxTokens: maxTokens, schema: schema)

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
            "generationConfig": generationConfig
        ]

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        return try await performRawHTTPRequest(request)
    }

    /// Which `responseSchema` a Gemini request carries.
    enum GeminiSchemaKind: Sendable {
        case unified
        case code
        case none
    }

    /// Gemini 3.5+ (3.5 Flash-Lite, 3.6, 3.8) and Gemini 4 models deprecate `temperature`, `topP` and `topK`;
    /// newer generations reject them, so they are only sent to older models.
    nonisolated static func geminiAcceptsSamplingParameters(model: String) -> Bool {
        let name = model.lowercased()
            .replacingOccurrences(of: "models/", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard name.hasPrefix("gemini-") else { return true }
        let versionPart = name.dropFirst("gemini-".count).prefix { $0.isNumber || $0 == "." }
        guard let version = Double(versionPart) else { return false }
        return version < 3.5
    }

    nonisolated static func geminiGenerationConfig(model: String, maxTokens: Int, schema: GeminiSchemaKind) -> [String: Any] {
        var config: [String: Any] = [
            "maxOutputTokens": maxTokens,
            "responseMimeType": "application/json"
        ]
        if geminiAcceptsSamplingParameters(model: model) {
            config["temperature"] = 0.1
        }
        switch schema {
        case .unified: config["responseSchema"] = geminiUnifiedSchema()
        case .code: config["responseSchema"] = geminiCodeSchema()
        case .none: break
        }
        return config
    }

    nonisolated static func geminiCodeSchema() -> [String: Any] {
        [
            "type": "OBJECT",
            "properties": [
                "task_type": ["type": "STRING", "enum": ["web_dev_ide", "dsa_code_ide"]],
                "language": ["type": "STRING"],
                "code": ["type": "STRING"],
                "files": [
                    "type": "ARRAY",
                    "items": [
                        "type": "OBJECT",
                        "properties": [
                            "filename": ["type": "STRING"],
                            "code": ["type": "STRING"]
                        ],
                        "required": ["filename", "code"]
                    ]
                ],
                "reasoning": ["type": "STRING"],
                "citations": ["type": "ARRAY", "items": ["type": "STRING"]]
            ],
            "required": ["task_type", "reasoning"]
        ]
    }

    private nonisolated static func geminiUnifiedSchema() -> [String: Any] {
        [
            "type": "OBJECT",
            "properties": [
                "stem_analysis": ["type": "STRING"],
                "option_analysis": [
                    "type": "ARRAY",
                    "items": [
                        "type": "OBJECT",
                        "properties": ["label": ["type": "STRING"], "verdict": ["type": "STRING"]],
                        "required": ["label", "verdict"]
                    ],
                    "nullable": true
                ],
                "selected_labels": ["type": "ARRAY", "items": ["type": "STRING"]],
                "selected_texts": ["type": "ARRAY", "items": ["type": "STRING"]],
                "reasoning": [
                    "type": "STRING"
                ],
                "answers": [
                    "type": "ARRAY",
                    "items": [
                        "type": "OBJECT",
                        "properties": [
                            "label": ["type": "STRING"],
                            "text": ["type": "STRING"],
                            "row_id": ["type": "INTEGER", "nullable": true],
                            "box_2d": [
                                "type": "ARRAY",
                                "items": ["type": "INTEGER"],
                                "nullable": true
                            ]
                        ],
                        "required": ["label", "text"]
                    ]
                ],
                "is_multi_select": [
                    "type": "BOOLEAN"
                ],
                "mode": [
                    "type": "STRING"
                ],
                "input_text": [
                    "type": "STRING",
                    "nullable": true
                ],
                "input_answer": [
                    "type": "STRING",
                    "nullable": true
                ],
                "citations": [
                    "type": "ARRAY",
                    "items": ["type": "STRING"],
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
            "required": ["stem_analysis", "selected_labels", "reasoning", "answers", "is_multi_select", "confidence"],
            "propertyOrdering": [
                "stem_analysis", "option_analysis", "selected_labels", "selected_texts", "reasoning", "answers",
                "is_multi_select", "mode", "input_text", "input_answer", "citations", "input_box_2d", "confidence"
            ]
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
            let rejectResponseFormat = lower.contains("response_format") || lower.contains("json_object")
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
            "messages": messages
        ]
        if !(provider == .openAICompatible && model.lowercased().hasPrefix("gemini-") && !geminiAcceptsSamplingParameters(model: model)) {
            body["temperature"] = 0.1
        }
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
        request.timeoutInterval = isLocalHostURL(url) ? localRequestTimeoutSeconds : requestTimeoutSeconds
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
        request.timeoutInterval = requestTimeoutSeconds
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

// MARK: - Structured Completions (coding tasks, self-heal repairs)

extension LLMRouter {
    struct StructuredCompletion: Sendable {
        let text: String
        let providerName: String
        let modelName: String
        let latencyMs: Int
    }

    /// Sends one prompt down the given slots in order (each slot's model, then its fallback model) and returns
    /// the first non-empty completion. Quota, cooldowns and rate limits are recorded like the answer waterfall.
    static func completeStructured(
        slots: [SlotCandidate],
        systemPrompt: String,
        userPrompt: String,
        jpegData: Data?,
        maxTokens: Int,
        geminiSchema: GeminiSchemaKind,
        quotaEngine: QuotaEngine,
        onStatusUpdate: LLMClient.StatusHandler? = nil
    ) async throws -> StructuredCompletion {
        await quotaEngine.syncConfiguredSlots(slots)
        var lastError: Error = LLMClient.LLMError.invalidResponse("No enabled API slots configured in Settings")
        var triedAny = false

        for slot in slots where slot.isEnabled && slotHasUsableCredentials(slot) {
            guard await quotaEngine.isSlotAvailable(slot.id) else { continue }
            let primary = slot.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = slot.fallbackModelName.trimmingCharacters(in: .whitespacesAndNewlines)
            var models = [primary]
            if !fallback.isEmpty && fallback != primary { models.append(fallback) }

            for model in models where !model.isEmpty && ModelHealthStore.shared.isUsable(slot, model: model) {
                try Task.checkCancellation()
                triedAny = true
                await onStatusUpdate?("Solving via \(slot.name) · \(AppState.friendlyModelDisplayName(model))...")
                let start = ContinuousClock.now
                let isLocal = URL(string: slot.baseURL).map(isLocalHostURL) ?? false
                let deadline = requestDeadline(maxTokens: maxTokens, isLocal: isLocal)
                do {
                    let (parsed, headers) = try await withDeadline(deadline) { () async throws -> (ParsedCompletion, [String: String]) in
                        if isAnthropicRequest(slot: slot) {
                            let response = try await postAnthropic(baseURL: slot.baseURL, model: model, apiKey: slot.apiKey, systemPrompt: systemPrompt, userPrompt: userPrompt, jpegData: jpegData, maxTokens: maxTokens)
                            return (try extractAnthropicCompletion(from: response.data), response.headers)
                        } else if slot.provider == .gemini {
                            let response = try await postGemini(baseURL: slot.baseURL, model: model, apiKey: slot.apiKey, systemPrompt: systemPrompt, userPrompt: userPrompt, jpegData: jpegData, maxTokens: maxTokens, schema: geminiSchema)
                            return (try extractGeminiCompletion(from: response.data), response.headers)
                        } else {
                            let response = try await postOpenAICompatible(provider: slot.provider, baseURL: slot.baseURL, model: model, apiKey: slot.apiKey, systemPrompt: systemPrompt, userPrompt: userPrompt, jpegData: jpegData, maxTokens: maxTokens)
                            return (try extractOpenAICompletion(from: response.data), response.headers)
                        }
                    }
                    guard !parsed.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw LLMClient.LLMError.invalidResponse("Empty completion")
                    }
                    // JSON was asked for: a reply that cannot be repaired into JSON fails over to the next model.
                    if geminiSchema != .none, !LLMClient.isRepairableJSON(parsed.text) {
                        await DiagnosticLog.shared.record("\(slot.name) · \(model): unreadable JSON — trying the next model")
                        throw LLMClient.LLMError.invalidResponse("Malformed JSON from \(model)")
                    }
                    ModelHealthStore.shared.recordSuccess(apiKey: slot.apiKey, baseURL: slot.baseURL, model: model, latencyMs: elapsedMilliseconds(since: start))
                    await quotaEngine.recordSuccess(
                        for: slot,
                        headers: headers,
                        inputTokens: parsed.inputTokens,
                        outputTokens: parsed.outputTokens,
                        explicitCostUSD: parsed.explicitCostUSD
                    )
                    return StructuredCompletion(
                        text: parsed.text,
                        providerName: slot.provider.shortName,
                        modelName: model,
                        latencyMs: elapsedMilliseconds(since: start)
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch let timeout as DeadlineExceeded {
                    lastError = timeout
                    ModelHealthStore.shared.recordFailure(apiKey: slot.apiKey, baseURL: slot.baseURL, model: model, statusCode: nil, message: "Timed out", timedOut: true)
                    await DiagnosticLog.shared.record("\(slot.name) · \(model): \(timeout.localizedDescription) — trying the next model")
                } catch let httpError as HTTPErrorWithHeaders {
                    lastError = httpError
                    ModelHealthStore.shared.recordFailure(apiKey: slot.apiKey, baseURL: slot.baseURL, model: model, statusCode: httpError.statusCode, message: httpError.message)
                    if httpError.statusCode == 429 || httpError.statusCode == 503 {
                        _ = await quotaEngine.recordRateLimitOrBusy(
                            for: slot,
                            statusCode: httpError.statusCode,
                            headers: httpError.headers,
                            errorBody: httpError.body,
                            errorMessage: httpError.message
                        )
                        if httpError.statusCode == 429 { break } // this key is cooling down: try the next slot
                    }
                } catch {
                    lastError = error
                }
            }
        }
        if !triedAny {
            throw LLMClient.LLMError.httpError(429, "No API slot is available right now (cooldown or quota)")
        }
        throw lastError
    }
}

// MARK: - Smart Fusion (notes + on-device + API)

extension LLMRouter {
    private enum FusionOutcome: Sendable {
        case api(Result<LLMClient.GroundingResult, Error>)
        case local(Result<LLMClient.GroundingResult, Error>)
        case grace
    }

    nonisolated static func evidenceSupport(of result: LLMClient.GroundingResult, passages: [String]) -> Double {
        EvidenceScorer.support(
            answer: EvidenceScorer.answerText(selectedOptions: result.selectedOptions, inputText: result.inputText),
            passages: passages
        )
    }

    /// Raises confidence when the user's notes back the answer.
    private nonisolated static func checkedAgainstNotes(_ result: LLMClient.GroundingResult, passages: [String]) -> LLMClient.GroundingResult {
        guard !passages.isEmpty, !result.wasCacheHit else { return result }
        let support = evidenceSupport(of: result, passages: passages)
        let adjusted = FusionPolicy.adjustedConfidence(result.confidence, support: support, hasNotes: true)
        guard adjusted != result.confidence else { return result }
        return annotate(result, notice: "Confirmed by your notes", confidence: adjusted)
    }

    /// Runs the on-device model and the API at once. A local answer the notes confirm is used immediately;
    /// a confident API answer is used immediately; otherwise both are weighed with note evidence.
    private static func runFusion(
        prepared: PreparedPromptInput,
        passages: [String],
        apiSlots: [SlotCandidate],
        localSlot: SlotCandidate,
        config: RouteRequestConfig,
        quotaEngine: QuotaEngine,
        answerCache: AnswerCache,
        onStatusUpdate: LLMClient.StatusHandler?
    ) async throws -> LLMClient.GroundingResult {
        await onStatusUpdate?(passages.isEmpty ? "Smart Fusion: on-device + API..." : "Smart Fusion: notes + on-device + API...")
        let hasNotes = !passages.isEmpty
        // Code, math, negation, multi-select and multi-step questions are left to the strongest cloud model.
        let hardQuestion = QuestionComplexity.requiresStrongModel(prepared.visualRows.map(\.fullText).joined(separator: "\n"))
        return try await withThrowingTaskGroup(of: FusionOutcome.self) { group in
            group.addTask {
                do {
                    return .api(.success(try await runWaterfall(prepared: prepared, slots: apiSlots, config: config, quotaEngine: quotaEngine, answerCache: answerCache, onStatusUpdate: nil)))
                } catch {
                    return .api(.failure(error))
                }
            }
            group.addTask {
                do {
                    return .local(.success(try await runWaterfall(prepared: prepared, slots: [localSlot], config: config, quotaEngine: quotaEngine, answerCache: answerCache, onStatusUpdate: nil)))
                } catch {
                    return .local(.failure(error))
                }
            }

            var apiResult: Result<LLMClient.GroundingResult, Error>?
            var localResult: Result<LLMClient.GroundingResult, Error>?
            var graceStarted = false

            for try await outcome in group {
                switch outcome {
                case .api(let result):
                    apiResult = result
                case .local(let result):
                    localResult = result
                case .grace:
                    if case .success(let api)? = apiResult {
                        group.cancelAll()
                        return annotate(checkedAgainstNotes(api, passages: passages), notice: "On-device model still thinking — used API")
                    }
                    continue
                }

                // Local finished first and the notes back it: answer now, skip waiting for the network.
                if case .success(let local)? = localResult, apiResult == nil {
                    let support = evidenceSupport(of: local, passages: passages)
                    if FusionPolicy.acceptLocalEarly(localConfidence: local.confidence, support: support, hasNotes: hasNotes, hardQuestion: hardQuestion) {
                        group.cancelAll()
                        return annotate(local, notice: "On-device answer confirmed by your notes", confidence: min(1, local.confidence + 0.05))
                    }
                }

                if case .success(let api)? = apiResult {
                    if case .success(let local)? = localResult {
                        group.cancelAll()
                        let decision = FusionPolicy.choose(
                            apiConfidence: api.confidence,
                            apiSupport: evidenceSupport(of: api, passages: passages),
                            localConfidence: local.confidence,
                            localSupport: evidenceSupport(of: local, passages: passages),
                            agree: answersAgree(api, local),
                            hardQuestion: hardQuestion
                        )
                        return annotate(decision.pick == .api ? api : local, notice: decision.note, confidence: decision.confidence)
                    }
                    if localResult != nil || hardQuestion || FusionPolicy.acceptAPIEarly(apiConfidence: api.confidence) {
                        group.cancelAll()
                        return checkedAgainstNotes(api, passages: passages)
                    }
                    if !graceStarted {
                        graceStarted = true
                        group.addTask {
                            try? await Task.sleep(for: .seconds(FusionPolicy.localGraceSeconds))
                            return .grace
                        }
                    }
                }

                // The API failed: the local answer (if any) is the result.
                if case .failure? = apiResult, case .success(let local)? = localResult {
                    group.cancelAll()
                    return annotate(local, notice: "API unavailable — answered on-device", confidence: FusionPolicy.adjustedConfidence(local.confidence, support: evidenceSupport(of: local, passages: passages), hasNotes: hasNotes))
                }
                if case .failure(let apiError)? = apiResult, case .failure? = localResult {
                    throw apiError
                }
            }
            if case .success(let api)? = apiResult { return checkedAgainstNotes(api, passages: passages) }
            if case .success(let local)? = localResult { return local }
            throw LLMClient.LLMError.invalidResponse("Neither the API nor the on-device model answered")
        }
    }
}
