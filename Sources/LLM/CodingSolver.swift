import Foundation

struct CodeFile: Sendable, Equatable, Codable {
    var filename: String
    var code: String
}

/// Everything the model needs to write code that fits the IDE's contract.
struct CodingContext: Sendable {
    var task: ScreenTask
    var language: String?
    var description: String
    /// Existing editor contents per file (DSA: one entry named after the language).
    var starterFiles: [CodeFile]
    var testcases: String?
    var referenceBlock: String?
    var referenceLabels: [String] = []
}

struct CodeSolution: Sendable, Equatable {
    var task: ScreenTask
    var language: String?
    var files: [CodeFile]
    var reasoning: String
    var citations: [String]
    var providerName: String = ""
    var modelName: String = ""
    var latencyMs: Int = 0
}

enum CodingSolver {
    nonisolated static let maxTokens = 8192

    nonisolated static let systemPrompt = """
    You are an expert software engineer completing a coding exercise shown in an online IDE.
    Return ONLY a JSON object, no markdown fences.
    For a single-editor algorithm task: {"task_type":"dsa_code_ide","language":"python3","code":"...","reasoning":"...","citations":[]}
    For a web task: {"task_type":"web_dev_ide","files":[{"filename":"index.html","code":"..."}],"reasoning":"...","citations":[]}
    Rules:
    - Output the COMPLETE contents of every file you return; it replaces the editor contents exactly.
    - Keep every function/class/method signature, parameter name, return type and wrapper class from <starter_code> exactly.
    - When driver code calls the function, do not read stdin and do not print output; just return the result.
    - For web tasks never rename or remove required ids, classes, element types, file names or literal strings from the requirements; return a file only if it needs changes, and include every file that does.
    - Handle edge cases from the constraints (empty input, negatives, large sizes) with an efficient algorithm.
    - Keep "reasoning" to 1–3 short sentences.
    """

    // MARK: Prompts

    nonisolated static func buildPrompt(_ context: CodingContext) -> String {
        var sections: [String] = []
        sections.append("<task_type>\(context.task.rawValue)</task_type>")
        if let language = context.language { sections.append("<language>\(language)</language>") }
        sections.append("<problem>\n\(String(context.description.prefix(9000)))\n</problem>")
        if !context.starterFiles.isEmpty {
            let starter = context.starterFiles.map { file in
                "--- \(file.filename) ---\n\(String(file.code.prefix(6000)))"
            }.joined(separator: "\n")
            sections.append("<starter_code>\n\(starter)\n</starter_code>")
        }
        if let testcases = context.testcases, !testcases.isEmpty {
            sections.append("<visible_testcases>\n\(testcases)\n</visible_testcases>")
        }
        if let reference = context.referenceBlock { sections.append(reference) }
        if context.task == .webDevIDE {
            let names = context.starterFiles.map(\.filename).joined(separator: ", ")
            sections.append("Write the files needed to meet every requirement. Available files: \(names.isEmpty ? "index.html, styles.css, script.js" : names).")
        } else {
            sections.append("Write the full solution for the editor in \(context.language ?? "the selected language").")
        }
        return sections.joined(separator: "\n\n")
    }

    nonisolated static func buildRepairPrompt(_ context: CodingContext, current: [CodeFile], failureReport: String, attempt: Int, passedChecks: [String] = []) -> String {
        var prompt = buildPrompt(CodingContext(
            task: context.task,
            language: context.language,
            description: context.description,
            starterFiles: [],
            testcases: context.testcases,
            referenceBlock: context.referenceBlock
        ))
        let currentCode = current.map { "--- \($0.filename) ---\n\(String($0.code.prefix(8000)))" }.joined(separator: "\n")
        prompt += """


        <current_code>
        \(currentCode)
        </current_code>

        <failing_checks attempt="\(attempt)">
        \(String(failureReport.prefix(6000)))
        </failing_checks>
        \(passedChecks.isEmpty ? "" : "\n<already_passing_checks>\n" + passedChecks.prefix(40).joined(separator: "\n") + "\n</already_passing_checks>\n")
        The code above was submitted and EVERY check listed under failing_checks failed (the list was read from the
        whole Results pane). Make a targeted, surgical fix for the root cause of each one. Do NOT break any check under
        already_passing_checks and do not restyle or rename things the checks do not mention. Return the complete
        corrected file(s) in the same JSON format; you may omit files you did not change.
        """
        return prompt
    }

    // MARK: Parsing

    enum ParseError: LocalizedError {
        case noJSON
        case noCode

        var errorDescription: String? {
            switch self {
            case .noJSON: return "The model did not return JSON code"
            case .noCode: return "The model returned no code"
            }
        }
    }

