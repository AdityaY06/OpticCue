import CryptoKit
import Foundation

/// Bridge to the bundled `docs2md` converter (PyMuPDF + python-pptx) used for PDF and PowerPoint reading.
/// It runs in a private virtualenv under `~/Library/Application Support/OpticCue/docs2md/`, created on first use.
/// When Python is unavailable the Knowledge Base falls back to the native PDFKit + Vision parser.
enum Docs2MDBridge {
    enum BridgeError: LocalizedError {
        case notBundled
        case noPython
        case setupFailed(String)
        case conversionFailed(String)

        var errorDescription: String? {
            switch self {
            case .notBundled:
                return "docs2md is missing from the app bundle"
            case .noPython:
                return "docs2md needs Python 3.10+ (install with `brew install python` or `brew install uv`)"
            case .setupFailed(let detail):
                return "docs2md setup failed: \(detail)"
            case .conversionFailed(let detail):
                return "docs2md could not convert the file: \(detail)"
            }
        }
    }

    struct Conversion: Sendable {
        let markdown: String
        let units: Int
        let ocrPages: Int
        let warnings: [String]
        /// 1-based PDF pages docs2md flagged as images it could not read (no Tesseract).
        let unreadImagePages: [Int]
    }

    static let pdfExtensions: Set<String> = ["pdf"]
    static let slideExtensions: Set<String> = ["pptx", "pptm", "ppsx"]

    static var bundledFolder: URL? {
        Bundle.main.url(forResource: "docs2md", withExtension: nil)
    }

    static var scriptURL: URL? { bundledFolder?.appendingPathComponent("docs2md.py") }
    static var requirementsURL: URL? { bundledFolder?.appendingPathComponent("requirements.txt") }

