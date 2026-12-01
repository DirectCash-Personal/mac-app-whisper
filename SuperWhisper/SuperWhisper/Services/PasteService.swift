import AppKit
import ApplicationServices

/// Delivers only to the exact editor and range captured before dictation starts.
class PasteService {
    private let pasteboard: NSPasteboard

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    struct Destination {
        let applicationPID: pid_t
        let element: AXUIElement
        let window: AXUIElement
        let originalValue: String
        let selectedRange: CFRange

        func matches(applicationPID: pid_t?, element: AXUIElement, window: AXUIElement,
                     value: String, range: CFRange) -> Bool {
            applicationPID == self.applicationPID && CFEqual(element, self.element) && CFEqual(window, self.window)
                && value == originalValue && range.location == selectedRange.location && range.length == selectedRange.length
        }
    }

    enum DeliveryError: LocalizedError, Equatable {
        case copyUnavailable, unavailable, changed, unconfirmed
        var errorDescription: String? {
            switch self {
            case .copyUnavailable: return "Não foi possível copiar o texto."
            case .unavailable: return "O campo de destino está indisponível."
            case .changed: return "O campo ou a seleção mudou."
            case .unconfirmed: return "Não foi possível confirmar a inserção no campo."
            }
        }
    }

    struct DictationDeliveryResult {
        let copied: Bool
        let inserted: Bool
        let copyError: DeliveryError?
        let insertionError: DeliveryError?

        var needsCopy: Bool { !copied }

        var message: String {
            switch (copied, inserted) {
            case (true, true):
                return "Texto inserido e copiado"
            case (true, false):
                return insertionError.map { "Texto copiado. \($0.localizedDescription)" } ?? "Texto copiado"
            case (false, true):
                return "Texto inserido. \((copyError ?? .copyUnavailable).localizedDescription)"
            case (false, false):
                let copyMessage = (copyError ?? .copyUnavailable).localizedDescription
                return insertionError.map { "\(copyMessage) \($0.localizedDescription)" } ?? copyMessage
            }
        }
    }

    func copyText(_ text: String) throws {
        try Self.copyText(text, to: pasteboard)
    }

    static func copyText(_ text: String, to pasteboard: NSPasteboard) throws {
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else { throw DeliveryError.copyUnavailable }
    }

