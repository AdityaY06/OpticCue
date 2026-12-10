import CoreGraphics
import CryptoKit
import Foundation
import os

final class AnswerCache: @unchecked Sendable {
    struct CachedAnswer: Sendable, Equatable {
        let solvedMode: LLMClient.SolvedQuestionMode
        let selectedOptions: [String]
        let selectedLineIDs: [Int]
        let fallbackHighlightRects: [CGRect]
        let inputText: String?
        let inputBoxRect: CGRect?
        let confidence: Double
        let mode: LLMClient.ResolvedGroundingMode
    }

    private struct Storage {
        var entries: [String: CachedAnswer] = [:]
        var accessOrder: [String] = [] // Oldest at index 0, most-recently-used at end
    }

    static let shared = AnswerCache(capacity: 100)

    let capacity: Int
    private let lock = OSAllocatedUnfairLock<Storage>(initialState: Storage())

    init(capacity: Int = 100) {
        self.capacity = max(1, capacity)
    }

    var count: Int {
        lock.withLock { $0.entries.count }
    }

    static func normalizeOCRText(_ lines: [OCRLine]) -> String {
        normalizeOCRText(lines.map(\.text).joined(separator: " "))
    }

    static func normalizeOCRText(_ raw: String) -> String {
        raw
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    static func sha256Hex(for normalizedText: String) -> String {
        let digest = SHA256.hash(data: Data(normalizedText.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func questionHash(from lines: [OCRLine]) -> String? {
        let normalized = normalizeOCRText(lines)
        guard !normalized.isEmpty else { return nil }
        return sha256Hex(for: normalized)
    }

    func get(forKey key: String) -> CachedAnswer? {
        lock.withLock { state in
            guard let value = state.entries[key] else {
                return nil
            }
            if let existingIndex = state.accessOrder.firstIndex(of: key) {
                state.accessOrder.remove(at: existingIndex)
            }
            state.accessOrder.append(key)
            return value
        }
    }

    func set(_ value: CachedAnswer, forKey key: String) {
        lock.withLock { state in
            state.entries[key] = value
            if let existingIndex = state.accessOrder.firstIndex(of: key) {
                state.accessOrder.remove(at: existingIndex)
            }
            state.accessOrder.append(key)

            while state.accessOrder.count > capacity {
                let evictedKey = state.accessOrder.removeFirst()
                state.entries.removeValue(forKey: evictedKey)
            }
        }
    }

    func clear() {
        lock.withLock { state in
            state.entries.removeAll()
            state.accessOrder.removeAll()
        }
    }

    func resolveGroundingResult(
        forKey key: String,
        currentOCRLines: [OCRLine],
        fullRowHighlight: Bool
    ) -> LLMClient.GroundingResult? {
        guard let cached = get(forKey: key) else {
            return nil
        }

        let rects: [CGRect]
        if !currentOCRLines.isEmpty && !cached.selectedLineIDs.isEmpty {
            let recomputed = LLMClient.buildTopLeftHighlightRects(
                from: currentOCRLines,
                selectedLineIDs: cached.selectedLineIDs,
                selectedOptions: cached.selectedOptions,
                fullRowHighlight: fullRowHighlight
            )
            rects = recomputed.isEmpty ? cached.fallbackHighlightRects : recomputed
        } else {
            rects = cached.fallbackHighlightRects
        }

        return LLMClient.GroundingResult(
            solvedMode: cached.solvedMode,
            selectedOptions: cached.selectedOptions,
            highlightRects: rects,
            inputText: cached.inputText,
            inputBoxRect: cached.inputBoxRect,
            confidence: cached.confidence,
            mode: cached.mode
        )
    }
}
