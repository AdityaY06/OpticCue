import CoreGraphics
import Foundation
import PDFKit

struct ParsedSection: Sendable, Equatable {
    let text: String
    let breadcrumb: String
    let page: Int?
}

struct ParsedDocument: Sendable {
    let kind: KBDocument.Kind
    let sections: [ParsedSection]
    let pageCount: Int?
    let ocrPageCount: Int
    var engine: String? = nil
    var warnings: [String] = []
}

/// Turns PDFs (PDFKit text layer, Vision OCR for scanned pages) and Markdown (heading breadcrumbs)
/// into sections ready for chunking. Everything runs on-device.
enum DocumentParser {
    enum ParseError: LocalizedError {
        case unsupported(String)
        case unreadable(String)
        case empty(String)

        var errorDescription: String? {
            switch self {
            case .unsupported(let name):
                return "\(name): only .pdf, .pptx, .md and .txt files are supported"
            case .unreadable(let name):
                return "\(name): could not be opened (locked or damaged?)"
            case .empty(let name):
                return "\(name): no readable text found"
            }
        }
    }

    static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd"]
    static let plainTextExtensions: Set<String> = ["txt", "text"]
    static let supportedExtensions: Set<String> = markdownExtensions
        .union(plainTextExtensions)
        .union(Docs2MDBridge.pdfExtensions)
        .union(Docs2MDBridge.slideExtensions)
    /// A page whose text layer has fewer non-space characters than this is treated as scanned.
    static let scannedPageCharacterThreshold = 40

    static func parse(url: URL) async throws -> ParsedDocument {
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else {
            throw ParseError.unsupported(name)
        }

        let document: ParsedDocument
        if Docs2MDBridge.slideExtensions.contains(ext) {
            guard Docs2MDBridge.isReady else {
                throw ParseError.unsupported("\(name) (PowerPoint needs the docs2md engine — set it up in Knowledge Base)")
            }
            document = try await parseWithDocs2MD(url: url, kind: .slides)
        } else if ext == "pdf" {
            if Docs2MDBridge.isReady {
                do {
                    document = try await parseWithDocs2MD(url: url, kind: .pdf)
                } catch {
                    // Native PDFKit + Vision parser keeps imports working if docs2md trips on a file.
                    var native = try await parsePDF(url: url)
                    native.warnings.append("docs2md failed (\(error.localizedDescription)); used native parser")
                    document = native
                }
            } else {
                document = try await parsePDF(url: url)
            }
        } else {
            guard let data = try? Data(contentsOf: url),
                  let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
            else {
                throw ParseError.unreadable(name)
            }
            // Plain text goes through the same parser: no headings means one breadcrumb-less section per file.
            let kind: KBDocument.Kind = plainTextExtensions.contains(ext) ? .text : .markdown
            document = ParsedDocument(kind: kind, sections: parseMarkdown(text), pageCount: nil, ocrPageCount: 0)
        }

        guard document.sections.contains(where: { !$0.text.isEmpty }) else {
            throw ParseError.empty(name)
        }
        return document
    }

    // MARK: - Markdown

