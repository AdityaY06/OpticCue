import AppKit
import CryptoKit
import Foundation
import SwiftUI

enum AccessTier: String, Codable, Sendable, CaseIterable {
    case free
    case pro
    case master
}

@MainActor
final class LicenseManager: ObservableObject {
    enum LicenseError: LocalizedError, Sendable {
        case emptyKey
        case invalidMasterKey
        case missingInstanceID
        case invalidEndpointURL
        case inactiveLicense(String?)
        case licenseNotFound
        case activationLimitReached(String?)
        case httpError(Int, String)
        case networkError(String)
        case invalidResponse(String)

        var errorDescription: String? {
            switch self {
            case .emptyKey:
                return "Enter a license key first"
            case .invalidMasterKey:
                return "Invalid Master Key signature"
            case .missingInstanceID:
                return "No active license instance found on this Mac"
            case .invalidEndpointURL:
                return "Invalid licensing server URL"
            case .inactiveLicense(let detail):
                return detail ?? "License key is inactive or expired (403)"
            case .licenseNotFound:
                return "License key not found (404)"
            case .activationLimitReached(let detail):
                return detail ?? "Activation limit reached for this license key (422)"
            case .httpError(let status, let message):
                return "License server error (\(status)): \(message)"
            case .networkError(let message):
                return "Network error: \(message)"
            case .invalidResponse(let detail):
                return "Unexpected license server response: \(detail)"
            }
        }
    }

    struct StoredLicense: Codable, Sendable, Equatable {
        let licenseKey: String
        let instanceID: String?
        let tier: AccessTier
        var lastValidatedAt: Date?
    }

    private struct MasterKeyPayload: Decodable {
        let role: String
    }

    private struct DodoActivateRequest: Encodable, Sendable {
        let license_key: String
        let name: String
    }

    private struct DodoValidateRequest: Encodable, Sendable {
        let license_key: String
        let license_key_instance_id: String
    }

    private struct DodoDeactivateRequest: Encodable, Sendable {
        let license_key: String
        let license_key_instance_id: String
    }

    private struct DodoActivateResponse: Decodable {
        let id: String?
        let license_key_instance_id: String?

        var resolvedInstanceID: String? {
            if let license_key_instance_id, !license_key_instance_id.isEmpty {
                return license_key_instance_id
            }
            if let id, !id.isEmpty {
                return id
            }
            return nil
        }
    }

    private struct DodoValidateResponse: Decodable {
        let valid: Bool
    }

    nonisolated static let masterPublicKeyBase64 = "AiFneSPe3KzqKp/rp0vJARUQEe2OfVEdTpqcBT3HKMc="
    nonisolated static let masterKeyPrefix = "OPTICCUE-M-"

    nonisolated static let liveDodoBaseURL = "https://live.dodopayments.com"
    nonisolated static let testDodoBaseURL = "https://test.dodopayments.com"

    #if DEBUG
    // Flip to `true` locally when testing against Dodo Payments sandbox.
    nonisolated static let useSandboxDodoEnvironment = false
    nonisolated static let dodoBaseURL = useSandboxDodoEnvironment ? testDodoBaseURL : liveDodoBaseURL
    #else
    nonisolated static let dodoBaseURL = liveDodoBaseURL
    #endif

    nonisolated static let proCheckoutURL = URL(
        string: "https://test.checkout.dodopayments.com/buy/pdt_0NtjZ34DDBqyEyld1WFTR?quantity=1"
    )!

    nonisolated static let offlineGraceInterval: TimeInterval = 48 * 60 * 60
    nonisolated static let freeDailyCaptureLimit = 5

    private enum DefaultsKey {
        static let dailyCaptureDay = "opticcue.dailyCaptureDay"
        static let dailyCaptureCount = "opticcue.dailyCaptureCount"
    }

    @Published private(set) var tier: AccessTier = .free
    @Published var licenseKeyInput: String = "" {
        didSet {
            let cleaned = Self.sanitizeLicenseKey(licenseKeyInput)
            if licenseKeyInput != cleaned {
                licenseKeyInput = cleaned
            }
        }
    }
    @Published private(set) var isProcessing: Bool = false
    @Published var statusMessage: String = ""
    @Published private(set) var statusIsError: Bool = false
    @Published private(set) var lastValidatedAt: Date?
    @Published private(set) var remainingFreeCapturesToday: Int = LicenseManager.freeDailyCaptureLimit

    private var storedLicense: StoredLicense?
    private var stateEpoch: Int = 0
    private let persistToDisk: Bool

