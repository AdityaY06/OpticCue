import CoreGraphics
import Foundation

/// A saved layout for one kind of workspace ("Web Dev Split IDE", "DSA Coding IDE", "MCQ Quick Review"):
/// QuestionFrame / NavFrame geometry plus the preferred mode, assistance level and repair limit.
struct WorkspaceProfile: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var name: String
    var questionFrame: CGRect?
    var navFrame: CGRect?
    var assistanceMode: String
    var assistanceLevel: String
    var maxSelfHealRetries: Int
    var savedAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        questionFrame: CGRect?,
        navFrame: CGRect?,
        assistanceMode: String,
        assistanceLevel: String,
        maxSelfHealRetries: Int,
        savedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.questionFrame = questionFrame
        self.navFrame = navFrame
        self.assistanceMode = assistanceMode
        self.assistanceLevel = assistanceLevel
        self.maxSelfHealRetries = maxSelfHealRetries
        self.savedAt = savedAt
    }

    /// One-line description for menus, e.g. "AutoPilot · Agent · 4 fixes".
    var detail: String {
        let mode = AppState.AssistanceMode(rawValue: assistanceMode)?.displayName ?? assistanceMode
        let level = AssistanceLevel(rawValue: assistanceLevel)?.shortName ?? assistanceLevel
        return "\(mode) · \(level) · \(maxSelfHealRetries) fix\(maxSelfHealRetries == 1 ? "" : "es")"
    }
}

/// Stores profiles in UserDefaults (local only, like every other OpticCue setting).
@MainActor
final class WorkspaceProfileStore: ObservableObject {
    static let shared = WorkspaceProfileStore()
    nonisolated static let defaultsKey = "opticcue.workspaceProfiles.v1"
    nonisolated static let maxProfiles = 12

    @Published private(set) var profiles: [WorkspaceProfile] = []
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        profiles = Self.decode(defaults.data(forKey: Self.defaultsKey))
    }

    nonisolated static func decode(_ data: Data?) -> [WorkspaceProfile] {
        guard let data, let list = try? JSONDecoder().decode([WorkspaceProfile].self, from: data) else { return [] }
        return list
    }

    nonisolated static func encode(_ profiles: [WorkspaceProfile]) -> Data? {
        try? JSONEncoder().encode(profiles)
    }

    /// Saves (or replaces, by case-insensitive name) a profile; newest first.
    nonisolated static func upserting(_ profile: WorkspaceProfile, into list: [WorkspaceProfile]) -> [WorkspaceProfile] {
        var updated = list.filter { $0.name.caseInsensitiveCompare(profile.name) != .orderedSame }
        updated.insert(profile, at: 0)
        return Array(updated.prefix(maxProfiles))
    }

    func save(_ profile: WorkspaceProfile) {
        profiles = Self.upserting(profile, into: profiles)
        persist()
    }

    func delete(_ profile: WorkspaceProfile) {
        profiles.removeAll { $0.id == profile.id }
        persist()
    }

    private func persist() {
        if let data = Self.encode(profiles) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}
