import AppKit
import Foundation

/// Manages the Ollama runtime that serves on-device models: detection, one-click install, start,
/// model download with progress, deletion and warm-up. Talks to Ollama only on 127.0.0.1:11434.
@MainActor
final class OllamaRuntime: ObservableObject {
    static let shared = OllamaRuntime()

    enum State: Equatable {
        case checking
        case notInstalled
        case stopped
        case running(version: String)
        case installing(String)
        case failed(String)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    struct InstalledModel: Identifiable, Equatable, Sendable {
        var id: String { name }
        let name: String
        let sizeGB: Double
    }

    struct PullProgress: Equatable {
        let tag: String
        var status: String
        var fraction: Double?
    }

    nonisolated static let apiBase = URL(string: "http://127.0.0.1:11434")!
    nonisolated static let downloadURL = URL(string: "https://ollama.com/download/Ollama.dmg")!

    @Published private(set) var state: State = .checking
    @Published private(set) var installedModels: [InstalledModel] = []
    @Published private(set) var pull: PullProgress?
    @Published private(set) var lastError: String?

    private var pullTask: Task<Void, Never>?

    // MARK: - Detection

    nonisolated static var appBundleCandidates: [URL] {
        [
            URL(fileURLWithPath: "/Applications/Ollama.app"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Ollama.app"),
        ]
    }

    nonisolated static func installedAppBundle() -> URL? {
        appBundleCandidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    nonisolated static func cliBinary() -> URL? {
        if let bundle = installedAppBundle() {
            let embedded = bundle.appendingPathComponent("Contents/Resources/ollama")
            if FileManager.default.isExecutableFile(atPath: embedded.path) { return embedded }
        }
        return ProcessRunner.which("ollama")
    }

    func refresh() async {
        if let version = await Self.serverVersion() {
            state = .running(version: version)
            await refreshInstalledModels()
        } else if Self.installedAppBundle() != nil || Self.cliBinary() != nil {
            state = .stopped
        } else {
            state = .notInstalled
        }
    }

    nonisolated static func serverVersion() async -> String? {
        var request = URLRequest(url: apiBase.appendingPathComponent("api/version"), timeoutInterval: 1.5)
        request.httpMethod = "GET"
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return json["version"] as? String ?? "unknown"
    }

    func refreshInstalledModels() async {
        guard let (data, _) = try? await URLSession.shared.data(from: Self.apiBase.appendingPathComponent("api/tags")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]]
        else {
            return
        }
        installedModels = models.compactMap { item in
            guard let name = item["name"] as? String else { return nil }
            let bytes = (item["size"] as? NSNumber)?.doubleValue ?? 0
            return InstalledModel(name: name, sizeGB: bytes / 1_073_741_824)
        }
        .sorted { $0.name < $1.name }
    }

    func isInstalled(_ tag: String) -> Bool {
        installedModels.contains { $0.name == tag || $0.name == "\(tag):latest" }
    }

    // MARK: - Install & Start

    /// Downloads the official Ollama.dmg, verifies its Developer ID signature, and copies Ollama.app
    /// to /Applications (or ~/Applications when /Applications is not writable).
    func installRuntime() async throws {
        state = .installing("Downloading Ollama…")
        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("opticcue-ollama-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let dmg = workDir.appendingPathComponent("Ollama.dmg")
        try await FileDownloader.download(Self.downloadURL, to: dmg) { [weak self] fraction in
            Task { @MainActor in
                self?.state = .installing("Downloading Ollama… \(Int(fraction * 100))%")
            }
        }

        state = .installing("Verifying and installing…")
        let mountPoint = workDir.appendingPathComponent("mnt")
        let hdiutil = URL(fileURLWithPath: "/usr/bin/hdiutil")
        let attach = try await ProcessRunner.run(
            hdiutil,
            arguments: ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mountPoint.path, dmg.path],
            timeout: 120
        )
        guard attach.exitCode == 0 else { throw RuntimeError.install("Could not open the Ollama disk image") }
        defer {
            Task.detached {
                _ = try? await ProcessRunner.run(hdiutil, arguments: ["detach", "-force", mountPoint.path], timeout: 60)
            }
        }

        let sourceApp = mountPoint.appendingPathComponent("Ollama.app")
        guard FileManager.default.fileExists(atPath: sourceApp.path) else {
            throw RuntimeError.install("Ollama.app not found in the download")
        }
        try await Self.verifyDeveloperIDSignature(of: sourceApp)

        let ditto = URL(fileURLWithPath: "/usr/bin/ditto")
        var destination = URL(fileURLWithPath: "/Applications/Ollama.app")
        if !FileManager.default.isWritableFile(atPath: "/Applications") {
            let userApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
            try FileManager.default.createDirectory(at: userApps, withIntermediateDirectories: true)
            destination = userApps.appendingPathComponent("Ollama.app")
        }
        let copy = try await ProcessRunner.run(ditto, arguments: [sourceApp.path, destination.path], timeout: 300)
        guard copy.exitCode == 0 else { throw RuntimeError.install(copy.stderrString) }
        DiagnosticLog.shared.record("Local AI: installed Ollama to \(destination.path)")
        state = .stopped
    }

    private nonisolated static func verifyDeveloperIDSignature(of app: URL) async throws {
        let codesign = URL(fileURLWithPath: "/usr/bin/codesign")
        let verify = try await ProcessRunner.run(codesign, arguments: ["--verify", "--deep", "--strict", app.path], timeout: 120)
        guard verify.exitCode == 0 else { throw RuntimeError.install("Ollama's code signature did not verify") }
        let details = try await ProcessRunner.run(codesign, arguments: ["-dv", "--verbose=2", app.path], timeout: 60)
        guard details.stderrString.contains("Authority=Developer ID Application") else {
            throw RuntimeError.install("Ollama is not signed with an Apple Developer ID")
        }
    }

    /// Starts the server hidden in the background (Ollama.app keeps it alive across OpticCue restarts).
    func startRuntime() async throws {
        if await Self.serverVersion() != nil {
            await refresh()
            return
        }
        state = .installing("Starting Ollama…")
        if let bundle = Self.installedAppBundle() {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            configuration.hides = true
            configuration.addsToRecentItems = false
            _ = try? await NSWorkspace.shared.openApplication(at: bundle, configuration: configuration)
        } else if let cli = Self.cliBinary() {
            let process = Process()
            process.executableURL = cli
            process.arguments = ["serve"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
        } else {
            throw RuntimeError.notInstalled
        }

        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(500))
            if await Self.serverVersion() != nil {
                await refresh()
                return
            }
        }
        state = .failed("Ollama did not start")
        throw RuntimeError.startTimeout
    }

