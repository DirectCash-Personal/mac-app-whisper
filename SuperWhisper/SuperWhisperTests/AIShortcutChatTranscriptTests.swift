import XCTest
@testable import SuperWhisper

final class AIShortcutChatTranscriptTests: XCTestCase {
    func testFollowUpIncludesInitialInstructionAndPreviousAnswer() {
        var transcript = AIShortcutChatTranscript(initialPrompt: "Instrução e seleção inicial")
        transcript.appendAnswer("Primeira resposta")
        XCTAssertTrue(transcript.appendQuestion("Reescreva mais curto"))
        XCTAssertEqual(transcript.messages, [
            AIChatMessage(role: .user, text: "Instrução e seleção inicial"),
            AIChatMessage(role: .assistant, text: "Primeira resposta"),
            AIChatMessage(role: .user, text: "Reescreva mais curto")
        ])
        XCTAssertTrue(transcript.awaitingReply)
    }

    func testFailedPendingQuestionCanBeRetriedWithoutAppendingAgain() {
        var transcript = AIShortcutChatTranscript(initialPrompt: "Seleção inicial")
        transcript.appendAnswer("Resposta inicial")
        XCTAssertTrue(transcript.appendQuestion("Pergunta que falhou"))
        let failedRequest = transcript.messages
        // A provider failure leaves the pending question intact. Retry reuses the same request.
        XCTAssertFalse(transcript.appendQuestion("Pergunta duplicada"))
        XCTAssertEqual(transcript.messages, failedRequest)
        transcript.appendAnswer("Resposta após retry")
        XCTAssertEqual(transcript.messages.filter { $0.text == "Pergunta que falhou" }.count, 1)
        XCTAssertFalse(transcript.awaitingReply)
    }

    func testNewConversationHasIndependentIdentityAndEmptyHistory() {
        var previous = AIShortcutChatTranscript(initialPrompt: "Primeira seleção")
        previous.appendAnswer("Resposta anterior")
        let current = AIShortcutChatTranscript(initialPrompt: "Segunda seleção")
        XCTAssertNotEqual(previous.id, current.id)
        XCTAssertEqual(current.messages, [AIChatMessage(role: .user, text: "Segunda seleção")])
        XCTAssertTrue(current.awaitingReply)
    }

    func testDuplicateAnswerAndEmptyFollowUpDoNotChangeHistory() {
        var transcript = AIShortcutChatTranscript(initialPrompt: "Seleção")
        transcript.appendAnswer("Resposta")
        transcript.appendAnswer("Resposta atrasada duplicada")
        XCTAssertFalse(transcript.appendQuestion(" \n "))
        XCTAssertEqual(transcript.messages.count, 2)
    }
    func testRegenerationUsesPromptAndHistoryWithoutLastAnswer() {
        var transcript = AIShortcutChatTranscript(initialPrompt: "Prompt original com seleção")
        transcript.appendAnswer("Primeira resposta")
        XCTAssertTrue(transcript.appendQuestion("Resuma"))
        transcript.appendAnswer("Resposta a regenerar")
        let original = transcript.messages
        XCTAssertEqual(transcript.messagesForRegeneration, [
            AIChatMessage(role: .user, text: "Prompt original com seleção"),
            AIChatMessage(role: .assistant, text: "Primeira resposta"),
            AIChatMessage(role: .user, text: "Resuma")
        ])
        // Preparing a request, including one that fails or is cancelled, leaves the visible answer intact.
        XCTAssertEqual(transcript.messages, original)
        XCTAssertTrue(transcript.canRegenerate)
    }

    func testSuccessfulRegenerationReplacesLastAnswerWithoutDuplicatingHistory() {
        var transcript = AIShortcutChatTranscript(initialPrompt: "Prompt")
        transcript.appendAnswer("Resposta anterior")
        let sessionID = transcript.id
        XCTAssertTrue(transcript.replaceLastAnswer("Nova resposta"))
        XCTAssertEqual(transcript.id, sessionID)
        XCTAssertEqual(transcript.messages, [
            AIChatMessage(role: .user, text: "Prompt"),
            AIChatMessage(role: .assistant, text: "Nova resposta")
        ])
        XCTAssertTrue(transcript.appendQuestion("Continue"))
        XCTAssertEqual(transcript.messages.last, AIChatMessage(role: .user, text: "Continue"))
        XCTAssertEqual(transcript.messages[1].text, "Nova resposta")
    }

    func testFailedRegenerationPreparationAllowsNewQuestionAboutExistingAnswer() {
        var transcript = AIShortcutChatTranscript(initialPrompt: "Prompt")
        transcript.appendAnswer("Resposta existente")
        _ = transcript.messagesForRegeneration
        // No successful reply is committed. The user can continue with the old answer.
        XCTAssertTrue(transcript.appendQuestion("Explique essa resposta"))
        XCTAssertEqual(transcript.messages[1].text, "Resposta existente")
        XCTAssertNil(transcript.messagesForRegeneration)
        XCTAssertFalse(transcript.replaceLastAnswer("Resposta tardia"))
    }

    func testRegenerationConfigurationPreservesOriginalActionAndUsesCompatibleEffort() {
        let original = AIShortcutAction(id: "d", title: "Ação", prompt: "Prompt privado", model: "gpt-6.2-sol",
                                        effort: "high", anthropic: false, outputMode: "replace")
        let nextAction = AIShortcutRegenerationConfiguration.action(replacing: original,
                                                                    model: "claude-haiku-4-5", anthropic: true)
        XCTAssertEqual(nextAction.model, "claude-haiku-4-5")
        XCTAssertTrue(nextAction.anthropic)
        XCTAssertEqual(nextAction.effort, "")
        XCTAssertEqual(nextAction.prompt, original.prompt)
        XCTAssertEqual(nextAction.outputMode, original.outputMode)
        XCTAssertEqual(original.model, "gpt-6.2-sol")
        XCTAssertFalse(original.anthropic)
        XCTAssertEqual(original.effort, "high")
        let compatibleAction = AIShortcutRegenerationConfiguration.action(replacing: original,
                                                                          model: "claude-sonnet-5-5", anthropic: true)
        XCTAssertEqual(compatibleAction.effort, "high")
    }

}
