import Foundation

/// Runs a child process off the main actor with a timeout, capturing stdout/stderr without pipe deadlocks.
enum ProcessRunner {
    struct Result: Sendable {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data

        var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
        var stderrString: String { String(decoding: stderr, as: UTF8.self) }
    }

    enum RunError: LocalizedError {
        case launchFailed(String)
        case timedOut(String)

        var errorDescription: String? {
            switch self {
            case .launchFailed(let detail):
                return "Could not start helper process: \(detail)"
            case .timedOut(let name):
                return "\(name) took too long and was stopped"
            }
        }
    }

    /// Homebrew and user tool folders first, so `tesseract`, `uv`, `ollama` are found from a GUI app.
    static var toolSearchPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
            .joined(separator: ":")
    }

    static func which(_ tool: String) -> URL? {
        for dir in toolSearchPath.split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent(tool)
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    static func run(
        _ executable: URL,
        arguments: [String],
        environment: [String: String] = [:],
        currentDirectory: URL? = nil,
        timeout: TimeInterval
    ) async throws -> Result {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = toolSearchPath
            for (key, value) in environment {
                env[key] = value
            }
            process.environment = env
            if let currentDirectory {
                process.currentDirectoryURL = currentDirectory
            }

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe
            process.standardInput = FileHandle.nullDevice

            let outBox = DataBox()
            let errBox = DataBox()
            outPipe.fileHandleForReading.readabilityHandler = { handle in outBox.append(handle.availableData) }
            errPipe.fileHandleForReading.readabilityHandler = { handle in errBox.append(handle.availableData) }

            do {
                try process.run()
            } catch {
                throw RunError.launchFailed(error.localizedDescription)
            }

            let deadline = Date().addingTimeInterval(timeout)
            while process.isRunning {
                if Task.isCancelled || Date() > deadline {
                    process.terminate()
                    try? await Task.sleep(for: .milliseconds(300))
                    if process.isRunning {
                        kill(process.processIdentifier, SIGKILL)
                    }
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    if Task.isCancelled { throw CancellationError() }
                    throw RunError.timedOut(executable.lastPathComponent)
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            process.waitUntilExit()
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            outBox.append(outPipe.fileHandleForReading.readDataToEndOfFile())
            errBox.append(errPipe.fileHandleForReading.readDataToEndOfFile())
            return Result(exitCode: process.terminationStatus, stdout: outBox.data, stderr: errBox.data)
        }.value
    }
}

/// Thread-safe byte accumulator for pipe readability handlers.
final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        storage.append(chunk)
        lock.unlock()
    }

    var data: Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