    init(persistToDisk: Bool = true) {
        self.persistToDisk = persistToDisk
        refreshDailyCaptureCounter()
        if persistToDisk {
            loadInitialLicenseState()
        } else {
            tier = .free
        }
    }

    var isProOrMaster: Bool {
        tier == .pro || tier == .master
    }

    var hasStoredLicense: Bool {
        storedLicense != nil
    }

    var canUseAutoModes: Bool {
        isProOrMaster
    }

    var canUseMultiProviderPool: Bool {
        isProOrMaster
    }

    var canCaptureToday: Bool {
        if isProOrMaster {
            return true
        }
        return remainingFreeCapturesToday > 0
    }

    var planBadgeText: String {
        switch tier {
        case .free:
            return "Free \(remainingFreeCapturesToday)/\(Self.freeDailyCaptureLimit) left"
        case .pro:
            return "Pro Active"
        case .master:
            return "Master · SinOfGreed"
        }
    }

    // MARK: - Daily Free Usage Tracking

    @discardableResult
    func refreshDailyCaptureCounter(now: Date = Date()) -> Int {
        let today = Self.calendarDayString(for: now)
        let defaults = UserDefaults.standard
        let storedDay = defaults.string(forKey: DefaultsKey.dailyCaptureDay)
        let usedCount: Int
        if storedDay == today {
            usedCount = max(0, defaults.integer(forKey: DefaultsKey.dailyCaptureCount))
        } else {
            defaults.set(today, forKey: DefaultsKey.dailyCaptureDay)
            defaults.set(0, forKey: DefaultsKey.dailyCaptureCount)
            usedCount = 0
        }
        let remaining = max(0, Self.freeDailyCaptureLimit - usedCount)
        if remainingFreeCapturesToday != remaining {
            remainingFreeCapturesToday = remaining
        }
        return remaining
    }

    func consumeFreeCaptureIfNeeded(now: Date = Date()) {
        guard tier == .free else { return }
        let today = Self.calendarDayString(for: now)
        let defaults = UserDefaults.standard
        let storedDay = defaults.string(forKey: DefaultsKey.dailyCaptureDay)
        let previousUsed = (storedDay == today) ? max(0, defaults.integer(forKey: DefaultsKey.dailyCaptureCount)) : 0
        let updatedUsed = previousUsed + 1
        defaults.set(today, forKey: DefaultsKey.dailyCaptureDay)
        defaults.set(updatedUsed, forKey: DefaultsKey.dailyCaptureCount)
        remainingFreeCapturesToday = max(0, Self.freeDailyCaptureLimit - updatedUsed)
    }

    // MARK: - Activation, Validation & Deactivation

    func activateEnteredKey() async {
        let trimmedKey = Self.sanitizeLicenseKey(licenseKeyInput)
        if licenseKeyInput != trimmedKey {
            licenseKeyInput = trimmedKey
        }
        guard !trimmedKey.isEmpty else {
            setStatus(LicenseError.emptyKey.localizedDescription, isError: true)
            return
        }

        if trimmedKey.hasPrefix(Self.masterKeyPrefix) {
            activateMasterKeyOffline(trimmedKey)
            return
        }

        guard !isProcessing else { return }
        isProcessing = true
        setStatus("Activating license...", isError: false)
        stateEpoch += 1
        let epoch = stateEpoch
        let existingLicense = storedLicense
        defer { isProcessing = false }

        do {
            let now = Date()
            if let existingLicense,
               existingLicense.licenseKey == trimmedKey,
               let existingInstanceID = existingLicense.instanceID,
               !existingInstanceID.isEmpty {
                do {
                    let isValid = try await Self.postValidate(
                        licenseKey: trimmedKey,
                        instanceID: existingInstanceID
                    )
                    guard epoch == stateEpoch else { return }
                    if isValid {
                        let refreshed = StoredLicense(
                            licenseKey: trimmedKey,
                            instanceID: existingInstanceID,
                            tier: .pro,
                            lastValidatedAt: now
                        )
                        if persistToDisk {
                            try Self.saveStoredLicense(refreshed)
                        }
                        self.storedLicense = refreshed
                        self.licenseKeyInput = trimmedKey
                        self.lastValidatedAt = now
                        self.tier = .pro
                        self.setStatus("Pro Active", isError: false)
                        return
                    }
                } catch LicenseError.licenseNotFound {
                    // Instance no longer exists on server; fall through to create a fresh activation.
                }
            }

            let deviceName = Self.currentDeviceName()
            let instanceID = try await Self.postActivate(licenseKey: trimmedKey, deviceName: deviceName)
            guard epoch == stateEpoch else { return }
            let license = StoredLicense(
                licenseKey: trimmedKey,
                instanceID: instanceID,
                tier: .pro,
                lastValidatedAt: now
            )
            if persistToDisk {
                try Self.saveStoredLicense(license)
            }
            self.storedLicense = license
            self.licenseKeyInput = trimmedKey
            self.lastValidatedAt = now
            self.tier = .pro
            self.setStatus("Pro license activated on \(deviceName)", isError: false)
        } catch {
            guard epoch == stateEpoch else { return }
            self.setStatus(error.localizedDescription, isError: true)
        }
    }

