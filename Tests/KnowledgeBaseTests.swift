import XCTest
@testable import OpticCue

final class KnowledgeBaseTests: XCTestCase {
    func testMarkdownBreadcrumbsIgnoreFencedHeadings() {
        let md = """
        ---
        title: x
        ---
        # Unit 2
        ## Mitochondria
        Powerhouse of the cell.
        ```
        # not a heading
        ```
        ### Krebs Cycle
        Occurs in the mitochondrial matrix.
        """
        let sections = DocumentParser.parseMarkdown(md)
        XCTAssertEqual(sections.map(\.breadcrumb), ["Unit 2 › Mitochondria", "Unit 2 › Mitochondria › Krebs Cycle"])
        XCTAssertTrue(sections[0].text.contains("# not a heading"))
    }

    func testChunkerRespectsTargetSize() {
        let text = String(repeating: "Enzymes lower activation energy. ", count: 120)
        let pieces = TextChunker.split(text)
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertTrue(pieces.allSatisfy { $0.count <= TextChunker.targetCharacters + TextChunker.overlapCharacters + 8 })
    }

    func testBM25RetrievesRelevantAndGatesIrrelevant() {
        let doc = UUID()
        let chunks = [
            KBChunk(id: UUID(), documentID: doc, ordinal: 0, text: "The Krebs cycle occurs in the mitochondrial matrix.", breadcrumb: "Biology", page: nil),
            KBChunk(id: UUID(), documentID: doc, ordinal: 1, text: "Snell's law relates angles of refraction.", breadcrumb: "Optics", page: 4),
        ]
        let snapshot = KBIndexSnapshot(
            chunks: chunks,
            documentNames: [doc: "notes.md"],
            vectors: [nil, nil],
            bm25: BM25Index(texts: chunks.map(\.indexText))
        )
        XCTAssertEqual(snapshot.search(query: "Where does the Krebs cycle happen?", queryVector: nil, limit: 4).first?.chunk.ordinal, 0)
        XCTAssertTrue(snapshot.search(query: "Who painted the Mona Lisa?", queryVector: nil, limit: 4).isEmpty)
    }

    func testCosineHelpers() {
        let v = GeminiEmbedder.normalized([3, 4])
        XCTAssertEqual(GeminiEmbedder.dot(v, v), 1, accuracy: 1e-5)
    }

    func testCodeIdentifiersIndexWholeAndSplit() {
        let tokens = BM25Index.tokenize("Call merge_sort(arr) on __init__ data")
        XCTAssertTrue(tokens.contains("merge_sort"))
        XCTAssertTrue(tokens.contains("merge"))
        XCTAssertTrue(tokens.contains("sort"))
        XCTAssertTrue(tokens.contains("init"))
        XCTAssertFalse(tokens.contains("on"))
    }
}
