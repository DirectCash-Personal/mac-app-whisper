import AppKit
import ApplicationServices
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
    private var raycastLaunchObserver: NSObjectProtocol?
    private var needsRaycastTapRefresh = false
    private var stopped = false
    private var executionTask: Task<Void, Never>?
    private var replacementTask: Task<Void, Never>?
    private var sourceApplication: NSRunningApplication?
    private var resultPanel: AIShortcutResultPanel?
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
        raycastLaunchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  application.bundleIdentifier == "com.raycast.macos" else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.refreshTapAfterRaycastLaunch()
            }
        }
        enabledSubscription = preferences.$enabled.removeDuplicates().sink { [weak self] enabled in
            Task { @MainActor in self?.register(enabled: enabled) }
        }
    }

    func stop() {
        stopped = true
        if let raycastLaunchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(raycastLaunchObserver)
        }
        raycastLaunchObserver = nil
        executionTask?.cancel()
        replacementTask?.cancel()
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

    private func refreshTapAfterRaycastLaunch() {
        guard preferences.enabled, !stopped else { return }
        // Drain consumed key-up events before changing the tap's position in the HID chain.
        guard consumedKeys.isEmpty else {
            needsRaycastTapRefresh = true
            return
        }
        register(enabled: true)
    }

    private func register(enabled: Bool) {
        guard !stopped else { return }
        if !consumedKeys.isEmpty {
            needsRaycastTapRefresh = enabled
            if !enabled {
                executionTask?.cancel()
                replacementTask?.cancel()
                resultPanel?.orderOut(nil)
            }
            return
        }
        unregister()
        preferences.shortcutStatus = ""
        guard enabled else {
            executionTask?.cancel()
            replacementTask?.cancel()
            resultPanel?.orderOut(nil)
            return
        }
        let eventMask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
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
        if type == .keyUp, consumedKeys.remove(keyCode) != nil {
            if consumedKeys.isEmpty {
                if !preferences.enabled {
                    DispatchQueue.main.async { [weak self] in self?.register(enabled: false) }
                } else if needsRaycastTapRefresh {
                    needsRaycastTapRefresh = false
                    DispatchQueue.main.async { [weak self] in self?.refreshTapAfterRaycastLaunch() }
                }
            }
            return nil
        }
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
        guard executionTask == nil, replacementTask == nil, preferences.enabled, !stopped else { return }
        let identifiers: [UInt32: String] = [1: "d", 2: "t", 3: "p"]
        guard let actionID = identifiers[identifier], let action = preferences.action(for: actionID) else { return }
        sourceApplication = NSWorkspace.shared.frontmostApplication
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
                let selection = AIShortcutPrompt.requiresSelection(template: action.prompt)
                    ? try AISelectedText.capture() : nil
                try Task.checkCancellation()
                capturedSelection = selection
                generatedText = nil
                showPanel(title: action.title, text: "Processando…", result: false, focusResult: action.outputMode == "preview")
                let prompt = try AIShortcutPrompt.prepare(template: action.prompt, selection: selection?.text) {
                    NSPasteboard.general.string(forType: .string) ?? ""
                }
                let result = try await AIActionClient.run(prompt: prompt, model: action.model,
                                                        effort: action.effort, apiKey: apiKey,
                                                        anthropic: action.anthropic)
                try Task.checkCancellation()
                generatedText = result
                showPanel(title: action.title, text: result, result: true, focusResult: action.outputMode != "replace")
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

    private func showPanel(title: String, text: String, result: Bool, focusResult: Bool = true) {
        if resultPanel == nil { makePanel() }
        resultPanel?.title = title
        resultTextView?.string = text
        copyButton?.isEnabled = result
        replaceButton?.isEnabled = result && capturedSelection?.canReplace == true
        panelStatus?.stringValue = result ? "Resultado" : title
        guard let panel = resultPanel else { return }
        if !panel.isVisible, let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2,
                                         y: frame.midY - panel.frame.height / 2))
        }
        // Capture happens before presentation. An accessory app launched hidden must
        // explicitly unhide before the WindowServer can display its first panel.
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        panel.orderFrontRegardless()
        let frontApplication = NSWorkspace.shared.frontmostApplication
        if focusResult && (frontApplication == sourceApplication || NSApp.isActive) {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        }
    }

    private func makePanel() {
        let panel = AIShortcutResultPanel(contentRect: NSRect(x: 0, y: 0, width: 620, height: 400),
                            styleMask: [.titled, .closable, .resizable],
                            backing: .buffered, defer: false)
        panel.closeAction = { [weak self] in self?.closePanel() }
        panel.replaceAction = { [weak self] in
            guard self?.replaceButton?.isEnabled == true else { return }
            self?.replaceResultClicked()
        }
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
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
        let copy = NSButton(title: "Copiar ⇧⌘C", target: self, action: #selector(copyResult(_:)))
        copy.keyEquivalent = "c"
        copy.keyEquivalentModifierMask = [.command, .shift]
        copy.setAccessibilityLabel("Copiar resultado, Command Shift C")
        let replace = NSButton(title: "Substituir ↵", target: self, action: #selector(replaceResultClicked))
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
        resultPanel = panel
        resultTextView = textView
        copyButton = copy
        replaceButton = replace
        panelStatus = status
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        executionTask?.cancel()
        replacementTask?.cancel()
        returnFocusAfterDismissal()
        return true
    }

    @objc private func closePanel() {
        executionTask?.cancel()
        replacementTask?.cancel()
        resultPanel?.orderOut(nil)
        returnFocusAfterDismissal()
    }

    private func returnFocusAfterDismissal() {
        if NSApp.isActive, let sourceApplication, sourceApplication != .current, !sourceApplication.isTerminated {
            sourceApplication.activate(options: [])
        }
    }

    @objc private func copyResult(_ sender: Any?) {
        guard let generatedText else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(generatedText, forType: .string)
        panelStatus?.stringValue = "Copiado"
    }

    @objc private func replaceResultClicked() {
        guard replacementTask == nil else { return }
        replacementTask = Task { [weak self] in
            guard let self else { return }
            defer { replacementTask = nil }
            await replaceResult(restoreSourceFocus: true)
        }
    }

    private func replaceResult(restoreSourceFocus: Bool = false) async {
        guard let generatedText, let capturedSelection else { return }
        do {
            if restoreSourceFocus {
                resultPanel?.orderOut(nil)
                try await capturedSelection.restoreFocus()
            }
            try Task.checkCancellation()
            try await capturedSelection.replace(with: generatedText)
            resultPanel?.orderOut(nil)
        } catch {
            guard !Task.isCancelled else { return }
            panelStatus?.stringValue = error.localizedDescription
            resultPanel?.makeKeyAndOrderFront(nil)
        }
    }
}

@MainActor
private final class AIShortcutResultPanel: NSPanel {
    var closeAction: (() -> Void)?
    var replaceAction: (() -> Void)?
    private var returnPressed = false
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53 {
            closeAction?()
            return
        }
        if event.type == .keyDown, event.keyCode == 36,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            returnPressed = true
            return
        }
        if event.type == .keyUp, event.keyCode == 36, returnPressed {
            returnPressed = false
            replaceAction?()
            return
        }
        super.sendEvent(event)
    }
}