    func revalidateOnLaunch() async {
        guard let license = storedLicense else { return }

        if license.licenseKey.hasPrefix(Self.masterKeyPrefix) {
            if Self.verifyMasterKey(license.licenseKey) {
                tier = .master
                setStatus("Master · SinOfGreed active", isError: false)
            } else {
                resetToFree(message: "Stored master key is invalid", isError: true)
            }
            return
        }

        _ = await validateStoredLicense(license, allowGraceOnNetworkFailure: true)
    }

    func revalidateBeforeAutoMode() async -> Bool {
        if let license = storedLicense, license.licenseKey.hasPrefix(Self.masterKeyPrefix) {
            let valid = Self.verifyMasterKey(license.licenseKey)
            if valid {
                tier = .master
                return true
            }
            resetToFree(message: "Stored master key is invalid", isError: true)
            return false
        }
        if tier == .master {
            return true
        }
        guard let license = storedLicense else {
            tier = .free
            setStatus("Pro license required for Auto modes", isError: true)
            return false
        }
        return await validateStoredLicense(license, allowGraceOnNetworkFailure: true)
    }

    func deactivate() async {
        if tier == .master || storedLicense?.licenseKey.hasPrefix(Self.masterKeyPrefix) == true {
            resetToFree(message: "Master license removed", isError: false)
            return
        }

        guard let license = storedLicense,
              let instanceID = license.instanceID,
              !instanceID.isEmpty
        else {
            resetToFree(message: "License cleared", isError: false)
            return
        }

        guard !isProcessing else { return }
        isProcessing = true
        setStatus("Deactivating license...", isError: false)
        stateEpoch += 1
        let epoch = stateEpoch
        defer { isProcessing = false }

        do {
            try await Self.postDeactivate(licenseKey: license.licenseKey, instanceID: instanceID)
            guard epoch == stateEpoch else { return }
            resetToFree(message: "License deactivated", isError: false)
        } catch LicenseError.licenseNotFound, LicenseError.inactiveLicense {
            guard epoch == stateEpoch else { return }
            resetToFree(message: "License deactivated", isError: false)
        } catch {
            guard epoch == stateEpoch else { return }
            setStatus(error.localizedDescription, isError: true)
        }
    }

    func openUpgradeCheckout() {
        NSWorkspace.shared.open(Self.proCheckoutURL)
    }

    // MARK: - Master Key Offline Verification

    private func activateMasterKeyOffline(_ key: String) {
        guard Self.verifyMasterKey(key) else {
            setStatus(LicenseError.invalidMasterKey.localizedDescription, isError: true)
            return
        }

        stateEpoch += 1
        let now = Date()
        let license = StoredLicense(
            licenseKey: key,
            instanceID: nil,
            tier: .master,
            lastValidatedAt: now
        )
        do {
            if persistToDisk {
                if persistToDisk {
                try Self.saveStoredLicense(license)
            }
            }
            self.storedLicense = license
            self.licenseKeyInput = key
            self.lastValidatedAt = now
            self.tier = .master
            self.setStatus("Master · SinOfGreed unlocked offline", isError: false)
        } catch {
            setStatus("Failed to save license file: \(error.localizedDescription)", isError: true)
        }
    }

    nonisolated static func sanitizeLicenseKey(_ rawKey: String) -> String {
        let normalizedDashes = rawKey
            .replacingOccurrences(of: "\u{2013}", with: "-") // en dash –
            .replacingOccurrences(of: "\u{2014}", with: "-") // em dash —
            .replacingOccurrences(of: "\u{2212}", with: "-") // minus −
            .replacingOccurrences(of: "\u{2010}", with: "-") // hyphen ‐
            .replacingOccurrences(of: "\u{200B}", with: "")  // zero-width space
            .replacingOccurrences(of: "\u{FEFF}", with: "")  // BOM
        return normalizedDashes.filter { !$0.isWhitespace && !$0.isNewline }
    }

