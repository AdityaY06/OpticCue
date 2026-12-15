import AppKit
import Foundation
import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    static let captureQuestion = Self(
        "captureQuestion",
        initial: .init(.x, modifiers: [.command, .shift])
    )
    static let clearOverlay = Self(
        "clearOverlay",
        initial: .init(.c, modifiers: [.command, .shift])
    )
    static let stopAutomation = Self(
        "stopAutomation",
        initial: .init(.k, modifiers: [.command, .shift])
    )
    static let toggleFrames = Self(
        "toggleFrames",
        initial: .init(.f, modifiers: [.command, .shift])
    )
    static let askOpticCue = Self(
        "askOpticCue",
        initial: .init(.a, modifiers: [.command, .shift])
    )
    static let togglePauseAutomation = Self(
        "togglePauseAutomation",
        initial: .init(.p, modifiers: [.command, .shift])
    )
}

@MainActor
final class HotkeyManager {
    private var listenerTasks: [Task<Void, Never>] = []
    private var globalEscapeMonitor: Any?
    private var localEscapeMonitor: Any?

    func start(
        onCaptureQuestion: @escaping @MainActor () -> Void,
        onClearOverlay: @escaping @MainActor () -> Void,
        onStopAutomation: @escaping @MainActor () -> Void,
        onTogglePauseAutomation: @escaping @MainActor () -> Void,
        onToggleFrames: @escaping @MainActor () -> Void = {},
        onAskOpticCue: @escaping @MainActor () -> Void = {}
    ) {
        stop()

        listenerTasks = [
            listen(for: .captureQuestion, action: onCaptureQuestion),
            listen(for: .clearOverlay, action: onClearOverlay),
            listen(for: .stopAutomation, action: onStopAutomation),
            listen(for: .togglePauseAutomation, action: onTogglePauseAutomation),
            listen(for: .toggleFrames, action: onToggleFrames),
            listen(for: .askOpticCue, action: onAskOpticCue)
        ]
    }

    func stop() {
        for task in listenerTasks {
            task.cancel()
        }
        listenerTasks.removeAll()
        removeEscapeKillSwitch()
    }

    func installEscapeKillSwitch(onEscape: @escaping @MainActor () -> Void) {
        removeEscapeKillSwitch()

        globalEscapeMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53 else { return }
            Task { @MainActor in
                onEscape()
            }
        }

        localEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 {
                Task { @MainActor in
                    onEscape()
                }
                return nil
            }
            return event
        }
    }

    func removeEscapeKillSwitch() {
        if let globalEscapeMonitor {
            NSEvent.removeMonitor(globalEscapeMonitor)
            self.globalEscapeMonitor = nil
        }
        if let localEscapeMonitor {
            NSEvent.removeMonitor(localEscapeMonitor)
            self.localEscapeMonitor = nil
        }
    }

    private func listen(
        for name: KeyboardShortcuts.Name,
        action: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        Task { @MainActor in
            for await _ in KeyboardShortcuts.events(.keyDown, for: name) {
                guard !Task.isCancelled else { break }
                action()
            }
        }
    }
}
