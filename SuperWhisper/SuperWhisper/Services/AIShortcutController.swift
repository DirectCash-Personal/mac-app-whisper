import AppKit
import ApplicationServices
import Combine
import OSLog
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
    private static let timingLog = Logger(subsystem: "com.superwhisper.app", category: "AIShortcutTiming")
    private let preferences: AIShortcutPreferences
    private let settings: SettingsService
    private var enabledSubscription: AnyCancellable?
    private var actionsSubscription: AnyCancellable?
    private var settingsSubscription: AnyCancellable?
    private var defaultsSubscription: AnyCancellable?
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
    private let chatState: AIShortcutChatState
    private let runtime: AIShortcutRuntime
    private var conversation: AIShortcutChatConversation?
    private var capturedSelection: (any AIShortcutTextDestination)?
    private var generatedText: String?
    private var applyWhenComplete = false

    init(settings: SettingsService, preferences: AIShortcutPreferences = .shared,
         chatState: AIShortcutChatState? = nil, runtime: AIShortcutRuntime? = nil) {
        self.settings = settings
        self.preferences = preferences
        self.chatState = chatState ?? AIShortcutChatState()
        self.runtime = runtime ?? AIShortcutRuntime.live(settings: settings, preferences: preferences)
        super.init()
        configureChatActions()
        guard self.runtime.registersShortcuts else { return }
        settingsSubscription = settings.objectWillChange.sink { [weak self] in
            Task { @MainActor in self?.updateBindingStatus(self?.preferences.actions ?? []) }
        }
        defaultsSubscription = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main).sink { [weak self] _ in
                self?.updateBindingStatus(self?.preferences.actions ?? [])
            }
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
        settingsSubscription?.cancel()
        defaultsSubscription?.cancel()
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
        let conflicts = actions.filter { actionConflictsWithDictation($0) }
        if !conflicts.isEmpty {
            let titles = conflicts.map(\.title).joined(separator: ", ")
            preferences.shortcutStatus = "\(titles) usa a tecla do ditado. Grave outra combinação para essa ação."
        } else {
            preferences.shortcutStatus = AIShortcutKeyRouter.configurationError(for: actions) ?? ""
        }
    }

    private func actionConflictsWithDictation(_ action: AIShortcutAction) -> Bool {
        AIShortcutPreferences.actionConflictsWithDictation(
            action: action, keyCode: settings.hotkeyKeyCode, modifiers: settings.hotkeyModifiers,
            customEnabled: settings.customShortcutEnabled, forceF5: settings.forceF5DictationKey
        )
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
            bindings: preferences.actions.filter { !actionConflictsWithDictation($0) }, enabled: preferences.enabled,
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

    func runShortcut(actionID: String) {
        guard preferences.enabled, !preferences.isRecordingShortcut, !stopped else { return }
        guard let action = preferences.action(for: actionID) else {
            showOpeningError("O atalho está indisponível. Confira os Ajustes.", offersSettings: true)
            return
        }
        guard !actionConflictsWithDictation(action) else {
            showOpeningError("\(action.title) usa a tecla do ditado. Grave outra combinação.", offersSettings: true)
            return
        }
        guard !action.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showOpeningError("Configure o prompt de \(action.title) em Ajustes > Atalhos de IA.", offersSettings: true)
            return
        }
        guard let apiKey = runtime.credentialForAction(action), !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            showOpeningError("Configure a chave de API em Ajustes > Atalhos de IA.", offersSettings: true)
            return
        }
        do {
            let preparedInput = try runtime.prepareInput(action)
            // Commit a new session only after every prerequisite succeeds.
            let nextSourceApplication = runtime.sourceApplication()
            invalidateConversation()
            sourceApplication = nextSourceApplication
            capturedSelection = preparedInput.selection
            conversation = AIShortcutChatConversation(action: action,
                                                       transcript: AIShortcutChatTranscript(initialPrompt: preparedInput.prompt))
            chatState.hasSession = true
            chatState.appliesOnSend = action.id == "d"
            let metadata = AIShortcutReplyMetadata(modelID: nil, effort: nil,
                                                   requestedModel: action.model, requestedEffort: action.effort)
            chatState.modelSummary = metadata.modelSummary
            chatState.effortSummary = metadata.effortSummary
            chatState.turns = [AIShortcutChatTurn(role: "user", text: preparedInput.visibleText)]
            updateRegenerationModels(model: action.model, anthropic: action.anthropic)
            showPanel(title: action.title, focusResult: action.outputMode == "preview")
            sendPendingQuestion(preparedAPIKey: apiKey)
        } catch {
            showOpeningError(error.localizedDescription, offersSettings: false)
        }
    }

    private func invalidateConversation() {
        executionTask?.cancel()
        replacementTask?.cancel()
        executionTask = nil
        replacementTask = nil
        conversation = nil
        chatState.hasSession = false
        chatState.appliesOnSend = false
        chatState.canRegenerate = false
        chatState.selectableModels = []
        capturedSelection = nil
        generatedText = nil
        applyWhenComplete = false
        chatState.endStream()
        chatState.turns = []
        chatState.modelSummary = ""
        chatState.effortSummary = ""
        chatState.draft = ""
        chatState.isSending = false
        chatState.error = nil
        chatState.requestError = nil
        chatState.showsSettingsAction = false
        chatState.canRetry = false
        chatState.canReplace = false
    }

    func handlePanelReturn() -> Bool {
        guard chatState.appliesOnSend else { return false }
        if chatState.canSend {
            submitFollowUp()
        } else if executionTask != nil, chatState.isSending, replacementTask == nil,
                  chatState.draft.isEmpty, capturedSelection != nil {
            // Remember one press while streaming, never insert a partial response.
            applyWhenComplete = true
        }
        return true
    }

    private func submitFollowUp() {
        guard executionTask == nil, replacementTask == nil,
              var currentConversation = conversation else { return }
        let question = chatState.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if question.isEmpty, chatState.appliesOnSend, chatState.canSend {
            replaceResultClicked()
            return
        }
        guard currentConversation.transcript.appendQuestion(question) else { return }
        conversation = currentConversation
        chatState.turns.append(AIShortcutChatTurn(role: "user", text: question))
        chatState.draft = ""
        sendPendingQuestion()
    }

    private func sendPendingQuestion(preparedAPIKey: String? = nil) {
        guard let currentConversation = conversation, currentConversation.transcript.awaitingReply else { return }
        executeReply(AIShortcutReplyRequest(sessionID: currentConversation.transcript.id,
                                           action: currentConversation.action,
                                           messages: currentConversation.transcript.messages, regenerating: false),
                     preparedAPIKey: preparedAPIKey)
    }

    private func regenerateLastAnswer(using choice: AIShortcutChatModelChoice) {
        guard executionTask == nil, replacementTask == nil, let currentConversation = conversation,
              let messages = currentConversation.transcript.messagesForRegeneration else { return }
        let action = AIShortcutRegenerationConfiguration.action(replacing: currentConversation.action,
                                                                model: choice.model, anthropic: choice.anthropic)
        let request = AIShortcutReplyRequest(sessionID: currentConversation.transcript.id,
                                            action: action, messages: messages, regenerating: true)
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
        chatState.hasSession = conversation != nil
        chatState.canRetry = !chatState.isSending && chatState.requestError != nil
            && conversation?.transcript.awaitingReply == true
        chatState.canRegenerate = !chatState.isSending && replacementTask == nil
            && conversation?.transcript.canRegenerate == true
    }

    private func executeReply(_ request: AIShortcutReplyRequest, preparedAPIKey: String? = nil) {
        guard executionTask == nil, replacementTask == nil, !stopped,
              conversation?.transcript.id == request.sessionID else { return }
        guard let apiKey = preparedAPIKey ?? runtime.credentialForAction(request.action),
              !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            recordRequestFailure("Configure a chave de API em Ajustes > Atalhos de IA.",
                                 request: request, offersSettings: true)
            return
        }
        let streamID = chatState.beginStream(replacing: request.regenerating ? chatState.turns.last?.id : nil)
        let previousModel = chatState.modelSummary
        let previousEffort = chatState.effortSummary
        if request.regenerating {
            chatState.modelSummary = request.action.model
            chatState.effortSummary = request.action.effort.isEmpty ? "Padrão" : request.action.effort
        }
        let firstTurn = !request.regenerating && request.messages.count == 1
        chatState.isSending = true
        chatState.canRegenerate = false
        chatState.error = nil
        chatState.requestError = nil
        chatState.showsSettingsAction = false
        chatState.canRetry = false
        executionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.conversation?.transcript.id == request.sessionID {
                    self.applyWhenComplete = false
                    self.executionTask = nil
                    self.chatState.isSending = false
                    self.updateRegenerationAvailability()
                }
            }
            do {
                let action = request.action
                let startedAt = ProcessInfo.processInfo.systemUptime
                let provider = action.anthropic ? "Anthropic" : "OpenAI"
                let reply = try await self.runtime.reply(request, apiKey) { [weak self] delta in
                    guard let self, !delta.isEmpty, self.conversation?.transcript.id == request.sessionID,
                          !Task.isCancelled else { return }
                    if self.chatState.partialResponse.isEmpty {
                        let delay = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
                        Self.timingLog.notice("\(provider, privacy: .public) primeiro texto em \(delay) ms")
                    }
                    self.chatState.receive(delta, for: streamID)
                }
                try Task.checkCancellation()
                guard self.conversation?.transcript.id == request.sessionID else { return }
                self.chatState.endStream()
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
                Self.timingLog.notice("\(provider, privacy: .public) resposta concluída em \(elapsed) ms")
                if request.regenerating {
                    guard let lastTurn = self.chatState.turns.indices.last,
                          self.chatState.turns[lastTurn].role == "assistant",
                          self.conversation?.transcript.replaceLastAnswer(reply.text) == true else { return }
                    self.chatState.turns[lastTurn].text = reply.text
                    self.conversation?.action = request.action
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
                if sameAsSelection {
                    self.chatState.replacementUnavailableReason = "A resposta já é igual ao texto selecionado."
                } else if self.capturedSelection == nil {
                    self.chatState.replacementUnavailableReason = "Este atalho não capturou uma seleção. Use Copiar."
                } else {
                    self.chatState.replacementUnavailableReason = "O aplicativo não permite editar esta seleção pelo atalho. Use Copiar."
                }
                let applyFollowUp = self.chatState.appliesOnSend && (self.applyWhenComplete || (!firstTurn && !request.regenerating))
                if applyFollowUp || (firstTurn && action.outputMode == "replace") {
                    await self.replaceResult(restoreSourceFocus: applyFollowUp)
                } else {
                    if self.chatState.appliesOnSend || (firstTurn && action.outputMode == "copy") {
                        self.copyResult(nil)
                    }
                    self.showPanel(title: action.title)
                }
            } catch {
                guard !Task.isCancelled, self.conversation?.transcript.id == request.sessionID else { return }
                self.chatState.endStream(keepPartial: !request.regenerating)
                if !self.chatState.partialResponse.isEmpty {
                    self.chatState.canReplace = false
                    self.chatState.replacementUnavailableReason = "Tente novamente para substituir com a resposta completa."
                }
                if request.regenerating {
                    self.chatState.modelSummary = previousModel
                    self.chatState.effortSummary = previousEffort
                }
                var offersSettings = false
                if case AIActionError.providerFailure(let status, _) = error {
                    offersSettings = status == 401 || status == 403
                }
                self.recordRequestFailure(error.localizedDescription, request: request, offersSettings: offersSettings)
            }
        }
    }

    private func recordRequestFailure(_ message: String, request: AIShortcutReplyRequest, offersSettings: Bool) {
        if request.regenerating {
            chatState.error = message
        } else {
            chatState.requestError = message
        }
        chatState.showsSettingsAction = offersSettings
        updateRegenerationAvailability()
        showPanel(title: request.action.title)
    }

    private func showOpeningError(_ message: String, offersSettings: Bool) {
        // Keep the draft and history, but a failed invocation must never arm
        // Enviar (or a late reply) against the previous editor.
        if chatState.appliesOnSend {
            capturedSelection = nil
            chatState.appliesOnSend = false
            applyWhenComplete = false
            chatState.canReplace = false
            chatState.replacementUnavailableReason = "Abra o atalho novamente com o texto selecionado."
            replacementTask?.cancel()
        }
        sourceApplication = runtime.sourceApplication()
        chatState.error = message
        chatState.showsSettingsAction = offersSettings
        updateRegenerationAvailability()
        showPanel(title: conversation?.action.title ?? "Atalhos de IA")
    }

    private func showPanel(title: String, focusResult: Bool = true) {
        guard runtime.presentsWindows else { return }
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

    private func configureChatActions() {
        chatState.onSend = { [weak self] in self?.submitFollowUp() }
        chatState.onRetry = { [weak self] in self?.sendPendingQuestion() }
        chatState.onRegenerate = { [weak self] choice in self?.regenerateLastAnswer(using: choice) }
        chatState.onCopy = { [weak self] in self?.copyResult(nil) }
        chatState.onReplace = { [weak self] in self?.replaceResultClicked() }
        chatState.onClose = { [weak self] in self?.closePanel() }
        chatState.onOpenSettings = { AppDelegate.shared?.openAIShortcutSettings() }
    }

    private func makePanel() {
        let panel = AIShortcutResultPanel(chatFrame: NSRect(x: 0, y: 0, width: 680, height: 560))
        panel.returnAction = { [weak self] in self?.handlePanelReturn() ?? false }
        panel.closeAction = { [weak self] in self?.closePanel() }
        panel.copyAction = { [weak self] in
            guard let self, !self.chatState.isSending else { return }
            self.copyResult(nil)
        }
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
        if runtime.presentsWindows, NSApp.isActive, let sourceApplication, sourceApplication != .current, !sourceApplication.isTerminated {
            sourceApplication.activate(options: [])
        }
    }

    @objc private func copyResult(_ sender: Any?) {
        let partial = chatState.partialResponse
        guard let text = partial.isEmpty ? generatedText : partial else { return }
        do { try PasteService.copyText(text, to: runtime.pasteboard) }
        catch { chatState.error = error.localizedDescription }
    }

    @objc private func replaceResultClicked() {
        guard replacementTask == nil, executionTask == nil, chatState.canReplace || chatState.appliesOnSend,
              let sessionID = conversation?.transcript.id else { return }
        chatState.canRegenerate = false
        chatState.isSending = true
        replacementTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if conversation?.transcript.id == sessionID {
                    replacementTask = nil
                    chatState.isSending = false
                    updateRegenerationAvailability()
                }
            }
            await replaceResult(restoreSourceFocus: true)
        }
    }

    private func replaceResult(restoreSourceFocus: Bool = false) async {
        guard let generatedText, let sessionID = conversation?.transcript.id else { return }
        do {
            try Task.checkCancellation()
            chatState.error = nil
            if chatState.appliesOnSend {
                try PasteService.copyText(generatedText, to: runtime.pasteboard)
            }
            guard let capturedSelection else { throw AISelectionError.pasteUnavailable }
            if restoreSourceFocus {
                guard runtime.sourceIsActiveOrPanelFocused(sourceApplication) else {
                    throw AISelectionError.selectionChanged
                }
                resultPanel?.orderOut(nil)
                try await capturedSelection.restoreFocus()
            }
            try Task.checkCancellation()
            guard conversation?.transcript.id == sessionID, self.capturedSelection != nil else { return }
            if generatedText != capturedSelection.text {
                if restoreSourceFocus && chatState.appliesOnSend {
                    try await capturedSelection.replaceFromPanel(with: generatedText)
                } else {
                    try await capturedSelection.replace(with: generatedText)
                }
            }
            guard conversation?.transcript.id == sessionID, !Task.isCancelled else { return }
            closePanel()
        } catch AISelectionError.unconfirmed where chatState.appliesOnSend {
            guard !Task.isCancelled, conversation?.transcript.id == sessionID else { return }
            // Dispatch happened. Never refocus a retry button over the destination
            // or encourage repeating a possibly successful edit.
            closePanel()
            Self.timingLog.notice("Edição enviada ao editor sem confirmação de leitura")
            if runtime.presentsWindows {
                DictationCompletionService.completed(message: "Confira a edição no campo de origem. A resposta foi copiada.",
                    notificationEnabled: settings.showNotification, soundEnabled: false)
            }
        } catch {
            guard !Task.isCancelled, conversation?.transcript.id == sessionID else { return }
            chatState.error = error.localizedDescription
            updateRegenerationAvailability()
            showPanel(title: conversation?.action.title ?? "Atalhos de IA")
        }
    }
}

