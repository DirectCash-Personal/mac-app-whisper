import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine

private func handleAIShortcutEvent(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, context: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let context else { return Unmanaged.passUnretained(event) }
    let controller = Unmanaged<AIShortcutController>.fromOpaque(context).takeUnretainedValue()
    // The tap source is installed on the main run loop.
    return MainActor.assumeIsolated { controller.handleKeyboardEvent(type: type, event: event) }
}

/// Owns the three global shortcuts and keeps captured source text separate from generated text.
@MainActor
final class AIShortcutController: NSObject, NSWindowDelegate {
    private let preferences: AIShortcutPreferences
    private let settings: SettingsService
    private var enabledSubscription: AnyCancellable?
    private var keyboardTap: CFMachPort?
    private var keyboardTapSource: CFRunLoopSource?
    private var consumedKeys: Set<Int64> = []
    private var executionTask: Task<Void, Never>?
    private var resultPanel: NSPanel?
    private var resultTextView: NSTextView?
    private var copyButton: NSButton?
    private var replaceButton: NSButton?
    private var capturedSelection: AISelectedText?
    private var generatedText: String?
    private var panelStatus: NSTextField?

    init(settings: SettingsService, preferences: AIShortcutPreferences = .shared) {
        self.settings = settings
        self.preferences = preferences
        super.init()
        enabledSubscription = preferences.$enabled.removeDuplicates().sink { [weak self] enabled in
            Task { @MainActor in self?.register(enabled: enabled) }
        }
    }

    func stop() {
        executionTask?.cancel()
        executionTask = nil
        enabledSubscription?.cancel()
        unregister()
        resultPanel?.close()
    }

    private func unregister() {
        if let keyboardTap { CFMachPortInvalidate(keyboardTap) }
        if let keyboardTapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), keyboardTapSource, .commonModes) }
        keyboardTap = nil
        keyboardTapSource = nil
        consumedKeys.removeAll()
    }

    private func register(enabled: Bool) {
        unregister()
        preferences.shortcutStatus = ""
        guard enabled else {
            executionTask?.cancel()
            resultPanel?.orderOut(nil)
            return
        }
        let eventMask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                         options: .defaultTap, eventsOfInterest: eventMask,
                                         callback: handleAIShortcutEvent,
                                         userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            preferences.shortcutStatus = "Ative Acessibilidade para habilitar os atalhos."
            return
        }
        keyboardTap = tap
        keyboardTapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), keyboardTapSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    fileprivate func handleKeyboardEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let keyboardTap { CGEvent.tapEnable(tap: keyboardTap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .keyUp, consumedKeys.remove(keyCode) != nil { return nil }
        if type == .keyDown, consumedKeys.contains(keyCode) { return nil }
        let modifiers = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
        let identifiers: [Int64: UInt32] = [2: 1, 17: 2, 35: 3]
        guard type == .keyDown, modifiers == .maskAlternate, preferences.enabled,
              let identifier = identifiers[keyCode] else { return Unmanaged.passUnretained(event) }
        let isFirstPress = consumedKeys.insert(keyCode).inserted
        if isFirstPress {
            DispatchQueue.main.async { [weak self] in self?.runShortcut(identifier: identifier) }
        }
        return nil
    }

    fileprivate func runShortcut(identifier: UInt32) {
        guard executionTask == nil, preferences.enabled else { return }
        let identifiers: [UInt32: String] = [1: "d", 2: "t", 3: "p"]
        guard let actionID = identifiers[identifier], let action = preferences.action(for: actionID) else { return }
        guard !action.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showMessage("Configure o prompt de \(action.title) em Ajustes > Atalhos de IA.")
            return
        }
        guard let apiKey = preferences.apiKey(for: action, settings: settings), !apiKey.isEmpty else {
            showMessage("Configure a chave de API em Ajustes > Atalhos de IA.")
            return
        }
        executionTask = Task { [weak self] in
            guard let self else { return }
            defer { self.executionTask = nil }
            do {
                let selection = try await AISelectedText.capture(needsClipboard: action.prompt.contains("{clipboard}"))
                try Task.checkCancellation()
                capturedSelection = selection
                generatedText = nil
                showPanel(title: action.title, text: "Processando…", result: false)
                let prompt = AIShortcutPrompt.render(template: action.prompt, selection: selection.text,
                                                      clipboard: selection.clipboardText)
                let result = try await AIActionClient.run(prompt: prompt, model: action.model,
                                                        effort: action.effort, apiKey: apiKey,
                                                        anthropic: action.anthropic)
                try Task.checkCancellation()
                generatedText = result
                showPanel(title: action.title, text: result, result: true)
                if action.outputMode == "copy" { copyResult(nil) }
                if action.outputMode == "replace" { await replaceResult() }
            } catch is CancellationError {
                resultPanel?.orderOut(nil)
            } catch {
                if Task.isCancelled {
                    resultPanel?.orderOut(nil)
                } else {
                    showMessage(error.localizedDescription)
                }
            }
        }
    }

    private func showMessage(_ message: String) {
        generatedText = nil
        showPanel(title: "Atalhos de IA", text: message, result: false)
    }

    private func showPanel(title: String, text: String, result: Bool) {
        if resultPanel == nil { makePanel() }
        resultPanel?.title = title
        resultTextView?.string = text
        copyButton?.isEnabled = result
        replaceButton?.isEnabled = result && capturedSelection?.canReplace == true
        panelStatus?.stringValue = result ? "Resultado" : title
        resultPanel?.orderFrontRegardless()
    }

    private func makePanel() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 400),
                            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.minSize = NSSize(width: 420, height: 250)
        panel.appearance = NSAppearance(named: .darkAqua)
        let content = NSView()
        panel.contentView = content
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = .systemFont(ofSize: 14)
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        scroll.documentView = textView
        let copy = NSButton(title: "Copiar", target: self, action: #selector(copyResult(_:)))
        let replace = NSButton(title: "Substituir seleção", target: self, action: #selector(replaceResultClicked))
        let cancel = NSButton(title: "Fechar", target: self, action: #selector(closePanel))
        let status = NSTextField(labelWithString: "")
        let controls = NSStackView(views: [status, copy, replace, cancel])
        controls.spacing = 10
        controls.orientation = .horizontal
        controls.alignment = .centerY
        for view in [scroll, controls] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: controls.topAnchor, constant: -12),
            controls.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            controls.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            controls.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12)
        ])
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        panel.center()
        resultPanel = panel
        resultTextView = textView
        copyButton = copy
        replaceButton = replace
        panelStatus = status
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        executionTask?.cancel()
        return true
    }

    @objc private func closePanel() {
        executionTask?.cancel()
        resultPanel?.orderOut(nil)
    }

    @objc private func copyResult(_ sender: Any?) {
        guard let generatedText else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(generatedText, forType: .string)
        panelStatus?.stringValue = "Copiado"
    }

    @objc private func replaceResultClicked() {
        Task { await replaceResult() }
    }

    private func replaceResult() async {
        guard let generatedText, let capturedSelection else { return }
        do {
            try await capturedSelection.replace(with: generatedText)
            resultPanel?.orderOut(nil)
        } catch {
            panelStatus?.stringValue = error.localizedDescription
        }
    }
}

