import Foundation

/// Paragraph-first chunking with sentence fallback and a small word-aligned overlap.
enum TextChunker {
    static let targetCharacters = 900
    static let overlapCharacters = 150
    static let minimumCharacters = 30

    static func chunk(_ sections: [ParsedSection], documentID: UUID) -> [KBChunk] {
        var chunks: [KBChunk] = []
        for section in sections {
            for piece in split(section.text) where piece.count >= minimumCharacters || sections.count == 1 {
                chunks.append(KBChunk(
                    id: UUID(),
                    documentID: documentID,
                    ordinal: chunks.count,
                    text: piece,
                    breadcrumb: section.breadcrumb,
                    page: section.page
                ))
            }
        }
        return chunks
    }

    static func split(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > targetCharacters else {
            return trimmed.isEmpty ? [] : [trimmed]
        }

        // Atomic units: paragraphs, with oversized paragraphs broken into sentences, then hard slices.
        var units: [String] = []
        for paragraph in trimmed.components(separatedBy: "\n\n") {
            let p = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !p.isEmpty else { continue }
            if p.count <= targetCharacters {
                units.append(p)
            } else {
                for sentence in sentences(in: p) {
                    if sentence.count <= targetCharacters {
                        units.append(sentence)
                    } else {
                        units.append(contentsOf: hardSlices(sentence))
                    }
                }
            }
        }

        var chunks: [String] = []
        var current = ""
        for unit in units {
            if current.isEmpty {
                current = unit
            } else if current.count + unit.count + 2 <= targetCharacters {
                current += "\n\n" + unit
            } else {
                chunks.append(current)
                let overlap = tail(of: current, length: overlapCharacters)
                current = overlap.isEmpty ? unit : overlap + " … " + unit
            }
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    private static func sentences(in text: String) -> [String] {
        var result: [String] = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .bySentences) { substring, _, _, _ in
            if let s = substring?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                result.append(s)
            }
        }
        return result.isEmpty ? [text] : result
    }

    private static func hardSlices(_ text: String) -> [String] {
        var slices: [String] = []
        var start = text.startIndex
        while start < text.endIndex {
            let end = text.index(start, offsetBy: targetCharacters, limitedBy: text.endIndex) ?? text.endIndex
            slices.append(String(text[start..<end]))
            start = end
        }
        return slices
    }

    private static func tail(of text: String, length: Int) -> String {
        guard text.count > length else { return "" }
        let suffix = String(text.suffix(length))
        guard let space = suffix.firstIndex(of: " ") else { return suffix }
        return String(suffix[suffix.index(after: space)...])
    }
}