    @MainActor
    func deliverDictation(_ text: String, to destination: Destination?, autoPaste: Bool) async throws -> DictationDeliveryResult {
        let copyError: DeliveryError?
        do {
            try copyText(text)
            copyError = nil
        } catch let error as DeliveryError {
            copyError = error
        } catch {
            copyError = .copyUnavailable
        }

        guard autoPaste else {
            return DictationDeliveryResult(copied: copyError == nil, inserted: false,
                                           copyError: copyError, insertionError: nil)
        }

        do {
            try await pasteText(text, to: destination)
            return DictationDeliveryResult(copied: copyError == nil, inserted: true,
                                           copyError: copyError, insertionError: nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as DeliveryError {
            return DictationDeliveryResult(copied: copyError == nil, inserted: false,
                                           copyError: copyError, insertionError: error)
        } catch {
            return DictationDeliveryResult(copied: copyError == nil, inserted: false,
                                           copyError: copyError, insertionError: .unavailable)
        }
    }

    static func attribute(_ key: String, from element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    private static func focusedElement() -> AXUIElement? {
        guard let element = attribute(kAXFocusedUIElementAttribute, from: AXUIElementCreateSystemWide()),
              CFGetTypeID(element) == AXUIElementGetTypeID() else { return nil }
        return (element as! AXUIElement)
    }

    private static func isSecure(_ element: AXUIElement) -> Bool {
        attribute(kAXSubroleAttribute, from: element) as? String == kAXSecureTextFieldSubrole
            || attribute("AXProtectedContent", from: element) as? Bool == true
    }

    func captureDestination() -> Destination? {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              let element = Self.focusedElement(), !Self.isSecure(element),
              let role = Self.attribute(kAXRoleAttribute, from: element) as? String,
              [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role),
              let windowValue = Self.attribute(kAXWindowAttribute, from: element),
              CFGetTypeID(windowValue) == AXUIElementGetTypeID(),
              let value = Self.attribute(kAXValueAttribute, from: element) as? String,
              let rangeValue = Self.attribute(kAXSelectedTextRangeAttribute, from: element),
              CFGetTypeID(rangeValue) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(rangeValue as! AXValue, .cfRange, &range),
              Self.replacingSelection(in: value, range: range, with: "") != nil else { return nil }
        return Destination(applicationPID: app.processIdentifier, element: element,
                           window: windowValue as! AXUIElement, originalValue: value, selectedRange: range)
    }

    static func replacingSelection(in original: String, range: CFRange, with text: String) -> String? {
        let source = original as NSString
        guard range.location >= 0, range.length >= 0, range.location <= source.length,
              range.length <= source.length - range.location else { return nil }
        return source.replacingCharacters(in: NSRange(location: range.location, length: range.length), with: text)
    }

    private static func validate(_ destination: Destination) throws {
        guard let focused = focusedElement(), !isSecure(focused),
              let currentWindow = attribute(kAXWindowAttribute, from: focused),
              CFGetTypeID(currentWindow) == AXUIElementGetTypeID(),
              let currentValue = attribute(kAXValueAttribute, from: focused) as? String,
              let currentRangeValue = attribute(kAXSelectedTextRangeAttribute, from: focused),
              CFGetTypeID(currentRangeValue) == AXValueGetTypeID() else { throw DeliveryError.changed }
        var currentRange = CFRange()
        guard AXValueGetValue(currentRangeValue as! AXValue, .cfRange, &currentRange),
              destination.matches(applicationPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                  element: focused, window: currentWindow as! AXUIElement,
                                  value: currentValue, range: currentRange) else { throw DeliveryError.changed }
    }

    @MainActor
    func pasteText(_ text: String, to destination: Destination?) async throws {
        guard AXIsProcessTrusted(), let destination,
              let expected = Self.replacingSelection(in: destination.originalValue, range: destination.selectedRange, with: text)
        else { throw DeliveryError.unavailable }
        try Self.validate(destination)
        let element = destination.element
        let children = Self.attribute(kAXChildrenAttribute, from: element) as? [AXUIElement]
        let role = Self.attribute(kAXRoleAttribute, from: element) as? String
        let application = NSRunningApplication(processIdentifier: destination.applicationPID)
        let chromeWebControl = application?.bundleIdentifier == "com.google.Chrome"
            && Self.attribute("ChromeAXNodeId", from: element) != nil
        var writable = DarwinBoolean(false)
        if !chromeWebControl,
           AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &writable) == .success,
           writable.boolValue {
            guard AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success
            else { throw DeliveryError.unavailable }
            try await Self.confirm(expected, at: element)
            return
        }
        // Chrome's web AXSelectedText setter can acknowledge without editing.
        // A full value is safe for a plain textarea or single-line text field.
        if (chromeWebControl && children?.isEmpty == true) || role == kAXTextFieldRole,
           AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &writable) == .success,
           writable.boolValue {
            guard AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, expected as CFString) == .success
            else { throw DeliveryError.unavailable }
            try await Self.confirm(expected, at: element)
            return
        }
        // A menu Paste command acts on the application's first responder at dispatch time.
        // Dictation can finish much later than it started. Only an operation addressed
        // to this field and range may insert automatically; otherwise offer Copy.
        var operations: CFArray?
        guard AXUIElementCopyParameterizedAttributeNames(element, &operations) == .success,
              (operations as? [String])?.contains("AXTextOperation") == true,
              let range = Self.attribute("AXSelectedTextMarkerRange", from: element) else {
            throw DeliveryError.unavailable
        }
        try Self.validate(destination)
        let edit = ["AXTextOperationType": "TextOperationReplacePreserveCase",
                    "AXTextOperationMarkerRanges": [range],
                    "AXTextOperationReplacementString": text] as CFDictionary
        var result: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, "AXTextOperation" as CFString, edit, &result) == .success
        else { throw DeliveryError.unavailable }
        try await Self.confirm(expected, at: element)
    }

    private static func confirm(_ expected: String, at element: AXUIElement) async throws {
        for attempt in 0...15 {
            try Task.checkCancellation()
            if attribute(kAXValueAttribute, from: element) as? String == expected { return }
            if attempt < 15 { try await Task.sleep(nanoseconds: 40_000_000) }
        }
        throw DeliveryError.unconfirmed
    }

    var isAccessibilityGranted: Bool { AXIsProcessTrusted() }

    func requestAccessibilityPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }
}
