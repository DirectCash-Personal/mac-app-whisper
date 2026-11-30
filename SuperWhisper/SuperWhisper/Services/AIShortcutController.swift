import AppKit
import ApplicationServices
import Combine
import Carbon.HIToolbox
import SwiftUI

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
    private var actionsSubscription: AnyCancellable?
    private var keyboardTap: CFMachPort?
    private var keyboardTapSource: CFRunLoopSource?
    private var keyRouter = AIShortcutKeyRouter()
    private var raycastLaunchObserver: NSObjectProtocol?
    private var needsRaycastTapRefresh = false
    private var stopped = false
    private var executionTask: Task<Void, Never>?
    private var replacementTask: Task<Void, Never>?
    private var sourceApplication: NSRunningApplication?
    private var resultPanel: AIShortcutResultPanel?
    private let chatState = AIShortcutChatState()
    private var conversation: AIShortcutChatConversation?
    private var capturedSelection: AISelectedText?
    private var generatedText: String?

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
        actionsSubscription = preferences.$actions.removeDuplicates().sink { [weak self] actions in
            Task { @MainActor in
                self?.updateBindingStatus(actions)
                if let action = self?.conversation?.action {
                    self?.updateRegenerationModels(model: action.model, anthropic: action.anthropic)
                }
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
        invalidateConversation()
        enabledSubscription?.cancel()
        actionsSubscription?.cancel()
        unregister()
        resultPanel?.close()
    }

    private func unregister() {
        if let keyboardTap { CFMachPortInvalidate(keyboardTap) }
        if let keyboardTapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), keyboardTapSource, .commonModes) }
        keyboardTap = nil
        keyboardTapSource = nil
        keyRouter = AIShortcutKeyRouter()
    }

    private func refreshTapAfterRaycastLaunch() {
        guard preferences.enabled, !stopped else { return }
        // Drain consumed key-up events before changing the tap's position in the HID chain.
        guard !keyRouter.hasPressedKeys else {
            needsRaycastTapRefresh = true
            return
        }
        register(enabled: true)
    }

    private func register(enabled: Bool) {
        guard !stopped else { return }
        if keyRouter.hasPressedKeys {
            needsRaycastTapRefresh = enabled
            if !enabled {
                invalidateConversation()
                resultPanel?.orderOut(nil)
            }
            return
        }
        unregister()
        preferences.shortcutStatus = ""
        guard enabled else {
            invalidateConversation()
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
        updateBindingStatus(preferences.actions)
    }

    private func updateBindingStatus(_ actions: [AIShortcutAction]) {
        guard keyboardTap != nil else { return }
        preferences.shortcutStatus = AIShortcutKeyRouter.configurationError(for: actions) ?? ""
    }

    fileprivate func handleKeyboardEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let keyboardTap { CGEvent.tapEnable(tap: keyboardTap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let rawKeyCode = event.getIntegerValueField(.keyboardEventKeycode)
        guard rawKeyCode >= 0, rawKeyCode <= Int64(UInt16.max) else { return Unmanaged.passUnretained(event) }
        let normalizedModifiers = AIShortcutKeyboardModifiers.normalized(keyCode: UInt32(rawKeyCode), flags: event.flags)
        let decision = keyRouter.route(
            keyCode: UInt32(rawKeyCode), modifiers: normalizedModifiers ?? 0,
            isKeyDown: type == .keyDown, isKeyUp: type == .keyUp,
            isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
            hasAdditionalModifiers: normalizedModifiers == nil,
            bindings: preferences.actions, enabled: preferences.enabled,
            isRecording: preferences.isRecordingShortcut
        )
        if type == .keyUp, !keyRouter.hasPressedKeys {
            if !preferences.enabled {
                DispatchQueue.main.async { [weak self] in self?.register(enabled: false) }
            } else if needsRaycastTapRefresh {
                needsRaycastTapRefresh = false
                DispatchQueue.main.async { [weak self] in self?.refreshTapAfterRaycastLaunch() }
            }
        }
        switch decision {
        case .pass: return Unmanaged.passUnretained(event)
        case .consume: return nil
        case .invoke(let actionID):
            DispatchQueue.main.async { [weak self] in self?.runShortcut(actionID: actionID) }
            return nil
        }
    }

    fileprivate func runShortcut(actionID: String) {
        guard preferences.enabled, !preferences.isRecordingShortcut, !stopped else { return }
        invalidateConversation()
        guard let action = preferences.action(for: actionID) else { return }
        let initialMetadata = AIShortcutReplyMetadata(modelID: nil, effort: nil,
                                                     requestedModel: action.model, requestedEffort: action.effort)
        chatState.modelSummary = initialMetadata.modelSummary
        chatState.effortSummary = initialMetadata.effortSummary
        sourceApplication = NSWorkspace.shared.frontmostApplication
        guard !action.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showMessage("Configure o prompt de \(action.title) em Ajustes > Atalhos de IA.")
            return
        }
        guard let apiKey = preferences.apiKey(for: action, settings: settings), !apiKey.isEmpty else {
            showMessage("Configure a chave de API em Ajustes > Atalhos de IA.")
            return
        }
        do {
            let selection = AIShortcutPrompt.requiresSelection(template: action.prompt)
                ? try AISelectedText.capture() : nil
            var explicitClipboard = ""
            let prompt = try AIShortcutPrompt.prepare(template: action.prompt, selection: selection?.text) {
                explicitClipboard = NSPasteboard.general.string(forType: .string) ?? ""
                return explicitClipboard
            }
            capturedSelection = selection
            conversation = AIShortcutChatConversation(action: action, apiKey: apiKey,
                                                       transcript: AIShortcutChatTranscript(initialPrompt: prompt))
            chatState.turns = [AIShortcutChatTurn(role: "user", text: selection?.text ?? explicitClipboard)]
            chatState.canReplace = false
            updateRegenerationModels(model: action.model, anthropic: action.anthropic)
            showPanel(title: action.title, focusResult: action.outputMode == "preview")
            sendPendingQuestion()
        } catch {
            showMessage(error.localizedDescription)
        }
    }

    private func invalidateConversation() {
        executionTask?.cancel()
        replacementTask?.cancel()
        executionTask = nil
        replacementTask = nil
        conversation = nil
        chatState.canRegenerate = false
        chatState.selectableModels = []
        capturedSelection = nil
        generatedText = nil
        chatState.turns = []
        chatState.modelSummary = ""
        chatState.effortSummary = ""
        chatState.draft = ""
        chatState.isSending = false
        chatState.error = nil
        chatState.canRetry = false
        chatState.canReplace = false
    }

    private func submitFollowUp() {
        guard executionTask == nil, replacementTask == nil,
              var currentConversation = conversation else { return }
        let question = chatState.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard currentConversation.transcript.appendQuestion(question) else { return }
        conversation = currentConversation
        chatState.turns.append(AIShortcutChatTurn(role: "user", text: question))
        chatState.draft = ""
        sendPendingQuestion()
    }

    private func sendPendingQuestion() {
        guard let currentConversation = conversation, currentConversation.transcript.awaitingReply else { return }
        executeReply(AIShortcutReplyRequest(sessionID: currentConversation.transcript.id,
                                           action: currentConversation.action, apiKey: currentConversation.apiKey,
                                           messages: currentConversation.transcript.messages, regenerating: false))
    }

    private func regenerateLastAnswer(using choice: AIShortcutChatModelChoice) {
        guard executionTask == nil, replacementTask == nil, let currentConversation = conversation,
              let messages = currentConversation.transcript.messagesForRegeneration else { return }
        let action = AIShortcutRegenerationConfiguration.action(replacing: currentConversation.action,
                                                                model: choice.model, anthropic: choice.anthropic)
        guard let apiKey = preferences.apiKey(for: action, settings: settings), !apiKey.isEmpty else {
            chatState.error = "Configure a chave de API do modelo escolhido em Ajustes > Atalhos de IA."
            chatState.canRetry = false
            return
        }
        let request = AIShortcutReplyRequest(sessionID: currentConversation.transcript.id,
                                            action: action, apiKey: apiKey, messages: messages, regenerating: true)
        executeReply(request)
    }

    private func updateRegenerationModels(model: String, anthropic: Bool) {
        var models = chatState.selectableModels
        for providerIsAnthropic in [false, true] {
            models.append(contentsOf: AIActionClient.availableModels(anthropic: providerIsAnthropic).map {
                AIShortcutChatModelChoice(model: $0, anthropic: providerIsAnthropic)
            })
        }
        models.append(contentsOf: preferences.actions.map {
            AIShortcutChatModelChoice(model: $0.model, anthropic: $0.anthropic)
        })
        models.append(AIShortcutChatModelChoice(model: model, anthropic: anthropic))
        var seenModelIDs: Set<String> = []
        chatState.selectableModels = models.filter {
            !$0.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && seenModelIDs.insert($0.id).inserted
        }
    }

    private func updateRegenerationAvailability() {
        chatState.canRegenerate = !chatState.isSending && replacementTask == nil
            && conversation?.transcript.canRegenerate == true
    }

    private func executeReply(_ request: AIShortcutReplyRequest) {
        guard executionTask == nil, replacementTask == nil, !stopped,
              conversation?.transcript.id == request.sessionID else { return }
        let firstTurn = !request.regenerating && request.messages.count == 1
        chatState.isSending = true
        chatState.canRegenerate = false
        chatState.error = nil
        chatState.canRetry = false
        executionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.conversation?.transcript.id == request.sessionID {
                    self.executionTask = nil
                    self.chatState.isSending = false
                    self.updateRegenerationAvailability()
                }
            }
            do {
                let action = request.action
                let reply = try await AIActionClient.reply(messages: request.messages,
                                                           model: action.model, effort: action.effort,
                                                           apiKey: request.apiKey, anthropic: action.anthropic)
                try Task.checkCancellation()
                guard self.conversation?.transcript.id == request.sessionID else { return }
                if request.regenerating {
                    guard let lastTurn = self.chatState.turns.indices.last,
                          self.chatState.turns[lastTurn].role == "assistant",
                          self.conversation?.transcript.replaceLastAnswer(reply.text) == true else { return }
                    self.chatState.turns[lastTurn].text = reply.text
                    self.conversation?.action = request.action
                    self.conversation?.apiKey = request.apiKey
                } else {
                    self.conversation?.transcript.appendAnswer(reply.text)
                    self.chatState.turns.append(AIShortcutChatTurn(role: "assistant", text: reply.text))
                }
                let metadata = AIShortcutReplyMetadata(modelID: reply.modelID, effort: reply.effort,
                                                       requestedModel: action.model, requestedEffort: action.effort)
                self.chatState.modelSummary = metadata.modelSummary
                self.chatState.effortSummary = metadata.effortSummary
                self.updateRegenerationModels(model: action.model, anthropic: action.anthropic)
                self.generatedText = reply.text
                let sameAsSelection = reply.text == self.capturedSelection?.text
                self.chatState.canReplace = self.capturedSelection?.canReplace == true && !sameAsSelection
                self.chatState.replacementUnavailableReason = sameAsSelection
                    ? "A resposta já é igual ao texto selecionado."
                    : "Texto de página não editável. Use Copiar."
                self.showPanel(title: action.title, focusResult: !firstTurn || action.outputMode != "replace")
                if firstTurn && action.outputMode == "copy" { self.copyResult(nil) }
                if firstTurn && action.outputMode == "replace" { await self.replaceResult() }
            } catch {
                guard !Task.isCancelled, self.conversation?.transcript.id == request.sessionID else { return }
                // Regeneration keeps the previous answer until a new reply succeeds.
                self.chatState.error = error.localizedDescription
                self.chatState.canRetry = !request.regenerating
                self.showPanel(title: request.action.title)
            }
        }
    }

    private func showMessage(_ message: String) {
        generatedText = nil
        chatState.error = message
        chatState.canRetry = false
        showPanel(title: "Atalhos de IA")
    }

    private func showPanel(title: String, focusResult: Bool = true) {
        if resultPanel == nil { makePanel() }
        resultPanel?.title = title
        guard let panel = resultPanel else { return }
        if !panel.isVisible, let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2,
                                         y: frame.midY - panel.frame.height / 2))
        }
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        panel.orderFrontRegardless()
        let frontApplication = NSWorkspace.shared.frontmostApplication
        if focusResult && (frontApplication == sourceApplication || NSApp.isActive) {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        }
    }

    private func makePanel() {
        let panel = AIShortcutResultPanel(contentRect: NSRect(x: 0, y: 0, width: 680, height: 560),
                                          styleMask: [.titled, .closable, .resizable],
                                          backing: .buffered, defer: false)
        panel.closeAction = { [weak self] in self?.closePanel() }
        panel.copyAction = { [weak self] in self?.copyResult(nil) }
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.minSize = NSSize(width: 460, height: 350)
        panel.appearance = NSAppearance(named: .darkAqua)
        chatState.onSend = { [weak self] in self?.submitFollowUp() }
        chatState.onRetry = { [weak self] in self?.sendPendingQuestion() }
        chatState.onRegenerate = { [weak self] choice in self?.regenerateLastAnswer(using: choice) }
        chatState.onCopy = { [weak self] in self?.copyResult(nil) }
        chatState.onReplace = { [weak self] in self?.replaceResultClicked() }
        chatState.onClose = { [weak self] in self?.closePanel() }
        panel.contentView = NSHostingView(rootView: AIShortcutChatView(state: chatState))
        resultPanel = panel
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        invalidateConversation()
        returnFocusAfterDismissal()
        return true
    }

    @objc private func closePanel() {
        invalidateConversation()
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
    }

    @objc private func replaceResultClicked() {
        guard replacementTask == nil, executionTask == nil, chatState.canReplace,
              let sessionID = conversation?.transcript.id else { return }
        chatState.canRegenerate = false
        replacementTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if conversation?.transcript.id == sessionID {
                    replacementTask = nil
                    updateRegenerationAvailability()
                }
            }
            await replaceResult(restoreSourceFocus: true)
        }
    }

    private func replaceResult(restoreSourceFocus: Bool = false) async {
        guard let generatedText, let capturedSelection,
              let sessionID = conversation?.transcript.id else { return }
        guard generatedText != capturedSelection.text else {
            chatState.canReplace = false
            chatState.replacementUnavailableReason = "A resposta já é igual ao texto selecionado."
            showPanel(title: conversation?.action.title ?? "Atalhos de IA")
            return
        }
        do {
            if restoreSourceFocus {
                resultPanel?.orderOut(nil)
                try await capturedSelection.restoreFocus()
            }
            try Task.checkCancellation()
            guard conversation?.transcript.id == sessionID else { return }
            try await capturedSelection.replace(with: generatedText)
            resultPanel?.orderOut(nil)
        } catch {
            guard !Task.isCancelled, conversation?.transcript.id == sessionID else { return }
            chatState.error = error.localizedDescription
            chatState.canRetry = false
            resultPanel?.makeKeyAndOrderFront(nil)
        }
    }
}