    static func supportDirectory() throws -> URL {
        let dir = try SecureFileIO.appSupportDirectory(createIfNeeded: true).appendingPathComponent("docs2md", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var venvPython: URL? {
        try? supportDirectory().appendingPathComponent("venv/bin/python")
    }

    private static func requirementsStamp() -> String? {
        guard let url = requirementsURL, let data = try? Data(contentsOf: url) else { return nil }
        let digest = SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
        return ".req-\(digest)"
    }

    /// True once the virtualenv exists with the bundled requirements installed.
    static var isReady: Bool {
        guard let python = venvPython, FileManager.default.isExecutableFile(atPath: python.path),
              let stamp = requirementsStamp(),
              let dir = try? supportDirectory()
        else {
            return false
        }
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent("venv/\(stamp)").path)
    }

    static var hasTesseract: Bool { ProcessRunner.which("tesseract") != nil }

    /// A Python 3.10+ interpreter (or uv) usable to build the virtualenv. `/usr/bin/python3` is only used when
    /// developer tools are installed, because otherwise it opens the Command Line Tools installer.
    static func bootstrapTool() -> (uv: URL?, python: URL?) {
        if let uv = ProcessRunner.which("uv") {
            return (uv, nil)
        }
        let candidates = [
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3",
            "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return (nil, URL(fileURLWithPath: path))
        }
        if FileManager.default.fileExists(atPath: "/Library/Developer/CommandLineTools/usr/bin/python3")
            || FileManager.default.fileExists(atPath: "/Applications/Xcode.app/Contents/Developer/usr/bin/python3") {
            return (nil, URL(fileURLWithPath: "/usr/bin/python3"))
        }
        return (nil, nil)
    }

    static var canSetUp: Bool {
        let tool = bootstrapTool()
        return scriptURL != nil && (tool.uv != nil || tool.python != nil)
    }

    /// Creates the private virtualenv and installs PyMuPDF + python-pptx (about a minute, once).
    static func setUp() async throws {
        guard let requirements = requirementsURL, let stamp = requirementsStamp() else { throw BridgeError.notBundled }
        let tool = bootstrapTool()
        let dir = try supportDirectory()
        let venv = dir.appendingPathComponent("venv", isDirectory: true)
        try? FileManager.default.removeItem(at: venv)

        if let uv = tool.uv {
            let create = try await ProcessRunner.run(uv, arguments: ["venv", "-q", "--python", "3.12", venv.path], timeout: 300)
            guard create.exitCode == 0 else { throw BridgeError.setupFailed(create.stderrString.suffix(300).description) }
            let install = try await ProcessRunner.run(
                uv,
                arguments: ["pip", "install", "-q", "--python", venv.appendingPathComponent("bin/python").path, "-r", requirements.path],
                timeout: 600
            )
            guard install.exitCode == 0 else { throw BridgeError.setupFailed(install.stderrString.suffix(300).description) }
        } else if let python = tool.python {
            let create = try await ProcessRunner.run(python, arguments: ["-m", "venv", venv.path], timeout: 300)
            guard create.exitCode == 0 else { throw BridgeError.setupFailed(create.stderrString.suffix(300).description) }
            let pip = venv.appendingPathComponent("bin/pip")
            let install = try await ProcessRunner.run(pip, arguments: ["install", "-q", "-r", requirements.path], timeout: 600)
            guard install.exitCode == 0 else { throw BridgeError.setupFailed(install.stderrString.suffix(300).description) }
        } else {
            throw BridgeError.noPython
        }
        FileManager.default.createFile(atPath: venv.appendingPathComponent(stamp).path, contents: Data())
    }

    /// Converts one PDF / PowerPoint to docs2md Markdown (single process, cached by docs2md itself).
    static func convert(_ file: URL) async throws -> Conversion {
        guard let script = scriptURL, let python = venvPython else { throw BridgeError.notBundled }
        let dir = try supportDirectory()
        let reportURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("opticcue-docs2md-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: reportURL) }

        var arguments = [
            "-I", script.path, file.path,
            "-o", "-", "-q",
            "--workers", "1",
            "--cache-dir", dir.appendingPathComponent("cache").path,
            "--report", reportURL.path,
        ]
        if hasTesseract {
            arguments.append("--ocr")
        }
        let result = try await ProcessRunner.run(python, arguments: arguments, timeout: 600)
        // 0 = ok, 3 = output written but the file failed / needs a password (details in the report).
        guard result.exitCode == 0 || result.exitCode == 3 else {
            let detail = result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            throw BridgeError.conversionFailed(detail.isEmpty ? "exit \(result.exitCode)" : String(detail.suffix(300)))
        }

        var units = 0
        var ocrPages = 0
        var warnings: [String] = []
        if let data = try? Data(contentsOf: reportURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let files = json["files"] as? [[String: Any]],
           let first = files.first {
            units = first["units"] as? Int ?? 0
            ocrPages = first["ocr_pages"] as? Int ?? 0
            warnings = first["warnings"] as? [String] ?? []
            if let status = first["status"] as? String, status == "failed" || status == "password_required" {
                throw BridgeError.conversionFailed(status == "password_required" ? "password protected" : (warnings.first ?? "failed"))
            }
        }
        let unread = warnings.compactMap { warning -> Int? in
            guard warning.contains("re-run with --ocr"), warning.hasPrefix("p") else { return nil }
            return Int(warning.dropFirst().prefix { $0.isNumber })
        }
        return Conversion(markdown: result.stdoutString, units: units, ocrPages: ocrPages, warnings: warnings, unreadImagePages: unread)
    }

    /// Splits docs2md's stable layout into page/slide sections with heading breadcrumbs.
    /// Skips front matter, Contents, the per-file facts table, anchors, images and the Extraction report.
    static func sections(fromMarkdown markdown: String) -> [ParsedSection] {
        var sections: [ParsedSection] = []
        var buffer: [String] = []
        var page: Int?
        var slideTitle: String?
        var headings: [(level: Int, title: String)] = []
        var inBody = false
        var inFrontMatter = false

        func flush() {
            let text = buffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            buffer.removeAll(keepingCapacity: true)
            guard inBody, !text.isEmpty, text != "_(OCR)_", !text.hasPrefix("_[No readable text") else { return }
            let crumbs = (slideTitle.map { [$0] } ?? []) + headings.map(\.title)
            let cleaned = text.replacingOccurrences(of: "_(OCR)_", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            sections.append(ParsedSection(text: cleaned, breadcrumb: crumbs.joined(separator: " › "), page: page))
        }

        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if index == 0 && trimmed == "---" {
                inFrontMatter = true
                continue
            }
            if inFrontMatter {
                if trimmed == "---" { inFrontMatter = false }
                continue
            }
            if trimmed.hasPrefix("<a id=") || trimmed.hasPrefix("![") || trimmed == "---" {
                continue
            }
            if trimmed.hasPrefix("## ") {
                flush()
                if trimmed == "## Extraction report" { break }
                // "## Contents" or a new file heading: wait for its first page/slide.
                inBody = false
                page = nil
                slideTitle = nil
                headings.removeAll()
                continue
            }
            if trimmed.hasPrefix("### ") {
                flush()
                let title = String(trimmed.dropFirst(4))
                if title.hasPrefix("Page "), let number = Int(title.dropFirst(5).prefix { $0.isNumber }) {
                    page = number
                    slideTitle = nil
                    inBody = true
                } else if title.hasPrefix("Slide "), let number = Int(title.dropFirst(6).prefix { $0.isNumber }) {
                    page = number
                    let parts = title.split(separator: ":", maxSplits: 1)
                    slideTitle = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : "Slide \(number)"
                    inBody = true
                }
                headings.removeAll()
                continue
            }
            if inBody, let heading = DocumentParser.atxHeading(trimmed), heading.level >= 4 {
                flush()
                headings.removeAll { $0.level >= heading.level }
                headings.append(heading)
                continue
            }
            if inBody {
                buffer.append(line)
            }
        }
        flush()
        return sections
    }
}
