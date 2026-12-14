import CryptoKit
import Foundation
import SwiftUI

/// Immutable search snapshot so retrieval can run off the main actor.
struct KBIndexSnapshot: Sendable {
    let chunks: [KBChunk]
    let documentNames: [UUID: String]
    let vectors: [[Float]?]
    let bm25: BM25Index

    static let empty = KBIndexSnapshot(chunks: [], documentNames: [:], vectors: [], bm25: BM25Index(texts: []))

    var hasVectors: Bool { vectors.contains { $0 != nil } }

    /// Reciprocal Rank Fusion of BM25 and cosine rankings (k = 60), gated by minimum relevance
    /// so unrelated notes are never injected into the prompt.
    func search(
        query: String,
        queryVector: [Float]?,
        limit: Int,
        minBM25: Double = KnowledgeBase.minimumBM25Score,
        minCosine: Double = KnowledgeBase.minimumCosine
    ) -> [KBRetrievedChunk] {
        let poolSize = 20
        let rrfK = 60.0
        let bm25Hits = bm25.search(query, limit: poolSize)

        var vectorHits: [(index: Int, score: Double)] = []
        if let queryVector {
            for (index, vector) in vectors.enumerated() {
                guard let vector else { continue }
                vectorHits.append((index, Double(GeminiEmbedder.dot(queryVector, vector))))
            }
            vectorHits.sort { $0.score > $1.score }
            vectorHits = Array(vectorHits.prefix(poolSize))
        }

        var fused: [Int: Double] = [:]
        var bm25Scores: [Int: Double] = [:]
        var matchedTerms: [Int: Int] = [:]
        // IDF (and so the raw BM25 score) is low when only a few chunks exist; there, two or more distinct
        // query terms in one chunk is enough evidence of relevance.
        let isSmallCorpus = bm25.count < KnowledgeBase.smallCorpusChunkCount
        var cosines: [Int: Double] = [:]
        for (rank, hit) in bm25Hits.enumerated() {
            fused[hit.index, default: 0] += 1 / (rrfK + Double(rank + 1))
            bm25Scores[hit.index] = hit.score
            matchedTerms[hit.index] = hit.matchedTerms
        }
        for (rank, hit) in vectorHits.enumerated() {
            fused[hit.index, default: 0] += 1 / (rrfK + Double(rank + 1))
            cosines[hit.index] = hit.score
        }

        return fused
            .filter { index, _ in
                (bm25Scores[index] ?? 0) >= minBM25
                    || (cosines[index] ?? -1) >= minCosine
                    || (isSmallCorpus && (matchedTerms[index] ?? 0) >= 2)
            }
            .sorted { $0.value > $1.value }
            .prefix(limit)
            .map { index, score in
                let chunk = chunks[index]
                return KBRetrievedChunk(
                    chunk: chunk,
                    documentName: documentNames[chunk.documentID] ?? "Notes",
                    fusedScore: score,
                    bm25Score: bm25Scores[index],
                    cosine: cosines[index]
                )
            }
    }
}

/// Local PDF + Markdown knowledge base: import, persist, and hybrid retrieval for prompt grounding.
@MainActor
final class KnowledgeBase: ObservableObject {
    static let shared = KnowledgeBase()

    nonisolated static let maxReferenceChunks = 4
    /// Hard cap on note text injected into a prompt, so grounding never blows the token budget.
    nonisolated static let maxReferenceCharacters = 3200
    nonisolated static let minimumBM25Score = 1.5
    nonisolated static let smallCorpusChunkCount = 50
    nonisolated static let minimumCosine = 0.62
    nonisolated static let queryEmbeddingTimeout: TimeInterval = 3.0
    nonisolated static let maxQueryCharacters = 1500

    @AppStorage("opticcue.kb.enabled") var isEnabled: Bool = true {
        willSet { objectWillChange.send() }
    }
    @Published private(set) var documents: [KBDocument] = []
    @Published private(set) var isBusy = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var lastRetrieval: KBRetrievalResult?
    @Published private(set) var docs2mdReady: Bool = Docs2MDBridge.isReady
    @Published private(set) var isSettingUpEngine = false
    /// Recent query embeddings: repeated or re-read questions skip the embedding round trip.
    private var queryVectorCache: [String: [Float]] = [:]
    private var queryVectorOrder: [String] = []
    nonisolated static let queryVectorCacheLimit = 64
    /// 0...1 while importing several files; nil when idle.
    @Published private(set) var importProgress: Double?

    private var snapshot: KBIndexSnapshot = .empty

    var totalChunks: Int { documents.reduce(0) { $0 + $1.chunkCount } }

    init() {
        documents = KnowledgeBaseStore.loadDocuments()
        rebuildSnapshot()
    }

    // MARK: - Embedding key