struct AIShortcutReplyMetadata {
    let modelSummary: String
    let effortSummary: String

    init(modelID: String?, effort: String?, requestedModel: String, requestedEffort: String) {
        let reportedModel = modelID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let reportedEffort = effort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        modelSummary = reportedModel.isEmpty ? requestedModel : reportedModel
        if !reportedEffort.isEmpty {
            effortSummary = reportedEffort
        } else if requestedEffort.isEmpty {
            effortSummary = "Padrão"
        } else {
            effortSummary = requestedEffort
        }
    }
}

private struct AIShortcutReplyRequest {
    let sessionID: UUID
    let action: AIShortcutAction
    let apiKey: String
    let messages: [AIChatMessage]
    let regenerating: Bool
}

enum AIShortcutRegenerationConfiguration {
    static func action(replacing original: AIShortcutAction, model: String, anthropic: Bool) -> AIShortcutAction {
        var replacement = original
        replacement.model = model
        replacement.anthropic = anthropic
        if !AIActionClient.availableEfforts(model: model, anthropic: anthropic).contains(original.effort) {
            replacement.effort = ""
        }
        return replacement
    }
}

private struct AIShortcutChatConversation {
    var action: AIShortcutAction
    var apiKey: String
    var transcript: AIShortcutChatTranscript
}

