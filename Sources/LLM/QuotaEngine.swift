import CryptoKit
import Foundation
import SwiftUI

@MainActor
final class QuotaEngine: ObservableObject {
    struct SlotQuotaState: Codable, Sendable, Equatable, Identifiable {
        let id: UUID
        var slotName: String
        var provider: AppState.Provider
        var modelName: String
        var keyFingerprint: String
        var requestsUsed: Int
        var inputTokens: Int
        var outputTokens: Int
        var estimatedCostUSD: Double
        var serverRemainingRequests: Int?
        var serverLimitRequests: Int?
        var serverRemainingTokens: Int?
        var serverRemainingCreditsUSD: Double?
        var serverLimitCreditsUSD: Double?
        var openRouterUsageDailyUSD: Double?
        var openRouterLimitReset: String?
        var dailyRequestCap: Int?
        var isDailyQuotaExhausted: Bool
        var cooldownUntil: Date?
        var cooldownReason: String?
        var resetAt: Date
        var dailyResetAt: Date
        var lastUpdatedAt: Date?

        func effectiveRemainingRequests(now: Date = Date()) -> Int? {
            if isDailyQuotaExhausted && now < dailyResetAt {
                return 0
            }
            if let serverRemainingRequests {
                if let dailyRequestCap, provider == .gemini {
                    return min(max(0, serverRemainingRequests), max(0, dailyRequestCap - requestsUsed))
                }
                return max(0, serverRemainingRequests)
            }
            if let dailyRequestCap, dailyRequestCap > 0 {
                return max(0, dailyRequestCap - requestsUsed)
            }
            return nil
        }

        func effectiveLimitRequests() -> Int? {
            if let serverLimitRequests, serverLimitRequests > 0 {
                return serverLimitRequests
            }
            if let dailyRequestCap, dailyRequestCap > 0 {
                return dailyRequestCap
            }
            return nil
        }

        func isInCooldown(now: Date = Date()) -> Bool {
            if isDailyQuotaExhausted && now < dailyResetAt {
                return true
            }
            if let cooldownUntil, cooldownUntil > now {
                return true
            }
            return false
        }

        func cooldownSecondsRemaining(now: Date = Date()) -> Int {
            guard let cooldownUntil, cooldownUntil > now else { return 0 }
            return max(1, Int(ceil(cooldownUntil.timeIntervalSince(now))))
        }
    }

    struct FuelRowSummary: Identifiable, Sendable, Equatable {
        let id: UUID
        let provider: AppState.Provider
        let label: String
        let detailText: String
        let progressFraction: Double?
        let isCoolingDown: Bool
        let isExhausted: Bool
        let cooldownSecondsRemaining: Int
    }

    struct AggregateFuelSummary: Sendable, Equatable {
        let totalRemainingRequests: Int?
        let totalRemainingCreditsUSD: Double?
        let hasUncappedActiveSlot: Bool
        let rows: [FuelRowSummary]

        var badgeText: String {
            var parts: [String] = []
            if let totalRemainingRequests {
                parts.append("\(QuotaEngine.formatInteger(totalRemainingRequests)) left")
            }
            if let totalRemainingCreditsUSD {
                parts.append(String(format: "$%.2f", max(0, totalRemainingCreditsUSD)))
            }
            if !parts.isEmpty {
                return parts.joined(separator: " + ")
            }
            return hasUncappedActiveSlot ? "Unlimited" : "No active keys"
        }
    }

    private struct UsageLedgerFile: Codable, Sendable {
        let version: Int
        var entries: [SlotQuotaState]
    }

    private struct OpenRouterKeyEnvelope: Decodable {
        struct KeyData: Decodable {
            let limit: Double?
            let limit_remaining: Double?
            let limit_reset: String?
            let usage_daily: Double?
            let usage: Double?
            let is_free_tier: Bool?
        }

        let data: KeyData
    }

    private nonisolated static let ledgerVersion = 1
    private nonisolated static let defaultCooldownSeconds: TimeInterval = 30
    private nonisolated static let openRouterKeyURL = URL(string: "https://openrouter.ai/api/v1/key")!

    @Published private(set) var entriesBySlotID: [UUID: SlotQuotaState] = [:]
    @Published private(set) var liveFailoverStatus: String?

    /// When false the ledger lives only in memory (used by unit tests so they never touch
    /// the real `usage_ledger.json`).
    private let persistsLedger: Bool

