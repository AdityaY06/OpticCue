import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

enum AccessibilityHelper {
    static func isTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    static func requestPermissionIfNeeded() -> Bool {
        if AXIsProcessTrusted() {
            return true
        }
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    @MainActor
    static func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Coordinate Helpers

    @MainActor
    static func primaryDisplayHeight() -> CGFloat {
        let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first
        return primary?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height
    }

    static func quartzRect(fromAppKitRect rect: CGRect, primaryDisplayHeight: CGFloat) -> CGRect {
        ScreenCaptureService.quartzRect(fromAppKitRect: rect, primaryDisplayHeight: primaryDisplayHeight)
    }

    static func quartzScreenPoint(
        forNormalizedTopLeftRect normalizedRect: CGRect,
        insideQuartzRect containerRect: CGRect
    ) -> CGPoint {
        CGPoint(
            x: containerRect.minX + normalizedRect.midX * containerRect.width,
            y: containerRect.minY + normalizedRect.midY * containerRect.height
        )
    }

    /// Converts a Vision normalized `[0, 1]` bounding box (bottom-left origin) into a top-left `[0, 1]` rect.
    static func topLeftNormalizedRect(fromVisionNormalizedRect visionRect: CGRect) -> CGRect {
        let minX = min(max(visionRect.minX, 0), 1)
        let minY = min(max(visionRect.minY, 0), 1)
        let maxX = min(max(visionRect.maxX, minX), 1)
        let maxY = min(max(visionRect.maxY, minY), 1)
        return CGRect(
            x: minX,
            y: min(max(1.0 - maxY, 0), 1),
            width: maxX - minX,
            height: maxY - minY
        )
    }

    /// Maps a Vision normalized bounding box (bottom-left origin inside a crop) to Quartz CGEvent coordinates
    /// using the exact same top-left normalized conversion helper used by QuestionFrame option clicks.
    static func quartzScreenPoint(
        forVisionNormalizedRect visionRect: CGRect,
        insideQuartzRect containerRect: CGRect
    ) -> CGPoint {
        let topLeftRect = topLeftNormalizedRect(fromVisionNormalizedRect: visionRect)
        return quartzScreenPoint(
            forNormalizedTopLeftRect: topLeftRect,
            insideQuartzRect: containerRect
        )
    }

    static func currentMouseLocationQuartz() -> CGPoint? {
        CGEvent(source: nil)?.location
    }

    // MARK: - Synthetic Mouse & Keyboard Dispatch

    static func moveCursor(to point: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        if let move = CGEvent(
            mouseEventSource: source,
            mouseType: .mouseMoved,
            mouseCursorPosition: point,
            mouseButton: .left
        ) {
            move.post(tap: .cghidEventTap)
        }
    }

    static func restoreCursor(to point: CGPoint) {
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
        moveCursor(to: point)
    }

    static func postLeftClick(at point: CGPoint) async throws {
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))

