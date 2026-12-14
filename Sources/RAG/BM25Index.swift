import Foundation

/// Okapi BM25 over chunk texts (k1 = 1.2, b = 0.75). Pure value type; safe to search off the main actor.
struct BM25Index: Sendable {
    static let k1 = 1.2
    static let b = 0.75

    private let termFrequencies: [[String: Int]]
    private let lengths: [Int]
    private let documentFrequency: [String: Int]
    private let averageLength: Double

    var count: Int { lengths.count }

    init(texts: [String]) {
        var tfs: [[String: Int]] = []
        var lens: [Int] = []
        var df: [String: Int] = [:]
        tfs.reserveCapacity(texts.count)
        for text in texts {
            let tokens = Self.tokenize(text)
            var tf: [String: Int] = [:]
            for token in tokens {
                tf[token, default: 0] += 1
            }
            for term in tf.keys {
                df[term, default: 0] += 1
            }
            tfs.append(tf)
            lens.append(tokens.count)
        }
        termFrequencies = tfs
        lengths = lens
        documentFrequency = df
        averageLength = lens.isEmpty ? 1 : max(1, Double(lens.reduce(0, +)) / Double(lens.count))
    }

    /// `matchedTerms` counts distinct query terms found in the chunk, so callers can judge relevance in
    /// small corpora where IDF (and therefore the raw score) is naturally low.
    func search(_ query: String, limit: Int) -> [(index: Int, score: Double, matchedTerms: Int)] {
        let queryTerms = Set(Self.tokenize(query))
        guard !queryTerms.isEmpty, !lengths.isEmpty else { return [] }
        let n = Double(lengths.count)

        var scored: [(index: Int, score: Double, matchedTerms: Int)] = []
        for (index, tf) in termFrequencies.enumerated() {
            var score = 0.0
            var matched = 0
            let lengthNorm = 1 - Self.b + Self.b * Double(lengths[index]) / averageLength
            for term in queryTerms {
                guard let f = tf[term] else { continue }
                matched += 1
                let df = Double(documentFrequency[term] ?? 0)
                let idf = log(1 + (n - df + 0.5) / (df + 0.5))
                let freq = Double(f)
                score += idf * (freq * (Self.k1 + 1)) / (freq + Self.k1 * lengthNorm)
            }
            if score > 0 {
                scored.append((index, score, matched))
            }
        }
        scored.sort { $0.score > $1.score }
        return Array(scored.prefix(limit))
    }

    /// Words and numbers; code identifiers like `merge_sort` are indexed whole *and* as their parts,
    /// so both "merge_sort" and "merge sort" match.
    static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        for raw in text.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_") }) {
            let word = String(raw).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
            guard !word.isEmpty else { continue }
            if word.contains("_") {
                tokens.append(word)
                tokens.append(contentsOf: word.split(separator: "_").map(String.init))
            } else {
                tokens.append(word)
            }
        }
        return tokens.filter { token in
            (token.count >= 2 || token.first?.isNumber == true) && !stopWords.contains(token)
        }
    }

    private static let stopWords: Set<String> = [
        "a", "an", "and", "are", "as", "at", "be", "but", "by", "can", "do", "does", "for", "from",
        "had", "has", "have", "he", "her", "his", "how", "if", "in", "into", "is", "it", "its",
        "of", "on", "or", "our", "she", "so", "such", "than", "that", "the", "their", "them", "then",
        "there", "these", "they", "this", "to", "was", "we", "were", "what", "when", "where", "which",
        "while", "who", "whom", "why", "will", "with", "would", "you", "your", "following", "select",
        "choose", "correct", "option", "options", "answer", "question", "true", "false",
    ]
}
