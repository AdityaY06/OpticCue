import Foundation

/// How strongly the user's own notes back an answer: the share of the answer's content words found in the
/// retrieved passages, or 1.0 when the whole answer phrase appears verbatim.
enum EvidenceScorer {
    nonisolated static let stopwords: Set<String> = [
        "the", "and", "for", "are", "but", "not", "with", "this", "that", "from", "into", "its", "was", "were",
        "has", "have", "had", "all", "any", "can", "will", "which", "what", "when", "where", "who", "why", "how",
        "than", "then", "there", "their", "they", "them", "these", "those", "only", "also", "both", "none", "above",
        "below", "option", "answer", "true", "false", "each", "such", "more", "most", "less", "very", "used"
    ]

    /// The answer's own words, without the option letter (e.g. "B · Merge sort" → "Merge sort").
    nonisolated static func answerText(selectedOptions: [String], inputText: String?) -> String {
        if let input = inputText?.trimmingCharacters(in: .whitespacesAndNewlines), !input.isEmpty {
            return input
        }
        return selectedOptions.map { option in
            option.replacingOccurrences(of: #"^\s*\(?[A-Ha-h1-8][\).:·\-]?\s*(·\s*)?"#, with: "", options: .regularExpression)
        }.joined(separator: " ")
    }

    nonisolated static func contentTokens(_ text: String) -> [String] {
        text.lowercased()
            .split { !($0.isLetter || $0.isNumber || $0 == "+" || $0 == "#") }
            .map(String.init)
            .filter { ($0.count >= 3 || $0.allSatisfy(\.isNumber)) && !stopwords.contains($0) }
    }

    nonisolated static func support(answer: String, passages: [String]) -> Double {
        guard !passages.isEmpty else { return 0 }
        let corpus = passages.joined(separator: "\n").lowercased()
        let phrase = answer.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if phrase.count >= 4, corpus.contains(phrase) { return 1 }
        let tokens = Set(contentTokens(answer))
        guard !tokens.isEmpty else { return 0 }
        let corpusTokens = Set(contentTokens(corpus))
        return Double(tokens.intersection(corpusTokens).count) / Double(tokens.count)
    }
}

/// Rules for Smart Fusion: on-device model + notes + API, run together.
enum FusionPolicy {
    enum Pick: Equatable, Sendable {
        case api
        case local
    }

    nonisolated static let localEarlyAcceptConfidence = 0.85
    nonisolated static let localEarlyAcceptSupport = 0.6
    nonisolated static let apiEarlyAcceptConfidence = 0.9
    nonisolated static let evidenceWeight = 0.35
    /// How long a finished, not-quite-certain API answer waits for the on-device opinion.
    nonisolated static let localGraceSeconds = 2.5

    /// A fast local answer is trusted on its own only when the user's notes back it up.
    nonisolated static func acceptLocalEarly(localConfidence: Double, support: Double, hasNotes: Bool) -> Bool {
        hasNotes && localConfidence >= localEarlyAcceptConfidence && support >= localEarlyAcceptSupport
    }

    nonisolated static func acceptAPIEarly(apiConfidence: Double) -> Bool {
        apiConfidence >= apiEarlyAcceptConfidence
    }

    /// Picks between two finished answers. Agreement raises confidence; on disagreement the answer with the
    /// better confidence + note-evidence score wins, with confidence capped so the run asks for review sooner.
    nonisolated static func choose(
        apiConfidence: Double,
        apiSupport: Double,
        localConfidence: Double,
        localSupport: Double,
        agree: Bool
    ) -> (pick: Pick, confidence: Double, note: String) {
        if agree {
            let boosted = min(1, max(apiConfidence, localConfidence) + 0.1 + (max(apiSupport, localSupport) >= 0.6 ? 0.05 : 0))
            return (.api, boosted, "On-device model agrees")
        }
        let apiScore = apiConfidence + evidenceWeight * apiSupport
        let localScore = localConfidence + evidenceWeight * localSupport
        if localScore > apiScore + 0.15 && localSupport > apiSupport {
            return (.local, min(localConfidence, 0.8), "Models disagreed — your notes back the on-device answer")
        }
        return (.api, min(apiConfidence, 0.75), "Models disagreed — kept API answer")
    }

    /// Confidence after checking an answer against the notes (single-answer paths).
    nonisolated static func adjustedConfidence(_ confidence: Double, support: Double, hasNotes: Bool) -> Double {
        guard hasNotes else { return confidence }
        if support >= 0.8 { return min(1, confidence + 0.07) }
        if support >= 0.6 { return min(1, confidence + 0.03) }
        return confidence
    }
}
