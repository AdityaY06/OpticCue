import Foundation

/// On-disk layout under `~/Library/Application Support/OpticCue/KnowledgeBase/` (0700 dir, 0600 files):
///   manifest.json          – [KBDocument]
///   <docID>.chunks.json    – [KBChunk]
///   <docID>.f32            – row-major Float32 vectors (chunkCount × dimension), only when embedded
enum KnowledgeBaseStore {
    private struct Manifest: Codable {
        var version: Int
        var documents: [KBDocument]
    }

    static func directory(create: Bool) throws -> URL {
        let base = try SecureFileIO.appSupportDirectory(createIfNeeded: create)
        let dir = base.appendingPathComponent("KnowledgeBase", isDirectory: true)
        if create {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int(0o700))]
            )
        }
        return dir
    }

    static func loadDocuments() -> [KBDocument] {
        guard let dir = try? directory(create: false),
              let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json"))
        else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(Manifest.self, from: data))?.documents ?? []
    }

    static func saveDocuments(_ documents: [KBDocument]) throws {
        let dir = try directory(create: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Manifest(version: 1, documents: documents))
        try SecureFileIO.writeAtomic0600(data, to: dir.appendingPathComponent("manifest.json"))
    }

    static func loadChunks(for id: UUID) -> [KBChunk] {
        guard let dir = try? directory(create: false),
              let data = try? Data(contentsOf: dir.appendingPathComponent("\(id.uuidString).chunks.json"))
        else {
            return []
        }
        return (try? JSONDecoder().decode([KBChunk].self, from: data)) ?? []
    }

    static func saveChunks(_ chunks: [KBChunk], for id: UUID) throws {
        let dir = try directory(create: true)
        let data = try JSONEncoder().encode(chunks)
        try SecureFileIO.writeAtomic0600(data, to: dir.appendingPathComponent("\(id.uuidString).chunks.json"))
    }

    static func loadVectors(for id: UUID, dimension: Int, count: Int) -> [[Float]]? {
        guard dimension > 0, count > 0,
              let dir = try? directory(create: false),
              let data = try? Data(contentsOf: dir.appendingPathComponent("\(id.uuidString).f32")),
              data.count == dimension * count * MemoryLayout<Float>.size
        else {
            return nil
        }
        let flat: [Float] = data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self))
        }
        return (0..<count).map { row in
            Array(flat[(row * dimension)..<((row + 1) * dimension)])
        }
    }

    static func saveVectors(_ vectors: [[Float]], for id: UUID) throws {
        let dir = try directory(create: true)
        var flat: [Float] = []
        flat.reserveCapacity(vectors.reduce(0) { $0 + $1.count })
        for vector in vectors {
            flat.append(contentsOf: vector)
        }
        let data = flat.withUnsafeBufferPointer { Data(buffer: $0) }
        try SecureFileIO.writeAtomic0600(data, to: dir.appendingPathComponent("\(id.uuidString).f32"))
    }

    static func deleteFiles(for id: UUID) {
        guard let dir = try? directory(create: false) else { return }
        for suffix in ["chunks.json", "f32"] {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(id.uuidString).\(suffix)"))
        }
    }
}
