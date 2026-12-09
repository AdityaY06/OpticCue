import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum LLMClient {
    enum ResolvedGroundingMode: Sendable {
        case visionBox
        case localOCR
    }

    typealias StatusHandler = @Sendable (String) async -> Void

    struct RequestConfig: Sendable {
        let provider: AppState.Provider
        let groundingMode: AppState.GroundingMode
        let baseURL: String
        let modelName: String
        let fallbackModelName: String
        let apiKey: String
        let fullRowHighlight: Bool

        init(
            provider: AppState.Provider,
            groundingMode: AppState.GroundingMode,
            baseURL: String,
            modelName: String,
            fallbackModelName: String = "",
            apiKey: String,
            fullRowHighlight: Bool
        ) {
            self.provider = provider
            self.groundingMode = groundingMode
            self.baseURL = baseURL
            self.modelName = modelName
            self.fallbackModelName = fallbackModelName
            self.apiKey = apiKey
            self.fullRowHighlight = fullRowHighlight
        }

        var resolvedGroundingMode: ResolvedGroundingMode {
            switch groundingMode {
            case .auto:
                return provider == .gemini ? .visionBox : .localOCR
            case .visionBox:
                return .visionBox
            case .localOCR:
                return .localOCR
            }
        }
    }

    struct GroundingResult: Sendable {
        let selectedOptions: [String]
        let highlightRects: [CGRect]
        let confidence: Double
        let mode: ResolvedGroundingMode

        var optionsSummary: String? {
            let cleaned = selectedOptions
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !cleaned.isEmpty else { return nil }
            return cleaned.joined(separator: ", ")
        }

        var badgeText: String? {
            guard let options = optionsSummary else { return nil }
            let pct = Int((confidence * 100).rounded())
            return "\(options) · \(pct)%"
        }
    }

    enum LLMError: LocalizedError, Sendable {
        case missingAPIKey
        case missingModelName
        case invalidURL(String)
        case imageEncodingFailed
        case noTextDetected
        case httpError(Int, String)
        case invalidResponse(String)

        var errorDescription: String? {
            switch self {
            case .missingAPIKey:
                return "API key missing — add one in Settings"
            case .missingModelName:
                return "Model name is empty — set a model in Settings"
            case .invalidURL(let urlString):
                return "Invalid Base URL: \(urlString)"
            case .imageEncodingFailed:
                return "Failed to prepare image for LLM request"
            case .noTextDetected:
                return "No readable text found inside the overlay frame"
            case .httpError(let status, let message):
                return "LLM API error (\(status)): \(message)"
            case .invalidResponse(let detail):
                return "Unexpected LLM response: \(detail)"
            }
        }
    }

    private struct VisionBoxPayload: Decodable {
        let selected_options: [String]
        let boxes_2d: [[Int]]
        let confidence: Double
    }

    private struct OCRSelectionPayload: Decodable {
        let selected_options: [String]
        let line_ids: [Int]
        let confidence: Double
    }

    private static let verticalRowPadding: CGFloat = 0.015
    private static let fullRowMinX: CGFloat = 0.02
    private static let fullRowMaxX: CGFloat = 0.98
    static let retryBackoffDelays: [Double] = [0.8, 1.8, 3.2]
    private static let retryableHTTPStatuses: Set<Int> = [503, 429, 500, 502, 504]

    // MARK: - Public Entry Point

    static func solveAndGround(
        image: CGImage,
        config: RequestConfig,
        onStatusUpdate: StatusHandler? = nil
    ) async throws -> GroundingResult {
        let model = config.modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else {
            throw LLMError.missingModelName
        }

        switch config.resolvedGroundingMode {
        case .visionBox:
            return try await runVisionBoxMode(
                image: image,
                model: model,
                config: config,
                onStatusUpdate: onStatusUpdate
            )
        case .localOCR:
            return try await runLocalOCRMode(
                image: image,
                model: model,
                config: config,
                onStatusUpdate: onStatusUpdate
            )
        }
    }

    // MARK: - Mode A: Vision + Native Box

    private static func runVisionBoxMode(
        image: CGImage,
        model: String,
        config: RequestConfig,
        onStatusUpdate: StatusHandler?
    ) async throws -> GroundingResult {
        let jpegData = try await Task.detached(priority: .userInitiated) {
            try resizeAndEncodeJPEG(image: image, maxEdge: 1024, quality: 0.82)
        }.value

        let prompt = """
        You are analyzing a screenshot of a multiple-choice question (often in a dark-mode card UI).
        Carefully read the question stem and any selection instructions (for example, "CHOOSE ONE ANSWER", "Select one", vs "Select all that apply" / "Choose two").
        Determine the correct option(s). For each selected option, return a 2D bounding box [ymin, xmin, ymax, xmax] normalized to integers 0..1000 (top-left origin) covering that correct option's FULL horizontal row/card (including both its option letter/checkbox badge and all of its option text).
        Return strict JSON matching the schema:
        {
          "selected_options": ["B"],
          "boxes_2d": [[ymin, xmin, ymax, xmax]],
          "confidence": 0.95
        }
        Ensure `boxes_2d` contains one bounding box per item in `selected_options`.
        """

        let rawJSONText = try await executeWithFallbackModel(
            primaryModel: model,
            fallbackModel: config.fallbackModelName,
            onStatusUpdate: onStatusUpdate
        ) { selectedModel, allowRetry in
            switch config.provider {
            case .gemini:
                return try await postGemini(
                    baseURL: config.baseURL,
                    model: selectedModel,
                    apiKey: config.apiKey,
                    prompt: prompt,
                    jpegData: jpegData,
                    schema: geminiVisionBoxSchema(),
                    allowRetry: allowRetry,
                    onStatusUpdate: onStatusUpdate
                )
            case .openAICompatible:
                return try await postOpenAICompatible(
                    baseURL: config.baseURL,
                    model: selectedModel,
                    apiKey: config.apiKey,
                    systemPrompt: "You solve multiple-choice questions and return strict JSON with 0..1000 bounding boxes.",
                    userPrompt: prompt,
                    jpegData: jpegData,
                    allowRetry: allowRetry,
                    onStatusUpdate: onStatusUpdate
                )
            }
        }

        let payload = try decodeJSON(VisionBoxPayload.self, from: rawJSONText)
        let rects = payload.boxes_2d.compactMap { box -> CGRect? in
            guard box.count == 4 else { return nil }
            let y0 = clampUnit(Double(min(box[0], box[2])) / 1000.0)
            let x0 = clampUnit(Double(min(box[1], box[3])) / 1000.0)
            let y1 = clampUnit(Double(max(box[0], box[2])) / 1000.0)
            let x1 = clampUnit(Double(max(box[1], box[3])) / 1000.0)
            let width = x1 - x0
            let height = y1 - y0
            guard width > 0.002, height > 0.002 else { return nil }
            return CGRect(x: x0, y: y0, width: width, height: height)
        }

        return GroundingResult(
            selectedOptions: payload.selected_options,
            highlightRects: rects,
            confidence: normalizeConfidence(payload.confidence),
            mode: .visionBox
        )
    }

    // MARK: - Mode B: Apple Vision OCR + Text LLM

    private static func runLocalOCRMode(
        image: CGImage,
        model: String,
        config: RequestConfig,
        onStatusUpdate: StatusHandler?
    ) async throws -> GroundingResult {
        // Always run Apple Vision OCR on the full-resolution CGImage.
        let ocrLines = try await VisionOCRService.recognizeLines(in: image)
        guard !ocrLines.isEmpty else {
            throw LLMError.noTextDetected
        }

        let formattedLines = VisionOCRService.formatPromptLines(ocrLines)
        let systemPrompt = """
        You solve multiple-choice questions extracted via OCR from a screen region (often dark-mode card-based UIs where option letters/badges and option descriptions appear on separate OCR lines).
        Respond ONLY with valid JSON matching:
        {
          "selected_options": ["B"],
          "line_ids": [4, 5],
          "confidence": 0.95
        }
        """

        let userPrompt = """
        Read the question instructions carefully (e.g., single-choice "CHOOSE ONE ANSWER" vs multi-select "SELECT ALL THAT APPLY" / "CHOOSE TWO").
        Determine the correct option(s) from the numbered OCR lines below.
        In `line_ids`, include ALL line IDs belonging to each selected option — include BOTH the option letter/number/badge line AND every line of that option's text. Do NOT include question lines or unselected options.

        OCR lines:
        \(formattedLines)
        """

        let rawJSONText = try await executeWithFallbackModel(
            primaryModel: model,
            fallbackModel: config.fallbackModelName,
            onStatusUpdate: onStatusUpdate
        ) { selectedModel, allowRetry in
            switch config.provider {
            case .gemini:
                return try await postGemini(
                    baseURL: config.baseURL,
                    model: selectedModel,
                    apiKey: config.apiKey,
                    prompt: "\(systemPrompt)\n\n\(userPrompt)",
                    jpegData: nil,
                    schema: geminiOCRSchema(),
                    allowRetry: allowRetry,
                    onStatusUpdate: onStatusUpdate
                )
            case .openAICompatible:
                return try await postOpenAICompatible(
                    baseURL: config.baseURL,
                    model: selectedModel,
                    apiKey: config.apiKey,
                    systemPrompt: systemPrompt,
                    userPrompt: userPrompt,
                    jpegData: nil,
                    allowRetry: allowRetry,
                    onStatusUpdate: onStatusUpdate
                )
            }
        }

        let payload = try decodeJSON(OCRSelectionPayload.self, from: rawJSONText)
        let rects = buildTopLeftHighlightRects(
            from: ocrLines,
            selectedLineIDs: payload.line_ids,
            selectedOptions: payload.selected_options,
            fullRowHighlight: config.fullRowHighlight
        )

        return GroundingResult(
            selectedOptions: payload.selected_options,
            highlightRects: rects,
            confidence: normalizeConfidence(payload.confidence),
            mode: .localOCR
        )
    }

    static func executeWithFallbackModel<T>(
        primaryModel: String,
        fallbackModel: String,
        onStatusUpdate: StatusHandler?,
        operation: (_ model: String, _ allowRetry: Bool) async throws -> T
    ) async throws -> T {
        do {
            return try await operation(primaryModel, true)
        } catch LLMError.httpError(let status, let message) where status == 503 {
            let trimmedFallback = fallbackModel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedFallback.isEmpty, trimmedFallback != primaryModel else {
                throw LLMError.httpError(status, message)
            }
            await onStatusUpdate?("Server busy, trying fallback (\(trimmedFallback))...")
            return try await operation(trimmedFallback, false)
        }
    }

    // MARK: - OCR Grouping & Coordinate Conversion

    static func buildTopLeftHighlightRects(
        from allLines: [OCRLine],
        selectedLineIDs: [Int],
        selectedOptions: [String],
        fullRowHighlight: Bool
    ) -> [CGRect] {
        let wantedIDs = Set(selectedLineIDs)
        let matched = allLines.filter { wantedIDs.contains($0.id) }
        guard !matched.isEmpty else { return [] }

        let groups = groupMatchedLines(
            matched,
            allLines: allLines,
            selectedOptions: selectedOptions
        )

        return groups.compactMap { group -> CGRect? in
            guard let unionVisionRect = unionRect(of: group.map(\.normalizedRect)) else {
                return nil
            }
            // Flip Y from Vision bottom-left origin to SwiftUI top-left origin.
            let flipped = CGRect(
                x: clampUnit(unionVisionRect.minX),
                y: clampUnit(1.0 - unionVisionRect.maxY),
                width: clampUnit(unionVisionRect.width),
                height: clampUnit(unionVisionRect.height)
            )
            if fullRowHighlight {
                let paddedMinY = max(0.0, flipped.minY - verticalRowPadding)
                let paddedMaxY = min(1.0, flipped.maxY + verticalRowPadding)
                let height = max(0.0, paddedMaxY - paddedMinY)
                guard height > 0 else { return nil }
                return CGRect(
                    x: fullRowMinX,
                    y: paddedMinY,
                    width: fullRowMaxX - fullRowMinX,
                    height: height
                )
            }
            guard flipped.width > 0, flipped.height > 0 else { return nil }
            return flipped
        }
    }

    private static func groupMatchedLines(
        _ matched: [OCRLine],
        allLines: [OCRLine],
        selectedOptions: [String]
    ) -> [[OCRLine]] {
        let optionCount = selectedOptions
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .count

        guard optionCount > 1, matched.count > 1 else {
            return [matched]
        }

        let targetGroups = min(optionCount, matched.count)
        let allIDSet = Set(allLines.map(\.id))

        // Step 1: Split on unselected OCR lines between matched lines or explicit option markers on new rows.
        var groups: [[OCRLine]] = [[matched[0]]]
        for index in 1..<matched.count {
            let prev = matched[index - 1]
            let curr = matched[index]

            let hasUnselectedBetween = (prev.id + 1..<curr.id).contains { allIDSet.contains($0) }
            let isNewRow = abs(prev.normalizedRect.midY - curr.normalizedRect.midY)
                > max(0.008, min(prev.normalizedRect.height, curr.normalizedRect.height) * 0.45)
            let startsNewOption = isNewRow && looksLikeOptionMarker(curr.text)

            if hasUnselectedBetween || startsNewOption {
                groups.append([curr])
            } else {
                groups[groups.count - 1].append(curr)
            }
        }

        // Step 2: If adjacent selected cards lacked OCR option badges, split largest group at widest vertical gap.
        while groups.count < targetGroups {
            guard let splitCandidate = widestVerticalGapSplit(in: groups) else { break }
            let group = groups[splitCandidate.groupIndex]
            let left = Array(group[..<splitCandidate.splitIndex])
            let right = Array(group[splitCandidate.splitIndex...])
            groups.replaceSubrange(splitCandidate.groupIndex...splitCandidate.groupIndex, with: [left, right])
        }

        // Step 3: If over-segmented, merge adjacent groups with smallest vertical gap and no unselected lines between.
        while groups.count > targetGroups {
            var bestMergeIndex: Int?
            var smallestScore = CGFloat.greatestFiniteMagnitude

            for i in 0..<(groups.count - 1) {
                guard let prevLast = groups[i].last, let nextFirst = groups[i + 1].first else { continue }
                let hasUnselected = (prevLast.id + 1..<nextFirst.id).contains { allIDSet.contains($0) }
                let gap = max(0, prevLast.normalizedRect.minY - nextFirst.normalizedRect.maxY)
                let penalty: CGFloat = hasUnselected ? 10.0 : 0.0
                let score = gap + penalty
                if score < smallestScore {
                    smallestScore = score
                    bestMergeIndex = i
                }
            }

            guard let mergeIndex = bestMergeIndex else { break }
            let merged = groups[mergeIndex] + groups[mergeIndex + 1]
            groups.replaceSubrange(mergeIndex...(mergeIndex + 1), with: [merged])
        }

        return groups
    }

    private static func widestVerticalGapSplit(
        in groups: [[OCRLine]]
    ) -> (groupIndex: Int, splitIndex: Int)? {
        var bestGroupIndex: Int?
        var bestSplitIndex: Int?
        var widestGap: CGFloat = -CGFloat.greatestFiniteMagnitude

        for (groupIndex, group) in groups.enumerated() where group.count >= 2 {
            for splitIndex in 1..<group.count {
                let prev = group[splitIndex - 1].normalizedRect
                let curr = group[splitIndex].normalizedRect
                // In Vision bottom-left coords, vertical distance from prev bottom to curr top:
                let gap = prev.minY - curr.maxY
                if gap > widestGap {
                    widestGap = gap
                    bestGroupIndex = groupIndex
                    bestSplitIndex = splitIndex
                }
            }
        }

        guard let bestGroupIndex, let bestSplitIndex else { return nil }
        return (bestGroupIndex, bestSplitIndex)
    }

    private static func looksLikeOptionMarker(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let pattern = #"^(\(?[A-Ha-h1-9]\)|[A-Ha-h1-9][.):]|\[[A-Ha-h1-9]\]|[A-H])$"#
        if trimmed.range(of: pattern, options: .regularExpression) != nil {
            return true
        }
        let prefixPattern = #"^(\(?[A-Ha-h1-9]\)|[A-Ha-h1-9][.):])\s+"#
        return trimmed.range(of: prefixPattern, options: .regularExpression) != nil
    }

    private static func unionRect(of rects: [CGRect]) -> CGRect? {
        guard let first = rects.first else { return nil }
        return rects.dropFirst().reduce(first) { $0.union($1) }
    }

    // MARK: - Networking: Gemini

    private static func postGemini(
        baseURL: String,
        model: String,
        apiKey: String,
        prompt: String,
        jpegData: Data?,
        schema: [String: Any],
        allowRetry: Bool,
        onStatusUpdate: StatusHandler?
    ) async throws -> String {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw LLMError.missingAPIKey
        }

        let endpointURL = try buildGeminiEndpointURL(baseURL: baseURL, model: model)
        var parts: [[String: Any]] = [["text": prompt]]
        if let jpegData {
            parts.append([
                "inline_data": [
                    "mime_type": "image/jpeg",
                    "data": jpegData.base64EncodedString()
                ]
            ])
        }

        let body: [String: Any] = [
            "contents": [
                [
                    "role": "user",
                    "parts": parts
                ]
            ],
            "generationConfig": [
                "temperature": 0.1,
                "responseMimeType": "application/json",
                "responseSchema": schema
            ]
        ]

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(trimmedKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data = try await performRequestWithRetry(
            request,
            allowRetry: allowRetry,
            onStatusUpdate: onStatusUpdate
        )
        return try extractGeminiText(from: data)
    }

    private static func geminiVisionBoxSchema() -> [String: Any] {
        [
            "type": "OBJECT",
            "properties": [
                "selected_options": [
                    "type": "ARRAY",
                    "items": ["type": "STRING"]
                ],
                "boxes_2d": [
                    "type": "ARRAY",
                    "items": [
                        "type": "ARRAY",
                        "items": ["type": "INTEGER"]
                    ]
                ],
                "confidence": [
                    "type": "NUMBER"
                ]
            ],
            "required": ["selected_options", "boxes_2d", "confidence"]
        ]
    }

    private static func geminiOCRSchema() -> [String: Any] {
        [
            "type": "OBJECT",
            "properties": [
                "selected_options": [
                    "type": "ARRAY",
                    "items": ["type": "STRING"]
                ],
                "line_ids": [
                    "type": "ARRAY",
                    "items": ["type": "INTEGER"]
                ],
                "confidence": [
                    "type": "NUMBER"
                ]
            ],
            "required": ["selected_options", "line_ids", "confidence"]
        ]
    }

    private static func buildGeminiEndpointURL(baseURL: String, model: String) throws -> URL {
        var trimmedBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmedBase.hasSuffix("/") {
            trimmedBase.removeLast()
        }
        if trimmedBase.isEmpty || trimmedBase.contains("api.openai.com") {
            trimmedBase = AppState.Provider.gemini.defaultBaseURL
        }
        if trimmedBase.contains(":generateContent") {
            guard let url = URL(string: trimmedBase) else {
                throw LLMError.invalidURL(trimmedBase)
            }
            return url
        }

        let cleanModel = model.hasPrefix("models/") ? String(model.dropFirst("models/".count)) : model
        let encodedModel = cleanModel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanModel

        guard var components = URLComponents(string: trimmedBase) else {
            throw LLMError.invalidURL(trimmedBase)
        }
        if components.path.isEmpty || components.path == "/" {
            components.path = "/v1beta"
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = "\(basePath)/models/\(encodedModel):generateContent"
        guard let finalURL = components.url else {
            throw LLMError.invalidURL(trimmedBase)
        }
        return finalURL
    }

    private static func extractGeminiText(from data: Data) throws -> String {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = root["candidates"] as? [[String: Any]],
              let firstCandidate = candidates.first,
              let content = firstCandidate["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]]
        else {
            throw LLMError.invalidResponse("Missing Gemini candidate content")
        }

        let textChunks = parts.compactMap { part -> String? in
            if let isThought = part["thought"] as? Bool, isThought {
                return nil
            }
            return part["text"] as? String
        }
        let joined = textChunks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else {
            throw LLMError.invalidResponse("Empty text returned by Gemini")
        }
        return joined
    }

    // MARK: - Networking: OpenAI-Compatible

    private static func postOpenAICompatible(
        baseURL: String,
        model: String,
        apiKey: String,
        systemPrompt: String,
        userPrompt: String,
        jpegData: Data?,
        allowRetry: Bool,
        onStatusUpdate: StatusHandler?
    ) async throws -> String {
        let endpointURL = try buildOpenAIEndpointURL(baseURL: baseURL)
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedKey.isEmpty && !isLocalHostURL(endpointURL) {
            throw LLMError.missingAPIKey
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
            let data = try await sendOpenAIChatRequest(
                url: endpointURL,
                model: model,
                apiKey: trimmedKey,
                messages: messages,
                includeResponseFormat: true,
                allowRetry: allowRetry,
                onStatusUpdate: onStatusUpdate
            )
            return try extractOpenAIText(from: data)
        } catch LLMError.httpError(let status, let message)
            where status == 400 && message.localizedCaseInsensitiveContains("response_format")
        {
            let data = try await sendOpenAIChatRequest(
                url: endpointURL,
                model: model,
                apiKey: trimmedKey,
                messages: messages,
                includeResponseFormat: false,
                allowRetry: allowRetry,
                onStatusUpdate: onStatusUpdate
            )
            return try extractOpenAIText(from: data)
        }
    }

    private static func sendOpenAIChatRequest(
        url: URL,
        model: String,
        apiKey: String,
        messages: [[String: Any]],
        includeResponseFormat: Bool,
        allowRetry: Bool,
        onStatusUpdate: StatusHandler?
    ) async throws -> Data {
        var body: [String: Any] = [
            "model": model,
            "temperature": 0.1,
            "messages": messages
        ]
        if includeResponseFormat {
            body["response_format"] = ["type": "json_object"]
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        return try await performRequestWithRetry(
            request,
            allowRetry: allowRetry,
            onStatusUpdate: onStatusUpdate
        )
    }

    private static func buildOpenAIEndpointURL(baseURL: String) throws -> URL {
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
            throw LLMError.invalidURL(trimmed)
        }
        return url
    }

    private static func isLocalHostURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    private static func extractOpenAIText(from data: Data) throws -> String {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let firstChoice = choices.first,
              let message = firstChoice["message"] as? [String: Any]
        else {
            throw LLMError.invalidResponse("Missing OpenAI-compatible choice message")
        }

        if let text = message["content"] as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        } else if let contentArray = message["content"] as? [[String: Any]] {
            let joined = contentArray
                .compactMap { $0["text"] as? String }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                return joined
            }
        }

        throw LLMError.invalidResponse("Empty content returned by model")
    }

    // MARK: - HTTP & JSON Helpers

    private static func performRequestWithRetry(
        _ request: URLRequest,
        allowRetry: Bool,
        onStatusUpdate: StatusHandler?
    ) async throws -> Data {
        try await executeWithRetry(
            delays: allowRetry ? retryBackoffDelays : [],
            onStatusUpdate: onStatusUpdate
        ) {
            try await performRequest(request)
        }
    }

    static func executeWithRetry<T>(
        delays: [Double] = retryBackoffDelays,
        onStatusUpdate: StatusHandler?,
        operation: () async throws -> T
    ) async throws -> T {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch {
                guard attempt < delays.count, isRetryableError(error) else {
                    throw error
                }
                let retryNumber = attempt + 1
                let delay = delays[attempt]
                attempt += 1
                await onStatusUpdate?("Server busy, retrying (\(retryNumber)/\(delays.count))...")
                try await Task.sleep(for: .seconds(delay))
            }
        }
    }

    private static func isRetryableError(_ error: Error) -> Bool {
        if case LLMError.httpError(let status, _) = error {
            return retryableHTTPStatuses.contains(status)
        }
        if let urlError = error as? URLError, urlError.code == .timedOut {
            return true
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut
    }

    private static func performRequest(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw LLMError.invalidResponse("Non-HTTP response")
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            let message = extractAPIErrorMessage(from: data)
                ?? HTTPURLResponse.localizedString(forStatusCode: httpResponse.statusCode)
            throw LLMError.httpError(httpResponse.statusCode, message)
        }
        return data
    }

    private static func extractAPIErrorMessage(from data: Data) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let errorDict = json["error"] as? [String: Any],
               let message = errorDict["message"] as? String,
               !message.isEmpty {
                return message
            }
            if let message = json["message"] as? String, !message.isEmpty {
                return message
            }
        }
        let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? String(raw!.prefix(240)) : nil
    }

    private static func decodeJSON<T: Decodable>(_ type: T.Type, from rawText: String) throws -> T {
        let cleaned = extractJSONObjectString(from: rawText)
        guard let data = cleaned.data(using: .utf8) else {
            throw LLMError.invalidResponse("Invalid UTF-8 JSON payload")
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw LLMError.invalidResponse("JSON parse failed: \(error.localizedDescription)")
        }
    }

    private static func extractJSONObjectString(from text: String) -> String {
        var stripped = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if stripped.hasPrefix("```") {
            let lines = stripped.components(separatedBy: .newlines)
            if lines.count >= 2 {
                stripped = lines.dropFirst().joined(separator: "\n")
                if let closingRange = stripped.range(of: "```", options: .backwards) {
                    stripped = String(stripped[..<closingRange.lowerBound])
                }
                stripped = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if let start = stripped.firstIndex(of: "{"),
           let end = stripped.lastIndex(of: "}"),
           start <= end {
            return String(stripped[start...end])
        }
        return stripped
    }

    // MARK: - Image Resizing & Encoding

    static func resizeAndEncodeJPEG(
        image: CGImage,
        maxEdge: CGFloat,
        quality: CGFloat
    ) throws -> Data {
        let resized = try resizeIfNeeded(image: image, maxEdge: maxEdge)
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw LLMError.imageEncodingFailed
        }
        let clampedQuality = min(max(quality, 0.0), 1.0)
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: clampedQuality
        ]
        CGImageDestinationAddImage(destination, resized, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw LLMError.imageEncodingFailed
        }
        return data as Data
    }

    private static func resizeIfNeeded(image: CGImage, maxEdge: CGFloat) throws -> CGImage {
        let width = CGFloat(image.width)
        let height = CGFloat(image.height)
        guard width > 0, height > 0 else {
            throw LLMError.imageEncodingFailed
        }
        let currentMaxEdge = max(width, height)
        guard currentMaxEdge > maxEdge else {
            return image
        }

        let scale = maxEdge / currentMaxEdge
        let targetWidth = max(1, Int((width * scale).rounded()))
        let targetHeight = max(1, Int((height * scale).rounded()))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        guard let context = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw LLMError.imageEncodingFailed
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        guard let scaled = context.makeImage() else {
            throw LLMError.imageEncodingFailed
        }
        return scaled
    }

    private static func normalizeConfidence(_ value: Double) -> Double {
        let normalized = (value > 1.0 && value <= 100.0) ? (value / 100.0) : value
        return clampUnit(normalized)
    }

    private static func clampUnit(_ value: Double) -> Double {
        min(max(value, 0.0), 1.0)
    }
}
