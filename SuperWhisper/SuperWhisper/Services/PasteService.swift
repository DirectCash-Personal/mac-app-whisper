import AppKit
import ApplicationServices

/// Delivers only to the exact editor and range captured before dictation starts.
class PasteService {
    private let pasteboard: NSPasteboard

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    typealias Destination = any AIShortcutTextDestination

    struct NumericTarget {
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

    @MainActor
    func captureDestination() -> Destination? {
        try? AISelectedText.capture(allowInsertionPoint: true)
    }

    @MainActor
    func pasteText(_ text: String, to destination: Destination?) async throws {
        guard let destination else { throw DeliveryError.unavailable }
        // Dictation never reactivates an application or moves the user's cursor.
        do {
            try Task.checkCancellation()
            try await destination.replace(with: text)
        } catch AISelectionError.selectionChanged {
            throw DeliveryError.changed
        } catch AISelectionError.unconfirmed {
            throw DeliveryError.unconfirmed
        } catch is AISelectionError {
            throw DeliveryError.unavailable
        }
    }

    var isAccessibilityGranted: Bool { AXIsProcessTrusted() }

    func requestAccessibilityPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }
}