/// Only the provider transcript contains the initial instruction. The view receives the selected text.
struct AIShortcutChatTranscript {
    let id = UUID()
    private(set) var messages: [AIChatMessage]
    private(set) var awaitingReply = true

    init(initialPrompt: String) {
        messages = [AIChatMessage(role: .user, text: initialPrompt)]
    }

    var canRegenerate: Bool { !awaitingReply && messages.last?.role == .assistant }

    var messagesForRegeneration: [AIChatMessage]? {
        guard canRegenerate else { return nil }
        return Array(messages.dropLast())
    }

    @discardableResult
    mutating func replaceLastAnswer(_ answer: String) -> Bool {
        guard canRegenerate else { return false }
        messages[messages.count - 1] = AIChatMessage(role: .assistant, text: answer)
        return true
    }

    mutating func appendQuestion(_ question: String) -> Bool {
        guard !awaitingReply, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        messages.append(AIChatMessage(role: .user, text: question))
        awaitingReply = true
        return true
    }

    mutating func appendAnswer(_ answer: String) {
        guard awaitingReply else { return }
        messages.append(AIChatMessage(role: .assistant, text: answer))
        awaitingReply = false
    }
}

@MainActor
private final class AIShortcutResultPanel: NSPanel {
    var closeAction: (() -> Void)?
    var copyAction: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53 {
            closeAction?()
            return
        }
        if event.type == .keyDown, event.charactersIgnoringModifiers?.lowercased() == "c",
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == [.command, .shift] {
            copyAction?()
            return
        }
        super.sendEvent(event)
    }
}

