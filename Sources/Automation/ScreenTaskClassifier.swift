import CoreGraphics
import Foundation

/// One OCR line in top-left normalized `[0, 1]` QuestionFrame coordinates.
struct ScreenLine: Sendable, Equatable {
    let text: String
    let rect: CGRect

    init(text: String, rect: CGRect) {
        self.text = text
        self.rect = rect
    }

    init(_ line: OCRLine) {
        self.text = line.text
        self.rect = AccessibilityHelper.topLeftNormalizedRect(fromVisionNormalizedRect: line.normalizedRect)
    }

    /// Lowercased, glyph-free, single-spaced text for keyword matching.
    var key: String { ScreenTaskClassifier.normalize(text) }
}

/// The four workflows Smart AutoPilot can run on a screen.
enum ScreenTask: String, Sendable, Equatable, CaseIterable {
    case webDevIDE = "web_dev_ide"
    case dsaCodeIDE = "dsa_code_ide"
    case mcq = "mcq"
    case singleInput = "single_input"

    var displayName: String {
        switch self {
        case .webDevIDE: return "Web Dev IDE"
        case .dsaCodeIDE: return "Coding IDE"
        case .mcq: return "MCQ"
        case .singleInput: return "Text Answer"
        }
    }

    var isCoding: Bool { self == .webDevIDE || self == .dsaCodeIDE }
}

struct ScreenClassification: Sendable, Equatable {
    var task: ScreenTask
    /// Language shown in the editor's selector, e.g. "Python 3".
    var language: String?
    /// Code file tabs (`index.html`, `styles.css`, ...) left to right.
    var fileTabs: [ScreenLine]
    /// The `</> Code` / language-selector toolbar row of a single-editor IDE.
    var toolbarRect: CGRect?
    /// Top edge of the `Testcase` / `Test Result` / `CONSOLE` pane under the editor, if visible.
    var lowerPaneTop: CGFloat?
    /// x where the description pane ends and the editor starts.
    var splitX: CGFloat
    var signals: [String]
}

enum ScreenTaskClassifier {
    nonisolated static let webFileExtensions: Set<String> = ["html", "htm", "css", "scss", "js", "jsx", "mjs", "ts", "tsx", "json", "vue", "svelte"]
    nonisolated static let languageNames: [String: String] = [
        "python 3": "Python 3", "python3": "Python 3", "python": "Python", "py": "Python",
        "c++": "C++", "cpp": "C++", "c++17": "C++", "c++20": "C++", "gnu c++": "C++",
        "java": "Java", "java 17": "Java", "java 21": "Java",
        "javascript": "JavaScript", "js": "JavaScript", "node.js": "JavaScript", "nodejs": "JavaScript",
        "typescript": "TypeScript", "ts": "TypeScript",
        "c": "C", "c#": "C#", "go": "Go", "golang": "Go", "kotlin": "Kotlin", "rust": "Rust", "swift": "Swift"
    ]
    /// Pane tabs that are never code files.
    nonisolated static let nonCodeTabs: Set<String> = [
        "description", "results", "result", "submits", "submissions", "solutions", "live preview",
        "preview", "full screen", "console", "testcase", "test result", "editorial", "notes",
        "files", "run", "submit", "reset", "output", "terminal"
    ]