@MainActor
protocol AIShortcutTextDestination {
    var text: String { get }
    var canReplace: Bool { get }
    func restoreFocus() async throws
    func replace(with replacement: String) async throws
    func replaceFromPanel(with replacement: String) async throws
}

extension AIShortcutTextDestination {
    func replaceFromPanel(with replacement: String) async throws {
        try await replace(with: replacement)
    }
}

@MainActor
struct AIShortcutPreparedInput {
    let prompt: String
    let visibleText: String
    var selection: (any AIShortcutTextDestination)? = nil
}

@MainActor
struct AIShortcutRuntime {
    var credentialForAction: (AIShortcutAction) -> String?
    var prepareInput: (AIShortcutAction) throws -> AIShortcutPreparedInput
    var reply: (AIShortcutReplyRequest, String, @escaping @MainActor @Sendable (String) -> Void) async throws -> AIActionReply
    var sourceApplication: () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication }
    var pasteboard: NSPasteboard = .general
    var presentsWindows = true
    var registersShortcuts = true

    func sourceIsActiveOrPanelFocused(_ source: NSRunningApplication?) -> Bool {
        !presentsWindows || NSApp.isActive || source?.isActive == true
    }

    static func live(settings: SettingsService, preferences: AIShortcutPreferences) -> AIShortcutRuntime {
        AIShortcutRuntime(credentialForAction: { preferences.apiKey(for: $0, settings: settings) }, prepareInput: { action in
            let selection = AIShortcutPrompt.requiresSelection(template: action.prompt) ? try AISelectedText.capture() : nil
            var explicitClipboard = ""
            let prompt = try AIShortcutPrompt.prepare(template: action.prompt, selection: selection?.text) {
                explicitClipboard = NSPasteboard.general.string(forType: .string) ?? ""
                return explicitClipboard
            }
            return AIShortcutPreparedInput(prompt: prompt, visibleText: selection?.text ?? explicitClipboard, selection: selection)
        }, reply: { request, apiKey, onDelta in
            try await AIActionClient.streamReply(messages: request.messages, model: request.action.model,
                                                 effort: request.action.effort, apiKey: apiKey,
                                                 anthropic: request.action.anthropic) { delta in
                await onDelta(delta)
            }
        })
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

struct AIShortcutReplyRequest {
    let sessionID: UUID
    let action: AIShortcutAction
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
final class AIShortcutResultPanel: NSPanel {
    convenience init(chatFrame: NSRect) {
        self.init(contentRect: chatFrame, styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
    }

    var returnAction: (() -> Bool)?
    var closeAction: (() -> Void)?
    var copyAction: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    static func isPlainReturn(keyCode: UInt16, flags: NSEvent.ModifierFlags, composing: Bool) -> Bool {
        (keyCode == 36 || keyCode == 76) && !composing
            && flags.intersection([.shift, .option, .command, .control]).isEmpty
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, Self.isPlainReturn(keyCode: event.keyCode, flags: event.modifierFlags,
            composing: (firstResponder as? NSTextView)?.hasMarkedText() == true) {
            if event.isARepeat || returnAction?() == true { return }
        }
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
    case accessibility, emptySelection, selectionChanged, pasteUnavailable, secureField, unconfirmed
    var errorDescription: String? {
        switch self {
        case .unconfirmed: return "Confira o campo de origem. Não foi possível confirmar a substituição."
        case .secureField: return "Os atalhos de IA ficam indisponíveis em campos de senha."
        case .accessibility: return "Ative a Acessibilidade do SuperWhisper nos Ajustes do Sistema."
        case .emptySelection: return "A seleção de texto está indisponível neste aplicativo."
        case .selectionChanged: return "A seleção mudou. O resultado continua disponível para copiar."
        case .pasteUnavailable: return "Este editor não permite substituir com segurança. Use Copiar."
        }
    }
}

struct AISelectedTextReplacementCapabilities {
    let hasWindow: Bool
    let isSecure: Bool
    let hasAcceptedTextRole: Bool
    let hasOriginalValue: Bool
    let hasNumericSelectionRange: Bool
    let hasTextMarkerRange: Bool
    let hasTextMarkerContext: Bool
    let hasEditableAncestor: Bool
    let selectedTextIsWritable: Bool
    let valueIsWritable: Bool
    let isBrowserWebElement: Bool
    var isKnownPlainWebControl = false
    let hasChildren: Bool
    var hasNativePasteCommand = true
    var preferEditorSelection = false
    var isDictation = false
    var supportsTextOperation = false
    var supportsReplaceRange = false
}

enum AISelectedTextReplacementStrategy: Equatable {
    case selectedText
    case fullValue
    case textOperation
    case replaceRange
    case nativeRangePaste
    case nativeMarkerPaste
    case unavailable

    static func choose(for capabilities: AISelectedTextReplacementCapabilities) -> Self {
        guard capabilities.hasWindow, !capabilities.isSecure else { return .unavailable }
        let hasNumericAnchor = capabilities.hasAcceptedTextRole
            && capabilities.hasOriginalValue
            && capabilities.hasNumericSelectionRange
        if hasNumericAnchor, capabilities.selectedTextIsWritable,
           !capabilities.isBrowserWebElement {
            return .selectedText
        }
        if hasNumericAnchor, capabilities.valueIsWritable, !capabilities.hasChildren,
           !capabilities.isBrowserWebElement || capabilities.isKnownPlainWebControl {
            return .fullValue
        }
        let editable = capabilities.hasEditableAncestor || capabilities.valueIsWritable || capabilities.selectedTextIsWritable
        let anchored = hasNumericAnchor || (capabilities.hasTextMarkerContext && capabilities.hasEditableAncestor)
        if editable && anchored {
            if capabilities.hasTextMarkerRange && capabilities.supportsTextOperation { return .textOperation }
            // Chromium can report fewer UTF-16 positions than its document has
            // when blank paragraphs are present. Paste into the real selection.
            if capabilities.preferEditorSelection && !capabilities.isDictation && hasNumericAnchor
                && capabilities.isBrowserWebElement && !capabilities.isKnownPlainWebControl {
                return capabilities.hasNativePasteCommand ? .nativeRangePaste : .unavailable
            }
            if capabilities.supportsReplaceRange && hasNumericAnchor { return .replaceRange }
        }
        // No app-wide Paste for a delayed transcript, even if the menu is enabled.
        if capabilities.isDictation { return .unavailable }
        if capabilities.hasTextMarkerRange, capabilities.hasTextMarkerContext,
           capabilities.hasEditableAncestor, capabilities.hasNativePasteCommand {
            return .nativeMarkerPaste
        }
        if hasNumericAnchor, capabilities.hasNativePasteCommand, editable {
            return .nativeRangePaste
        }
        return .unavailable
    }
}

enum AISelectedTextMarkerIdentity {
    static func matches(_ first: CFTypeRef, _ second: CFTypeRef) -> Bool {
        guard CFGetTypeID(first) == AXTextMarkerRangeGetTypeID(),
              CFGetTypeID(second) == AXTextMarkerRangeGetTypeID() else { return false }
        let firstRange = first as! AXTextMarkerRange
        let secondRange = second as! AXTextMarkerRange
        return markerBytes(AXTextMarkerRangeCopyStartMarker(firstRange))
            == markerBytes(AXTextMarkerRangeCopyStartMarker(secondRange))
            && markerBytes(AXTextMarkerRangeCopyEndMarker(firstRange))
            == markerBytes(AXTextMarkerRangeCopyEndMarker(secondRange))
    }

    static func isCollapsed(atBoundaryOf captured: CFTypeRef, current: CFTypeRef) -> Bool {
        guard CFGetTypeID(captured) == AXTextMarkerRangeGetTypeID(),
              CFGetTypeID(current) == AXTextMarkerRangeGetTypeID() else { return false }
        let capturedRange = captured as! AXTextMarkerRange
        let currentRange = current as! AXTextMarkerRange
        let currentStart = markerBytes(AXTextMarkerRangeCopyStartMarker(currentRange))
        let currentEnd = markerBytes(AXTextMarkerRangeCopyEndMarker(currentRange))
        guard currentStart == currentEnd else { return false }
        return currentStart == markerBytes(AXTextMarkerRangeCopyStartMarker(capturedRange))
            || currentStart == markerBytes(AXTextMarkerRangeCopyEndMarker(capturedRange))
    }

    private static func markerBytes(_ marker: AXTextMarker) -> Data {
        Data(bytes: AXTextMarkerGetBytePtr(marker), count: AXTextMarkerGetLength(marker))
    }
}

enum AISelectedTextSelectionRestoreDecision: Equatable {
    case alreadySelected
    case restore
    case reject

    static func choose(captured: CFRange, current: CFRange, selectedTextIsEmpty: Bool) -> Self {
        if captured.location == current.location, captured.length == current.length,
           !selectedTextIsEmpty {
            return .alreadySelected
        }
        let (capturedEnd, overflow) = captured.location.addingReportingOverflow(captured.length)
        guard !overflow else { return .reject }
        if selectedTextIsEmpty, current.length == 0,
           current.location == captured.location || current.location == capturedEnd {
            return .restore
        }
        return .reject
    }
}

struct AISelectedTextMarkerContext: Equatable {
    let prefix: String
    let selection: String
    let suffix: String

    var originalText: String { prefix + selection + suffix }
    func replacingSelection(with replacement: String) -> String { prefix + replacement + suffix }
}

@MainActor
struct AISelectedText: AIShortcutTextDestination {
    let text: String
    let application: NSRunningApplication
    let element: AXUIElement?
    let selectionRange: CFTypeRef?
    let textMarkerRange: CFTypeRef?
    let focusedAtCapture: AXUIElement
    let window: CFTypeRef?
    let originalValue: String?
    let editableAncestor: AXUIElement?
    let markerContext: AISelectedTextMarkerContext?
    let isDictation: Bool

    static func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    static func focusedElement() -> AXUIElement? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        // The system-wide query can return no value even when Chromium exposes its focused editor.
        for root in [AXUIElementCreateSystemWide(), AXUIElementCreateApplication(pid)] {
            guard let value = attribute(kAXFocusedUIElementAttribute, of: root),
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { continue }
            let field = value as! AXUIElement
            var owner: pid_t = 0
            if AXUIElementGetPid(field, &owner) == .success, owner == pid { return field }
        }
        return nil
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

    private static func editableAncestor(of element: AXUIElement) -> AXUIElement? {
        guard let ancestor = attribute(kAXEditableAncestorAttribute as String, of: element),
              CFGetTypeID(ancestor) == AXUIElementGetTypeID() else { return nil }
        return (ancestor as! AXUIElement)
    }

    private static func markerContext(in element: AXUIElement, markerRange: CFTypeRef,
                                      selectedText: String) -> AISelectedTextMarkerContext? {
        guard CFGetTypeID(markerRange) == AXTextMarkerRangeGetTypeID(),
              let start = attribute(kAXStartTextMarkerAttribute as String, of: element),
              CFGetTypeID(start) == AXTextMarkerGetTypeID(),
              let end = attribute(kAXEndTextMarkerAttribute as String, of: element),
              CFGetTypeID(end) == AXTextMarkerGetTypeID() else { return nil }
        let selectionRange = markerRange as! AXTextMarkerRange
        let prefixRange = AXTextMarkerRangeCreate(nil, start as! AXTextMarker,
                                                   AXTextMarkerRangeCopyStartMarker(selectionRange))
        let suffixRange = AXTextMarkerRangeCreate(nil, AXTextMarkerRangeCopyEndMarker(selectionRange),
                                                   end as! AXTextMarker)
        guard let prefix = parameterizedAttribute(kAXStringForTextMarkerRangeParameterizedAttribute as String,
                                                  parameter: prefixRange, of: element) as? String,
              let suffix = parameterizedAttribute(kAXStringForTextMarkerRangeParameterizedAttribute as String,
                                                  parameter: suffixRange, of: element) as? String,
              accessibleText(in: element) == prefix + selectedText + suffix else { return nil }
        return AISelectedTextMarkerContext(prefix: prefix, selection: selectedText, suffix: suffix)
    }

    private static func accessibleText(in element: AXUIElement) -> String? {
        guard let start = attribute(kAXStartTextMarkerAttribute as String, of: element),
              CFGetTypeID(start) == AXTextMarkerGetTypeID(),
              let end = attribute(kAXEndTextMarkerAttribute as String, of: element),
              CFGetTypeID(end) == AXTextMarkerGetTypeID() else { return nil }
        let range = AXTextMarkerRangeCreate(nil, start as! AXTextMarker, end as! AXTextMarker)
        return parameterizedAttribute(kAXStringForTextMarkerRangeParameterizedAttribute as String,
                                      parameter: range, of: element) as? String
    }

    private static func numericRange(_ value: CFTypeRef?) -> CFRange? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    static func capture(allowInsertionPoint: Bool = false) throws -> AISelectedText {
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
            let selectedText = selectedText(in: source) ?? ""
            if !allowInsertionPoint, selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            let range = attribute(kAXSelectedTextRangeAttribute, of: source)
            let originalValue = attribute(kAXValueAttribute, of: source) as? String
            let role = attribute(kAXRoleAttribute, of: source) as? String
            let isTextControl = [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role)
            // Web editors sometimes expose a numeric range relative to a different node.
            // Use it only when it actually describes this selection in this value.
            let hasNumericAnchor = isTextControl && numericRange(range).map { selection in
                guard let originalValue else { return false }
                return AIShortcutPrompt.replacingSelection(in: originalValue, range: selection,
                    selectedText: selectedText, replacement: "") != nil
            } == true
            let markerRange = attribute(kAXSelectedTextMarkerRangeAttribute as String, of: source)
            let editableAncestor = editableAncestor(of: source)
            if let editableAncestor, isSecure(editableAncestor) { throw AISelectionError.secureField }
            let context = hasNumericAnchor ? nil : markerRange.flatMap { marker -> AISelectedTextMarkerContext? in
                guard let editableAncestor else { return nil }
                return markerContext(in: editableAncestor, markerRange: marker, selectedText: selectedText)
            }
            if allowInsertionPoint && !hasNumericAnchor && context == nil { continue }
            guard NSWorkspace.shared.frontmostApplication == application else { throw AISelectionError.selectionChanged }
            return AISelectedText(text: selectedText, application: application, element: source,
                                  selectionRange: hasNumericAnchor ? range : nil,
                                  textMarkerRange: markerRange,
                                  focusedAtCapture: focusedElement,
                                  window: attribute(kAXWindowAttribute, of: source),
                                  originalValue: hasNumericAnchor ? originalValue : nil,
                                  editableAncestor: editableAncestor, markerContext: context, isDictation: allowInsertionPoint)
        }
        throw AISelectionError.emptySelection
    }

    private static func isWritable(_ attributeName: String, of element: AXUIElement) -> Bool {
        var writable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, attributeName as CFString, &writable) == .success
            && writable.boolValue
    }

    private static func isWebContent(_ element: AXUIElement) -> Bool {
        var candidate: AXUIElement? = element
        for _ in 0..<24 {
            guard let current = candidate else { return false }
            if attribute(kAXRoleAttribute, of: current) as? String == "AXWebArea" { return true }
            guard let parent = attribute(kAXParentAttribute, of: current),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { return false }
            candidate = (parent as! AXUIElement)
        }
        return false
    }

    private static func isKnownPlainWebControl(_ element: AXUIElement) -> Bool {
        guard let htmlTag = attribute("AXHTMLTag", of: element) as? String else { return false }
        return ["input", "textarea"].contains(htmlTag.lowercased())
    }

    private func replacementStrategy(for element: AXUIElement, isWebEditor: Bool, preferEditorSelection: Bool = false) -> AISelectedTextReplacementStrategy {
        let role = Self.attribute(kAXRoleAttribute, of: element) as? String
        let children = Self.attribute(kAXChildrenAttribute, of: element) as? [AXUIElement]
        var capabilities = AISelectedTextReplacementCapabilities(
            hasWindow: window != nil,
            isSecure: Self.isSecure(element),
            hasAcceptedTextRole: [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role),
            hasOriginalValue: originalValue != nil,
            hasNumericSelectionRange: selectionRange.map { CFGetTypeID($0) == AXValueGetTypeID() } == true,
            hasTextMarkerRange: textMarkerRange.map { CFGetTypeID($0) == AXTextMarkerRangeGetTypeID() } == true,
            hasTextMarkerContext: markerContext != nil,
            hasEditableAncestor: editableAncestor != nil,
            selectedTextIsWritable: Self.isWritable(kAXSelectedTextAttribute, of: element),
            valueIsWritable: Self.isWritable(kAXValueAttribute, of: element),
            isBrowserWebElement: isWebEditor,
            isKnownPlainWebControl: Self.isKnownPlainWebControl(element),
            // Unknown children are not proof that replacing the entire value is safe.
            hasChildren: children?.isEmpty != true,
            hasNativePasteCommand: false, preferEditorSelection: preferEditorSelection, isDictation: isDictation
        )
        var names: CFArray?
        if AXUIElementCopyParameterizedAttributeNames(element, &names) == .success,
           let attributes = names as? [String] {
            capabilities.supportsTextOperation = attributes.contains("AXTextOperation")
            capabilities.supportsReplaceRange = attributes.contains("AXReplaceRangeWithText")
        }
        let directStrategy = AISelectedTextReplacementStrategy.choose(for: capabilities)
        if directStrategy != .unavailable || isDictation { return directStrategy }
        capabilities.hasNativePasteCommand = nativePasteMenuItem() != nil
        return AISelectedTextReplacementStrategy.choose(for: capabilities)
    }

    var canReplace: Bool {
        guard let element else { return false }
        return replacementStrategy(for: element, isWebEditor: Self.isWebContent(element)) != .unavailable
    }

    private func validateStableTargetForSelectionRestore(_ element: AXUIElement) throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier,
              let focused = Self.focusedElement(), CFEqual(focusedAtCapture, focused),
              !Self.isSecure(focused), !Self.isSecure(element),
              let window, let currentWindow = Self.attribute(kAXWindowAttribute, of: element),
              CFEqual(window, currentWindow) else { throw AISelectionError.selectionChanged }
        if let originalValue {
            guard Self.attribute(kAXValueAttribute, of: element) as? String == originalValue else {
                throw AISelectionError.selectionChanged
            }
        }
        if let markerContext {
            guard let editableAncestor,
                  Self.accessibleText(in: editableAncestor) == markerContext.originalText else {
                throw AISelectionError.selectionChanged
            }
        }
        if let editableAncestor {
            guard let currentEditableAncestor = Self.editableAncestor(of: element),
                  CFEqual(editableAncestor, currentEditableAncestor) else {
                throw AISelectionError.selectionChanged
            }
        }
    }

    private func restoreSelectionIfCollapsed(in element: AXUIElement) async throws {
        try validateStableTargetForSelectionRestore(element)
        let selectionIsEmpty = Self.selectedText(in: element)?.isEmpty != false
        if let selectionRange, CFGetTypeID(selectionRange) == AXValueGetTypeID() {
            guard let currentRange = Self.attribute(kAXSelectedTextRangeAttribute, of: element),
                  CFGetTypeID(currentRange) == AXValueGetTypeID() else {
                throw AISelectionError.selectionChanged
            }
            var captured = CFRange()
            var current = CFRange()
            guard AXValueGetValue(selectionRange as! AXValue, .cfRange, &captured),
                  AXValueGetValue(currentRange as! AXValue, .cfRange, &current) else {
                throw AISelectionError.selectionChanged
            }
            switch AISelectedTextSelectionRestoreDecision.choose(
                captured: captured, current: current, selectedTextIsEmpty: selectionIsEmpty
            ) {
            case .alreadySelected:
                guard Self.selectedText(in: element) == text else { throw AISelectionError.selectionChanged }
                return
            case .restore:
                guard Self.isWritable(kAXSelectedTextRangeAttribute, of: element),
                      AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString,
                                                   selectionRange) == .success,
                      try await waitForRestoredSelection(in: element) else {
                    throw AISelectionError.selectionChanged
                }
                return
            case .reject:
                throw AISelectionError.selectionChanged
            }
        }
        if let textMarkerRange, CFGetTypeID(textMarkerRange) == AXTextMarkerRangeGetTypeID() {
            guard let currentRange = Self.attribute(kAXSelectedTextMarkerRangeAttribute as String, of: element) else {
                throw AISelectionError.selectionChanged
            }
            if AISelectedTextMarkerIdentity.matches(textMarkerRange, currentRange) {
                guard Self.selectedText(in: element) == text else { throw AISelectionError.selectionChanged }
                return
            }
            guard selectionIsEmpty,
                  AISelectedTextMarkerIdentity.isCollapsed(atBoundaryOf: textMarkerRange, current: currentRange),
                  Self.isWritable(kAXSelectedTextMarkerRangeAttribute as String, of: element),
                  AXUIElementSetAttributeValue(element, kAXSelectedTextMarkerRangeAttribute as CFString,
                                               textMarkerRange) == .success,
                  try await waitForRestoredSelection(in: element) else {
                throw AISelectionError.selectionChanged
            }
            return
        }
        throw AISelectionError.selectionChanged
    }

    private func waitForRestoredSelection(in element: AXUIElement) async throws -> Bool {
        for attempt in 0...8 {
            try Task.checkCancellation()
            let numericRangeMatches = selectionRange.flatMap { captured in
                Self.attribute(kAXSelectedTextRangeAttribute, of: element).map {
                    Self.numericSelectionRangesMatch(captured, $0)
                }
            } == true
            let markerRangeMatches = textMarkerRange.flatMap { captured in
                Self.attribute(kAXSelectedTextMarkerRangeAttribute as String, of: element).map {
                    AISelectedTextMarkerIdentity.matches(captured, $0)
                }
            } == true
            if (numericRangeMatches || markerRangeMatches), Self.selectedText(in: element) == text { return true }
            if attempt < 8 { try await Task.sleep(nanoseconds: 25_000_000) }
        }
        return false
    }

    func restoreFocus() async throws {
        guard !application.isTerminated, let element,
              let window, let currentWindow = Self.attribute(kAXWindowAttribute, of: element),
              CFEqual(window, currentWindow), !Self.isSecure(focusedAtCapture) else {
            throw AISelectionError.selectionChanged
        }
        if !application.isActive { application.activate(options: []) }
        for _ in 0..<35 {
            try Task.checkCancellation()
            if application.isActive, let focused = Self.focusedElement(), CFEqual(focusedAtCapture, focused) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        // After activation the editor can regain focus before its selection and
        // value are published. Retry only reads, never repeat a write.
        for _ in 0..<12 {
            try Task.checkCancellation()
            guard application.isActive, let focused = Self.focusedElement(), CFEqual(focused, focusedAtCapture) else { break }
            if (try? validateTarget(element)) != nil { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        // Re-focusing an already focused Chrome field can reset a partial selection.
        if let focused = Self.focusedElement(), CFEqual(focusedAtCapture, focused) {
            try await restoreSelectionIfCollapsed(in: element)
            return
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier,
              let activeWindow = Self.attribute(kAXFocusedWindowAttribute, of: AXUIElementCreateApplication(application.processIdentifier)),
              CFEqual(window, activeWindow) else { throw AISelectionError.selectionChanged }
        // Do not move focus away from a different editor chosen during generation.
        if let focused = Self.focusedElement(), !CFEqual(focusedAtCapture, focused),
           let role = Self.attribute(kAXRoleAttribute, of: focused) as? String,
           [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(role) || Self.editableAncestor(of: focused) != nil {
            throw AISelectionError.selectionChanged
        }
        try Task.checkCancellation()
        AXUIElementSetAttributeValue(focusedAtCapture, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        for _ in 0..<12 {
            if let focused = Self.focusedElement(), CFEqual(focused, focusedAtCapture) {
                try await restoreSelectionIfCollapsed(in: element)
                return
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        throw AISelectionError.selectionChanged
    }

    private static func numericSelectionRangesMatch(_ first: CFTypeRef, _ second: CFTypeRef) -> Bool {
        guard CFGetTypeID(first) == AXValueGetTypeID(), CFGetTypeID(second) == AXValueGetTypeID() else { return false }
        var firstRange = CFRange()
        var secondRange = CFRange()
        return AXValueGetValue(first as! AXValue, .cfRange, &firstRange)
            && AXValueGetValue(second as! AXValue, .cfRange, &secondRange)
            && firstRange.location == secondRange.location
            && firstRange.length == secondRange.length
    }

    private func validateTarget(_ element: AXUIElement) throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier,
              let focused = Self.focusedElement(), CFEqual(focusedAtCapture, focused),
              !Self.isSecure(focused), !Self.isSecure(element),
              let window, CFGetTypeID(window) == AXUIElementGetTypeID(),
              let currentWindow = Self.attribute(kAXWindowAttribute, of: element), CFEqual(window, currentWindow),
              (Self.selectedText(in: element) ?? "") == text else {
            throw AISelectionError.selectionChanged
        }
        if let originalValue, let capturedRange = Self.numericRange(selectionRange) {
            let target = PasteService.NumericTarget(applicationPID: application.processIdentifier,
                element: focusedAtCapture, window: window as! AXUIElement,
                originalValue: originalValue, selectedRange: capturedRange)
            guard let currentRange = Self.numericRange(Self.attribute(kAXSelectedTextRangeAttribute, of: element)),
                  let currentValue = Self.attribute(kAXValueAttribute, of: element) as? String,
                  target.matches(applicationPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                 element: focused, window: currentWindow as! AXUIElement,
                                 value: currentValue, range: currentRange) else { throw AISelectionError.selectionChanged }
        } else if markerContext == nil {
            throw AISelectionError.pasteUnavailable
        }
        if let markerContext {
            guard let textMarkerRange, let editableAncestor,
                  let currentMarkerRange = Self.attribute(kAXSelectedTextMarkerRangeAttribute as String, of: element),
                  AISelectedTextMarkerIdentity.matches(textMarkerRange, currentMarkerRange),
                  Self.markerContext(in: editableAncestor, markerRange: currentMarkerRange,
                                     selectedText: text) == markerContext else {
                throw AISelectionError.selectionChanged
            }
        }
        if let editableAncestor {
            guard let currentEditableAncestor = Self.editableAncestor(of: element),
                  CFEqual(editableAncestor, currentEditableAncestor) else {
                throw AISelectionError.selectionChanged
            }
        }
    }

    func replaceFromPanel(with replacement: String) async throws {
        try await replace(with: replacement, preferEditorSelection: true)
    }

    func replace(with replacement: String) async throws {
        try await replace(with: replacement, preferEditorSelection: false)
    }

    private func replace(with replacement: String, preferEditorSelection: Bool) async throws {
        guard AXIsProcessTrusted() else { throw AISelectionError.accessibility }
        guard let element else { throw AISelectionError.pasteUnavailable }
        let isWebEditor = Self.isWebContent(element)
        let strategy = replacementStrategy(for: element, isWebEditor: isWebEditor, preferEditorSelection: preferEditorSelection)
        guard strategy != .unavailable else { throw AISelectionError.pasteUnavailable }
        try Task.checkCancellation()
        try validateTarget(element)
        if replacement == text { return }

        switch strategy {
        case .selectedText:
            guard let originalValue, let expected = expectedValue(afterReplacingWith: replacement),
                  expected != originalValue else {
                throw AISelectionError.selectionChanged
            }
            try Self.checkDispatch(AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString,
                                                               replacement as CFString))
            try await Self.confirmEdit(expected: expected, original: originalValue, isWebEditor: isWebEditor) {
                Self.attribute(kAXValueAttribute, of: element) as? String
            }
        case .fullValue:
            guard let originalValue, let expected = expectedValue(afterReplacingWith: replacement),
                  expected != originalValue else {
                throw AISelectionError.selectionChanged
            }
            try Self.checkDispatch(AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString,
                                                               expected as CFString))
            try await Self.confirmEdit(expected: expected, original: originalValue, isWebEditor: isWebEditor) {
                Self.attribute(kAXValueAttribute, of: element) as? String
            }
        case .textOperation, .replaceRange:
            let operation: String
            let parameters: CFDictionary
            if strategy == .textOperation {
                guard let textMarkerRange,
                      let current = Self.attribute(kAXSelectedTextMarkerRangeAttribute, of: element),
                      AISelectedTextMarkerIdentity.matches(textMarkerRange, current) else {
                    throw AISelectionError.selectionChanged
                }
                operation = "AXTextOperation"
                parameters = ["AXTextOperationType": "TextOperationReplacePreserveCase",
                              "AXTextOperationMarkerRanges": [textMarkerRange],
                              "AXTextOperationReplacementString": replacement] as CFDictionary
            } else {
                guard let selectionRange else { throw AISelectionError.pasteUnavailable }
                operation = "AXReplaceRangeWithText"
                parameters = ["AXReplacementRange": selectionRange, "AXReplacementText": replacement as CFString] as CFDictionary
            }
            var result: CFTypeRef?
            try Self.checkDispatch(AXUIElementCopyParameterizedAttributeValue(element, operation as CFString, parameters, &result))
            if let originalValue, let expected = expectedValue(afterReplacingWith: replacement) {
                try await Self.confirmEdit(expected: expected, original: originalValue, isWebEditor: isWebEditor) {
                    Self.attribute(kAXValueAttribute, of: element) as? String
                }
            } else if let markerContext, let editableAncestor {
                try await Self.confirmEdit(expected: markerContext.replacingSelection(with: replacement),
                                           original: markerContext.originalText, isWebEditor: isWebEditor) {
                    Self.accessibleText(in: editableAncestor)
                }
            } else { throw AISelectionError.unconfirmed }
        case .nativeRangePaste:
            guard let originalValue, let expected = expectedValue(afterReplacingWith: replacement),
                  expected != originalValue else { throw AISelectionError.selectionChanged }
            try await nativePaste(replacement, into: element) {
                try await Self.confirmEdit(expected: expected, original: originalValue, isWebEditor: isWebEditor) {
                    Self.attribute(kAXValueAttribute, of: element) as? String
                }
            }
        case .nativeMarkerPaste:
            guard let markerContext, let editableAncestor else { throw AISelectionError.pasteUnavailable }
            let expected = markerContext.replacingSelection(with: replacement)
            guard expected != markerContext.originalText else { return }
            try await nativePaste(replacement, into: element) {
                try await Self.confirmEdit(expected: expected, original: markerContext.originalText, isWebEditor: isWebEditor) {
                    Self.accessibleText(in: editableAncestor)
                }
            }
        case .unavailable:
            throw AISelectionError.pasteUnavailable
        }
    }

    private func expectedValue(afterReplacingWith replacement: String) -> String? {
        guard let originalValue, let selectionRange,
              CFGetTypeID(selectionRange) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(selectionRange as! AXValue, .cfRange, &range) else { return nil }
        return AIShortcutPrompt.replacingSelection(in: originalValue, range: range,
                                                   selectedText: text, replacement: replacement)
    }

    private func nativePaste(_ replacement: String, into element: AXUIElement,
                             waitForConfirmation: () async throws -> Void) async throws {
        guard let paste = nativePasteMenuItem() else { throw AISelectionError.pasteUnavailable }
        try await AIShortcutPasteboard.withReplacement(replacement) {
            try Task.checkCancellation()
            guard Self.attribute(kAXEnabledAttribute, of: paste) as? Bool != false,
                  NSPasteboard.general.string(forType: .string) == replacement else {
                throw AISelectionError.pasteUnavailable
            }
            try validateTarget(element)
            guard application.isActive, let current = Self.focusedElement(), CFEqual(current, focusedAtCapture),
                  NSPasteboard.general.string(forType: .string) == replacement else { throw AISelectionError.selectionChanged }
            try Self.checkDispatch(AXUIElementPerformAction(paste, kAXPressAction as CFString))
            try await waitForConfirmation()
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

    // A timed-out AX invocation can still have reached the editor.
    static func checkDispatch(_ status: AXError) throws {
        guard status == .success || status == .cannotComplete else { throw AISelectionError.pasteUnavailable }
    }

    struct EditConfirmation {
        let expected: String
        let original: String
        let isWebEditor: Bool

        func matches(_ current: String) -> Bool {
            guard current != original else { return false }
            if current == expected { return true }
            func normalized(_ value: String) -> String {
                value.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\u{00A0}", with: " ")
            }
            let actual = normalized(current)
            let wanted = normalized(expected)
            if actual == wanted { return true }
            // Only after dispatch: a web paragraph can expose one extra LF or
            // consume the placeholder LF of an empty composer on first input.
            guard isWebEditor, !actual.isEmpty, !wanted.isEmpty else { return false }
            return actual == wanted + "\n" || (normalized(original).hasSuffix("\n") && wanted == actual + "\n")
        }
    }

    // Observe the same editor through transient accessibility updates. Never paste twice.
    static func confirmEdit(expected: String, original: String, isWebEditor: Bool = false,
                            readValue: () -> String?) async throws {
        let confirmation = EditConfirmation(expected: expected, original: original, isWebEditor: isWebEditor)
        for attempt in 0...30 {
            try Task.checkCancellation()
            if let current = readValue(), confirmation.matches(current) { return }
            if attempt < 30 { try await Task.sleep(for: .milliseconds(40)) }
        }
        throw AISelectionError.unconfirmed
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
