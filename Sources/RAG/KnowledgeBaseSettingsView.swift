import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Settings tab 5: drag-and-drop PDF / Markdown import, document list, and Test Retrieval.
struct KnowledgeBaseSettingsView: View {
    @ObservedObject var knowledgeBase: KnowledgeBase
    /// Returns the user's Gemini key (BYOK) for embeddings, or nil for BM25-only.
    let embeddingKeyProvider: () -> String?

    @State private var isDropTargeted = false
    @State private var testQuery = ""
    @State private var testResult: KBRetrievalResult?
    @State private var isTesting = false

    var body: some View {
        Form {
            Section {
                HStack {
                    Toggle("Enable RAG Context", isOn: $knowledgeBase.isEnabled)
                    Spacer()
                    retrievalModeBadge
                }
                Text("Relevant excerpts are added to the prompt as <reference_notes> and cited as [n] in the reasoning. Files never leave this Mac; only chunk text is sent to Gemini for embeddings when a Gemini key is configured.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Document Engine") {
                HStack {
                    Image(systemName: knowledgeBase.docs2mdReady ? "checkmark.seal.fill" : "wrench.and.screwdriver")
                        .foregroundStyle(knowledgeBase.docs2mdReady ? .green : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(knowledgeBase.docs2mdReady ? "docs2md (PyMuPDF + python-pptx)" : "Built-in reader (PDFKit + Vision)")
                            .font(.callout.weight(.medium))
                        Text(engineDetail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !knowledgeBase.docs2mdReady {
                        Button(knowledgeBase.isSettingUpEngine ? "Setting up…" : "Set Up docs2md") {
                            Task { await knowledgeBase.setUpDocs2MD() }
                        }
                        .disabled(knowledgeBase.isSettingUpEngine || !Docs2MDBridge.canSetUp)
                        .help(Docs2MDBridge.canSetUp ? "Creates a private Python environment once" : "Install Python first: brew install uv")
                    }
                }
            }

            Section("Documents") {
                dropZone

                if knowledgeBase.documents.isEmpty {
                    Text("No documents yet")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(knowledgeBase.documents) { document in
                        documentRow(document)
                    }
                    if knowledgeBase.documents.contains(where: { !$0.hasEmbeddings }) {
                        Button("Generate missing embeddings") {
                            guard let key = embeddingKeyProvider() else { return }
                            Task { await knowledgeBase.embedMissing(embeddingKey: key) }
                        }
                        .disabled(knowledgeBase.isBusy || embeddingKeyProvider() == nil)
                        .help(embeddingKeyProvider() == nil ? "Add an enabled Gemini API slot first" : "Embed with \(GeminiEmbedder.model)")
                    }
                }

                if let status = knowledgeBase.statusMessage {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }

            Section("Test Retrieval") {
                HStack {
                    TextField("Paste a sample question…", text: $testQuery)
                        .onSubmit(runTest)
                    Button(isTesting ? "Searching…" : "Test", action: runTest)
                        .disabled(isTesting || testQuery.trimmingCharacters(in: .whitespaces).isEmpty || knowledgeBase.documents.isEmpty)
                }
                if let testResult {
                    Text("\(testResult.mode.rawValue) · \(testResult.chunks.count) hit(s) · \(testResult.latencyMs) ms")
                        .font(.caption.weight(.semibold))
                    if let note = testResult.note {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if testResult.chunks.isEmpty {
                        Text("Nothing passed the relevance threshold — the prompt would be sent without notes.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(testResult.chunks.enumerated()), id: \.element.id) { offset, hit in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("[\(offset + 1)] \(hit.citationLabel)")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(scoreLine(hit))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                            Text(hit.chunk.text)
                                .font(.caption)
                                .lineLimit(3)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    /// "Hybrid Vector + BM25" when any active document has embeddings and a Gemini key exists, else "Local BM25".
    private var retrievalModeBadge: some View {
        let hasVectors = knowledgeBase.documents.contains { $0.isActive && $0.hasEmbeddings }
        let isHybrid = hasVectors && embeddingKeyProvider() != nil
        return Text(isHybrid ? "Hybrid Vector + BM25" : "Local BM25")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background((isHybrid ? Color.purple : Color.secondary).opacity(0.15), in: Capsule())
            .foregroundStyle(isHybrid ? Color.purple : Color.secondary)
            .help(isHybrid ? "Semantic embeddings fused with keyword search (RRF)" : "Keyword search — add a Gemini key and generate embeddings for semantic search")
    }

    private var dropZone: some View {
        VStack(spacing: 6) {
            Image(systemName: knowledgeBase.isBusy ? "hourglass" : "tray.and.arrow.down")
                .font(.title2)
            Text(knowledgeBase.isBusy ? "Importing…" : "Drop PDF, PowerPoint, Markdown or .txt files — or whole folders")
                .font(.callout.weight(.medium))
            if let progress = knowledgeBase.importProgress {
                ProgressView(value: progress)
                    .frame(maxWidth: 260)
            }
            HStack {
                Button("Add PDF / MD Files…") { openPanel(folders: false) }
                Button("Add Folder…") { openPanel(folders: true) }
            }
            .controlSize(.small)
            .disabled(knowledgeBase.isBusy)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isDropTargeted ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                .foregroundStyle(isDropTargeted ? Color.accentColor : Color.secondary.opacity(0.5))
        )
        .dropDestination(for: URL.self) { urls, _ in
            importURLs(urls)
            return true
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
    }

    private var engineDetail: String {
        if knowledgeBase.docs2mdReady {
            return Docs2MDBridge.hasTesseract
                ? "Columns, tables, PowerPoint, Tesseract OCR"
                : "Columns, tables, PowerPoint · scans read with Apple Vision"
        }
        return Docs2MDBridge.canSetUp
            ? "Set up docs2md for multi-column PDFs, tables and .pptx"
            : "Python not found — install it (brew install uv) to enable docs2md"
    }

    private func documentRow(_ document: KBDocument) -> some View {
        HStack(spacing: 8) {
            Toggle("", isOn: Binding(
                get: { document.isActive },
                set: { knowledgeBase.setActive(document.id, $0) }
            ))
            .toggleStyle(.checkbox)
            .labelsHidden()
            .help(document.isActive ? "Used for grounding — uncheck to exclude" : "Excluded from grounding")
            Text(document.kind.badge)
                .font(.caption2.weight(.bold).monospaced())
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 1) {
                Text(document.fileName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(detail(for: document))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .opacity(document.isActive ? 1 : 0.5)
            Spacer()
            Button {
                let key = embeddingKeyProvider()
                Task { await knowledgeBase.reindex(document.id, embeddingKey: key) }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help(document.sourcePath == nil ? "Drop the file in again to re-index" : "Re-index from the original file")
            .disabled(knowledgeBase.isBusy || document.sourcePath == nil)
            Button(role: .destructive) {
                knowledgeBase.remove(document.id)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .help("Remove from Knowledge Base")
            .disabled(knowledgeBase.isBusy)
        }
    }

    private func detail(for document: KBDocument) -> String {
        var parts = ["\(document.chunkCount) chunks"]
        if let pages = document.pageCount {
            parts.append("\(pages) pages")
        }
        if document.ocrPageCount > 0 {
            parts.append("\(document.ocrPageCount) OCR'd")
        }
        if let engine = document.parserEngine {
            parts.append(engine)
        }
        parts.append(document.hasEmbeddings ? "Vector + BM25" : "BM25")
        return parts.joined(separator: " · ")
    }

    private func scoreLine(_ hit: KBRetrievedChunk) -> String {
        var parts = [String(format: "rrf %.4f", hit.fusedScore)]
        if let bm25 = hit.bm25Score {
            parts.append(String(format: "bm25 %.2f", bm25))
        }
        if let cosine = hit.cosine {
            parts.append(String(format: "cos %.3f", cosine))
        }
        return parts.joined(separator: "  ")
    }

    private func openPanel(folders: Bool) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = folders
        panel.canChooseFiles = !folders
        if !folders {
            var types: [UTType] = [.pdf, .plainText]
            for ext in DocumentParser.supportedExtensions {
                if let type = UTType(filenameExtension: ext), !types.contains(type) {
                    types.append(type)
                }
            }
            panel.allowedContentTypes = types
        }
        panel.message = folders
            ? "Choose folders — every PDF, PowerPoint, Markdown and .txt file inside is imported"
            : "Choose PDF, PowerPoint, Markdown or text notes to add to the Knowledge Base"
        if panel.runModal() == .OK {
            importURLs(panel.urls)
        }
    }

    private func importURLs(_ urls: [URL]) {
        let key = embeddingKeyProvider()
        Task { await knowledgeBase.importFiles(urls, embeddingKey: key) }
    }

    private func runTest() {
        let query = testQuery
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        isTesting = true
        let key = embeddingKeyProvider()
        Task {
            testResult = await knowledgeBase.retrieve(query: query, embeddingKey: key)
            isTesting = false
        }
    }
}