    nonisolated static func normalize(_ text: String) -> String {
        let stripped = text.lowercased().unicodeScalars.map { scalar -> String in
            switch scalar {
            case "▷", "►", "▶", "⏵", "✓", "✔", "→", "›", "‹", "»", "«", "★", "☆", "●", "○", "◉":
                return " "
            default:
                return String(scalar)
            }
        }.joined()
        return stripped.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " :|"))
    }

    nonisolated static func isWebFileName(_ text: String) -> Bool {
        let key = normalize(text).replacingOccurrences(of: " ", with: "")
        guard let dot = key.lastIndex(of: "."), dot != key.startIndex else { return false }
        let ext = String(key[key.index(after: dot)...])
        let base = key[..<dot]
        guard webFileExtensions.contains(ext), base.count <= 40 else { return false }
        return base.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." || $0 == "/" }
    }

    nonisolated static func languageName(for text: String) -> String? {
        let key = normalize(text)
        if let name = languageNames[key] { return name }
        // Selectors often render as "Python 3 ⌄" or "Language: Java".
        let trimmed = key.replacingOccurrences(of: "language", with: "")
            .replacingOccurrences(of: "⌄", with: "")
            .replacingOccurrences(of: "v", with: "", options: .anchored)
            .trimmingCharacters(in: .whitespaces)
        if trimmed.count <= 12, let name = languageNames[trimmed] { return name }
        return nil
    }

    nonisolated static func isCodeHeader(_ text: String) -> Bool {
        let key = normalize(text).replacingOccurrences(of: " ", with: "")
        return key == "</>code" || key == "code" || key == "<>code" || key == "/>code"
    }

    nonisolated static func isOptionLabelLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.range(of: #"^(\(?[A-Fa-f][\).:]|[A-F]\s{1,3}[A-Za-z0-9])\s*\S"#, options: .regularExpression) != nil
            || trimmed.range(of: #"^(option|choice)\s+[A-Fa-f1-6]\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: Classification

    nonisolated static func classify(_ lines: [ScreenLine]) -> ScreenClassification {
        var signals: [String] = []

        var seenTabs = Set<String>()
        let fileTabs = lines
            .filter { isWebFileName($0.text) && $0.rect.minY < 0.6 && !nonCodeTabs.contains(normalize($0.text)) }
            .sorted { $0.rect.minY == $1.rect.minY ? $0.rect.minX < $1.rect.minX : $0.rect.minY < $1.rect.minY }
            .filter { seenTabs.insert(normalize($0.text)).inserted }
            .sorted { $0.rect.minX < $1.rect.minX }
        let languageLine = lines.first { languageName(for: $0.text) != nil && $0.text.count <= 24 }
        let codeHeader = lines.first { isCodeHeader($0.text) }
        let runButton = lines.first { $0.key == "run" || $0.key == "run code" }
        let submitButton = lines.first { $0.key == "submit" || $0.key == "submit code" }
        let testcasePane = lines.first {
            let key = $0.key
            return key == "testcase" || key == "testcases" || key == "test result" || key == "test results"
                || key.hasPrefix(">_ test result") || key == "_ test result" || key == "test cases"
        }
        let livePreview = lines.contains { $0.key == "live preview" || $0.key == "preview" }
        let consolePane = lines.first { $0.key == "console" }

        if !fileTabs.isEmpty { signals.append("tabs:\(fileTabs.map(\.text).joined(separator: ","))") }
        if let languageLine { signals.append("lang:\(languageLine.text)") }
        if codeHeader != nil { signals.append("code-header") }
        if runButton != nil { signals.append("run") }
        if submitButton != nil { signals.append("submit") }
        if testcasePane != nil { signals.append("testcase") }
        if livePreview { signals.append("live-preview") }
        if consolePane != nil { signals.append("console") }

        let editorAnchors = ([codeHeader, languageLine].compactMap { $0 } + fileTabs).map(\.rect.minX)
        let splitX = editorAnchors.min().map { max(0.15, min(0.7, $0 - 0.01)) } ?? 0.45
        let toolbarRect = [codeHeader, languageLine].compactMap { $0?.rect }.reduce(CGRect.null) { $0.union($1) }
        let lowerPaneTop = [testcasePane, consolePane].compactMap { $0 }
            .filter { $0.rect.minX >= splitX - 0.02 && $0.rect.minY > (toolbarRect.isNull ? 0.2 : toolbarRect.maxY) + 0.05 }
            .map(\.rect.minY)
            .min()

        var classification = ScreenClassification(
            task: .singleInput,
            language: languageLine.flatMap { languageName(for: $0.text) },
            fileTabs: fileTabs,
            toolbarRect: toolbarRect.isNull ? nil : toolbarRect,
            lowerPaneTop: lowerPaneTop,
            splitX: splitX,
            signals: signals
        )

        // 1. Web Dev IDE: a web file tab, or a live preview / console next to an editor.
        let hasEditor = codeHeader != nil || languageLine != nil || runButton != nil || !fileTabs.isEmpty
        if !fileTabs.isEmpty || ((livePreview || consolePane != nil) && hasEditor && languageLine == nil) {
            classification.task = .webDevIDE
            return classification
        }

        // 2. DSA IDE: language selector or `</> Code` plus Run/Submit or a Testcase pane.
        let dsaScore = [languageLine != nil, codeHeader != nil, runButton != nil, submitButton != nil, testcasePane != nil]
            .filter { $0 }.count
        if (languageLine != nil || codeHeader != nil) && dsaScore >= 2 {
            classification.task = .dsaCodeIDE
            return classification
        }

        // 3. MCQ: two or more labelled option rows.
        if lines.filter({ isOptionLabelLine($0.text) }).count >= 2 {
            classification.task = .mcq
            return classification
        }

        classification.task = .singleInput
        return classification
    }

    // MARK: Session progress & completion

    /// Parses `< 3/19 >`, `Q 3/19`, `3 / 19` from a top bar or NavFrame, ignoring scores such as `100/100`
    /// and section labels (`WEB DEV`, `CODING`, `QUIZ`).
    nonisolated static func parseSlashProgress(_ text: String) -> (current: Int, total: Int)? {
        let pattern = #"(?:^|[\s<‹(\[]|q)(\d{1,3})\s*/\s*(\d{1,3})(?=$|[\s>›)\]])"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        var best: (current: Int, total: Int, score: Int)?
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.lowercased()
            let range = NSRange(line.startIndex..., in: line)
            for match in regex.matches(in: line, range: range) {
                guard let currentRange = Range(match.range(at: 1), in: line),
                      let totalRange = Range(match.range(at: 2), in: line),
                      let current = Int(line[currentRange]), let total = Int(line[totalRange]) else { continue }
                guard total >= 2, total <= 400, current >= 1, current <= total else { continue }
                let isScore = total == 100 || line.contains("score") || line.contains("best")
                    || line.contains("pass") || line.contains("point") || line.contains("%") || line.contains("test")
                if isScore { continue }
                var score = 1
                if line.contains("<") || line.contains(">") || line.contains("‹") || line.contains("›") { score += 2 }
                if line.trimmingCharacters(in: .whitespaces).count <= 12 { score += 1 }
                if best == nil || score > best!.score { best = (current, total, score) }
            }
        }
        return best.map { ($0.current, $0.total) }
    }

    /// True when the current question already shows a passing or saved state.
    nonisolated static func isAlreadyCompleted(_ lines: [ScreenLine], task: ScreenTask) -> Bool {
        let text = lines.map(\.text).joined(separator: "\n").lowercased()
        if text.range(of: #"best\s*:?\s*100\s*/\s*100"#, options: .regularExpression) != nil { return true }
        switch task {
        case .webDevIDE, .dsaCodeIDE:
            if text.range(of: #"score\s*:?\s*100\s*/\s*100"#, options: .regularExpression) != nil { return true }
            return lines.contains { ["accepted", "all tests passed", "all test cases passed", "solved"].contains($0.key) }
        case .mcq, .singleInput:
            // Only an explicit saved-answer message counts. Single words like "Answered" / "Saved" are usually a
            // palette legend ("Answered · Not answered · Marked"), present on every question.
            if text.contains("not answered") || text.contains("unanswered") || text.contains("not visited") {
                return false
            }
            let explicit = [
                #"\byour answer (has been |was )?(saved|submitted|recorded)\b"#,
                #"\b(answer|response) (has been |was )?(saved|submitted|recorded)\b"#,
                #"\byou (have )?(already )?answered\b"#,
                #"\balready (answered|submitted|attempted)\b"#,
            ]
            return explicit.contains { text.range(of: $0, options: .regularExpression) != nil }
        }
    }
}
