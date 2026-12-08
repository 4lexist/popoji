import AppKit
import ApplicationServices

@MainActor
protocol KeyboardMonitorDelegate: AnyObject {
    func keyboardMonitor(_ monitor: KeyboardMonitor, didMatch query: String, near caretBounds: CGRect)
    func keyboardMonitorMoveSelection(_ monitor: KeyboardMonitor, by offset: Int)
    func keyboardMonitorConfirmSelection(_ monitor: KeyboardMonitor)
    func keyboardMonitorCancelSelection(_ monitor: KeyboardMonitor)
}

final class KeyboardMonitor {
    private static let injectedEventMarker: Int64 = 0x504F504F4A49 // "POPOJI"

    weak var delegate: KeyboardMonitorDelegate?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var buffer = ""
    private(set) var isPickerVisible = false
    private var isInjectingText = false
    private var excludedBundleIdentifiers: Set<String> = []

    func setExcludedBundleIdentifiers(_ bundleIdentifiers: Set<String>) {
        excludedBundleIdentifiers = bundleIdentifiers
    }

    @discardableResult
    func start() -> Bool {
        guard eventTap == nil else { return true }

        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<KeyboardMonitor>.fromOpaque(refcon).takeUnretainedValue()
            return monitor.handle(type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        eventTap = tap
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    func stop() {
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
        buffer = ""
    }

    func setPickerVisible(_ visible: Bool) {
        isPickerVisible = visible
        if !visible { buffer = "" }
    }

    func replaceTrigger(with emoji: String) {
        let triggerLength = buffer.count
        isPickerVisible = false
        buffer = ""
        isInjectingText = true

        let source = CGEventSource(stateID: .combinedSessionState)
        for _ in 0..<triggerLength {
            postKey(source: source, keyCode: 51, keyDown: true)
            postKey(source: source, keyCode: 51, keyDown: false)
        }

        let utf16 = Array(emoji.utf16)
        let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
        utf16.withUnsafeBufferPointer { pointer in
            down?.keyboardSetUnicodeString(stringLength: pointer.count, unicodeString: pointer.baseAddress!)
        }
        down?.setIntegerValueField(.eventSourceUserData, value: Self.injectedEventMarker)
        down?.post(tap: .cghidEventTap)
        postKey(source: source, keyCode: 0, keyDown: false)

        DispatchQueue.main.async { [weak self] in self?.isInjectingText = false }
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown,
              !isInjectingText,
              event.getIntegerValueField(.eventSourceUserData) != Self.injectedEventMarker
        else { return Unmanaged.passUnretained(event) }

        if let bundleIdentifier = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
           excludedBundleIdentifiers.contains(bundleIdentifier) {
            resetForExcludedApplication()
            return Unmanaged.passUnretained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags

        if isPickerVisible {
            switch keyCode {
            case 125: // down
                Task { @MainActor in self.delegate?.keyboardMonitorMoveSelection(self, by: 1) }
                return nil
            case 126: // up
                Task { @MainActor in self.delegate?.keyboardMonitorMoveSelection(self, by: -1) }
                return nil
            case 36, 76: // return / keypad enter
                Task { @MainActor in self.delegate?.keyboardMonitorConfirmSelection(self) }
                return nil
            case 53: // escape
                Task { @MainActor in self.delegate?.keyboardMonitorCancelSelection(self) }
                return nil
            case 51 where flags.contains(.maskCommand) || flags.contains(.maskAlternate): // command / option-delete
                Task { @MainActor in self.delegate?.keyboardMonitorCancelSelection(self) }
                return Unmanaged.passUnretained(event)
            case 51: // delete
                if buffer.count > 1 {
                    buffer.removeLast()
                    notifyQueryChanged()
                } else {
                    buffer = ""
                    isPickerVisible = false
                    Task { @MainActor in self.delegate?.keyboardMonitorCancelSelection(self) }
                }
                return Unmanaged.passUnretained(event)
            default:
                if !flags.contains(.maskCommand),
                   !flags.contains(.maskControl),
                   !flags.contains(.maskAlternate),
                   let characters = event.keyboardCharacters,
                   characters.count == 1,
                   Self.isQueryCharacter(characters) {
                    buffer.append(characters.lowercased())
                    notifyQueryChanged()
                }
                return Unmanaged.passUnretained(event)
            }
        }

        if flags.contains(.maskCommand) || flags.contains(.maskControl) || flags.contains(.maskAlternate) {
            buffer = ""
            return Unmanaged.passUnretained(event)
        }

        guard let characters = event.keyboardCharacters, characters.count == 1 else {
            if keyCode == 51 { buffer = String(buffer.dropLast()) } else { buffer = "" }
            return Unmanaged.passUnretained(event)
        }

        let character = characters.lowercased()
        if character == ":" {
            buffer = Self.canStartTriggerAtFocusedSelection() ? ":" : ""
        } else if buffer.hasPrefix(":"), Self.isQueryCharacter(character) {
            buffer.append(character)
            if buffer.count >= 3 { notifyQueryChanged() }
        } else {
            buffer = ""
        }

        return Unmanaged.passUnretained(event)
    }

    private func resetForExcludedApplication() {
        buffer = ""
        guard isPickerVisible else { return }
        isPickerVisible = false
        Task { @MainActor in self.delegate?.keyboardMonitorCancelSelection(self) }
    }

    private func notifyQueryChanged() {
        let query = String(buffer.dropFirst())
        let caretBounds = Self.focusedCaretBounds() ?? CGRect(origin: NSEvent.mouseLocation, size: .zero)
        Task { @MainActor in self.delegate?.keyboardMonitor(self, didMatch: query, near: caretBounds) }
    }

    private static func isQueryCharacter(_ character: String) -> Bool {
        character.range(of: "^[a-zA-Z0-9+ -]$", options: .regularExpression) != nil
    }

    private func postKey(source: CGEventSource?, keyCode: CGKeyCode, keyDown: Bool) {
        let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: keyDown)
        event?.setIntegerValueField(.eventSourceUserData, value: Self.injectedEventMarker)
        event?.post(tap: .cghidEventTap)
    }

    private static func focusedElement() -> AXUIElement? {
        let system = AXUIElementCreateSystemWide()
        var focusedValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focusedValue) == .success,
              let focusedValue,
              CFGetTypeID(focusedValue) == AXUIElementGetTypeID()
        else { return nil }
        return (focusedValue as! AXUIElement)
    }

    private static func canStartTriggerAtFocusedSelection() -> Bool {
        // The event tap sees the colon before it replaces the current selection.
        guard let focused = focusedElement(),
              let (_, selection) = selectedTextRange(in: focused)
        else { return false }
        if selection.location == 0 { return true }
        guard selection.location > 0 else { return false }

        var precedingRange = CFRange(location: selection.location - 1, length: 1)
        var precedingValue: CFTypeRef?
        if let rangeValue = AXValueCreate(.cfRange, &precedingRange),
           AXUIElementCopyParameterizedAttributeValue(
               focused,
               kAXStringForRangeParameterizedAttribute as CFString,
               rangeValue,
               &precedingValue
           ) == .success,
           let text = precedingValue as? String,
           let character = text.last {
            return character.isWhitespace
        }

        var textValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focused, kAXValueAttribute as CFString, &textValue) == .success,
              let text = textValue as? NSString,
              precedingRange.location < text.length
        else { return false }
        let character = text.character(at: precedingRange.location)
        return Unicode.Scalar(character).map { CharacterSet.whitespacesAndNewlines.contains($0) } == true
    }

