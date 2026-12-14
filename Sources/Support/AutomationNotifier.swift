import Foundation
@preconcurrency import UserNotifications

/// Posts a macOS notification when a hands-free run ends or needs attention, so the user can look away
/// from the quiz window. Permission is requested lazily, the first time it is actually needed.
enum AutomationNotifier {
    enum Outcome: Equatable {
        case finished(answered: Int)
        case needsAttention(reason: String)
    }

    static func content(for outcome: Outcome, modeName: String) -> (title: String, body: String) {
        switch outcome {
        case .finished(let answered):
            return (
                "\(modeName) finished",
                answered > 0 ? "Answered \(answered) question\(answered == 1 ? "" : "s"). Open OpticCue to review the session." : "The run ended. Open OpticCue to review."
            )
        case .needsAttention(let reason):
            let cleaned = reason.replacingOccurrences(of: "Paused: ", with: "")
            return ("\(modeName) paused — needs you", cleaned.isEmpty ? "Open OpticCue to resume." : cleaned)
        }
    }

    static func post(_ outcome: Outcome, modeName: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let message = content(for: outcome, modeName: modeName)
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = message.title
            content.body = message.body
            content.sound = .default
            let request = UNNotificationRequest(identifier: "opticcue.automation.\(UUID().uuidString)", content: content, trigger: nil)
            center.add(request)
        }
    }
}