        let source = CGEventSource(stateID: .hidSystemState)
        if let move = CGEvent(
            mouseEventSource: source,
            mouseType: .mouseMoved,
            mouseCursorPosition: point,
            mouseButton: .left
        ) {
            move.post(tap: .cghidEventTap)
        }
        try await Task.sleep(for: .milliseconds(18))
        if let down = CGEvent(
            mouseEventSource: source,
            mouseType: .leftMouseDown,
            mouseCursorPosition: point,
            mouseButton: .left
        ) {
            down.post(tap: .cghidEventTap)
        }
        try await Task.sleep(for: .milliseconds(16))
        if let up = CGEvent(
            mouseEventSource: source,
            mouseType: .leftMouseUp,
            mouseCursorPosition: point,
            mouseButton: .left
        ) {
            up.post(tap: .cghidEventTap)
        }
        // Allow WindowServer to process leftMouseUp at `point` before any cursor restore warps away.
        try await Task.sleep(for: .milliseconds(20))
    }

    static func postKeyCombo(virtualKey: CGKeyCode, flags: CGEventFlags = []) async throws {
        let source = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true) {
            down.flags = flags
            down.post(tap: .cghidEventTap)
        }
        try await Task.sleep(for: .milliseconds(12))
        if let up = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false) {
            up.flags = flags
            up.post(tap: .cghidEventTap)
        }
    }

    static func postUnicodeCharacter(_ scalarString: String) async throws {
        let source = CGEventSource(stateID: .hidSystemState)
        var utf16 = Array(scalarString.utf16)
        guard !utf16.isEmpty else { return }

        if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) {
            down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
            down.post(tap: .cghidEventTap)
        }
        try await Task.sleep(for: .milliseconds(8))
        if let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
            up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
            up.post(tap: .cghidEventTap)
        }
    }

    // MARK: - AXUIElement Editable Field Lookup

    static func findEditableTextFieldCenter(insideQuartzRect containerRect: CGRect) -> CGPoint? {
        guard isTrusted(), containerRect.width > 4, containerRect.height > 4 else {
            return nil
        }

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let systemWide = AXUIElementCreateSystemWide()
        var discoveredPIDs: [pid_t] = []

        // Probe a coarse 3x3 grid inside QuestionFrame first for fast hit-testing.
        let fractions: [CGFloat] = [0.5, 0.25, 0.75]
        for fy in fractions {
            for fx in fractions {
                let px = Float(containerRect.minX + containerRect.width * fx)
                let py = Float(containerRect.minY + containerRect.height * fy)
                var hit: AXUIElement?
                if AXUIElementCopyElementAtPosition(systemWide, px, py, &hit) == .success, let hit {
                    var pid: pid_t = 0
                    if AXUIElementGetPid(hit, &pid) == .success, pid != currentPID, !discoveredPIDs.contains(pid) {
                        discoveredPIDs.append(pid)
                    }
                    if let rect = editableElementRectIfMatch(hit, inside: containerRect) {
                        return clampedCenter(of: rect, inside: containerRect)
                    }
                }
            }
        }

        // Fall back to breadth-first traversal of the target application's focused window.
        if let frontApp = NSWorkspace.shared.frontmostApplication,
           frontApp.processIdentifier != currentPID,
           !discoveredPIDs.contains(frontApp.processIdentifier) {
            discoveredPIDs.append(frontApp.processIdentifier)
        }

        for pid in discoveredPIDs {
            let appElement = AXUIElementCreateApplication(pid)
            var roots: [AXUIElement] = []
            if let focusedWindow = copyElementAttribute(appElement, attribute: kAXFocusedWindowAttribute as CFString) {
                roots.append(focusedWindow)
            }
            if let mainWindow = copyElementAttribute(appElement, attribute: kAXMainWindowAttribute as CFString) {
                roots.append(mainWindow)
            }
            if roots.isEmpty {
                roots.append(appElement)
            }

            if let rect = bfsEditableTextField(from: roots, inside: containerRect) {
                return clampedCenter(of: rect, inside: containerRect)
            }
        }

        return nil
    }

    private static func bfsEditableTextField(
        from roots: [AXUIElement],
        inside containerRect: CGRect
    ) -> CGRect? {
        var queue: [(element: AXUIElement, depth: Int)] = roots.map { ($0, 0) }
        var head = 0
        let maxNodes = 320
        let maxDepth = 12

        while head < queue.count && head < maxNodes {
            let (element, depth) = queue[head]
            head += 1

            if let matchRect = editableElementRectIfMatch(element, inside: containerRect) {
                return matchRect
            }

            guard depth < maxDepth else { continue }
            if let children = copyChildrenAttribute(element) {
                for child in children.prefix(40) {
                    queue.append((child, depth + 1))
                }
            }
        }
        return nil
    }

    private static func editableElementRectIfMatch(_ element: AXUIElement, inside containerRect: CGRect) -> CGRect? {
        guard let role = copyStringAttribute(element, attribute: kAXRoleAttribute as CFString) else {
            return nil
        }
        let targetRoles: Set<String> = [
            kAXTextFieldRole as String,
            kAXTextAreaRole as String,
            kAXComboBoxRole as String
        ]
        guard targetRoles.contains(role) else { return nil }

        if let enabled = copyBoolAttribute(element, attribute: kAXEnabledAttribute as CFString), !enabled {
            return nil
        }

        var isSettable: DarwinBoolean = false
        let settableStatus = AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &isSettable)
        if settableStatus == .success && !isSettable.boolValue {
            return nil
        }

        guard let frame = copyFrame(of: element) else { return nil }
        let intersection = frame.intersection(containerRect)
        guard !intersection.isNull, intersection.width >= 8, intersection.height >= 8 else {
            return nil
        }
        return intersection
    }

    private static func clampedCenter(of rect: CGRect, inside container: CGRect) -> CGPoint {
        let x = min(max(rect.midX, container.minX + 4), container.maxX - 4)
        let y = min(max(rect.midY, container.minY + 4), container.maxY - 4)
        return CGPoint(x: x, y: y)
    }

    /// Inspects the currently focused Accessibility element to determine whether it contains non-empty draft text
    /// (distinct from placeholder text) before issuing `Cmd+A` + Backspace.
    static func focusedElementHasNonEmptyDraftText() -> Bool {
        guard isTrusted() else { return false }
        let systemWide = AXUIElementCreateSystemWide()
        guard let focused = copyElementAttribute(systemWide, attribute: kAXFocusedUIElementAttribute as CFString) else {
            return false
        }
        if let charCount = copyIntAttribute(focused, attribute: kAXNumberOfCharactersAttribute as CFString) {
            return charCount > 0
        }
        if let value = copyStringAttribute(focused, attribute: kAXValueAttribute as CFString) {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }
            if let placeholder = copyStringAttribute(focused, attribute: kAXPlaceholderValueAttribute as CFString),
               trimmed == placeholder.trimmingCharacters(in: .whitespacesAndNewlines) {
                return false
            }
            return true
        }
        return false
    }

    private static func copyIntAttribute(_ element: AXUIElement, attribute: CFString) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let num = value as? NSNumber
        else {
            return nil
        }
        return num.intValue
    }

    private static func copyElementAttribute(_ element: AXUIElement, attribute: CFString) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID()
        else {
            return nil
        }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private static func copyChildrenAttribute(_ element: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
              let array = value as? [AXUIElement]
        else {
            return nil
        }
        return array
    }

    private static func copyStringAttribute(_ element: AXUIElement, attribute: CFString) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func copyBoolAttribute(_ element: AXUIElement, attribute: CFString) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let num = value as? NSNumber
        else {
            return nil
        }
        return num.boolValue
    }

    private static func copyFrame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef,
              let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID()
        else {
            return nil
        }
        let posValue = unsafeDowncast(posRef, to: AXValue.self)
        let sizeValue = unsafeDowncast(sizeRef, to: AXValue.self)
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posValue, .cgPoint, &point),
              AXValueGetValue(sizeValue, .cgSize, &size),
              size.width > 0,
              size.height > 0
        else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }
}
