import CoreGraphics
import Foundation

// MARK: - Settle guard

/// Never read or click a page that is still loading: waits for two matching frames 200 ms apart with real
/// content (no spinner / skeleton / "Loading…", at least 15 readable characters), up to 4 s.
enum ScreenSettleGuard {
    nonisolated static let frameGap: Duration = .milliseconds(200)
    nonisolated static let timeout: Duration = .seconds(4)
    nonisolated static let minimumReadableCharacters = 15
    /// dHash bits two frames may differ by and still count as the same (caret blink, cursor).
    nonisolated static let stableHashDistance = 2

    nonisolated static let loadingPattern =
        #"(?i)^\s*(loading|please wait|fetching|evaluating|running tests?|submitting|compiling|processing|judging|pending)\b.{0,20}$"#

    /// Readable characters (letters and digits) on screen.
    nonisolated static func readableCharacterCount(_ lines: [ScreenLine]) -> Int {
        lines.reduce(0) { total, line in
            total + line.text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
        }
    }

    /// True while the screen is a spinner / skeleton / short "Loading…" state.
    nonisolated static func looksUnsettled(_ lines: [ScreenLine]) -> Bool {
        if readableCharacterCount(lines) < minimumReadableCharacters { return true }
        let loading = lines.filter { $0.text.range(of: loadingPattern, options: .regularExpression) != nil }
        // A lone loading label on an otherwise sparse page; a full page that mentions "Loading" is fine.
        return !loading.isEmpty && lines.count <= 6
    }

    nonisolated static func framesMatch(_ a: UInt64, _ b: UInt64) -> Bool {
        (a ^ b).nonzeroBitCount <= stableHashDistance
    }
}

// MARK: - Circuit breaker

/// Stops a run that is going nowhere: three identical screens in a row (clicks that do nothing) or three
/// failed actions in a row. Prevents click loops and runaway API spend.
struct RunCircuitBreaker: Sendable, Equatable {
    nonisolated static let limit = 3

    private(set) var identicalScreens = 0
    private(set) var consecutiveFailures = 0
    private var lastSignature: String?

    nonisolated init() {}

    enum Trip: Equatable, Sendable {
        case repeatedScreen(Int)
        case repeatedFailures(Int)

        var reason: String {
            switch self {
            case .repeatedScreen(let count): return "The screen stayed the same for \(count) steps in a row — stopped to avoid a click loop"
            case .repeatedFailures(let count): return "\(count) actions failed in a row — stopped to avoid wasted requests"
            }
        }
    }

    /// Call once per step with a signature of what is on screen. Returns a trip when the limit is reached.
    nonisolated mutating func recordScreen(_ signature: String) -> Trip? {
        guard !signature.isEmpty else { return nil }
        if signature == lastSignature {
            identicalScreens += 1
        } else {
            identicalScreens = 1
            lastSignature = signature
        }
        return identicalScreens >= Self.limit ? .repeatedScreen(identicalScreens) : nil
    }

    nonisolated mutating func recordFailure() -> Trip? {
        consecutiveFailures += 1
        return consecutiveFailures >= Self.limit ? .repeatedFailures(consecutiveFailures) : nil
    }

    nonisolated mutating func recordSuccess() {
        consecutiveFailures = 0
    }

    nonisolated mutating func reset() {
        self = RunCircuitBreaker()
    }
}

// MARK: - Editor tab switching and paste guard

enum EditorBufferGuard {
    enum Language: String, Sendable {
        case html, css, javascript, unknown
    }

    nonisolated static func language(ofFile filename: String) -> Language {
        let lower = filename.lowercased()
        if lower.hasSuffix(".html") || lower.hasSuffix(".htm") { return .html }
        if lower.hasSuffix(".css") || lower.hasSuffix(".scss") { return .css }
        if lower.hasSuffix(".js") || lower.hasSuffix(".mjs") || lower.hasSuffix(".jsx") || lower.hasSuffix(".ts") { return .javascript }
        return .unknown
    }

