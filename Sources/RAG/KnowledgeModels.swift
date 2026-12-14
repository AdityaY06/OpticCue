import Foundation

/// One imported study file (PDF or Markdown) in the local Knowledge Base.
struct KBDocument: Codable, Sendable, Identifiable, Equatable {
    enum Kind: String, Codable, Sendable {
        case pdf
        case markdown
        case slides
        case text

        var badge: String {
            switch self {
            case .pdf: return "PDF"
            case .markdown: return "MD"
            case .slides: return "PPT"
            case .text: return "TXT"
            }
        }
    }

    let id: UUID
    var fileName: String
    var kind: Kind
    var importedAt: Date
    var chunkCount: Int
    var pageCount: Int?
    var ocrPageCount: Int
    /// Embedding model used for this document's vectors; nil means BM25-only.
    var embeddingModel: String?
    var embeddingDimension: Int?
    /// "docs2md" or "native" (PDFKit + Vision); nil for Markdown.
    var parserEngine: String?
    /// SHA-256 of the source file, so re-importing identical bytes is a no-op (v2.2.0; nil for older imports).
    var contentHash: String?
    /// Where the file was imported from, for Re-index (nil for older imports).
    var sourcePath: String?
    /// Stored inverted so manifests written before v2.2.0 (no key) decode as active.
    var isDisabled: Bool?

    var hasEmbeddings: Bool { embeddingModel != nil }
    var isActive: Bool { isDisabled != true }
}

/// A retrievable slice of a document, with its heading breadcrumb and page for citations.
struct KBChunk: Codable, Sendable, Identifiable, Equatable {
    let id: UUID
    let documentID: UUID
    let ordinal: Int
    let text: String
    let breadcrumb: String
    let page: Int?

    /// Text used for BM25 and embeddings: headings carry strong topical signal.
    var indexText: String {
        breadcrumb.isEmpty ? text : breadcrumb + "\n" + text
    }
}

struct KBRetrievedChunk: Sendable, Identifiable, Equatable {
    var id: UUID { chunk.id }
    let chunk: KBChunk
    let documentName: String
    let fusedScore: Double
    let bm25Score: Double?
    let cosine: Double?

    var citationLabel: String {
        var parts = [documentName]
        if let page = chunk.page {
            parts.append("p.\(page)")
        }
        if !chunk.breadcrumb.isEmpty {
            parts.append(chunk.breadcrumb)
        }
        return parts.joined(separator: " › ")
    }
}

enum KBRetrievalMode: String, Sendable {
    case hybrid = "Hybrid (BM25 + Gemini embeddings, RRF)"
    case bm25Only = "BM25 only"
}

struct KBRetrievalResult: Sendable {
    let chunks: [KBRetrievedChunk]
    let mode: KBRetrievalMode
    let note: String?
    let latencyMs: Int
}

/// What the router gets from the Knowledge Base for one question.
struct KBReferenceBundle: Sendable, Equatable {
    let block: String
    let labels: [String]
    let passages: [String]
}
