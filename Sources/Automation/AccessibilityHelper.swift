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
        CoordinateMapper.quartzPoint(normalized: CGPoint(x: normalizedRect.midX, y: normalizedRect.midY), inQuartzFrame: containerRect)
    }

    /// Converts a Vision normalized `[0, 1]` bounding box (bottom-left origin) into a top-left `[0, 1]` rect.
    static func topLeftNormalizedRect(fromVisionNormalizedRect visionRect: CGRect) -> CGRect {
        CoordinateMapper.topLeftNormalizedRect(fromVisionNormalizedRect: visionRect)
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

    /// Quartz bounds of every active display (multi-monitor safe; secondary displays may be negative).
    static func activeDisplayBounds() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }

    static func postLeftClick(at requestedPoint: CGPoint) async throws {
        let point = CoordinateMapper.clampToDisplays(requestedPoint, displays: activeDisplayBounds())
        releaseAllModifiers()
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))

        let source = CGEventSource(stateID: .hidSystemState)
        if let move = CGEvent(
            mouseEventSource: source,
            mouseType: .mouseMoved,
            mouseCursorPosition: point,
            mouseButton: .left
        ) {
            move.flags = []
            move.post(tap: .cghidEventTap)
        }
        try await Task.sleep(for: .milliseconds(25))
        if let down = CGEvent(
            mouseEventSource: source,
            mouseType: .leftMouseDown,
            mouseCursorPosition: point,
            mouseButton: .left
        ) {
            // Chromium/Electron drop clicks whose click state is 0.
            down.setIntegerValueField(.mouseEventClickState, value: 1)
            // Never a ⌘/⌥/⇧-click, whatever the modifier state left by an earlier shortcut.
            down.flags = []
            down.post(tap: .cghidEventTap)
        }
        // A 45ms press reads as a deliberate click to web frameworks that debounce very short presses.
        try await Task.sleep(for: .milliseconds(45))
        if let up = CGEvent(
            mouseEventSource: source,
            mouseType: .leftMouseUp,
            mouseCursorPosition: point,
            mouseButton: .left
        ) {
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            up.flags = []
            up.post(tap: .cghidEventTap)
        }
        // Allow WindowServer to process leftMouseUp at `point` before any cursor restore warps away.
        try await Task.sleep(for: .milliseconds(30))
    }

    /// Scrolls the view under `point` by `lines` (negative = down) in small steps, so web panes scroll smoothly.
    static func postScroll(at point: CGPoint, lines: Int32, step: Int32 = 6) async throws {
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(boolean_t(1))
        let source = CGEventSource(stateID: .hidSystemState)
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            move.post(tap: .cghidEventTap)
        }
        try await Task.sleep(for: .milliseconds(30))
        var remaining = lines
        let stepSize = max(1, abs(step))
        while remaining != 0 {
            try Task.checkCancellation()
            let delta = remaining < 0 ? max(remaining, -stepSize) : min(remaining, stepSize)
            if let scroll = CGEvent(
                scrollWheelEvent2Source: source,
                units: .line,
                wheelCount: 1,
                wheel1: delta,
                wheel2: 0,
                wheel3: 0
            ) {
                scroll.location = point
                scroll.post(tap: .cghidEventTap)
            }
            remaining -= delta
            try await Task.sleep(for: .milliseconds(35))
        }
    }

    // MARK: - Modifier hygiene (v2.5)
    //
    // A key-up posted with `.maskCommand` still set, through the shared HID event source, leaves the system
    // believing ⌘ is held. The next synthetic click then arrives as ⌘-click — in Monaco / VS Code-style editors
    // that is "Go to Definition" / the References peek widget. Every shortcut therefore presses the real
    // modifier keys, releases them explicitly, and ends with a flags-cleared event; every mouse event is
    // posted with empty flags.

    /// Virtual key codes of the left-hand modifier keys for `flags`, in press order.
    nonisolated static func modifierKeyCodes(for flags: CGEventFlags) -> [CGKeyCode] {
        var codes: [CGKeyCode] = []
        if flags.contains(.maskControl) { codes.append(0x3B) }
        if flags.contains(.maskAlternate) { codes.append(0x3A) }
        if flags.contains(.maskShift) { codes.append(0x38) }
        if flags.contains(.maskCommand) { codes.append(0x37) }
        return codes
    }

    /// One posted key event in a shortcut, kept pure so the press/release order is unit-testable.
    struct KeyEventStep: Equatable, Sendable {
        let keyCode: CGKeyCode
        let keyDown: Bool
        let flags: CGEventFlags.RawValue
    }

    /// Modifiers down (accumulating flags) → key down/up with flags → modifiers up in reverse order, each with
    /// the flags still held after it, ending at empty flags.
    nonisolated static func keyComboSequence(virtualKey: CGKeyCode, flags: CGEventFlags) -> [KeyEventStep] {
        let modifierMasks: [(CGKeyCode, CGEventFlags)] = [(0x3B, .maskControl), (0x3A, .maskAlternate), (0x38, .maskShift), (0x37, .maskCommand)]
            .filter { flags.contains($0.1) }
        var steps: [KeyEventStep] = []
        var held: CGEventFlags = []
        for (code, mask) in modifierMasks {
            held.insert(mask)
            steps.append(KeyEventStep(keyCode: code, keyDown: true, flags: held.rawValue))
        }
        steps.append(KeyEventStep(keyCode: virtualKey, keyDown: true, flags: held.rawValue))
        steps.append(KeyEventStep(keyCode: virtualKey, keyDown: false, flags: held.rawValue))
        for (code, mask) in modifierMasks.reversed() {
            held.remove(mask)
            steps.append(KeyEventStep(keyCode: code, keyDown: false, flags: held.rawValue))
        }
        return steps
    }

    static func postKeyCombo(virtualKey: CGKeyCode, flags: CGEventFlags = []) async throws {
        let source = CGEventSource(stateID: .hidSystemState)
        for step in keyComboSequence(virtualKey: virtualKey, flags: flags) {
            if let event = CGEvent(keyboardEventSource: source, virtualKey: step.keyCode, keyDown: step.keyDown) {
                event.flags = CGEventFlags(rawValue: step.flags)
                event.post(tap: .cghidEventTap)
            }
            try await Task.sleep(for: .milliseconds(step.keyDown ? 10 : 8))
        }
        if !flags.isEmpty {
            releaseAllModifiers()
        }
    }

    /// Posts key-up for every modifier plus a flags-cleared event, so nothing stays "held" by our events.
    static func releaseAllModifiers() {
        let source = CGEventSource(stateID: .hidSystemState)
        for code in modifierKeyCodes(for: [.maskCommand, .maskShift, .maskAlternate, .maskControl]) {
            if let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) {
                up.flags = []
                up.post(tap: .cghidEventTap)
            }
        }
        if let cleared = CGEvent(source: source) {
            cleared.type = .flagsChanged
            cleared.flags = []
            cleared.post(tap: .cghidEventTap)
        }
    }

    /// Esc twice, 80 ms apart: closes Monaco's References peek, autocomplete and the inline find bar.
    static func dismissEditorPopups() async throws {
        try await postKeyCombo(virtualKey: 0x35)
        try await Task.sleep(for: .milliseconds(80))
        try await postKeyCombo(virtualKey: 0x35)
        try await Task.sleep(for: .milliseconds(60))
    }

    static func postUnicodeCharacter(_ scalarString: String) async throws {
        let source = CGEventSource(stateID: .hidSystemState)
        var utf16 = Array(scalarString.utf16)
        guard !utf16.isEmpty else { return }

        if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) {
            // Explicitly no modifiers: a held Cmd/Option must never turn typed text into shortcuts.
            down.flags = []
            down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
            down.post(tap: .cghidEventTap)
        }
        try await Task.sleep(for: .milliseconds(8))
        if let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
            up.flags = []
            up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
            up.post(tap: .cghidEventTap)
        }
    }

    // MARK: - Own-Window Click-Through (v2.2.0)

    /// Makes every OpticCue window ignore the mouse (HUD, NavFrame, overlay chrome, popovers) so a synthetic
    /// click can never land on our own UI. Returns a closure that restores the previous state.
    @MainActor
    static func makeOwnWindowsClickThrough() -> () -> Void {
        let saved: [(NSWindow, Bool)] = NSApp.windows
            .filter { $0.isVisible }
            .map { ($0, $0.ignoresMouseEvents) }
        for (window, _) in saved {
            window.ignoresMouseEvents = true
        }
        return {
            for (window, previous) in saved {
                window.ignoresMouseEvents = previous
            }
        }
    }

    // MARK: - Target App Activation (v2.2.0)

    /// PID of the frontmost normal-layer window under a Quartz (top-left origin) point, skipping OpticCue's own panels.
    static func windowOwnerPID(atQuartzPoint point: CGPoint) -> pid_t? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard let infos = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }
        for info in infos {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.contains(point)
            else {
                continue
            }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                continue
            }
            return pid
        }
        return nil
    }

    /// Brings the app (and the specific window) under `point` to the front so the next synthetic
    /// click is delivered to the page instead of being consumed as a focus-only click.
    /// Returns true when the owner was already frontmost or became frontmost within the timeout.
    @MainActor
    @discardableResult
    static func activateOwningApplication(atQuartzPoint point: CGPoint) async -> Bool {
        guard let pid = windowOwnerPID(atQuartzPoint: point),
              let app = NSRunningApplication(processIdentifier: pid)
        else {
            return false
        }
        enableWebAccessibility(pid: pid)

        let alreadyFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        if !alreadyFront {
            NSApp.yieldActivation(to: app)
            app.activate()
        }
        raiseWindow(atQuartzPoint: point, pid: pid)
        if alreadyFront { return true }

        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(25))
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                // Give the window server one frame to route key focus before the click lands.
                try? await Task.sleep(for: .milliseconds(40))
                return true
            }
        }
        return false
    }

    /// Chromium/Electron only build their web AX tree when an AT asks for it.
    static func enableWebAccessibility(pid: pid_t) {
        guard isTrusted() else { return }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }

    private static func raiseWindow(atQuartzPoint point: CGPoint, pid: pid_t) {
        guard isTrusted() else { return }
        let appElement = AXUIElementCreateApplication(pid)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(appElement, Float(point.x), Float(point.y), &hit) == .success,
              let hit,
              let window = copyElementAttribute(hit, attribute: kAXWindowAttribute as CFString)
        else {
            return
        }
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    }

    /// Clicks after activating the owning app; use for any click that must trigger a page handler.
    @MainActor
    static func postActivatedLeftClick(at point: CGPoint) async throws {
        await activateOwningApplication(atQuartzPoint: point)
        try await postLeftClick(at: point)
    }

    /// Fallback for clicks a page ignores: performs AXPress on the pressable element under `point`
    /// (button, link, radio, …) found by walking up to 6 ancestors. Returns true if an action was sent.
    @discardableResult
    static func pressAccessibilityElement(atQuartzPoint point: CGPoint) -> Bool {
        guard isTrusted() else { return false }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let root: AXUIElement
        if let pid = windowOwnerPID(atQuartzPoint: point) {
            root = AXUIElementCreateApplication(pid)
        } else {
            root = AXUIElementCreateSystemWide()
        }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit) == .success,
              var element = hit
        else {
            return false
        }
        var pid: pid_t = 0
        if AXUIElementGetPid(element, &pid) == .success, pid == ownPID {
            return false
        }

        for _ in 0..<6 {
            var actionsRef: CFArray?
            if AXUIElementCopyActionNames(element, &actionsRef) == .success,
               let actions = actionsRef as? [String],
               actions.contains(kAXPressAction as String) {
                return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
            }
            guard let parent = copyElementAttribute(element, attribute: kAXParentAttribute as CFString) else {
                return false
            }
            element = parent
        }
        return false
    }

    // MARK: - Text Field Focus & Verification (v2.2.0)

    /// Editable element under a Quartz point (or its nearest editable ancestor/descendant).
    static func editableElement(atQuartzPoint point: CGPoint) -> AXUIElement? {
        guard isTrusted() else { return nil }
        let root: AXUIElement
        if let pid = windowOwnerPID(atQuartzPoint: point) {
            root = AXUIElementCreateApplication(pid)
        } else {
            root = AXUIElementCreateSystemWide()
        }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit) == .success,
              var element = hit
        else {
            return nil
        }
        let probe = CGRect(x: point.x - 400, y: point.y - 300, width: 800, height: 600)
        for _ in 0..<4 {
            if editableElementRectIfMatch(element, inside: probe) != nil {
                return element
            }
            guard let parent = copyElementAttribute(element, attribute: kAXParentAttribute as CFString) else {
                break
            }
            element = parent
        }
        return nil
    }

    /// Asks the app to focus the element; harmless if the app ignores it (the click still focuses).
    @discardableResult
    static func focus(_ element: AXUIElement) -> Bool {
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    /// Current string value of the system-wide focused text element, if readable.
    static func focusedElementValue() -> String? {
        guard isTrusted() else { return nil }
        let systemWide = AXUIElementCreateSystemWide()
        guard let focused = copyElementAttribute(systemWide, attribute: kAXFocusedUIElementAttribute as CFString) else {
            return nil
        }
        return copyStringAttribute(focused, attribute: kAXValueAttribute as CFString)
    }

    /// True when the focused element is a text input (so keystrokes will not land on the page body).
    static func focusedElementIsEditable() -> Bool {
        guard isTrusted() else { return false }
        let systemWide = AXUIElementCreateSystemWide()
        guard let focused = copyElementAttribute(systemWide, attribute: kAXFocusedUIElementAttribute as CFString),
              let role = copyStringAttribute(focused, attribute: kAXRoleAttribute as CFString)
        else {
            return false
        }
        return [kAXTextFieldRole as String, kAXTextAreaRole as String, kAXComboBoxRole as String, "AXSearchField"]
            .contains(role)
            || copyBoolAttribute(focused, attribute: "AXEditable" as CFString) == true
    }

    /// True when the focused text element accepts multiple lines (AXTextArea).
    static func focusedElementIsMultiline() -> Bool {
        guard isTrusted() else { return false }
        let systemWide = AXUIElementCreateSystemWide()
        guard let focused = copyElementAttribute(systemWide, attribute: kAXFocusedUIElementAttribute as CFString),
              let role = copyStringAttribute(focused, attribute: kAXRoleAttribute as CFString)
        else {
            return false
        }
        return role == kAXTextAreaRole as String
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