    /// Splits Markdown at ATX headings (`#`..`######`), giving each block a breadcrumb such as
    /// `Unit 2 › Enzymes › Inhibition`. Headings inside fenced code blocks are ignored.
    static func parseMarkdown(_ text: String) -> [ParsedSection] {
        var sections: [ParsedSection] = []
        var headingStack: [(level: Int, title: String)] = []
        var buffer: [String] = []
        var inFence = false

        func flush() {
            let body = buffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                sections.append(ParsedSection(
                    text: body,
                    breadcrumb: headingStack.map(\.title).joined(separator: " › "),
                    page: nil
                ))
            }
            buffer.removeAll(keepingCapacity: true)
        }

        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        // Drop YAML front matter.
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---",
           let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            lines.removeSubrange(0...end)
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                buffer.append(line)
                continue
            }
            if !inFence, let heading = atxHeading(trimmed) {
                flush()
                headingStack.removeAll { $0.level >= heading.level }
                headingStack.append(heading)
                continue
            }
            buffer.append(line)
        }
        flush()
        return sections
    }

    static func atxHeading(_ line: String) -> (level: Int, title: String)? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return nil }
        let rest = line.dropFirst(hashes)
        guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
        var title = rest.trimmingCharacters(in: .whitespaces)
        while title.hasSuffix("#") {
            title.removeLast()
        }
        title = title.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }
        return (hashes, title)
    }

    // MARK: - docs2md (PyMuPDF / python-pptx)

    private static func parseWithDocs2MD(url: URL, kind: KBDocument.Kind) async throws -> ParsedDocument {
        let conversion = try await Docs2MDBridge.convert(url)
        var sections = Docs2MDBridge.sections(fromMarkdown: conversion.markdown)
        var ocrPages = conversion.ocrPages

        // Pages docs2md could not read (scans without Tesseract): OCR them on-device with Apple Vision.
        if kind == .pdf, !conversion.unreadImagePages.isEmpty, let pdf = PDFDocument(url: url) {
            let outline = outlineBreadcrumbs(for: pdf)
            for pageNumber in conversion.unreadImagePages {
                try Task.checkCancellation()
                guard let page = pdf.page(at: pageNumber - 1), let image = render(page: page) else { continue }
                let lines = (try? await VisionOCRService.recognizeLines(in: image)) ?? []
                let text = normalizePDFText(lines.map(\.text).joined(separator: "\n"))
                guard !text.isEmpty else { continue }
                sections.removeAll { $0.page == pageNumber }
                sections.append(ParsedSection(text: text, breadcrumb: outline[pageNumber - 1] ?? "", page: pageNumber))
                ocrPages += 1
            }
            sections.sort { ($0.page ?? 0) < ($1.page ?? 0) }
        }

        return ParsedDocument(
            kind: kind,
            sections: sections,
            pageCount: conversion.units > 0 ? conversion.units : sections.compactMap(\.page).max(),
            ocrPageCount: ocrPages,
            engine: "docs2md",
            warnings: conversion.warnings.filter { !$0.contains("re-run with --ocr") }
        )
    }

    // MARK: - PDF (native fallback)

    private static func parsePDF(url: URL) async throws -> ParsedDocument {
        let name = url.lastPathComponent
        guard let pdf = PDFDocument(url: url), !pdf.isLocked else {
            throw ParseError.unreadable(name)
        }

        let pageCount = pdf.pageCount
        let outline = outlineBreadcrumbs(for: pdf)
        var sections: [ParsedSection] = []
        var ocrPages = 0

        for index in 0..<pageCount {
            try Task.checkCancellation()
            guard let page = pdf.page(at: index) else { continue }
            var text = page.string ?? ""
            let visible = text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.count
            if visible < scannedPageCharacterThreshold, let image = render(page: page) {
                let lines = (try? await VisionOCRService.recognizeLines(in: image)) ?? []
                let ocrText = lines.map(\.text).joined(separator: "\n")
                if ocrText.count > text.count {
                    text = ocrText
                    ocrPages += 1
                }
            }
            let cleaned = normalizePDFText(text)
            guard !cleaned.isEmpty else { continue }
            sections.append(ParsedSection(text: cleaned, breadcrumb: outline[index] ?? "", page: index + 1))
        }

        return ParsedDocument(kind: .pdf, sections: sections, pageCount: pageCount, ocrPageCount: ocrPages, engine: "native")
    }

    /// Re-joins hyphenated line breaks and collapses single newlines inside paragraphs.
    static func normalizePDFText(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\r", with: "\n")
        text = text.replacingOccurrences(of: "-\n", with: "")
        let paragraphs = text.components(separatedBy: "\n\n").map { paragraph in
            paragraph
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .joined(separator: " ")
        }
        return paragraphs
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Renders a page at ~2x for OCR (longest edge capped at 2200 px).
    private static func render(page: PDFPage) -> CGImage? {
        guard let cgPage = page.pageRef else { return nil }
        let box = cgPage.getBoxRect(.mediaBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let scale = min(2.0, 2200 / max(box.width, box.height))
        let width = Int(box.width * scale)
        let height = Int(box.height * scale)
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -box.minX, y: -box.minY)
        context.drawPDFPage(cgPage)
        return context.makeImage()
    }

    /// Maps each page index to the deepest outline (bookmark) path that starts on or before it.
    private static func outlineBreadcrumbs(for pdf: PDFDocument) -> [Int: String] {
        guard let root = pdf.outlineRoot else { return [:] }
        var starts: [(page: Int, path: [String])] = []

        func walk(_ item: PDFOutline, path: [String], depth: Int) {
            guard depth < 6 else { return }
            for childIndex in 0..<item.numberOfChildren {
                guard let child = item.child(at: childIndex) else { continue }
                let label = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let childPath = label.isEmpty ? path : path + [label]
                if let page = child.destination?.page {
                    let index = pdf.index(for: page)
                    if index != NSNotFound {
                        starts.append((index, childPath))
                    }
                }
                walk(child, path: childPath, depth: depth + 1)
            }
        }
        walk(root, path: [], depth: 0)
        guard !starts.isEmpty else { return [:] }

        let ordered = starts.enumerated()
            .sorted { lhs, rhs in
                lhs.element.page == rhs.element.page ? lhs.offset < rhs.offset : lhs.element.page < rhs.element.page
            }
            .map(\.element)
        var map: [Int: String] = [:]
        var cursor = 0
        var current: [String] = []
        for pageIndex in 0..<pdf.pageCount {
            while cursor < ordered.count && ordered[cursor].page <= pageIndex {
                current = ordered[cursor].path
                cursor += 1
            }
            if !current.isEmpty {
                map[pageIndex] = current.joined(separator: " › ")
            }
        }
        return map
    }
}
