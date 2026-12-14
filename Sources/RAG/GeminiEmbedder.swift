import Accelerate
import Foundation

/// Gemini `gemini-embedding-001` client (direct HTTPS with the user's own key) plus vDSP cosine helpers.
enum GeminiEmbedder {
    static let model = "gemini-embedding-001"
    static let dimension = 768
    static let batchSize = 100
    static let maxInputCharacters = 7000
    static let defaultBaseURL = "https://generativelanguage.googleapis.com/v1beta"

    enum TaskType: String {
        case document = "RETRIEVAL_DOCUMENT"
        case query = "RETRIEVAL_QUERY"
    }

    enum EmbedError: LocalizedError {
        case http(Int, String)
        case malformed

        var errorDescription: String? {
            switch self {
            case .http(let status, let message):
                return "Embedding request failed (\(status)): \(message)"
            case .malformed:
                return "Embedding response was malformed"
            }
        }
    }

    static func embed(
        _ texts: [String],
        taskType: TaskType,
        apiKey: String,
        timeout: TimeInterval = 30
    ) async throws -> [[Float]] {
        var vectors: [[Float]] = []
        vectors.reserveCapacity(texts.count)
        var start = 0
        while start < texts.count {
            try Task.checkCancellation()
            let end = min(start + batchSize, texts.count)
            let batch = try await embedBatch(Array(texts[start..<end]), taskType: taskType, apiKey: apiKey, timeout: timeout)
            vectors.append(contentsOf: batch)
            start = end
        }
        return vectors
    }

    private static func embedBatch(
        _ texts: [String],
        taskType: TaskType,
        apiKey: String,
        timeout: TimeInterval
    ) async throws -> [[Float]] {
        guard let url = URL(string: "\(defaultBaseURL)/models/\(model):batchEmbedContents") else {
            throw EmbedError.malformed
        }
        let requests: [[String: Any]] = texts.map { text in
            [
                "model": "models/\(model)",
                "content": ["parts": [["text": String(text.prefix(maxInputCharacters))]]],
                "taskType": taskType.rawValue,
                "outputDimensionality": dimension,
            ]
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["requests": requests])

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])
                .flatMap { ($0["error"] as? [String: Any])?["message"] as? String }
                ?? HTTPURLResponse.localizedString(forStatusCode: status)
            throw EmbedError.http(status, message)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let embeddings = json["embeddings"] as? [[String: Any]],
              embeddings.count == texts.count
        else {
            throw EmbedError.malformed
        }
        return try embeddings.map { item in
            guard let values = item["values"] as? [Double], !values.isEmpty else {
                throw EmbedError.malformed
            }
            return normalized(values.map(Float.init))
        }
    }

    /// L2-normalizes so a dot product equals cosine similarity (truncated 768-d vectors are not unit length).
    static func normalized(_ vector: [Float]) -> [Float] {
        var norm: Float = 0
        vDSP_svesq(vector, 1, &norm, vDSP_Length(vector.count))
        norm = sqrt(norm)
        guard norm > 0 else { return vector }
        var divisor = norm
        var result = [Float](repeating: 0, count: vector.count)
        vDSP_vsdiv(vector, 1, &divisor, &result, 1, vDSP_Length(vector.count))
        return result
    }

    static func dot(_ lhs: [Float], _ rhs: [Float]) -> Float {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return 0 }
        var result: Float = 0
        vDSP_dotpr(lhs, 1, rhs, 1, &result, vDSP_Length(lhs.count))
        return result
    }
}