    init(persistsLedger: Bool = true) {
        self.persistsLedger = persistsLedger
        if persistsLedger {
            loadLedger()
        }
        refreshExpiredResets()
    }

    // MARK: - Slot Synchronization & Resets

    func syncConfiguredSlots(_ slots: [LLMRouter.SlotCandidate], now: Date = Date()) {
        refreshExpiredResets(now: now)
        let activeIDs = Set(slots.map(\.id))
        var changed = false

        for slot in slots {
            if upsertEntry(for: slot, now: now) {
                changed = true
            }
        }

        let staleIDs = entriesBySlotID.keys.filter { !activeIDs.contains($0) }
        for staleID in staleIDs {
            entriesBySlotID.removeValue(forKey: staleID)
            changed = true
        }

        if changed {
            saveLedger()
        }
    }

    @discardableResult
    private func upsertEntry(for slot: LLMRouter.SlotCandidate, now: Date = Date()) -> Bool {
        let fingerprint = Self.keyFingerprint(for: slot.apiKey)
        if var existing = entriesBySlotID[slot.id] {
            var changed = false
            if existing.keyFingerprint != fingerprint {
                existing.keyFingerprint = fingerprint
                existing.serverRemainingRequests = nil
                existing.serverLimitRequests = nil
                existing.serverRemainingTokens = nil
                existing.serverRemainingCreditsUSD = nil
                existing.serverLimitCreditsUSD = nil
                existing.openRouterUsageDailyUSD = nil
                existing.openRouterLimitReset = nil
                existing.isDailyQuotaExhausted = false
                // A new key is a new quota bucket: the old key's daily usage (pinned to the cap on a
                // daily lockout) must not keep the slot blocked until tomorrow.
                existing.requestsUsed = 0
                existing.cooldownUntil = nil
                existing.cooldownReason = nil
                changed = true
            }
            if existing.slotName != slot.name {
                existing.slotName = slot.name
                changed = true
            }
            if existing.provider != slot.provider {
                existing.provider = slot.provider
                existing.serverRemainingRequests = nil
                existing.serverLimitRequests = nil
                existing.serverRemainingTokens = nil
                existing.serverRemainingCreditsUSD = nil
                existing.serverLimitCreditsUSD = nil
                existing.openRouterUsageDailyUSD = nil
                existing.openRouterLimitReset = nil
                existing.isDailyQuotaExhausted = false
                existing.cooldownUntil = nil
                existing.cooldownReason = nil
                existing.resetAt = Self.defaultResetDate(for: slot.provider, from: now)
                existing.dailyResetAt = Self.defaultDailyResetDate(for: slot.provider, from: now)
                changed = true
            }
            if existing.modelName != slot.modelName {
                // Gemini/Groq quotas are tracked per model: a cooldown or daily-RPD lockout
                // earned by the old model must not block the newly saved one.
                existing.modelName = slot.modelName
                existing.serverRemainingRequests = nil
                existing.serverLimitRequests = nil
                existing.serverRemainingTokens = nil
                existing.isDailyQuotaExhausted = false
                existing.requestsUsed = 0
                existing.cooldownUntil = nil
                existing.cooldownReason = nil
                changed = true
            }
            if existing.dailyRequestCap != slot.dailyRequestCap {
                existing.dailyRequestCap = slot.dailyRequestCap
                if let cap = slot.dailyRequestCap, existing.requestsUsed < cap {
                    existing.isDailyQuotaExhausted = false
                }
                changed = true
            }
            if changed {
                entriesBySlotID[slot.id] = existing
            }
            return changed
        } else {
            let initialReset = Self.defaultResetDate(for: slot.provider, from: now)
            let initialDailyReset = Self.defaultDailyResetDate(for: slot.provider, from: now)
            entriesBySlotID[slot.id] = SlotQuotaState(
                id: slot.id,
                slotName: slot.name,
                provider: slot.provider,
                modelName: slot.modelName,
                keyFingerprint: fingerprint,
                requestsUsed: 0,
                inputTokens: 0,
                outputTokens: 0,
                estimatedCostUSD: 0,
                serverRemainingRequests: nil,
                serverLimitRequests: nil,
                serverRemainingTokens: nil,
                serverRemainingCreditsUSD: nil,
                serverLimitCreditsUSD: nil,
                openRouterUsageDailyUSD: nil,
                openRouterLimitReset: nil,
                dailyRequestCap: slot.dailyRequestCap,
                isDailyQuotaExhausted: false,
                cooldownUntil: nil,
                cooldownReason: nil,
                resetAt: initialReset,
                dailyResetAt: initialDailyReset,
                lastUpdatedAt: nil
            )
            return true
        }
    }