/// Quartz marks F-keys and navigation keys with the same flag as the physical Fn modifier.
/// The recorder and HID router normalize that flag using the actual key code.
enum AIShortcutKeyboardModifiers {
    private static let functionAndNavigationKeys = Set([
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
        kVK_LeftArrow, kVK_RightArrow, kVK_DownArrow, kVK_UpArrow,
        kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete
    ].map { UInt32($0) })

    static func normalized(keyCode: UInt32, flags: CGEventFlags) -> UInt32? {
        guard !flags.contains(.maskHelp) else { return nil }
        if flags.contains(.maskSecondaryFn), !functionAndNavigationKeys.contains(keyCode) { return nil }
        var modifiers: UInt32 = 0
        if flags.contains(.maskCommand) { modifiers |= UInt32(cmdKey) }
        if flags.contains(.maskControl) { modifiers |= UInt32(controlKey) }
        if flags.contains(.maskAlternate) { modifiers |= UInt32(optionKey) }
        if flags.contains(.maskShift) { modifiers |= UInt32(shiftKey) }
        return modifiers
    }
}

enum AIShortcutKeyDecision: Equatable {
    case pass
    case consume
    case invoke(String)
}

/// Pure keyboard routing keeps normal typing and recorder input outside the action flow.
struct AIShortcutKeyRouter {
    private var pressedKeys: Set<UInt32> = []
    var hasPressedKeys: Bool { !pressedKeys.isEmpty }