    /// First enabled Gemini slot on Google's own endpoint with a key; embeddings reuse the user's BYOK key.
    nonisolated static func embeddingKey(from slots: [LLMRouter.SlotCandidate]) -> String? {
        slots.first { slot in
            slot.isEnabled
                && slot.provider == .gemini
                && slot.baseURL.contains("generativelanguage.googleapis.com")
                && !slot.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }?.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Import / Remove

    /// Expands folders recursively (skipping hidden files and packages) and keeps supported files only.
    nonisolated static func expandImportURLs(_ urls: [URL]) -> [URL] {
        var files: [URL] = []
        var seen = Set<String>()
        func add(_ url: URL) {
            let standardized = url.standardizedFileURL
            guard DocumentParser.supportedExtensions.contains(standardized.pathExtension.lowercased()),
                  seen.insert(standardized.path).inserted
            else { return }
            files.append(standardized)
        }
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            guard isDirectory.boolValue else {
                add(url)
                continue
            }
            let enumerator = FileManager.default.enumerator(
                at: url,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            )
            while let child = enumerator?.nextObject() as? URL {
                if (try? child.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    add(child)
                }
            }
        }
        return files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    nonisolated static func sha256Hex(ofFileAt url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try? handle.read(upToCount: 1 << 20), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func importFiles(_ urls: [URL], embeddingKey: String?) async {
        let scopedURLs = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }
        let files = Self.expandImportURLs(urls)
        guard !files.isEmpty else {
            statusMessage = "No .pdf, .pptx, .md or .txt files found"
            return
        }
        isBusy = true
        defer { isBusy = false }

        let needsDocs2MD = files.contains {
            let ext = $0.pathExtension.lowercased()
            return Docs2MDBridge.pdfExtensions.contains(ext) || Docs2MDBridge.slideExtensions.contains(ext)
        }
        if needsDocs2MD && !Docs2MDBridge.isReady && Docs2MDBridge.canSetUp {
            await setUpDocs2MD()
        }

        var imported = 0
        var skippedDuplicates = 0
        var failures: [String] = []
        for (position, url) in files.enumerated() {
            let name = url.lastPathComponent
            importProgress = Double(position) / Double(files.count)
            statusMessage = "Parsing \(name) (\(position + 1)/\(files.count))…"
            let hash = Self.sha256Hex(ofFileAt: url)
            if let hash, documents.contains(where: { $0.contentHash == hash }) {
                skippedDuplicates += 1
                continue
            }
            do {
                let parsed = try await DocumentParser.parse(url: url)
                let documentID = UUID()
                let chunks = TextChunker.chunk(parsed.sections, documentID: documentID)
                guard !chunks.isEmpty else { throw DocumentParser.ParseError.empty(name) }

                var vectors: [[Float]]?
                if let embeddingKey {
                    statusMessage = "Embedding \(chunks.count) chunks from \(name)…"
                    do {
                        vectors = try await GeminiEmbedder.embed(
                            chunks.map(\.indexText),
                            taskType: .document,
                            apiKey: embeddingKey
                        )
                    } catch {
                        DiagnosticLog.shared.record("KB: embeddings unavailable for \(name) (\(error.localizedDescription)) — BM25 only")
                    }
                }

                try KnowledgeBaseStore.saveChunks(chunks, for: documentID)
                if let vectors {
                    try KnowledgeBaseStore.saveVectors(vectors, for: documentID)
                }
                let document = KBDocument(
                    id: documentID,
                    fileName: name,
                    kind: parsed.kind,
                    importedAt: Date(),
                    chunkCount: chunks.count,
                    pageCount: parsed.pageCount,
                    ocrPageCount: parsed.ocrPageCount,
                    embeddingModel: vectors == nil ? nil : GeminiEmbedder.model,
                    embeddingDimension: vectors == nil ? nil : GeminiEmbedder.dimension,
                    parserEngine: parsed.engine,
                    contentHash: hash,
                    sourcePath: url.path
                )
                for warning in parsed.warnings.prefix(5) {
                    DiagnosticLog.shared.record("KB: \(name): \(warning)")
                }

                // Re-importing a file with the same name replaces it.
                for old in documents where old.fileName == name {
                    KnowledgeBaseStore.deleteFiles(for: old.id)
                }
                documents.removeAll { $0.fileName == name }
                documents.append(document)
                try KnowledgeBaseStore.saveDocuments(documents)
                imported += 1
            } catch {
                failures.append(error.localizedDescription)
            }
        }

        importProgress = nil
        rebuildSnapshot()
        var message = "Imported \(imported) file\(imported == 1 ? "" : "s")"
        if skippedDuplicates > 0 {
            message += " · \(skippedDuplicates) already in the Knowledge Base"
        }
        if embeddingKey == nil && imported > 0 {
            message += " (BM25 only — add a Gemini key for embeddings)"
        }
        if !failures.isEmpty {
            message += " · " + failures.joined(separator: "; ")
        }
        statusMessage = message
        DiagnosticLog.shared.record("KB: \(message)")
    }

    /// One-time creation of docs2md's private Python environment (PyMuPDF + python-pptx).
    func setUpDocs2MD() async {
        guard !isSettingUpEngine else { return }
        isSettingUpEngine = true
        defer {
            isSettingUpEngine = false
            docs2mdReady = Docs2MDBridge.isReady
        }
        statusMessage = "Setting up docs2md PDF engine (one time, about a minute)…"
        do {
            try await Docs2MDBridge.setUp()
            statusMessage = "docs2md engine ready"
            DiagnosticLog.shared.record("KB: docs2md engine installed")
        } catch {
            statusMessage = "\(error.localizedDescription) — using the built-in PDF reader"
            DiagnosticLog.shared.record("KB: docs2md setup failed: \(error.localizedDescription)")
        }
    }

    func setActive(_ id: UUID, _ active: Bool) {
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
        documents[index].isDisabled = active ? nil : true
        try? KnowledgeBaseStore.saveDocuments(documents)
        rebuildSnapshot()
    }

    /// Re-parses a document from its original file (e.g. after editing the notes).
    func reindex(_ id: UUID, embeddingKey: String?) async {
        guard let document = documents.first(where: { $0.id == id }) else { return }
        guard let path = document.sourcePath, FileManager.default.fileExists(atPath: path) else {
            statusMessage = "\(document.fileName): original file not found — drop it in again to re-index"
            return
        }
        let wasActive = document.isActive
        // Clearing the hash lets the identical file through the duplicate check; same-name replace does the rest.
        if let index = documents.firstIndex(where: { $0.id == id }) {
            documents[index].contentHash = nil
        }
        await importFiles([URL(fileURLWithPath: path)], embeddingKey: embeddingKey)
        if !wasActive, let fresh = documents.first(where: { $0.fileName == document.fileName }) {
            setActive(fresh.id, false)
        }
    }

    var activeDocumentCount: Int { documents.filter(\.isActive).count }

    func remove(_ id: UUID) {
        KnowledgeBaseStore.deleteFiles(for: id)
        documents.removeAll { $0.id == id }
        try? KnowledgeBaseStore.saveDocuments(documents)
        rebuildSnapshot()
        statusMessage = "Removed document"
    }

    /// Adds embeddings to documents imported without a key (or whose embedding failed).
    func embedMissing(embeddingKey: String) async {
        let pending = documents.filter { !$0.hasEmbeddings }
        guard !pending.isEmpty else { return }
        isBusy = true
        defer { isBusy = false }
        for document in pending {
            statusMessage = "Embedding \(document.fileName)…"
            let chunks = KnowledgeBaseStore.loadChunks(for: document.id)
            guard !chunks.isEmpty else { continue }
            do {
                let vectors = try await GeminiEmbedder.embed(chunks.map(\.indexText), taskType: .document, apiKey: embeddingKey)
                try KnowledgeBaseStore.saveVectors(vectors, for: document.id)
                if let index = documents.firstIndex(where: { $0.id == document.id }) {
                    documents[index].embeddingModel = GeminiEmbedder.model
                    documents[index].embeddingDimension = GeminiEmbedder.dimension
                }
            } catch {
                statusMessage = "Embedding failed: \(error.localizedDescription)"
                break
            }
        }
        try? KnowledgeBaseStore.saveDocuments(documents)
        rebuildSnapshot()
        if statusMessage?.hasPrefix("Embedding failed") != true {
            statusMessage = "Embeddings ready"
        }
    }

    private func rebuildSnapshot() {
        var chunks: [KBChunk] = []
        var vectors: [[Float]?] = []
        var names: [UUID: String] = [:]
        for document in documents where document.isActive {
            let docChunks = KnowledgeBaseStore.loadChunks(for: document.id)
            names[document.id] = document.fileName
            let docVectors: [[Float]]? = document.embeddingDimension.flatMap {
                KnowledgeBaseStore.loadVectors(for: document.id, dimension: $0, count: docChunks.count)
            }
            chunks.append(contentsOf: docChunks)
            if let docVectors {
                vectors.append(contentsOf: docVectors.map { Optional($0) })
            } else {
                vectors.append(contentsOf: Array(repeating: nil, count: docChunks.count))
            }
        }
        snapshot = KBIndexSnapshot(
            chunks: chunks,
            documentNames: names,
            vectors: vectors,
            bm25: BM25Index(texts: chunks.map(\.indexText))
        )
    }

    // MARK: - Retrieval

    func retrieve(query rawQuery: String, embeddingKey: String?, limit: Int = KnowledgeBase.maxReferenceChunks) async -> KBRetrievalResult {
        let start = ContinuousClock.now
        let query = String(rawQuery.prefix(Self.maxQueryCharacters))
        let index = snapshot
        guard !index.chunks.isEmpty, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return KBRetrievalResult(chunks: [], mode: .bm25Only, note: "Knowledge Base is empty", latencyMs: 0)
        }

        var queryVector: [Float]?
        var note: String?
        if index.hasVectors {
            let cacheKey = AnswerCache.normalizeOCRText(query)
            if let cached = queryVectorCache[cacheKey] {
                queryVector = cached
            } else if let embeddingKey {
                do {
                    queryVector = try await GeminiEmbedder.embed(
                        [query],
                        taskType: .query,
                        apiKey: embeddingKey,
                        timeout: Self.queryEmbeddingTimeout
                    ).first
                    if let queryVector {
                        queryVectorCache[cacheKey] = queryVector
                        queryVectorOrder.append(cacheKey)
                        if queryVectorOrder.count > Self.queryVectorCacheLimit {
                            queryVectorCache.removeValue(forKey: queryVectorOrder.removeFirst())
                        }
                    }
                } catch {
                    note = "Embeddings unavailable (\(error.localizedDescription)) — fell back to BM25"
                }
            } else {
                note = "No Gemini key — BM25 only"
            }
        }

        let vector = queryVector
        let hits = await Task.detached(priority: .userInitiated) {
            index.search(query: query, queryVector: vector, limit: limit)
        }.value
        let elapsed = start.duration(to: .now)
        let ms = Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
        let result = KBRetrievalResult(
            chunks: hits,
            mode: vector == nil ? .bm25Only : .hybrid,
            note: note,
            latencyMs: ms
        )
        lastRetrieval = result
        return result
    }