    func refreshExpiredResets(now: Date = Date()) {
        var changed = false
        for (slotID, entry) in entriesBySlotID {
            let (updated, entryChanged) = Self.normalizedState(entry, at: now)
            if entryChanged {
                entriesBySlotID[slotID] = updated
                changed = true
            }
        }

        if changed {
            saveLedger()
        }
    }

    private nonisolated static func normalizedState(
        _ entry: SlotQuotaState,
        at now: Date
    ) -> (state: SlotQuotaState, changed: Bool) {
        var updated = entry
        var changed = false

        if now >= updated.dailyResetAt {
            updated.requestsUsed = 0
            updated.inputTokens = 0
            updated.outputTokens = 0
            updated.estimatedCostUSD = 0
            updated.isDailyQuotaExhausted = false
            updated.cooldownReason = nil
            if updated.provider == .gemini {
                updated.serverRemainingRequests = nil
                updated.cooldownUntil = nil
            }
            updated.dailyResetAt = defaultDailyResetDate(for: updated.provider, from: now)
            if now >= updated.resetAt {
                updated.resetAt = updated.dailyResetAt
            }
            changed = true
        }

        if now >= updated.resetAt {
            if updated.provider == .groq {
                updated.serverRemainingRequests = updated.serverLimitRequests
                updated.resetAt = defaultResetDate(for: .groq, from: now)
            } else if updated.provider == .openRouter {
                updated.resetAt = openRouterResetDate(limitReset: updated.openRouterLimitReset, from: now)
            } else {
                updated.resetAt = defaultResetDate(for: updated.provider, from: now)
            }
            changed = true
        }

        if let cooldownUntil = updated.cooldownUntil, now >= cooldownUntil {
            updated.cooldownUntil = nil
            if !updated.isDailyQuotaExhausted {
                updated.cooldownReason = nil
            }
            changed = true
        }

        return (updated, changed)
    }

    func isSlotAvailable(_ slotID: UUID, now: Date = Date()) -> Bool {
        refreshExpiredResets(now: now)
        guard let entry = entriesBySlotID[slotID] else { return true }
        if entry.isDailyQuotaExhausted && now < entry.dailyResetAt {
            return false
        }
        if let cooldownUntil = entry.cooldownUntil, cooldownUntil > now {
            return false
        }
        if entry.provider == .gemini,
           let cap = entry.dailyRequestCap,
           cap > 0,
           entry.requestsUsed >= cap {
            return false
        }
        return true
    }

    func earliestCooldownSeconds(for slotIDs: [UUID], now: Date = Date()) -> Int? {
        let remaining = slotIDs.compactMap { id -> Int? in
            guard let entry = entriesBySlotID[id],
                  let until = entry.cooldownUntil,
                  until > now
            else {
                return nil
            }
            return max(1, Int(ceil(until.timeIntervalSince(now))))
        }
        return remaining.min()
    }

    // MARK: - Recording Usage & Provider Headers

    func recordSuccess(
        for slot: LLMRouter.SlotCandidate,
        headers: [String: String],
        inputTokens: Int,
        outputTokens: Int,
        explicitCostUSD: Double? = nil,
        now: Date = Date()
    ) {
        refreshExpiredResets(now: now)
        upsertEntry(for: slot, now: now)
        guard var entry = entriesBySlotID[slot.id] else { return }

        entry.requestsUsed += 1
        entry.inputTokens += max(0, inputTokens)
        entry.outputTokens += max(0, outputTokens)
        let addedCost = explicitCostUSD ?? Self.estimateCostUSD(
            provider: slot.provider,
            modelName: slot.modelName,
            inputTokens: max(0, inputTokens),
            outputTokens: max(0, outputTokens)
        )
        entry.estimatedCostUSD += max(0, addedCost)
        entry.cooldownUntil = nil
        entry.cooldownReason = nil
        entry.isDailyQuotaExhausted = false
        entry.lastUpdatedAt = now

        applyResponseHeaders(headers, to: &entry, now: now)

        if slot.provider == .gemini {
            entry.resetAt = Self.nextMidnightPacific(from: now)
            entry.dailyResetAt = entry.resetAt
            if let cap = entry.dailyRequestCap, cap > 0 {
                entry.serverLimitRequests = cap
                entry.serverRemainingRequests = max(0, cap - entry.requestsUsed)
            }
        }

        entriesBySlotID[slot.id] = entry
        saveLedger()
    }