    private static func focusedCaretBounds() -> CGRect? {
        guard let primaryScreen = NSScreen.screens.first,
              let focused = focusedElement()
        else { return nil }

        if let rect = selectedTextBounds(in: focused) ?? textMarkerBounds(in: focused) {
            return appKitBounds(rect, on: primaryScreen)
        }
        return nil
    }

    private static func selectedTextRange(in element: AXUIElement) -> (AXValue, CFRange)? {
        var rangeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeValue) == .success,
              let rangeValue,
              CFGetTypeID(rangeValue) == AXValueGetTypeID()
        else { return nil }

        let selectedRangeValue = rangeValue as! AXValue
        var selectedRange = CFRange()
        guard AXValueGetType(selectedRangeValue) == .cfRange,
              AXValueGetValue(selectedRangeValue, .cfRange, &selectedRange)
        else { return nil }
        return (selectedRangeValue, selectedRange)
    }

    private static func selectedTextBounds(in element: AXUIElement) -> CGRect? {
        guard let (selectedRangeValue, selectedRange) = selectedTextRange(in: element) else { return nil }
        let selectionBounds = bounds(for: selectedRangeValue, in: element)
        guard selectedRange.location >= 0, selectedRange.length == 0 else { return selectionBounds }

        // Use the typed character for the line's vertical bounds. Some editors
        // report a different vertical origin for an empty insertion range.
        let hasPrecedingCharacter = selectedRange.location > 0
        var characterRange = CFRange(
            location: hasPrecedingCharacter ? selectedRange.location - 1 : 0,
            length: 1
        )
        guard let characterRangeValue = AXValueCreate(.cfRange, &characterRange),
              let characterBounds = bounds(for: characterRangeValue, in: element),
              characterBounds.width > 0
        else { return selectionBounds }

        let characterEdge = hasPrecedingCharacter ? characterBounds.maxX : characterBounds.minX
        return CGRect(
            x: selectionBounds?.minX ?? characterEdge,
            y: characterBounds.minY,
            width: 0,
            height: characterBounds.height
        )
    }

    private static func appKitBounds(_ rect: CGRect, on primaryScreen: NSScreen) -> CGRect {
        // Accessibility uses top-left coordinates, so the text's bottom edge becomes AppKit's minY.
        CGRect(x: rect.minX, y: primaryScreen.frame.maxY - rect.maxY, width: 0, height: rect.height)
    }

    private static func textMarkerBounds(in element: AXUIElement) -> CGRect? {
        var markerRange: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            "AXSelectedTextMarkerRange" as CFString,
            &markerRange
        ) == .success,
              let markerRange
        else { return nil }

        var boundsValue: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            "AXBoundsForTextMarkerRange" as CFString,
            markerRange,
            &boundsValue
        ) == .success,
              let boundsValue
        else { return nil }

        var rect = CGRect.zero
        guard AXValueGetValue(boundsValue as! AXValue, .cgRect, &rect),
              rect.height > 0,
              rect.minX.isFinite,
              rect.minY.isFinite
        else { return nil }
        return rect
    }

    private static func bounds(for range: AXValue, in element: AXUIElement) -> CGRect? {
        var boundsValue: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            range,
            &boundsValue
        ) == .success,
              let boundsValue
        else { return nil }

        var rect = CGRect.zero
        guard AXValueGetValue(boundsValue as! AXValue, .cgRect, &rect),
              rect.height > 0,
              rect.minX.isFinite,
              rect.minY.isFinite
        else { return nil }
        return rect
    }
}

private extension CGEvent {
    var keyboardCharacters: String? {
        var length = 0
        keyboardGetUnicodeString(maxStringLength: 0, actualStringLength: &length, unicodeString: nil)
        guard length > 0 else { return nil }
        var buffer = [UniChar](repeating: 0, count: length)
        keyboardGetUnicodeString(maxStringLength: length, actualStringLength: &length, unicodeString: &buffer)
        return String(utf16CodeUnits: buffer, count: length)
    }
}