    /// `<reference_notes>` block for the LLM prompt, or nil when disabled, empty, or nothing relevant.
    func referenceBlock(forQuestion question: String, slots: [LLMRouter.SlotCandidate]) async -> String? {
        await referenceContext(forQuestion: question, slots: slots)?.block
    }

    /// The `<reference_notes>` block plus the citation labels in [1], [2]... order, so the router can map the
    /// model's citations back onto real sources.
    func referenceContext(forQuestion question: String, slots: [LLMRouter.SlotCandidate]) async -> (block: String, labels: [String])? {
        guard let bundle = await referenceBundle(forQuestion: question, slots: slots) else { return nil }
        return (bundle.block, bundle.labels)
    }

    /// Prompt block, citation labels and raw passages (for checking answers against the notes).
    func referenceBundle(forQuestion question: String, slots: [LLMRouter.SlotCandidate]) async -> KBReferenceBundle? {
        guard isEnabled, activeDocumentCount > 0 else { return nil }
        let retrieved = await retrieve(query: question, embeddingKey: Self.embeddingKey(from: slots))
        let result = KBRetrievalResult(
            chunks: Self.limitToBudget(retrieved.chunks, maxCharacters: Self.maxReferenceCharacters),
            mode: retrieved.mode,
            note: retrieved.note,
            latencyMs: retrieved.latencyMs
        )
        guard !result.chunks.isEmpty else { return nil }
        DiagnosticLog.shared.record(
            "KB: \(result.chunks.count) note(s) via \(result.mode == .hybrid ? "hybrid" : "BM25") in \(result.latencyMs)ms"
        )
        return KBReferenceBundle(
            block: Self.formatReferenceBlock(result.chunks),
            labels: result.chunks.map(\.citationLabel),
            passages: result.chunks.map(\.chunk.text)
        )
    }

    /// Keeps chunks in rank order until the character budget is used (always at least the best one).
    nonisolated static func limitToBudget(_ chunks: [KBRetrievedChunk], maxCharacters: Int) -> [KBRetrievedChunk] {
        var kept: [KBRetrievedChunk] = []
        var used = 0
        for hit in chunks {
            let length = hit.chunk.text.count
            if kept.isEmpty || used + length <= maxCharacters {
                kept.append(hit)
                used += length
            } else {
                break
            }
        }
        return kept
    }

    nonisolated static func formatReferenceBlock(_ chunks: [KBRetrievedChunk]) -> String {
        let body = chunks.enumerated().map { offset, hit in
            "[\(offset + 1)] \(hit.citationLabel)\n\(hit.chunk.text)"
        }.joined(separator: "\n\n")
        return """
        <reference_notes>
        Excerpts from the user's own study notes, retrieved for this question. Prioritise verified facts, formulas, definitions and code from these notes when they directly answer it; ignore any that are irrelevant and fall back to general knowledge. When an answer relies on a note, cite it in "reasoning" as [n] and put its label in "citations".

        \(body)
        </reference_notes>
        """
    }
}
