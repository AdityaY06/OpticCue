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
}

@MainActor
final class HotkeyManager {
    private var listenerTasks: [Task<Void, Never>] = []

    func start(
        onCaptureQuestion: @escaping @MainActor () -> Void,
        onClearOverlay: @escaping @MainActor () -> Void
    ) {
        stop()

        listenerTasks = [
            listen(for: .captureQuestion, action: onCaptureQuestion),
            listen(for: .clearOverlay, action: onClearOverlay)
        ]
    }

    func stop() {
        for task in listenerTasks {
            task.cancel()
        }
        listenerTasks.removeAll()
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