private struct AIClipboardSnapshot {
    let entries: [[NSPasteboard.PasteboardType: Data]]

    init() {
        entries = (NSPasteboard.general.pasteboardItems ?? []).map { item in
            var representations: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types { representations[type] = item.data(forType: type) }
            return representations
        }
    }

    func restore(ifChangeCount expectedCount: Int) {
        let clipboard = NSPasteboard.general
        guard clipboard.changeCount == expectedCount else { return }
        clipboard.clearContents()
        let items = entries.map { representations in
            let item = NSPasteboardItem()
            for (type, contents) in representations { item.setData(contents, forType: type) }
            return item
        }
        clipboard.writeObjects(items)
    }
}

private enum AISelectionError: LocalizedError {
    case accessibility, emptySelection, selectionChanged, pasteUnavailable, secureField
    var errorDescription: String? {
        switch self {
        case .secureField: return "Os atalhos de IA ficam indisponíveis em campos de senha."
        case .accessibility: return "Ative a Acessibilidade do SuperWhisper nos Ajustes do Sistema."
        case .emptySelection: return "Selecione o texto antes de acionar o atalho."
        case .selectionChanged: return "A seleção mudou. O resultado continua disponível para copiar."
        case .pasteUnavailable: return "Não foi possível substituir. Copie o resultado."
        }
    }
}

@MainActor
private struct AISelectedText {
    let text: String
    let clipboardText: String
    let application: NSRunningApplication
    let element: AXUIElement?
    let selectionRange: CFTypeRef?
    let window: CFTypeRef?
    let originalValue: String?

    static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    static func focusedElement() -> AXUIElement? {
        guard let value = attribute(kAXFocusedUIElementAttribute, of: AXUIElementCreateSystemWide()),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func capture(needsClipboard: Bool) async throws -> AISelectedText {
        guard AXIsProcessTrusted() else { throw AISelectionError.accessibility }
        guard let application = NSWorkspace.shared.frontmostApplication else { throw AISelectionError.emptySelection }
        let element = focusedElement()
        if let element,
           attribute(kAXSubroleAttribute, of: element) as? String == kAXSecureTextFieldSubrole {
            throw AISelectionError.secureField
        }
        let clipboardText = needsClipboard ? (NSPasteboard.general.string(forType: .string) ?? "") : ""
        let selectionRange = element.flatMap { attribute(kAXSelectedTextRangeAttribute, of: $0) }
        var selectedText = element.flatMap { attribute(kAXSelectedTextAttribute, of: $0) as? String } ?? ""
        if selectedText.isEmpty {
            let snapshot = AIClipboardSnapshot()
            let clipboard = NSPasteboard.general
            clipboard.clearContents()
            let clearedCount = clipboard.changeCount
            var ownedClipboardCount = clearedCount
            defer { snapshot.restore(ifChangeCount: ownedClipboardCount) }
            try sendCommand(key: 8)
            for _ in 0..<15 {
                try await Task.sleep(nanoseconds: 30_000_000)
                if clipboard.changeCount != clearedCount { break }
            }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier else {
                throw AISelectionError.selectionChanged
            }
            ownedClipboardCount = clipboard.changeCount
            selectedText = clipboard.string(forType: .string) ?? ""
        }
        guard !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AISelectionError.emptySelection }
        return AISelectedText(text: selectedText, clipboardText: clipboardText, application: application,
                              element: element, selectionRange: selectionRange,
                              window: element.flatMap { attribute(kAXWindowAttribute, of: $0) },
                              originalValue: element.flatMap { attribute(kAXValueAttribute, of: $0) as? String })
    }