    static func configurationError(for actions: [AIShortcutAction]) -> String? {
        var combinations: Set<String> = []
        for action in actions {
            if action.isCustom && action.keyCode == 0 && action.modifiers == 0 { continue }
            guard AIShortcutAction.isValidGlobalShortcut(keyCode: action.keyCode, modifiers: action.modifiers) else {
                return "Há atalhos sem uma combinação válida. Grave as teclas nos Ajustes."
            }
            let combination = "\(action.keyCode):\(action.modifiers)"
            guard combinations.insert(combination).inserted else {
                return "Há atalhos com a mesma combinação. Altere as teclas nos Ajustes."
            }
        }
        return nil
    }

    mutating func route(keyCode: UInt32, modifiers: UInt32, isKeyDown: Bool, isKeyUp: Bool,
                        isRepeat: Bool = false, hasAdditionalModifiers: Bool = false,
                        bindings: [AIShortcutAction], enabled: Bool, isRecording: Bool) -> AIShortcutKeyDecision {
        // Releases and repeats belong to the original consumed press, even if settings changed meanwhile.
        if isKeyUp, pressedKeys.remove(keyCode) != nil { return .consume }
        if isKeyDown, pressedKeys.contains(keyCode) { return .consume }
        guard isKeyDown, !isRepeat, enabled, !isRecording, !hasAdditionalModifiers,
              AIShortcutAction.isValidGlobalShortcut(keyCode: keyCode, modifiers: modifiers) else { return .pass }
        let matchingActions = bindings.filter { $0.keyCode == keyCode && $0.modifiers == modifiers }
        guard matchingActions.count == 1, let action = matchingActions.first else { return .pass }
        pressedKeys.insert(keyCode)
        return .invoke(action.id)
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
        guard let element, originalValue != nil, selectionRange != nil, window != nil,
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
        // Re-focusing an already focused Chrome field can reset a partial selection.
        if let focused = Self.focusedElement(), CFEqual(focusedAtCapture, focused) { return }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier,
              let activeWindow = Self.attribute(kAXFocusedWindowAttribute, of: AXUIElementCreateApplication(application.processIdentifier)),
              CFEqual(window, activeWindow) else { throw AISelectionError.selectionChanged }
        AXUIElementSetAttributeValue(focusedAtCapture, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        for _ in 0..<12 {
            if let focused = Self.focusedElement(), CFEqual(focused, focusedAtCapture) { return }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        throw AISelectionError.selectionChanged
    }

    private func validateTarget(_ element: AXUIElement) throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier,
              let focused = Self.focusedElement(), CFEqual(focusedAtCapture, focused),
              !Self.isSecure(focused), !Self.isSecure(element),
              let window, let currentWindow = Self.attribute(kAXWindowAttribute, of: element), CFEqual(window, currentWindow),
              let currentRange = Self.attribute(kAXSelectedTextRangeAttribute, of: element),
              let selectionRange, CFEqual(selectionRange, currentRange),
              Self.selectedText(in: element) == text,
              Self.attribute(kAXValueAttribute, of: element) as? String == originalValue else {
            throw AISelectionError.selectionChanged
        }
    }

    func replace(with replacement: String) async throws {
        guard AXIsProcessTrusted() else { throw AISelectionError.accessibility }
        guard canReplace, let element, let originalValue, let selectionRange,
              CFGetTypeID(selectionRange) == AXValueGetTypeID() else { throw AISelectionError.pasteUnavailable }
        try validateTarget(element)
        var range = CFRange()
        guard AXValueGetValue(selectionRange as! AXValue, .cfRange, &range),
              let expected = AIShortcutPrompt.replacingSelection(in: originalValue, range: range,
                                                                 selectedText: text, replacement: replacement)
        else { throw AISelectionError.selectionChanged }
        if expected == originalValue { return }

        // Chrome web controls can report a successful AXSelectedText write without
        // changing the DOM. Use an idempotent full-value write for plain controls and
        // the editor's native range paste for rich content; issue just one edit.
        let chromeWebField = application.bundleIdentifier == "com.google.Chrome"
            && Self.attribute("ChromeAXNodeId", of: element) != nil
        if !chromeWebField, Self.isWritable(kAXSelectedTextAttribute, of: element),
           AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, replacement as CFString) == .success {
            guard try await Self.waitForEdit(element, original: originalValue, expected: expected)
            else { throw AISelectionError.pasteUnavailable }
            return
        }
        try validateTarget(element)
        let children = Self.attribute(kAXChildrenAttribute, of: element) as? [AXUIElement]
        if children?.isEmpty == true && Self.isWritable(kAXValueAttribute, of: element) {
            guard AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, expected as CFString) == .success,
                  try await Self.waitForEdit(element, original: originalValue, expected: expected)
            else { throw AISelectionError.pasteUnavailable }
            return
        }
        guard let paste = nativePasteMenuItem() else { throw AISelectionError.pasteUnavailable }
        try await AIShortcutPasteboard.withReplacement(replacement) {
            try Task.checkCancellation()
            try validateTarget(element)
            guard AXUIElementPerformAction(paste, kAXPressAction as CFString) == .success,
                  try await Self.waitForEdit(element, original: originalValue, expected: expected)
            else { throw AISelectionError.pasteUnavailable }
        }
    }

    private func nativePasteMenuItem() -> AXUIElement? {
        let app = AXUIElementCreateApplication(application.processIdentifier)
        guard let value = Self.attribute(kAXMenuBarAttribute, of: app), CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        let menuBar = value as! AXUIElement
        let topLevel = Self.attribute(kAXChildrenAttribute, of: menuBar) as? [AXUIElement] ?? []
        for entry in topLevel {
            let menus = Self.attribute(kAXChildrenAttribute, of: entry) as? [AXUIElement] ?? []
            for menu in menus {
                let commands = Self.attribute(kAXChildrenAttribute, of: menu) as? [AXUIElement] ?? []
                // Select the editor's standard Command+V item independent of UI language.
                if let paste = commands.first(where: {
                    (Self.attribute(kAXMenuItemCmdCharAttribute, of: $0) as? String)?.lowercased() == "v"
                        && (Self.attribute(kAXMenuItemCmdModifiersAttribute, of: $0) as? NSNumber)?.intValue == 0
                }) { return paste }
            }
        }
        return nil
    }

    private static func waitForEdit(_ element: AXUIElement, original: String, expected: String) async throws -> Bool {
        for attempt in 0...12 {
            try Task.checkCancellation()
            let current = attribute(kAXValueAttribute, of: element) as? String
            if current == expected { return true }
            guard current == original else { throw AISelectionError.selectionChanged }
            if attempt < 12 { try await Task.sleep(nanoseconds: 40_000_000) }
        }
        return false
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
