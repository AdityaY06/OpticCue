import CryptoKit
import Darwin
import Foundation

enum SecureFileIO {
    enum StorageError: LocalizedError {
        case directoryUnavailable
        case fileWriteFailed(Int32)

        var errorDescription: String? {
            switch self {
            case .directoryUnavailable:
                return "Unable to locate Application Support directory"
            case .fileWriteFailed(let code):
                return "Failed to write secure file (\(String(cString: strerror(code))))"
            }
        }
    }

    static func appSupportDirectory(createIfNeeded: Bool) throws -> URL {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw StorageError.directoryUnavailable
        }

        let directory = appSupport.appendingPathComponent("OpticCue", isDirectory: true)
        if createIfNeeded {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int(0o700))]
            )
            try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: Int(0o700))],
                ofItemAtPath: directory.path
            )
        }
        return directory
    }

    static func writeAtomic0600(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        let tempURL = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp", isDirectory: false)
        let mode: mode_t = S_IRUSR | S_IWUSR // 0600

        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL, mode)
        guard fd >= 0 else {
            throw StorageError.fileWriteFailed(errno)
        }

        var writeSucceeded = false
        defer {
            close(fd)
            if !writeSucceeded {
                unlink(tempURL.path)
            }
        }

        try data.withUnsafeBytes { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            var remaining = buffer.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(fd, baseAddress.advanced(by: offset), remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw StorageError.fileWriteFailed(errno)
                }
                offset += written
                remaining -= written
            }
        }

        if fchmod(fd, mode) != 0 {
            throw StorageError.fileWriteFailed(errno)
        }

        if rename(tempURL.path, url.path) != 0 {
            throw StorageError.fileWriteFailed(errno)
        }
        writeSucceeded = true
    }
}

enum KeychainStore {
    enum StoreError: LocalizedError {
        case encodingFailed
        case encryptionFailed

        var errorDescription: String? {
            switch self {
            case .encodingFailed:
                return "Failed to encode credentials payload"
            case .encryptionFailed:
                return "Failed to encrypt API key"
            }
        }
    }

    private struct StoredCredentialsFile: Codable {
        let version: Int
        let salt: String
        var entries: [String: String]
    }

    private static let lock = NSLock()
    private static let appInfoTag = Data("com.sinofgreed.opticcue.credentials.v1".utf8)
    private static let obfuscationPepper = "OpticCue::SinOfGreed::LocalSecret::v1"

    static func save(_ value: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }

        let fileURL = try credentialsFileURL(createDirectoryIfNeeded: true)
        var store = loadStore(from: fileURL) ?? makeNewStore()
        guard let saltData = Data(base64Encoded: store.salt) else {
            throw StoreError.encodingFailed
        }

        let key = deriveKey(salt: saltData)
        guard let sealed = try? AES.GCM.seal(Data(value.utf8), using: key),
              let combined = sealed.combined
        else {
            throw StoreError.encryptionFailed
        }

        store.entries[account] = combined.base64EncodedString()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(store)
        try SecureFileIO.writeAtomic0600(data, to: fileURL)
    }

    static func read(account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }

        guard let fileURL = try? credentialsFileURL(createDirectoryIfNeeded: false),
              FileManager.default.fileExists(atPath: fileURL.path),
              let store = loadStore(from: fileURL),
              let saltData = Data(base64Encoded: store.salt),
              let encodedBox = store.entries[account],
              let combined = Data(base64Encoded: encodedBox),
              let box = try? AES.GCM.SealedBox(combined: combined)
        else {
            return nil
        }

        let key = deriveKey(salt: saltData)
        guard let plaintext = try? AES.GCM.open(box, using: key) else {
            return nil
        }
        return String(data: plaintext, encoding: .utf8)
    }

    static func delete(account: String) {
        lock.lock()
        defer { lock.unlock() }

        guard let fileURL = try? credentialsFileURL(createDirectoryIfNeeded: false),
              FileManager.default.fileExists(atPath: fileURL.path),
              var store = loadStore(from: fileURL)
        else {
            return
        }

        store.entries.removeValue(forKey: account)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(store) {
            try? SecureFileIO.writeAtomic0600(data, to: fileURL)
        }
    }

    // MARK: - Helpers

    private static func credentialsFileURL(createDirectoryIfNeeded: Bool) throws -> URL {
        let directory = try SecureFileIO.appSupportDirectory(createIfNeeded: createDirectoryIfNeeded)
        return directory.appendingPathComponent("credentials.json", isDirectory: false)
    }

    private static func makeNewStore() -> StoredCredentialsFile {
        let randomSalt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        return StoredCredentialsFile(
            version: 1,
            salt: randomSalt.base64EncodedString(),
            entries: [:]
        )
    }

    private static func loadStore(from url: URL) -> StoredCredentialsFile? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(StoredCredentialsFile.self, from: data)
    }

    private static func deriveKey(salt: Data) -> SymmetricKey {
        let material = "\(obfuscationPepper)::\(NSUserName())::\(NSHomeDirectory())"
        let inputKey = SymmetricKey(data: Data(material.utf8))
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: inputKey,
            salt: salt,
            info: appInfoTag,
            outputByteCount: 32
        )
    }
}
