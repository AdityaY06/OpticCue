import AppKit
import Foundation

@MainActor
final class DiagnosticLog: ObservableObject {
    struct Event: Identifiable, Sendable, Equatable {
        let id = UUID()
        let timestamp: Date
        let message: String
    }

    static let shared = DiagnosticLog()
    private static let maxEvents = 50

    @Published private(set) var events: [Event] = []

    func record(_ rawMessage: String) {
        let sanitized = Self.sanitizeDiagnosticMessage(rawMessage)
        events.append(Event(timestamp: Date(), message: sanitized))
        if events.count > Self.maxEvents {
            events.removeFirst(events.count - Self.maxEvents)
        }
    }

    func clear() {
        events.removeAll()
    }

    nonisolated static func redactSecret(_ secret: String) -> String {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "(none)" }
        if trimmed.count <= 4 {
            return "••••"
        }
        return "••••\(trimmed.suffix(4))"
    }

    nonisolated static func sanitizeDiagnosticMessage(_ raw: String) -> String {
        // Redact common API key prefixes or Bearer tokens if ever present in error strings.
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"(AIza[0-9A-Za-z\-_]{12,})"#,
            #"(sk-[A-Za-z0-9\-_]{12,})"#,
            #"(gsk_[A-Za-z0-9\-_]{12,})"#,
            #"(OPTICCUE-M-[A-Za-z0-9+/=._\-]{8,})"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "[REDACTED]")
            }
        }
        return text
    }

    func buildSummaryReport(appState: AppState, licenseManager: LicenseManager) -> String {
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.4.0"
        let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "3"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let screenScales = NSScreen.screens.enumerated().map { index, screen in
            let w = Int(screen.frame.width)
            let h = Int(screen.frame.height)
            let scale = String(format: "%.1fx", screen.backingScaleFactor)
            return "Display \(index + 1): \(w)x\(h) @ \(scale)"
        }.joined(separator: "; ")

        let iso = ISO8601DateFormatter()
        let recentLines = events.suffix(20).map { event in
            "- [\(iso.string(from: event.timestamp))] \(event.message)"
        }
        let eventsSection = recentLines.isEmpty ? "- (no events recorded)" : recentLines.joined(separator: "\n")

        return """
        OpticCue Diagnostic Summary
        ===========================
        App Version: \(appVersion) (\(buildNumber))
        macOS: \(osVersion)
        Displays: \(screenScales.isEmpty ? "Unknown" : screenScales)
        Screen Recording: \(appState.hasScreenRecordingPermission ? "Granted" : "Not Granted")
        Accessibility: \(appState.hasAccessibilityPermission ? "Granted" : "Not Granted")
        Plan Tier: \(licenseManager.tier.rawValue)
        Assistance Mode: \(appState.assistanceMode.displayName)
        Grounding Mode: \(appState.groundingMode.displayName)
        Accuracy Preset: \(appState.accuracyPreset.displayName)
        Provider / Model: \(appState.provider.displayName) / \(appState.modelName)
        Fallback Model: \(appState.fallbackModelName.isEmpty ? "(none)" : appState.fallbackModelName)
        Allow Submit Clicks: \(appState.allowSubmitClicks ? "YES" : "NO")
        API Slots Enabled: \(appState.apiPool.filter(\.isEnabled).count)/\(appState.apiPool.count)

        Recent Sanitized Events (last \(min(events.count, 20))):
        \(eventsSection)
        """
    }
}
