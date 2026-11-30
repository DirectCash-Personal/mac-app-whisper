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
}