    @discardableResult
    func recordRateLimitOrBusy(
        for slot: LLMRouter.SlotCandidate,
        statusCode: Int,
        headers: [String: String],
        errorBody: Data?,
        errorMessage: String?,
        now: Date = Date()
    ) -> TimeInterval {
        refreshExpiredResets(now: now)
        upsertEntry(for: slot, now: now)
        guard var entry = entriesBySlotID[slot.id] else {
            return Self.defaultCooldownSeconds
        }

        applyResponseHeaders(headers, to: &entry, now: now)
        entry.lastUpdatedAt = now

        let retryAfter = Self.parseRetryAfterSeconds(from: headers, now: now)
        let cooldownDuration = max(1, min(retryAfter ?? Self.defaultCooldownSeconds, 3600))

        if slot.provider == .gemini && statusCode == 429 && (
            Self.isGeminiDailyQuotaError(errorBody: errorBody, errorMessage: errorMessage)
                || (retryAfter ?? 0) >= 3600
        ) {
            let cap = max(1, entry.dailyRequestCap ?? slot.dailyRequestCap ?? 1500)
            entry.isDailyQuotaExhausted = true
            entry.serverLimitRequests = cap
            entry.serverRemainingRequests = 0
            entry.requestsUsed = max(entry.requestsUsed, cap)
            entry.resetAt = Self.nextMidnightPacific(from: now)
            entry.dailyResetAt = entry.resetAt
            entry.cooldownUntil = entry.resetAt
            entry.cooldownReason = "Daily RPD limit reached (429)"
            entriesBySlotID[slot.id] = entry
            saveLedger()
            return max(cooldownDuration, entry.resetAt.timeIntervalSince(now))
        }

        entry.cooldownUntil = now.addingTimeInterval(cooldownDuration)
        entry.cooldownReason = statusCode == 429
            ? "Rate limited (429 · \(Int(cooldownDuration.rounded()))s)"
            : "Busy (\(statusCode) · \(Int(cooldownDuration.rounded()))s)"
        entriesBySlotID[slot.id] = entry
        saveLedger()
        return cooldownDuration
    }

    /// Clears every local cooldown and daily-exhaustion lock so the next request retries all slots.
    /// Usage counters are kept; only the lockouts are lifted.
    func resetAllCooldowns(now: Date = Date()) {
        var changed = false
        for (slotID, var entry) in entriesBySlotID
        where entry.cooldownUntil != nil || entry.isDailyQuotaExhausted || entry.cooldownReason != nil {
            entry.cooldownUntil = nil
            entry.cooldownReason = nil
            entry.isDailyQuotaExhausted = false
            if let cap = entry.dailyRequestCap, entry.requestsUsed >= cap {
                entry.requestsUsed = max(0, cap - 1)
            }
            entry.serverRemainingRequests = nil
            entry.lastUpdatedAt = now
            entriesBySlotID[slotID] = entry
            changed = true
        }
        if changed {
            saveLedger()
        }
        setLiveFailoverStatus(nil)
    }

    func setLiveFailoverStatus(_ message: String?) {
        if liveFailoverStatus != message {
            liveFailoverStatus = message
        }
    }

    // MARK: - OpenRouter Live Key Balance Refresh