    private static func isWritable(_ attributeName: String, of element: AXUIElement) -> Bool {
        var writable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, attributeName as CFString, &writable) == .success
            && writable.boolValue
    }

    var canReplace: Bool {
        guard let element, selectionRange != nil, window != nil,
              let role = Self.attribute(kAXRoleAttribute, of: element) as? String,
              [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role),
              Self.attribute(kAXSubroleAttribute, of: element) as? String != kAXSecureTextFieldSubrole else { return false }
        return Self.isWritable(kAXSelectedTextAttribute, of: element)
            || (originalValue != nil && Self.isWritable(kAXValueAttribute, of: element))
    }

    func replace(with replacement: String) async throws {
        guard AXIsProcessTrusted() else { throw AISelectionError.accessibility }
        guard canReplace else { throw AISelectionError.pasteUnavailable }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier,
              let element, let focused = Self.focusedElement(), CFEqual(element, focused),
              let window, let currentWindow = Self.attribute(kAXWindowAttribute, of: element), CFEqual(window, currentWindow),
              let currentRange = Self.attribute(kAXSelectedTextRangeAttribute, of: element),
              let selectionRange, CFEqual(selectionRange, currentRange),
              Self.attribute(kAXSelectedTextAttribute, of: element) as? String == text else {
            throw AISelectionError.selectionChanged
        }
        if let originalValue, Self.attribute(kAXValueAttribute, of: element) as? String != originalValue {
            throw AISelectionError.selectionChanged
        }
        if Self.isWritable(kAXSelectedTextAttribute, of: element),
           AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, replacement as CFString) == .success {
            return
        }
        // A full-value AX replacement is available only for a verified editable text field.
        // Apps exposing selection exclusively via Copy retain the result panel for manual copying.
        guard let originalValue, CFGetTypeID(selectionRange) == AXValueGetTypeID(),
              Self.isWritable(kAXValueAttribute, of: element) else { throw AISelectionError.pasteUnavailable }
        var range = CFRange()
        guard AXValueGetValue(selectionRange as! AXValue, .cfRange, &range),
              let replacementValue = AIShortcutPrompt.replacingSelection(in: originalValue, range: range,
                                                                         selectedText: text, replacement: replacement),
              AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, replacementValue as CFString) == .success,
              Self.attribute(kAXValueAttribute, of: element) as? String == replacementValue else {
            throw AISelectionError.pasteUnavailable
        }
    }

    static func sendCommand(key: CGKeyCode) throws {
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false) else {
            throw AISelectionError.pasteUnavailable
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }
}

/// Interpolates only the original template. Braces inside source text remain literal.
enum AIShortcutPrompt {
    static func replacingSelection(in originalValue: String, range: CFRange,
                                   selectedText: String, replacement: String) -> String? {
        let sourceValue = originalValue as NSString
        guard range.location >= 0, range.length >= 0,
              range.location <= sourceValue.length,
              range.length <= sourceValue.length - range.location else { return nil }
        let selectionRange = NSRange(location: range.location, length: range.length)
        guard sourceValue.substring(with: selectionRange) == selectedText else { return nil }
        return sourceValue.replacingCharacters(in: selectionRange, with: replacement)
    }

    static func render(template: String, selection: String, clipboard: String) -> String {
        let originalTemplate = template as NSString
        let placeholderPattern = #"\{(selection|selectedText|clipboard)\}"#
        guard let expression = try? NSRegularExpression(pattern: placeholderPattern) else { return template }
        let matches = expression.matches(in: template, range: NSRange(location: 0, length: originalTemplate.length))
        var renderedPrompt = ""
        var consumedLength = 0
        var includesSelection = false
        for match in matches {
            renderedPrompt += originalTemplate.substring(with: NSRange(location: consumedLength,
                                                                       length: match.range.location - consumedLength))
            let marker = originalTemplate.substring(with: match.range(at: 1))
            renderedPrompt += marker == "clipboard" ? clipboard : selection
            includesSelection = includesSelection || marker != "clipboard"
            consumedLength = NSMaxRange(match.range)
        }
        renderedPrompt += originalTemplate.substring(from: consumedLength)
        if !includesSelection { renderedPrompt += "\n\n" + selection }
        return renderedPrompt
    }
}
