import AppKit
import Foundation
import Security

/// Keeps macOS privacy permissions working across upgrades.
///
/// macOS ties Screen Recording / Accessibility grants to the app's code-signing requirement. When that requirement
/// changes (any ad-hoc build, or the switch to a stable signing certificate), System Settings keeps the old entry:
/// it still looks switched on, but no longer matches the app, so turning it on again does nothing. The fix is to
/// remove OpticCue's own entries with `tccutil` so macOS asks afresh.
enum PermissionRepair {
    nonisolated static let services = ["ScreenCapture", "Accessibility"]
    private nonisolated static let requirementDefaultsKey = "opticcue.lastSigningRequirement"

    /// The running app's designated requirement, e.g. `identifier "…" and certificate leaf = H"…"`.
    nonisolated static func currentDesignatedRequirement() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess, let requirement else { return nil }
        var text: CFString?
        guard SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text else { return nil }
        return text as String
    }

    /// Ad-hoc signatures change with every build, so grants never survive an upgrade.
    nonisolated static func isAdHocRequirement(_ requirement: String?) -> Bool {
        guard let requirement else { return true }
        return requirement.contains("cdhash")
    }

    /// Decides whether stale permission entries must be cleared at launch.
    /// - Clears when the signing requirement changed since the last launch and a permission is now missing.
    /// - Clears on the first launch that records a requirement if a permission is missing (older versions left
    ///   entries that can never match again).
    nonisolated static func shouldResetAtLaunch(previous: String?, current: String?, permissionsMissing: Bool) -> Bool {
        guard permissionsMissing, let current else { return false }
        return previous != current
    }

    /// Runs at launch, before permissions are requested. Returns true if stale entries were cleared.
    @MainActor
    @discardableResult
    static func repairIfSigningChanged(hasScreenRecording: Bool, hasAccessibility: Bool, defaults: UserDefaults = .standard) -> Bool {
        let current = currentDesignatedRequirement()
        let previous = defaults.string(forKey: requirementDefaultsKey)
        let missing = !hasScreenRecording || !hasAccessibility
        let reset = shouldResetAtLaunch(previous: previous, current: current, permissionsMissing: missing)
        if reset {
            var cleared: [String] = []
            if !hasScreenRecording { cleared.append("ScreenCapture") }
            if !hasAccessibility { cleared.append("Accessibility") }
            resetEntries(cleared)
            DiagnosticLog.shared.record("Signing changed — cleared stale permission entries: \(cleared.joined(separator: ", "))")
        }
        if let current {
            defaults.set(current, forKey: requirementDefaultsKey)
        }
        return reset
    }

    /// Removes OpticCue's own entries for the given privacy services (no admin password needed).
    @discardableResult
    static func resetEntries(_ services: [String] = PermissionRepair.services) -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier else { return false }
        var allOK = true
        for service in services {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            process.arguments = ["reset", service, bundleID]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
                allOK = allOK && process.terminationStatus == 0
            } catch {
                allOK = false
            }
        }
        return allOK
    }

    /// Quits and reopens OpticCue (macOS only applies a new Screen Recording grant after a relaunch).
    @MainActor
    static func relaunch() {
        let path = Bundle.main.bundleURL.path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "sleep 1; /usr/bin/open -n \"$0\"", path]
        try? process.run()
        NSApp.terminate(nil)
    }
}