    /// The language the visible editor text most looks like (unknown when empty or ambiguous).
    nonisolated static func language(ofBuffer text: String) -> Language {
        let lower = text.lowercased()
        guard lower.trimmingCharacters(in: .whitespacesAndNewlines).count >= 8 else { return .unknown }
        var html = 0, css = 0, js = 0
        if lower.contains("<!doctype html") { html += 4 }
        if lower.range(of: #"<(html|head|body|div|section|header|footer|main|nav|ul|li|p|h[1-6]|script|link|meta|span|button|form|input)[\s>/]"#, options: .regularExpression) != nil { html += 2 }
        if lower.range(of: #"</[a-z0-9]+>"#, options: .regularExpression) != nil { html += 1 }
        if lower.range(of: #"[.#]?[a-z0-9_-]+\s*\{[^}]*[a-z-]+\s*:\s*[^;]+;"#, options: .regularExpression) != nil { css += 2 }
        if lower.range(of: #"\b(color|margin|padding|display|font-size|background|border|justify-content|align-items)\s*:"#, options: .regularExpression) != nil { css += 2 }
        if lower.range(of: #":root\s*\{|@media|--[a-z0-9-]+\s*:"#, options: .regularExpression) != nil { css += 2 }
        if lower.range(of: #"\b(const|let|var|function|=>|document\.|addeventlistener|queryselector|console\.log)\b"#, options: .regularExpression) != nil { js += 3 }
        let best = max(html, css, js)
        guard best >= 2 else { return .unknown }
        let winners = [(html, Language.html), (css, Language.css), (js, Language.javascript)].filter { $0.0 == best }
        return winners.count == 1 ? winners[0].1 : .unknown
    }

    /// True when pasting `filename` into a buffer that visibly holds another language — the sign that the
    /// tab click did not switch the editor (e.g. CSS about to replace `<!DOCTYPE html>`).
    nonisolated static func wouldPasteIntoWrongBuffer(filename: String, bufferText: String) -> Bool {
        let target = language(ofFile: filename)
        let shown = language(ofBuffer: bufferText)
        guard target != .unknown, shown != .unknown else { return false }
        return target != shown
    }

    /// The tab switch registered: the editor text changed, or the active tab label moved to the target.
    nonisolated static func tabSwitched(beforeText: String, afterText: String, activeTabAfter: String?, target: String) -> Bool {
        if let activeTabAfter, ScreenTaskClassifier.normalize(activeTabAfter) == ScreenTaskClassifier.normalize(target) { return true }
        let a = ScreenTaskClassifier.normalize(beforeText), b = ScreenTaskClassifier.normalize(afterText)
        if a.isEmpty && b.isEmpty { return false }
        return a != b
    }
}

// MARK: - Auto-Input escalation

enum WorkflowEscalation {
    /// Auto-Input on a code workspace runs the full multi-file / DSA workflow instead of single-field paste.
    nonisolated static func shouldEscalate(mode: AppState.AssistanceMode, task: ScreenTask) -> Bool {
        task.isCoding && (mode == .autoPilot || mode == .autoInput)
    }

    /// Text for the run HUD, e.g. "Auto-Input → Web IDE".
    nonisolated static func pipelineLabel(mode: AppState.AssistanceMode, task: ScreenTask) -> String {
        mode == .autoPilot ? task.displayName : "\(mode.displayName) → \(task.displayName)"
    }
}

// MARK: - Pre-flight

/// A sub-second readiness check before an autonomous run, so setup problems show up front with a fix.
enum PreflightCheck {
    enum Issue: Equatable, Sendable {
        case screenRecordingMissing
        case accessibilityMissing
        case noHealthyModel
        case frameUnreadable(characters: Int)
        case unexpectedTask(detected: String)

        var message: String {
            switch self {
            case .screenRecordingMissing: return "Screen Recording permission is off"
            case .accessibilityMissing: return "Accessibility permission is off (needed to click and type)"
            case .noHealthyModel: return "No working model — connect a key or run Test Models Now"
            case .frameUnreadable(let count): return "The QuestionFrame shows almost no text (\(count) characters) — move it over the exercise"
            case .unexpectedTask(let detected): return "Detected \(detected) — pick a matching mode or reposition the frame"
            }
        }

        var fixTitle: String {
            switch self {
            case .screenRecordingMissing, .accessibilityMissing: return "Fix Permissions"
            case .noHealthyModel: return "Open Connections"
            case .frameUnreadable, .unexpectedTask: return "Adjust Frame"
            }
        }

        /// Issues that make a run pointless; the rest are warnings.
        var isBlocking: Bool {
            switch self {
            case .screenRecordingMissing, .accessibilityMissing, .noHealthyModel, .frameUnreadable: return true
            case .unexpectedTask: return false
            }
        }
    }

    nonisolated static func evaluate(
        hasScreenRecording: Bool,
        hasAccessibility: Bool,
        usableModelCount: Int,
        frameLines: [ScreenLine]?,
        mode: AppState.AssistanceMode
    ) -> [Issue] {
        var issues: [Issue] = []
        if !hasScreenRecording { issues.append(.screenRecordingMissing) }
        if !hasAccessibility { issues.append(.accessibilityMissing) }
        if usableModelCount == 0 { issues.append(.noHealthyModel) }
        if let frameLines {
            let readable = ScreenSettleGuard.readableCharacterCount(frameLines)
            if readable < ScreenSettleGuard.minimumReadableCharacters {
                issues.append(.frameUnreadable(characters: readable))
            } else if mode == .autoMCQ {
                let task = ScreenTaskClassifier.classify(frameLines).task
                if task.isCoding { issues.append(.unexpectedTask(detected: task.displayName)) }
            }
        }
        return issues
    }
}