    // MARK: - Models

    /// Streams `/api/pull` so the UI shows real download progress.
    func pullModel(_ tag: String) async throws {
        pull = PullProgress(tag: tag, status: "Preparing download…", fraction: nil)
        defer { pull = nil }

        var request = URLRequest(url: Self.apiBase.appendingPathComponent("api/pull"))
        request.httpMethod = "POST"
        request.timeoutInterval = 60 * 60 * 3
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": tag, "stream": true])

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw RuntimeError.pull("Ollama refused the download")
        }
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard let data = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                continue
            }
            if let error = json["error"] as? String {
                throw RuntimeError.pull(error)
            }
            let status = json["status"] as? String ?? ""
            var fraction: Double?
            if let total = (json["total"] as? NSNumber)?.doubleValue, total > 0,
               let completed = (json["completed"] as? NSNumber)?.doubleValue {
                fraction = completed / total
            }
            pull = PullProgress(tag: tag, status: Self.friendlyPullStatus(status, fraction: fraction), fraction: fraction)
            if status == "success" { break }
        }
        await refreshInstalledModels()
    }

    func cancelPull() {
        pullTask?.cancel()
        pullTask = nil
        pull = nil
    }

    func deleteModel(_ tag: String) async throws {
        var request = URLRequest(url: Self.apiBase.appendingPathComponent("api/delete"))
        request.httpMethod = "DELETE"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["model": tag])
        _ = try await URLSession.shared.data(for: request)
        await refreshInstalledModels()
    }

    /// Loads the model into memory now and keeps it resident, so the first quiz answer is not slowed by loading.
    func warmUp(_ tag: String) async {
        var request = URLRequest(url: Self.apiBase.appendingPathComponent("api/generate"), timeoutInterval: 180)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["model": tag, "keep_alive": "30m", "prompt": ""])
        _ = try? await URLSession.shared.data(for: request)
    }

    /// The single-click path: install the runtime if needed, start it, download the model and warm it up.
    func oneClickSetup(tag: String, appState: AppState) {
        guard pullTask == nil else { return }
        lastError = nil
        pullTask = Task { [weak self] in
            guard let self else { return }
            defer { self.pullTask = nil }
            do {
                await self.refresh()
                if self.state == .notInstalled {
                    try await self.installRuntime()
                }
                if !self.state.isRunning {
                    try await self.startRuntime()
                }
                if !self.isInstalled(tag) {
                    try await self.pullModel(tag)
                }
                appState.localModelName = tag
                if appState.hybridMode == .apiOnly {
                    appState.hybridMode = .smartFusion
                }
                self.pull = PullProgress(tag: tag, status: "Loading into memory…", fraction: nil)
                await self.warmUp(tag)
                self.pull = nil
                DiagnosticLog.shared.record("Local AI: \(tag) ready")
            } catch is CancellationError {
                self.pull = nil
            } catch {
                self.lastError = error.localizedDescription
                self.pull = nil
                await self.refresh()
                if case .installing = self.state {
                    self.state = .failed(error.localizedDescription)
                }
            }
        }
    }

    private static func friendlyPullStatus(_ status: String, fraction: Double?) -> String {
        if status.hasPrefix("pulling"), let fraction {
            return "Downloading… \(Int(fraction * 100))%"
        }
        switch status {
        case "pulling manifest": return "Fetching model info…"
        case "verifying sha256 digest": return "Verifying download…"
        case "writing manifest": return "Finishing…"
        case "success": return "Installed"
        default: return status.capitalized
        }
    }

    enum RuntimeError: LocalizedError {
        case notInstalled
        case startTimeout
        case install(String)
        case pull(String)

        var errorDescription: String? {
            switch self {
            case .notInstalled: return "Ollama is not installed"
            case .startTimeout: return "Ollama did not start within 30 seconds"
            case .install(let detail): return "Ollama install failed: \(detail)"
            case .pull(let detail): return "Model download failed: \(detail)"
            }
        }
    }
}

/// URLSession download with byte progress, bridged to async/await.
final class FileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<Void, Error>?

    private init(destination: URL, onProgress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    static func download(_ url: URL, to destination: URL, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        let downloader = FileDownloader(destination: destination, onProgress: onProgress)
        let session = URLSession(configuration: .default, delegate: downloader, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            downloader.continuation = continuation
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw URLError(.badServerResponse)
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
            continuation?.resume()
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            continuation?.resume(throwing: error)
            continuation = nil
        }
    }
}