    func refreshOpenRouterKeys(for slots: [LLMRouter.SlotCandidate]) async {
        let openRouterSlots = slots.filter { slot in
            slot.provider == .openRouter
                && slot.isEnabled
                && !slot.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !openRouterSlots.isEmpty else { return }

        refreshExpiredResets()
        for slot in openRouterSlots {
            upsertEntry(for: slot)
        }

        for slot in openRouterSlots {
            do {
                let keyData = try await Self.fetchOpenRouterKeyData(apiKey: slot.apiKey)
                let now = Date()
                guard var entry = entriesBySlotID[slot.id] else { continue }
                entry.serverLimitCreditsUSD = keyData.limit
                entry.serverRemainingCreditsUSD = keyData.limit_remaining
                entry.openRouterUsageDailyUSD = keyData.usage_daily
                entry.openRouterLimitReset = keyData.limit_reset
                entry.resetAt = Self.openRouterResetDate(limitReset: keyData.limit_reset, from: now)
                entry.lastUpdatedAt = now
                if let remaining = keyData.limit_remaining, remaining <= 0 {
                    entry.isDailyQuotaExhausted = true
                    entry.cooldownUntil = entry.resetAt
                    entry.cooldownReason = "OpenRouter credits exhausted"
                } else if entry.cooldownReason == "OpenRouter credits exhausted" {
                    entry.isDailyQuotaExhausted = false
                    entry.cooldownUntil = nil
                    entry.cooldownReason = nil
                }
                entriesBySlotID[slot.id] = entry
                saveLedger()
            } catch {
                // Keep cached values if offline or request fails transiently.
            }
        }
    }

    // MARK: - Fuel Gauge Summaries

    /// Computes a read-only fuel gauge summary without mutating published state inside SwiftUI view bodies.
    func fuelSummary(for slots: [LLMRouter.SlotCandidate], now: Date = Date()) -> AggregateFuelSummary {
        let activeSlots = slots.filter { $0.isEnabled }

        var totalRequests = 0
        var hasRequestCountedSlot = false
        var totalCredits = 0.0
        var hasCreditSlot = false
        var hasUncappedActiveSlot = false
        var rows: [FuelRowSummary] = []

        for slot in activeSlots {
            let entry = entriesBySlotID[slot.id].map { Self.normalizedState($0, at: now).state }
            let isExhausted = entry?.isDailyQuotaExhausted == true && now < (entry?.dailyResetAt ?? now)
            let cooldownRemaining = entry?.cooldownSecondsRemaining(now: now) ?? 0
            let isCooling = isExhausted || cooldownRemaining > 0

            let row = buildFuelRow(
                for: slot,
                entry: entry,
                isCoolingDown: isCooling,
                isExhausted: isExhausted,
                cooldownSecondsRemaining: cooldownRemaining,
                now: now
            )
            rows.append(row)

            if let remaining = entry?.effectiveRemainingRequests(now: now) ?? slot.dailyRequestCap {
                totalRequests += max(0, remaining)
                hasRequestCountedSlot = true
            } else if slot.provider == .openRouter, let remainingUSD = entry?.serverRemainingCreditsUSD {
                totalCredits += max(0, remainingUSD)
                hasCreditSlot = true
            } else {
                hasUncappedActiveSlot = true
            }
        }

        return AggregateFuelSummary(
            totalRemainingRequests: hasRequestCountedSlot ? totalRequests : nil,
            totalRemainingCreditsUSD: hasCreditSlot ? totalCredits : nil,
            hasUncappedActiveSlot: hasUncappedActiveSlot,
            rows: rows
        )
    }

    private func buildFuelRow(
        for slot: LLMRouter.SlotCandidate,
        entry: SlotQuotaState?,
        isCoolingDown: Bool,
        isExhausted: Bool,
        cooldownSecondsRemaining: Int,
        now: Date
    ) -> FuelRowSummary {
        let label = slot.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? slot.provider.shortName
            : slot.name
        let resetDate = entry?.resetAt ?? Self.defaultResetDate(for: slot.provider, from: now)
        let resetText = Self.formatCountdown(until: resetDate, from: now)

        if slot.provider == .openRouter {
            if let remainingUSD = entry?.serverRemainingCreditsUSD {
                let limitUSD = entry?.serverLimitCreditsUSD
                let fraction: Double?
                if let limitUSD, limitUSD > 0 {
                    fraction = min(max(remainingUSD / limitUSD, 0), 1)
                } else {
                    fraction = nil
                }
                var detail = String(format: "%@: $%.2f left", label, max(0, remainingUSD))
                if let dailyUSD = entry?.openRouterUsageDailyUSD {
                    detail += String(format: " · $%.2f today", max(0, dailyUSD))
                }
                if entry?.openRouterLimitReset != nil {
                    detail += " · resets in \(resetText)"
                }
                return FuelRowSummary(
                    id: slot.id,
                    provider: slot.provider,
                    label: label,
                    detailText: detail,
                    progressFraction: fraction,
                    isCoolingDown: isCoolingDown,
                    isExhausted: isExhausted,
                    cooldownSecondsRemaining: cooldownSecondsRemaining
                )
            }

            if let dailyUSD = entry?.openRouterUsageDailyUSD ?? entry?.estimatedCostUSD, dailyUSD > 0 {
                let reqs = entry?.requestsUsed ?? 0
                return FuelRowSummary(
                    id: slot.id,
                    provider: slot.provider,
                    label: label,
                    detailText: String(format: "%@: $%.2f used · %@ reqs", label, dailyUSD, Self.formatInteger(reqs)),
                    progressFraction: nil,
                    isCoolingDown: isCoolingDown,
                    isExhausted: isExhausted,
                    cooldownSecondsRemaining: cooldownSecondsRemaining
                )
            }
        }

        let remaining = entry?.effectiveRemainingRequests(now: now) ?? slot.dailyRequestCap
        let limit = entry?.effectiveLimitRequests() ?? slot.dailyRequestCap

        if let remaining, let limit, limit > 0 {
            let fraction = min(max(Double(remaining) / Double(limit), 0), 1)
            let detail = "\(label): \(Self.formatInteger(remaining)) / \(Self.formatInteger(limit)) left · resets in \(resetText)"
            return FuelRowSummary(
                id: slot.id,
                provider: slot.provider,
                label: label,
                detailText: detail,
                progressFraction: fraction,
                isCoolingDown: isCoolingDown,
                isExhausted: isExhausted,
                cooldownSecondsRemaining: cooldownSecondsRemaining
            )
        }

        let used = entry?.requestsUsed ?? 0
        let detail: String
        if let tokens = entry?.serverRemainingTokens {
            detail = "\(label): \(Self.formatInteger(used)) used · \(Self.formatInteger(tokens)) tok left"
        } else if Self.isLocalHostURLString(slot.baseURL) {
            detail = "\(label): \(Self.formatInteger(used)) reqs today · local"
        } else {
            let cost = entry?.estimatedCostUSD ?? 0
            detail = String(format: "%@: %@ reqs today · $%.3f", label, Self.formatInteger(used), cost)
        }

        return FuelRowSummary(
            id: slot.id,
            provider: slot.provider,
            label: label,
            detailText: detail,
            progressFraction: nil,
            isCoolingDown: isCoolingDown,
            isExhausted: isExhausted,
            cooldownSecondsRemaining: cooldownSecondsRemaining
        )
    }

    // MARK: - Header Parsing

    private func applyResponseHeaders(
        _ headers: [String: String],
        to entry: inout SlotQuotaState,
        now: Date
    ) {
        let normalized = Self.normalizeHeaders(headers)

        if let limitStr = normalized["x-ratelimit-limit-requests"] ?? normalized["anthropic-ratelimit-requests-limit"],
           let limit = Int(limitStr.trimmingCharacters(in: .whitespacesAndNewlines)) {
            entry.serverLimitRequests = limit
        }

        if let remStr = normalized["x-ratelimit-remaining-requests"] ?? normalized["anthropic-ratelimit-requests-remaining"],
           let remaining = Int(remStr.trimmingCharacters(in: .whitespacesAndNewlines)) {
            entry.serverRemainingRequests = max(0, remaining)
        }

        if let tokStr = normalized["x-ratelimit-remaining-tokens"] ?? normalized["anthropic-ratelimit-tokens-remaining"],
           let remainingTokens = Int(tokStr.trimmingCharacters(in: .whitespacesAndNewlines)) {
            entry.serverRemainingTokens = max(0, remainingTokens)
        }

        if let resetStr = normalized["x-ratelimit-reset-requests"] ?? normalized["anthropic-ratelimit-requests-reset"],
           let parsedReset = Self.parseResetDate(from: resetStr, now: now) {
            if entry.provider == .groq {
                // Groq x-ratelimit-reset-requests always tracks daily RPD reset.
                entry.resetAt = parsedReset
            } else if parsedReset.timeIntervalSince(now) >= 60 {
                entry.resetAt = parsedReset
            }
        }
    }

    // MARK: - Nonisolated Parsing, Math & Networking Helpers

    private nonisolated static func normalizeHeaders(_ headers: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in headers {
            result[key.lowercased()] = value
        }
        return result
    }

    nonisolated static func parseDurationSeconds(_ raw: String) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }

        if let plainSeconds = Double(trimmed), plainSeconds.isFinite, plainSeconds >= 0 {
            return plainSeconds
        }

        let pattern = #"(\d+(?:\.\d+)?)(ms|d|h|m|s)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return nil
        }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        let matches = regex.matches(in: trimmed, range: range)
        guard !matches.isEmpty else { return nil }

        var totalSeconds: TimeInterval = 0
        for match in matches {
            guard match.numberOfRanges == 3,
                  let valueRange = Range(match.range(at: 1), in: trimmed),
                  let unitRange = Range(match.range(at: 2), in: trimmed),
                  let value = Double(trimmed[valueRange])
            else {
                continue
            }
            switch trimmed[unitRange] {
            case "d":
                totalSeconds += value * 86_400
            case "h":
                totalSeconds += value * 3_600
            case "m":
                totalSeconds += value * 60
            case "s":
                totalSeconds += value
            case "ms":
                totalSeconds += value / 1_000
            default:
                break
            }
        }
        return totalSeconds > 0 ? totalSeconds : nil
    }

    nonisolated static func parseResetDate(from raw: String, now: Date = Date()) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let seconds = parseDurationSeconds(trimmed) {
            return now.addingTimeInterval(seconds)
        }

        if let epoch = Double(trimmed), epoch > 1_000_000_000 {
            return Date(timeIntervalSince1970: epoch)
        }

        let isoWithFractional = ISO8601DateFormatter()
        isoWithFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = isoWithFractional.date(from: trimmed) {
            return date
        }

        let isoPlain = ISO8601DateFormatter()
        isoPlain.formatOptions = [.withInternetDateTime]
        return isoPlain.date(from: trimmed)
    }

    nonisolated static func parseRetryAfterSeconds(from headers: [String: String], now: Date = Date()) -> TimeInterval? {
        let normalized = normalizeHeaders(headers)
        guard let raw = normalized["retry-after"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return nil
        }

        if let seconds = Double(raw), seconds.isFinite, seconds > 0 {
            return seconds
        }
        if let duration = parseDurationSeconds(raw), duration > 0 {
            return duration
        }

        let httpDateFormatter = DateFormatter()
        httpDateFormatter.locale = Locale(identifier: "en_US_POSIX")
        httpDateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        httpDateFormatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = httpDateFormatter.date(from: raw) {
            let delta = date.timeIntervalSince(now)
            return delta > 0 ? delta : nil
        }
        return nil
    }

    nonisolated static func isGeminiDailyQuotaError(errorBody: Data?, errorMessage: String?) -> Bool {
        var combined = errorMessage?.lowercased() ?? ""
        if let errorBody, let bodyText = String(data: errorBody, encoding: .utf8)?.lowercased() {
            combined += " " + bodyText
        }
        let dailyMarkers = [
            "perday",
            "per_day",
            "requestsperday",
            "requests per day",
            "daily",
            "rpd"
        ]
        return dailyMarkers.contains { combined.contains($0) }
    }

    nonisolated static func nextMidnightPacific(from now: Date = Date()) -> Date {
        let ptZone = TimeZone(identifier: "America/Los_Angeles") ?? TimeZone(secondsFromGMT: -8 * 3600)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = ptZone
        let startOfToday = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? now.addingTimeInterval(86_400)
    }

    nonisolated static func nextMidnightUTC(from now: Date = Date()) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let startOfToday = calendar.startOfDay(for: now)
        return calendar.date(byAdding: .day, value: 1, to: startOfToday) ?? now.addingTimeInterval(86_400)
    }

    nonisolated static func openRouterResetDate(limitReset: String?, from now: Date = Date()) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let startOfToday = calendar.startOfDay(for: now)

        switch limitReset?.lowercased() {
        case "weekly":
            // Next Monday 00:00 UTC.
            let weekday = calendar.component(.weekday, from: startOfToday) // Sunday=1, Monday=2
            let daysUntilMonday = (9 - weekday) % 7
            let delta = daysUntilMonday == 0 ? 7 : daysUntilMonday
            return calendar.date(byAdding: .day, value: delta, to: startOfToday) ?? nextMidnightUTC(from: now)
        case "monthly":
            let comps = calendar.dateComponents([.year, .month], from: startOfToday)
            if let firstOfMonth = calendar.date(from: comps),
               let nextMonth = calendar.date(byAdding: .month, value: 1, to: firstOfMonth) {
                return nextMonth
            }
            return nextMidnightUTC(from: now)
        default:
            return nextMidnightUTC(from: now)
        }
    }

    private nonisolated static func defaultResetDate(for provider: AppState.Provider, from now: Date) -> Date {
        switch provider {
        case .gemini:
            return nextMidnightPacific(from: now)
        case .groq, .openRouter, .openAICompatible, .anthropic:
            return nextMidnightUTC(from: now)
        }
    }

    private nonisolated static func defaultDailyResetDate(for provider: AppState.Provider, from now: Date) -> Date {
        provider == .gemini ? nextMidnightPacific(from: now) : nextMidnightUTC(from: now)
    }

    nonisolated static func estimateCostUSD(
        provider: AppState.Provider,
        modelName: String,
        inputTokens: Int,
        outputTokens: Int
    ) -> Double {
        let lower = modelName.lowercased()
        let (inPerMillion, outPerMillion): (Double, Double)
        switch provider {
        case .gemini:
            if lower.contains("pro") {
                (inPerMillion, outPerMillion) = (1.25, 10.0)
            } else if lower.contains("lite") {
                (inPerMillion, outPerMillion) = (0.075, 0.30)
            } else {
                (inPerMillion, outPerMillion) = (0.15, 0.60)
            }
        case .groq:
            if lower.contains("70b") {
                (inPerMillion, outPerMillion) = (0.59, 0.79)
            } else {
                (inPerMillion, outPerMillion) = (0.11, 0.34)
            }
        case .openRouter:
            if lower.contains(":free") {
                (inPerMillion, outPerMillion) = (0.0, 0.0)
            } else if lower.contains("lite") {
                (inPerMillion, outPerMillion) = (0.075, 0.30)
            } else {
                (inPerMillion, outPerMillion) = (0.15, 0.60)
            }
        case .anthropic:
            if lower.contains("opus") {
                (inPerMillion, outPerMillion) = (15.0, 75.0)
            } else if lower.contains("sonnet") {
                (inPerMillion, outPerMillion) = (3.0, 15.0)
            } else {
                (inPerMillion, outPerMillion) = (0.80, 4.0)
            }
        case .openAICompatible:
            if lower.contains("gpt-4o-mini") || lower.contains("mini") {
                (inPerMillion, outPerMillion) = (0.15, 0.60)
            } else if lower.contains("gpt-4o") {
                (inPerMillion, outPerMillion) = (2.50, 10.0)
            } else if lower.contains("llama") || lower.contains("qwen") || lower.contains("mistral") || lower.contains("gemma") {
                (inPerMillion, outPerMillion) = (0.0, 0.0)
            } else {
                (inPerMillion, outPerMillion) = (0.20, 0.80)
            }
        }
        return (Double(inputTokens) / 1_000_000.0) * inPerMillion
            + (Double(outputTokens) / 1_000_000.0) * outPerMillion
    }

    private nonisolated static func fetchOpenRouterKeyData(apiKey: String) async throws -> OpenRouterKeyEnvelope.KeyData {
        var request = URLRequest(url: openRouterKeyURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        request.setValue("Bearer \(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(OpenRouterKeyEnvelope.self, from: data).data
    }

    nonisolated static func formatInteger(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    nonisolated static func formatCountdown(until target: Date, from now: Date = Date()) -> String {
        let seconds = max(0, Int(target.timeIntervalSince(now)))
        if seconds < 60 {
            return "\(seconds)s"
        }
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        if hours >= 24 {
            let days = hours / 24
            let remHours = hours % 24
            return remHours > 0 ? "\(days)d \(remHours)h" : "\(days)d"
        }
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }

    private nonisolated static func isLocalHostURLString(_ raw: String) -> Bool {
        guard let host = URL(string: raw)?.host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    private nonisolated static func keyFingerprint(for apiKey: String) -> String {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Persistence (`usage_ledger.json`, 0600)

    private func loadLedger() {
        guard let loaded = Self.loadLedgerFile() else {
            entriesBySlotID = [:]
            return
        }
        entriesBySlotID = Dictionary(uniqueKeysWithValues: loaded.entries.map { ($0.id, $0) })
    }

    private func saveLedger() {
        guard persistsLedger else { return }
        let entries = entriesBySlotID.values.sorted { $0.id.uuidString < $1.id.uuidString }
        let file = UsageLedgerFile(version: Self.ledgerVersion, entries: entries)
        try? Self.saveLedgerFile(file)
    }

    private nonisolated static func ledgerFileURL(createDirectoryIfNeeded: Bool) throws -> URL {
        let directory = try SecureFileIO.appSupportDirectory(createIfNeeded: createDirectoryIfNeeded)
        return directory.appendingPathComponent("usage_ledger.json", isDirectory: false)
    }

    private nonisolated static func loadLedgerFile() -> UsageLedgerFile? {
        guard let url = try? ledgerFileURL(createDirectoryIfNeeded: false),
              let data = try? Data(contentsOf: url)
        else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(UsageLedgerFile.self, from: data)
    }

    private nonisolated static func saveLedgerFile(_ ledger: UsageLedgerFile) throws {
        let url = try ledgerFileURL(createDirectoryIfNeeded: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(ledger)
        try SecureFileIO.writeAtomic0600(data, to: url)
    }
}