    nonisolated static func parse(_ text: String, context: CodingContext) throws -> CodeSolution {
        guard let object = extractJSONObject(text) else { throw ParseError.noJSON }
        let reasoning = (object["reasoning"] as? String) ?? ""
        let citations = (object["citations"] as? [String]) ?? []
        let language = (object["language"] as? String) ?? context.language
        var files: [CodeFile] = []

        if let rawFiles = object["files"] as? [[String: Any]] {
            for raw in rawFiles {
                guard let name = raw["filename"] as? String, let code = raw["code"] as? String else { continue }
                let cleaned = stripFences(code)
                guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                files.append(CodeFile(filename: name.trimmingCharacters(in: .whitespaces), code: cleaned))
            }
        }
        if files.isEmpty, let code = object["code"] as? String {
            let cleaned = stripFences(code)
            if !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let name = context.task == .webDevIDE ? (context.starterFiles.first?.filename ?? "index.html") : (language ?? "solution")
                files.append(CodeFile(filename: name, code: cleaned))
            }
        }
        guard !files.isEmpty else { throw ParseError.noCode }
        return CodeSolution(task: context.task, language: language, files: files, reasoning: reasoning, citations: citations)
    }

    nonisolated static func extractJSONObject(_ text: String) -> [String: Any]? {
        let stripped = stripFences(text)
        guard let start = stripped.firstIndex(of: "{"), let end = stripped.lastIndex(of: "}"), start < end else { return nil }
        let candidate = String(stripped[start...end])
        guard let data = candidate.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Removes a surrounding ```lang ... ``` fence if the model wrapped the payload in one.
    /// Every editor tab's current contents: what OpticCue wrote, plus starter tabs it never touched.
    nonisolated static func currentFiles(starter: [CodeFile], written: [CodeFile]) -> [CodeFile] {
        var result = written
        for file in starter where !written.contains(where: { $0.filename.lowercased() == file.filename.lowercased() }) {
            result.append(file)
        }
        return result
    }

    nonisolated static func stripFences(_ text: String) -> String {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return text }
        if let firstNewline = trimmed.firstIndex(of: "\n") {
            trimmed = String(trimmed[trimmed.index(after: firstNewline)...])
        } else {
            return text
        }
        if trimmed.hasSuffix("```") {
            trimmed = String(trimmed.dropLast(3))
        }
        return trimmed.trimmingCharacters(in: .newlines)
    }

    /// Matches a returned file to an IDE tab (exact name first, then same extension).
    nonisolated static func tabIndex(for file: CodeFile, tabs: [String]) -> Int? {
        let name = file.filename.lowercased()
        if let exact = tabs.firstIndex(where: { $0.lowercased() == name }) { return exact }
        let ext = name.split(separator: ".").last.map(String.init)
        return tabs.firstIndex { tab in
            let tabExt = tab.lowercased().split(separator: ".").last.map(String.init)
            return ext != nil && tabExt == ext
        }
    }

    // MARK: Calls

    static func solve(
        _ context: CodingContext,
        screenshotJPEG: Data?,
        slots: [LLMRouter.SlotCandidate],
        quotaEngine: QuotaEngine,
        onStatusUpdate: LLMClient.StatusHandler?
    ) async throws -> CodeSolution {
        try await run(prompt: buildPrompt(context), context: context, screenshotJPEG: screenshotJPEG, slots: slots, quotaEngine: quotaEngine, onStatusUpdate: onStatusUpdate)
    }

    static func repair(
        _ context: CodingContext,
        current: [CodeFile],
        failureReport: String,
        attempt: Int,
        passedChecks: [String] = [],
        slots: [LLMRouter.SlotCandidate],
        quotaEngine: QuotaEngine,
        onStatusUpdate: LLMClient.StatusHandler?
    ) async throws -> CodeSolution {
        let prompt = buildRepairPrompt(context, current: current, failureReport: failureReport, attempt: attempt, passedChecks: passedChecks)
        var solution = try await run(prompt: prompt, context: context, screenshotJPEG: nil, slots: slots, quotaEngine: quotaEngine, onStatusUpdate: onStatusUpdate)
        // A repair may return only the files it changed: keep the others as they were.
        if context.task == .webDevIDE {
            var merged = current
            for file in solution.files {
                if let index = merged.firstIndex(where: { $0.filename.lowercased() == file.filename.lowercased() }) {
                    merged[index] = file
                } else {
                    merged.append(file)
                }
            }
            solution.files = merged
        }
        return solution
    }

    private static func run(
        prompt: String,
        context: CodingContext,
        screenshotJPEG: Data?,
        slots: [LLMRouter.SlotCandidate],
        quotaEngine: QuotaEngine,
        onStatusUpdate: LLMClient.StatusHandler?
    ) async throws -> CodeSolution {
        let completion = try await LLMRouter.completeStructured(
            slots: TaskModelRouter.route(slots, tier: .coding),
            systemPrompt: systemPrompt,
            userPrompt: prompt,
            jpegData: screenshotJPEG,
            maxTokens: maxTokens,
            geminiSchema: .code,
            quotaEngine: quotaEngine,
            onStatusUpdate: onStatusUpdate
        )
        var solution = try parse(completion.text, context: context)
        solution.providerName = completion.providerName
        solution.modelName = completion.modelName
        solution.latencyMs = completion.latencyMs
        solution.citations = LLMRouter.resolveCitations(
            modelCitations: solution.citations,
            reasoning: solution.reasoning,
            labels: context.referenceLabels
        )
        return solution
    }
}