enum AISelectionError: LocalizedError {
    case accessibility, emptySelection, selectionChanged, pasteUnavailable, secureField
    var errorDescription: String? {
        switch self {
        case .secureField: return "Os atalhos de IA ficam indisponíveis em campos de senha."
        case .accessibility: return "Ative a Acessibilidade do SuperWhisper nos Ajustes do Sistema."
        case .emptySelection: return "A seleção de texto está indisponível neste aplicativo."
        case .selectionChanged: return "A seleção mudou. O resultado continua disponível para copiar."
        case .pasteUnavailable: return "Não foi possível substituir. Copie o resultado."
        }
    }
}

@MainActor
private struct AISelectedText {
    let text: String
    let application: NSRunningApplication
    let element: AXUIElement?
    let selectionRange: CFTypeRef?
    let textMarkerRange: CFTypeRef?
    let focusedAtCapture: AXUIElement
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

    private static func parameterizedAttribute(_ name: String, parameter: CFTypeRef,
                                               of element: AXUIElement) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(element, name as CFString, parameter, &result) == .success else { return nil }
        return result
    }

    private static func isSecure(_ element: AXUIElement) -> Bool {
        attribute(kAXSubroleAttribute, of: element) as? String == kAXSecureTextFieldSubrole
            || (attribute("AXProtectedContent", of: element) as? Bool == true)
    }

    private static func selectedText(in element: AXUIElement) -> String? {
        if let directText = attribute(kAXSelectedTextAttribute, of: element) as? String, !directText.isEmpty {
            return directText
        }
        if let range = attribute(kAXSelectedTextRangeAttribute, of: element),
           let rangeText = parameterizedAttribute(kAXStringForRangeParameterizedAttribute, parameter: range,
                                                   of: element) as? String, !rangeText.isEmpty {
            return rangeText
        }
        if let markerRange = attribute("AXSelectedTextMarkerRange", of: element),
           let markerText = parameterizedAttribute("AXStringForTextMarkerRange", parameter: markerRange,
                                                    of: element) as? String, !markerText.isEmpty {
            return markerText
        }
        guard let range = attribute(kAXSelectedTextRangeAttribute, of: element),
              CFGetTypeID(range) == AXValueGetTypeID() else { return nil }
        var selectedRange = CFRange()
        guard AXValueGetValue(range as! AXValue, .cfRange, &selectedRange), selectedRange.length > 0,
              let entireValue = attribute(kAXValueAttribute, of: element) as? String else { return nil }
        return AIShortcutPrompt.selection(in: entireValue, range: selectedRange)
    }

    static func capture() throws -> AISelectedText {
        guard AXIsProcessTrusted() else { throw AISelectionError.accessibility }
        guard let application = NSWorkspace.shared.frontmostApplication,
              let focusedElement = focusedElement() else { throw AISelectionError.emptySelection }
        // Check focused text and its ancestry before reading any text-bearing attribute.
        var selectionSources: [AXUIElement] = []
        var ancestor: AXUIElement? = focusedElement
        for _ in 0..<12 {
            guard let candidate = ancestor else { break }
            guard !isSecure(candidate) else { throw AISelectionError.secureField }
            selectionSources.append(candidate)
            let role = attribute(kAXRoleAttribute, of: candidate) as? String
            if role == kAXWindowRole || role == kAXApplicationRole { break }
            guard let parent = attribute(kAXParentAttribute, of: candidate),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            ancestor = (parent as! AXUIElement)
        }
        for source in selectionSources {
            guard let selectedText = selectedText(in: source),
                  !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let range = attribute(kAXSelectedTextRangeAttribute, of: source)
            return AISelectedText(text: selectedText, application: application, element: source,
                                  selectionRange: range,
                                  textMarkerRange: attribute("AXSelectedTextMarkerRange", of: source),
                                  focusedAtCapture: focusedElement,
                                  window: attribute(kAXWindowAttribute, of: source),
                                  originalValue: range == nil ? nil : attribute(kAXValueAttribute, of: source) as? String)
        }
        throw AISelectionError.emptySelection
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

    func restoreFocus() async throws {
        guard !application.isTerminated, let element,
              let window, let currentWindow = Self.attribute(kAXWindowAttribute, of: element),
              CFEqual(window, currentWindow), !Self.isSecure(focusedAtCapture) else {
            throw AISelectionError.selectionChanged
        }
        application.activate(options: [.activateIgnoringOtherApps])
        for _ in 0..<10 {
            try Task.checkCancellation()
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        // Restore AX focus only. Selection and original value are checked again before writing.
        AXUIElementSetAttributeValue(focusedAtCapture, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }

    func replace(with replacement: String) async throws {
        guard AXIsProcessTrusted() else { throw AISelectionError.accessibility }
        guard canReplace else { throw AISelectionError.pasteUnavailable }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier,
              let element, let focused = Self.focusedElement(), CFEqual(focusedAtCapture, focused),
              let window, let currentWindow = Self.attribute(kAXWindowAttribute, of: element), CFEqual(window, currentWindow),
              let currentRange = Self.attribute(kAXSelectedTextRangeAttribute, of: element),
              let selectionRange, CFEqual(selectionRange, currentRange),
              Self.selectedText(in: element) == text else {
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
        // Read-only selections retain the result panel for manual copying.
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


}

/// Interpolates only the original template. Braces inside source text remain literal.
enum AIShortcutPrompt {
    static func requiresSelection(template: String) -> Bool {
        template.contains("{selection}") || template.contains("{selectedText}") || !template.contains("{clipboard}")
    }

    static func prepare(template: String, selection: String?, clipboard: () -> String) throws -> String {
        if requiresSelection(template: template),
           selection?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            throw AISelectionError.emptySelection
        }
        let clipboardInput = template.contains("{clipboard}") ? clipboard() : ""
        return render(template: template, selection: selection ?? "", clipboard: clipboardInput)
    }

    static func selection(in originalValue: String, range: CFRange) -> String? {
        let sourceValue = originalValue as NSString
        guard range.location >= 0, range.length > 0,
              range.location <= sourceValue.length,
              range.length <= sourceValue.length - range.location else { return nil }
        return sourceValue.substring(with: NSRange(location: range.location, length: range.length))
    }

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
        if !includesSelection && !template.contains("{clipboard}") { renderedPrompt += "\n\n" + selection }
        return renderedPrompt
    }
}