    nonisolated static func verifyMasterKey(_ rawKey: String) -> Bool {
        let trimmed = sanitizeLicenseKey(rawKey)
        guard trimmed.hasPrefix(masterKeyPrefix) else { return false }

        let remainder = String(trimmed.dropFirst(masterKeyPrefix.count))
        let parts = remainder.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }

        let payloadPart = String(parts[0])
        let sigPart = String(parts[1])
        guard !payloadPart.isEmpty,
              !sigPart.isEmpty,
              let payloadData = decodeFlexibleBase64(payloadPart),
              let sigData = decodeFlexibleBase64(sigPart),
              let publicKeyData = Data(base64Encoded: masterPublicKeyBase64),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData)
        else {
            return false
        }

        let payloadASCII = Data(payloadPart.utf8)
        let signatureMatches = publicKey.isValidSignature(sigData, for: payloadData)
            || publicKey.isValidSignature(sigData, for: payloadASCII)
        guard signatureMatches else { return false }

        guard let payload = try? JSONDecoder().decode(MasterKeyPayload.self, from: payloadData) else {
            return false
        }
        return payload.role == "master"
    }

    // MARK: - Internal State & Validation

    private func loadInitialLicenseState() {
        guard let loaded = Self.loadStoredLicense() else {
            tier = .free
            return
        }

        storedLicense = loaded
        licenseKeyInput = loaded.licenseKey
        lastValidatedAt = loaded.lastValidatedAt

        if loaded.licenseKey.hasPrefix(Self.masterKeyPrefix) {
            if Self.verifyMasterKey(loaded.licenseKey) {
                tier = .master
                setStatus("Master · SinOfGreed active", isError: false)
            } else {
                resetToFree(message: "Invalid stored master key cleared", isError: true)
            }
            return
        }

        guard let instanceID = loaded.instanceID, !instanceID.isEmpty else {
            resetToFree(message: LicenseError.missingInstanceID.localizedDescription, isError: true)
            return
        }

        if Self.isWithinOfflineGraceWindow(loaded.lastValidatedAt) {
            tier = .pro
            setStatus("Pro Active", isError: false)
        } else {
            tier = .free
            setStatus("Pro license offline grace expired — revalidating...", isError: true)
        }
    }

    private func validateStoredLicense(
        _ license: StoredLicense,
        allowGraceOnNetworkFailure: Bool
    ) async -> Bool {
        guard let instanceID = license.instanceID, !instanceID.isEmpty else {
            resetToFree(message: LicenseError.missingInstanceID.localizedDescription, isError: true)
            return false
        }

        let capturedEpoch = stateEpoch
        do {
            let isValid = try await Self.postValidate(licenseKey: license.licenseKey, instanceID: instanceID)
            guard capturedEpoch == stateEpoch else { return isProOrMaster }
            if isValid {
                let now = Date()
                let updated = StoredLicense(
                    licenseKey: license.licenseKey,
                    instanceID: instanceID,
                    tier: .pro,
                    lastValidatedAt: now
                )
                if persistToDisk {
                    try? Self.saveStoredLicense(updated)
                }
                self.storedLicense = updated
                self.lastValidatedAt = now
                self.tier = .pro
                self.setStatus("Pro Active", isError: false)
                return true
            } else {
                resetToFree(message: "License is no longer valid", isError: true)
                return false
            }
        } catch LicenseError.inactiveLicense(let detail) {
            guard capturedEpoch == stateEpoch else { return isProOrMaster }
            resetToFree(message: detail ?? "License key is inactive or expired (403)", isError: true)
            return false
        } catch LicenseError.licenseNotFound {
            guard capturedEpoch == stateEpoch else { return isProOrMaster }
            resetToFree(message: "License key not found (404)", isError: true)
            return false
        } catch {
            guard capturedEpoch == stateEpoch else { return isProOrMaster }
            if allowGraceOnNetworkFailure && Self.isWithinOfflineGraceWindow(license.lastValidatedAt) {
                self.tier = .pro
                self.setStatus("Pro Active (offline grace)", isError: false)
                return true
            } else {
                self.tier = .free
                self.setStatus("Offline grace expired — connect to revalidate Pro license", isError: true)
                return false
            }
        }
    }

    private func resetToFree(message: String, isError: Bool) {
        stateEpoch += 1
        if persistToDisk {
            Self.deleteStoredLicense()
        }
        storedLicense = nil
        lastValidatedAt = nil
        licenseKeyInput = ""
        tier = .free
        setStatus(message, isError: isError)
    }

    private func setStatus(_ message: String, isError: Bool) {
        statusMessage = message
        statusIsError = isError
    }

    nonisolated static func isWithinOfflineGraceWindow(_ lastValidatedAt: Date?, now: Date = Date()) -> Bool {
        guard let lastValidatedAt else { return false }
        let elapsed = now.timeIntervalSince(lastValidatedAt)
        return elapsed >= -60 && elapsed <= offlineGraceInterval
    }

    // MARK: - Dodo Payments Public HTTP Client (No Authorization Header)

    private nonisolated static func postActivate(
        licenseKey: String,
        deviceName: String
    ) async throws -> String {
        let payload = DodoActivateRequest(license_key: licenseKey, name: deviceName)
        let data = try await sendDodoPost(path: "/licenses/activate", body: payload)
        guard let decoded = try? JSONDecoder().decode(DodoActivateResponse.self, from: data),
              let instanceID = decoded.resolvedInstanceID
        else {
            throw LicenseError.invalidResponse("Missing license_key_instance_id (lki_) in activate response")
        }
        return instanceID
    }

    private nonisolated static func postValidate(
        licenseKey: String,
        instanceID: String
    ) async throws -> Bool {
        let payload = DodoValidateRequest(license_key: licenseKey, license_key_instance_id: instanceID)
        let data = try await sendDodoPost(path: "/licenses/validate", body: payload)
        guard let decoded = try? JSONDecoder().decode(DodoValidateResponse.self, from: data) else {
            throw LicenseError.invalidResponse("Missing valid flag in validate response")
        }
        return decoded.valid
    }

    private nonisolated static func postDeactivate(
        licenseKey: String,
        instanceID: String
    ) async throws {
        let payload = DodoDeactivateRequest(license_key: licenseKey, license_key_instance_id: instanceID)
        _ = try await sendDodoPost(path: "/licenses/deactivate", body: payload)
    }

    private nonisolated static func sendDodoPost<Body: Encodable>(
        path: String,
        body: Body
    ) async throws -> Data {
        guard let url = URL(string: dodoBaseURL + path) else {
            throw LicenseError.invalidEndpointURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw LicenseError.networkError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw LicenseError.invalidResponse("Non-HTTP response")
        }

        guard (200..<300).contains(http.statusCode) else {
            let serverMessage = extractErrorMessage(from: data)
            switch http.statusCode {
            case 403:
                throw LicenseError.inactiveLicense(serverMessage.map { "\($0) (403)" })
            case 404:
                throw LicenseError.licenseNotFound
            case 422:
                throw LicenseError.activationLimitReached(serverMessage.map { "\($0) (422)" })
            default:
                throw LicenseError.httpError(
                    http.statusCode,
                    serverMessage ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
                )
            }
        }

        return data
    }

    private nonisolated static func extractErrorMessage(from data: Data) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let message = json["message"] as? String, !message.isEmpty {
                return message
            }
            if let errorDict = json["error"] as? [String: Any],
               let message = errorDict["message"] as? String,
               !message.isEmpty {
                return message
            }
            if let errorText = json["error"] as? String, !errorText.isEmpty {
                return errorText
            }
            if let detail = json["detail"] as? String, !detail.isEmpty {
                return detail
            }
        }
        return nil
    }

    // MARK: - Secure Local File Persistence (0600)

    private nonisolated static func licenseFileURL(createDirectoryIfNeeded: Bool) throws -> URL {
        let directory = try SecureFileIO.appSupportDirectory(createIfNeeded: createDirectoryIfNeeded)
        return directory.appendingPathComponent("license.json", isDirectory: false)
    }

    private nonisolated static func loadStoredLicense() -> StoredLicense? {
        guard let url = try? licenseFileURL(createDirectoryIfNeeded: false),
              let data = try? Data(contentsOf: url)
        else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(StoredLicense.self, from: data)
    }

    private nonisolated static func saveStoredLicense(_ license: StoredLicense) throws {
        let url = try licenseFileURL(createDirectoryIfNeeded: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(license)
        try SecureFileIO.writeAtomic0600(data, to: url)
    }

    private nonisolated static func deleteStoredLicense() {
        guard let url = try? licenseFileURL(createDirectoryIfNeeded: false) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Utilities

    private nonisolated static func decodeFlexibleBase64(_ input: String) -> Data? {
        var normalized = input
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder > 0 {
            normalized.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: normalized)
    }

    private static func currentDeviceName() -> String {
        let trimmed = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            return trimmed
        }
        return "Mac"
    }

    private nonisolated static func calendarDayString(for date: Date) -> String {
        let comps = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }
}
