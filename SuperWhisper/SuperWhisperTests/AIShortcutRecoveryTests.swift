import AppKit
import XCTest
import Carbon.HIToolbox
@testable import SuperWhisper

@MainActor
final class AIShortcutRecoveryTests: XCTestCase {
    private func action(_ identifier: String, prompt: String = "Revise {selection}") -> AIShortcutAction {
        AIShortcutAction(id: identifier, title: identifier, prompt: prompt, model: "gpt-6.2-sol", effort: "low",
                         anthropic: false, outputMode: "preview", keyCode: UInt32(kVK_ANSI_J),
                         modifiers: UInt32(optionKey | shiftKey))
    }

    private func preferences(actions: [AIShortcutAction]) -> (AIShortcutPreferences, () -> Void) {
        let suiteName = "SuperWhisper-recovery-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let preferences = AIShortcutPreferences(defaults: defaults)
        preferences.actions = actions
        preferences.enabled = true
        return (preferences, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func waitUntil(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(predicate(), file: file, line: line)
    }

    func testReplaceButtonKeepsPanelClosedWhenWebKitAddsAParagraphTerminator() async throws {
        let (preferences, cleanup) = preferences(actions: [action("d")])
        defer { cleanup() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let state = AIShortcutChatState()
        let destination = RecordingDestination()
        destination.webParagraph = true
        let runtime = AIShortcutRuntime(credentialForAction: { _ in "synthetic" }, prepareInput: { _ in
            AIShortcutPreparedInput(prompt: "Original", visibleText: destination.text, selection: destination)
        }, reply: { _, _, _ in
            AIActionReply(text: "Resposta final", modelID: nil, effort: nil)
        }, sourceApplication: { nil }, pasteboard: board, presentsWindows: false, registersShortcuts: false)
        let controller = AIShortcutController(settings: SettingsService(), preferences: preferences, chatState: state, runtime: runtime)
        defer { controller.stop() }
        controller.runShortcut(actionID: "d")
        try await waitUntil { state.canReplace && !state.isSending }
        state.onReplace()
        try await waitUntil { !state.isSending }
        XCTAssertEqual(destination.edits, ["Resposta final"])
        XCTAssertEqual(board.string(forType: .string), "Resposta final")
        XCTAssertNil(state.error)
        XCTAssertFalse(state.hasSession)
    }

    func testPanelHandlesReturnAndKeypadEnterWithoutTakingShiftOrComposition() {
        for key: UInt16 in [36, 76] {
            XCTAssertTrue(AIShortcutResultPanel.isPlainReturn(keyCode: key, flags: [.numericPad], composing: false))
            XCTAssertFalse(AIShortcutResultPanel.isPlainReturn(keyCode: key, flags: [.shift], composing: false))
            XCTAssertFalse(AIShortcutResultPanel.isPlainReturn(keyCode: key, flags: [.command], composing: false))
            XCTAssertFalse(AIShortcutResultPanel.isPlainReturn(keyCode: key, flags: [], composing: true))
        }
        XCTAssertFalse(AIShortcutResultPanel.isPlainReturn(keyCode: 53, flags: [], composing: false))
    }

    func testReturnDuringStreamingAppliesOnlyTheFinishedReplyOnce() async throws {
        let (preferences, cleanup) = preferences(actions: [action("d")])
        defer { cleanup() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let state = AIShortcutChatState()
        let destination = RecordingDestination()
        var pending: CheckedContinuation<AIActionReply, Error>?
        let runtime = AIShortcutRuntime(credentialForAction: { _ in "synthetic" }, prepareInput: { _ in
            AIShortcutPreparedInput(prompt: "Original", visibleText: destination.text, selection: destination)
        }, reply: { _, _, onDelta in
            onDelta("Parcial")
            return try await withCheckedThrowingContinuation { pending = $0 }
        }, sourceApplication: { nil }, pasteboard: board, presentsWindows: false, registersShortcuts: false)
        let controller = AIShortcutController(settings: SettingsService(), preferences: preferences, chatState: state, runtime: runtime)
        defer { controller.stop() }
        controller.runShortcut(actionID: "d")
        try await waitUntil { pending != nil }
        XCTAssertTrue(controller.handlePanelReturn())
        XCTAssertTrue(controller.handlePanelReturn())
        XCTAssertTrue(destination.edits.isEmpty)
        XCTAssertNil(board.string(forType: .string))
        pending?.resume(returning: AIActionReply(text: "Uma linha\n\nOutra linha", modelID: nil, effort: nil))
        try await waitUntil { !state.isSending }
        XCTAssertEqual(destination.edits, ["Uma linha\n\nOutra linha"])
        XCTAssertEqual(destination.restores, 1)
        XCTAssertFalse(state.hasSession)
        XCTAssertFalse(controller.handlePanelReturn())
    }

    func testOptionDDoesNotReactivatePanelAfterUnconfirmedDispatch() async throws {
        let (preferences, cleanup) = preferences(actions: [action("d")])
        defer { cleanup() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let state = AIShortcutChatState()
        let destination = RecordingDestination()
        destination.unconfirmedAfterWrite = true
        let runtime = AIShortcutRuntime(credentialForAction: { _ in "synthetic" }, prepareInput: { _ in
            AIShortcutPreparedInput(prompt: "Original", visibleText: destination.text, selection: destination)
        }, reply: { _, _, _ in
            AIActionReply(text: "Resposta completa", modelID: nil, effort: nil)
        }, sourceApplication: { nil }, pasteboard: board, presentsWindows: false, registersShortcuts: false)
        let controller = AIShortcutController(settings: SettingsService(), preferences: preferences, chatState: state, runtime: runtime)
        defer { controller.stop() }
        controller.runShortcut(actionID: "d")
        try await waitUntil { state.canSend }
        state.onSend()
        try await waitUntil { !state.isSending }
        XCTAssertEqual(destination.edits, ["Resposta completa"])
        XCTAssertFalse(state.hasSession)
        XCTAssertEqual(board.string(forType: .string), "Resposta completa")
    }

    func testOptionDSendAppliesCompletedFollowUpOnlyOnceAndCloses() async throws {
        let (preferences, cleanup) = preferences(actions: [action("d")])
        defer { cleanup() }
        let state = AIShortcutChatState()
        let destination = RecordingDestination()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var replies = ["Prévia", "Resposta final"]
        let runtime = AIShortcutRuntime(credentialForAction: { _ in "synthetic" }, prepareInput: { _ in
            AIShortcutPreparedInput(prompt: "Original", visibleText: destination.text, selection: destination)
        }, reply: { _, _, onDelta in
            onDelta("Trecho")
            return AIActionReply(text: replies.removeFirst(), modelID: nil, effort: nil)
        }, sourceApplication: { nil }, pasteboard: board, presentsWindows: false, registersShortcuts: false)
        let controller = AIShortcutController(settings: SettingsService(), preferences: preferences, chatState: state, runtime: runtime)
        defer { controller.stop() }
        controller.runShortcut(actionID: "d")
        try await waitUntil { !state.isSending }
        XCTAssertTrue(state.canSend)
        XCTAssertTrue(destination.edits.isEmpty)
        XCTAssertEqual(board.string(forType: .string), "Prévia")
        state.draft = "Mais direto"
        state.onSend()
        state.onSend()
        try await waitUntil { !state.isSending }
        XCTAssertEqual(destination.edits, ["Resposta final"])
        XCTAssertEqual(destination.restores, 1)
        XCTAssertEqual(board.string(forType: .string), "Resposta final")
        XCTAssertFalse(state.hasSession)
    }

    func testOptionDSendWithoutDraftUsesPreviewAndKeepsItOnFailedEdit() async throws {
        let (preferences, cleanup) = preferences(actions: [action("d")])
        defer { cleanup() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let state = AIShortcutChatState()
        let destination = FailingDestination()
        var requests = 0
        let runtime = AIShortcutRuntime(credentialForAction: { _ in "synthetic" }, prepareInput: { _ in
            AIShortcutPreparedInput(prompt: "Original", visibleText: destination.text, selection: destination)
        }, reply: { _, _, _ in
            requests += 1
            return AIActionReply(text: "Revisão", modelID: nil, effort: nil)
        }, sourceApplication: { nil }, pasteboard: board, presentsWindows: false, registersShortcuts: false)
        let controller = AIShortcutController(settings: SettingsService(), preferences: preferences, chatState: state, runtime: runtime)
        defer { controller.stop() }
        controller.runShortcut(actionID: "d")
        try await waitUntil { state.canSend }
        board.clearContents()
        state.onSend()
        try await waitUntil { !state.isSending }
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(destination.attempts, 1)
        XCTAssertEqual(board.string(forType: .string), "Revisão")
        XCTAssertNotNil(state.error)
        XCTAssertTrue(state.hasSession)
    }

    func testOptionDUnchangedAnswerClosesWithoutRewritingTheSelection() async throws {
        let (preferences, cleanup) = preferences(actions: [action("d")])
        defer { cleanup() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let state = AIShortcutChatState()
        let destination = RecordingDestination()
        let runtime = AIShortcutRuntime(credentialForAction: { _ in "synthetic" }, prepareInput: { _ in
            AIShortcutPreparedInput(prompt: "Original", visibleText: destination.text, selection: destination)
        }, reply: { _, _, _ in
            AIActionReply(text: destination.text, modelID: nil, effort: nil)
        }, sourceApplication: { nil }, pasteboard: board, presentsWindows: false, registersShortcuts: false)
        let controller = AIShortcutController(settings: SettingsService(), preferences: preferences, chatState: state, runtime: runtime)
        defer { controller.stop() }
        controller.runShortcut(actionID: "d")
        try await waitUntil { state.canSend }
        state.onSend()
        try await waitUntil { !state.isSending }
        XCTAssertEqual(board.string(forType: .string), destination.text)
        XCTAssertTrue(destination.edits.isEmpty)
        XCTAssertFalse(state.hasSession)
    }

    func testFailedOptionDOpeningDisarmsPreviousSelectionEvenForASubsequentFollowUp() async throws {
        let (preferences, cleanup) = preferences(actions: [action("d")])
        defer { cleanup() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let state = AIShortcutChatState()
        let destination = RecordingDestination()
        var captureCount = 0
        let runtime = AIShortcutRuntime(credentialForAction: { _ in "synthetic" }, prepareInput: { _ in
            captureCount += 1
            if captureCount > 1 { throw AISelectionError.emptySelection }
            return AIShortcutPreparedInput(prompt: "Original", visibleText: destination.text, selection: destination)
        }, reply: { _, _, _ in
            AIActionReply(text: "Prévia", modelID: nil, effort: nil)
        }, sourceApplication: { nil }, pasteboard: board, presentsWindows: false, registersShortcuts: false)
        let controller = AIShortcutController(settings: SettingsService(), preferences: preferences, chatState: state, runtime: runtime)
        defer { controller.stop() }
        controller.runShortcut(actionID: "d")
        try await waitUntil { state.canSend }
        controller.runShortcut(actionID: "d")
        XCTAssertNotNil(state.error)
        XCTAssertFalse(state.canSend)
        XCTAssertFalse(state.canReplace)
        state.onSend()
        try await waitUntil { !state.isSending }
        XCTAssertTrue(destination.edits.isEmpty)
        XCTAssertTrue(state.hasSession)
        state.draft = "Pergunta"
        state.onSend()
        try await waitUntil { !state.isSending }
        XCTAssertTrue(destination.edits.isEmpty)
        XCTAssertEqual(destination.restores, 0)
    }

    func testLivePreviewArrivesBeforeCompletionAndRetryDoesNotSendPartialHistory() async throws {
        let (preferences, cleanup) = preferences(actions: [action("stream")])
        defer { cleanup() }
        let state = AIShortcutChatState()
        var pending: CheckedContinuation<AIActionReply, Error>?
        var requests: [AIShortcutReplyRequest] = []
        let runtime = AIShortcutRuntime(credentialForAction: { _ in "synthetic" }, prepareInput: { _ in
            AIShortcutPreparedInput(prompt: "Original", visibleText: "seleção")
        }, reply: { request, _, onDelta in
            requests.append(request)
            onDelta("Primeiro")
            onDelta(" trecho")
            return try await withCheckedThrowingContinuation { pending = $0 }
        }, sourceApplication: { nil }, presentsWindows: false, registersShortcuts: false)
        let controller = AIShortcutController(settings: SettingsService(), preferences: preferences, chatState: state, runtime: runtime)
        defer { controller.stop() }

        controller.runShortcut(actionID: "stream")
        try await waitUntil { state.partialResponse == "Primeiro trecho" }
        XCTAssertTrue(state.isSending)
        XCTAssertEqual(state.turns.map(\.role), ["user"])
        pending?.resume(throwing: AIActionError.incompleteResponse)
        try await waitUntil { state.canRetry }
        XCTAssertEqual(state.partialResponse, "Primeiro trecho")
        state.onRetry()
        try await waitUntil { requests.count == 2 }
        XCTAssertEqual(requests[0].messages, requests[1].messages)
        pending?.resume(returning: AIActionReply(text: "Resposta completa", modelID: "um", effort: "low"))
        try await waitUntil { !state.isSending }
        XCTAssertEqual(state.turns.map(\.text), ["seleção", "Resposta completa"])
        XCTAssertTrue(state.partialResponse.isEmpty)

        state.onRegenerate(AIShortcutChatModelChoice(model: "gpt-6.2-sol", anthropic: false))
        try await waitUntil { state.partialResponse == "Primeiro trecho" }
        XCTAssertEqual(state.regeneratingTurnID, state.turns.last?.id)
        XCTAssertEqual(state.turns.last?.text, "Resposta completa")
        pending?.resume(throwing: AIActionError.incompleteResponse)
        try await waitUntil { !state.isSending }
        XCTAssertEqual(state.modelSummary, "um")
        XCTAssertEqual(state.turns.last?.text, "Resposta completa")
        XCTAssertTrue(state.partialResponse.isEmpty)
        XCTAssertTrue(state.canRegenerate)
    }

    func testLateDeltasCannotRepopulateANewChatOrClosedPreview() async throws {
        let state = AIShortcutChatState()
        let old = state.beginStream(replacing: nil)
        state.receive("A", for: old)
        state.receive("B", for: old)
        let current = state.beginStream(replacing: nil)
        state.receive("velho", for: old)
        state.receive("novo", for: current)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(state.partialResponse, "novo")
        state.endStream()
        state.receive("tardio", for: current)
        XCTAssertTrue(state.partialResponse.isEmpty)
    }

    func testInvalidOpeningPreservesConversationDraftAndOriginalSession() async throws {
        let (preferences, cleanup) = preferences(actions: [action("valid"), action("empty-prompt", prompt: ""),
                                                          action("missing-key"), action("missing-selection")])
        defer { cleanup() }
        let state = AIShortcutChatState()
        var requests: [AIShortcutReplyRequest] = []
        let runtime = AIShortcutRuntime(credentialForAction: { $0.id == "missing-key" ? nil : "synthetic-key" },
                                       prepareInput: { action in
            if action.id == "missing-selection" { throw AISelectionError.emptySelection }
            return AIShortcutPreparedInput(prompt: "Prompt com seleção", visibleText: "seleção")
        }, reply: { request, _, _ in
            requests.append(request)
            return AIActionReply(text: "Resposta", modelID: "effective-model", effort: "low")
        }, sourceApplication: { nil }, presentsWindows: false, registersShortcuts: false)
        let controller = AIShortcutController(settings: SettingsService(), preferences: preferences, chatState: state, runtime: runtime)
        defer { controller.stop() }
        controller.runShortcut(actionID: "valid")
        try await waitUntil { !state.isSending && state.turns.count == 2 }
        let originalTurns = state.turns.map(\.text)
        state.draft = "Rascunho que precisa continuar aqui"
        for invalidActionID in ["empty-prompt", "missing-key", "missing-selection"] {
            controller.runShortcut(actionID: invalidActionID)
            XCTAssertEqual(state.turns.map(\.text), originalTurns)
            XCTAssertEqual(state.draft, "Rascunho que precisa continuar aqui")
            XCTAssertEqual(state.modelSummary, "effective-model")
            XCTAssertTrue(state.hasSession)
            XCTAssertTrue(state.canSend)
            XCTAssertNotNil(state.error)
        }
        state.onSend()
        try await waitUntil { !state.isSending && state.turns.count == 4 }
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].sessionID, requests[1].sessionID)
        XCTAssertEqual(requests[1].messages.last?.text, "Rascunho que precisa continuar aqui")
    }

    func testSendIsUnavailableWithoutValidSessionAndShowsSettingsRecovery() {
        let (preferences, cleanup) = preferences(actions: [action("invalid", prompt: "")])
        defer { cleanup() }
        let state = AIShortcutChatState()
        var calls = 0
        let runtime = AIShortcutRuntime(credentialForAction: { _ in "synthetic-key" }, prepareInput: { _ in
            AIShortcutPreparedInput(prompt: "Prompt", visibleText: "seleção")
        }, reply: { _, _, _ in
            calls += 1
            return AIActionReply(text: "Resposta", modelID: nil, effort: nil)
        }, sourceApplication: { nil }, presentsWindows: false, registersShortcuts: false)
        let controller = AIShortcutController(settings: SettingsService(), preferences: preferences, chatState: state, runtime: runtime)
        defer { controller.stop() }
        controller.runShortcut(actionID: "invalid")
        state.draft = "Uma pergunta"
        XCTAssertFalse(state.hasSession)
        XCTAssertFalse(state.canSend)
        XCTAssertTrue(state.showsSettingsAction)
        state.onSend()
        XCTAssertEqual(calls, 0)
        XCTAssertTrue(state.turns.isEmpty)
        XCTAssertEqual(state.draft, "Uma pergunta")
    }

    func testReplacementErrorPreservesPendingQuestionAndRetry() async throws {
        let (preferences, cleanup) = preferences(actions: [action("valid")])
        defer { cleanup() }
        let state = AIShortcutChatState()
        let destination = FailingDestination()
        var requests: [AIShortcutReplyRequest] = []
        let runtime = AIShortcutRuntime(credentialForAction: { _ in "synthetic-key" }, prepareInput: { _ in
            AIShortcutPreparedInput(prompt: "Prompt", visibleText: destination.text, selection: destination)
        }, reply: { request, _, _ in
            requests.append(request)
            if requests.count == 2 { throw AIActionError.providerFailure(500, "Synthetic request failure") }
            return AIActionReply(text: requests.count == 1 ? "Resposta anterior" : "Resposta recuperada", modelID: nil, effort: nil)
        }, sourceApplication: { nil }, presentsWindows: false, registersShortcuts: false)
        let controller = AIShortcutController(settings: SettingsService(), preferences: preferences, chatState: state, runtime: runtime)
        defer { controller.stop() }
        controller.runShortcut(actionID: "valid")
        try await waitUntil { !state.isSending && state.turns.count == 2 }
        state.draft = "Pergunta pendente"
        state.onSend()
        try await waitUntil { state.canRetry }
        let requestError = state.requestError
        XCTAssertNotNil(requestError)
        state.onReplace()
        try await waitUntil { destination.attempts == 1 && state.error != nil }
        XCTAssertTrue(state.canRetry)
        XCTAssertEqual(state.requestError, requestError)
        XCTAssertFalse(state.canSend)
        state.onRetry()
        try await waitUntil { !state.isSending && state.turns.last?.text == "Resposta recuperada" }
        XCTAssertEqual(requests[1].messages, requests[2].messages)
        XCTAssertEqual(state.turns.filter { $0.text == "Pergunta pendente" }.count, 1)
        XCTAssertNil(state.requestError)
    }

    func testRetryAndFollowUpResolveCurrentCredentialWithoutChangingHistoryOrModel() async throws {
        let (preferences, cleanup) = preferences(actions: [action("valid")])
        defer { cleanup() }
        let state = AIShortcutChatState()
        var credential = "rejected-synthetic-key"
        var sentCredentials: [String] = []
        var requests: [AIShortcutReplyRequest] = []
        let runtime = AIShortcutRuntime(credentialForAction: { _ in credential }, prepareInput: { _ in
            AIShortcutPreparedInput(prompt: "Prompt estável", visibleText: "seleção")
        }, reply: { request, apiKey, _ in
            sentCredentials.append(apiKey)
            requests.append(request)
            if apiKey == "rejected-synthetic-key" { throw AIActionError.providerFailure(401, "Synthetic unauthorized") }
            return AIActionReply(text: "Resposta autorizada", modelID: nil, effort: nil)
        }, sourceApplication: { nil }, presentsWindows: false, registersShortcuts: false)
        let controller = AIShortcutController(settings: SettingsService(), preferences: preferences, chatState: state, runtime: runtime)
        defer { controller.stop() }
        controller.runShortcut(actionID: "valid")
        try await waitUntil { state.canRetry }
        XCTAssertTrue(state.showsSettingsAction)
        credential = "corrected-synthetic-key"
        state.onRetry()
        try await waitUntil { !state.isSending && state.turns.count == 2 }
        XCTAssertEqual(sentCredentials, ["rejected-synthetic-key", "corrected-synthetic-key"])
        XCTAssertEqual(requests[0].messages, requests[1].messages)
        XCTAssertEqual(requests[0].action.model, requests[1].action.model)
        credential = "rotated-synthetic-key"
        state.draft = "Continuação"
        state.onSend()
        try await waitUntil { !state.isSending && state.turns.count == 4 }
        XCTAssertEqual(sentCredentials.last, "rotated-synthetic-key")
        XCTAssertEqual(requests[2].action.model, requests[0].action.model)
    }
}

@MainActor
private final class FailingDestination: AIShortcutTextDestination {
    let text = "seleção original"
    let canReplace = true
    var attempts = 0
    func restoreFocus() async throws {}
    func replace(with replacement: String) async throws {
        attempts += 1
        throw AISelectionError.selectionChanged
    }
}

@MainActor
final class RecordingDestination: AIShortcutTextDestination {
    let text = "original"
    let canReplace = true
    var restores = 0
    var edits: [String] = []
    func restoreFocus() async throws { restores += 1 }
    var webParagraph = false
    var unconfirmedAfterWrite = false
    func replace(with replacement: String) async throws {
        edits.append(replacement)
        if unconfirmedAfterWrite { throw AISelectionError.unconfirmed }
        if webParagraph {
            try await AISelectedText.confirmEdit(expected: replacement, original: text, isWebEditor: true) { replacement + "\n" }
        }
    }
}
