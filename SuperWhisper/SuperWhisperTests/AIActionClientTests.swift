import XCTest
@testable import SuperWhisper

final class AIActionClientTests: XCTestCase {
    func testOpenAIRequestUsesResponsesEffortAndDisablesStorage() throws {
        let request = try AIActionClient.makeRequest(prompt: "Texto de teste", model: "gpt-6.2-sol",
                                                    effort: "low", apiKey: "test-key", anthropic: false)
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["input"] as? [[String: String]], [["role": "user", "content": "Texto de teste"]])
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual((body["reasoning"] as? [String: String])?["effort"], "low")
    }

    func testAnthropicRequestUsesSeparateAuthenticationAndEffort() throws {
        let request = try AIActionClient.makeRequest(prompt: "Texto de teste", model: "claude-sonnet-5-5",
                                                    effort: "xhigh", apiKey: "test-key", anthropic: true)
        XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test-key")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual((body["output_config"] as? [String: String])?["effort"], "xhigh")
        XCTAssertEqual(body["max_tokens"] as? Int, 32768)
    }

    func testDefaultEffortOmitsOptionalParameter() throws {
        let request = try AIActionClient.makeRequest(prompt: "Teste", model: "gpt-4.1",
                                                    effort: "", apiKey: "test-key", anthropic: false)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertNil(body["reasoning"])
        XCTAssertThrowsError(try AIActionClient.makeRequest(prompt: "Teste", model: "gpt-4.1",
                                                           effort: "high", apiKey: "test-key", anthropic: false))
    }

    func testOpenAIExtractsAllTextAndSkipsReasoning() throws {
        let response = Data(#"{"status":"completed","output":[{"type":"reasoning"},{"type":"message","content":[{"type":"output_text","text":"Primeiro\n"},{"type":"output_text","text":"Segundo"}]}]}"#.utf8)
        XCTAssertEqual(try AIActionClient.responseText(from: response, anthropic: false), "Primeiro\nSegundo")
    }

    func testAnthropicSkipsThinkingBlocks() throws {
        let response = Data(#"{"stop_reason":"end_turn","content":[{"type":"thinking","thinking":"Privado"},{"type":"text","text":"Resultado"}]}"#.utf8)
        XCTAssertEqual(try AIActionClient.responseText(from: response, anthropic: true), "Resultado")
    }

    func testTruncatedAndEmptyOutputsAreRejected() {
        let openAIResponse = Data(#"{"status":"incomplete","output":[{"type":"message","content":[{"type":"output_text","text":"Cortado"}]}]}"#.utf8)
        let anthropicResponse = Data(#"{"stop_reason":"max_tokens","content":[{"type":"text","text":"Cortado"}]}"#.utf8)
        let emptyResponse = Data(#"{"status":"completed","output":[]}"#.utf8)
        XCTAssertThrowsError(try AIActionClient.responseText(from: openAIResponse, anthropic: false))
        XCTAssertThrowsError(try AIActionClient.responseText(from: anthropicResponse, anthropic: true))
        XCTAssertThrowsError(try AIActionClient.responseText(from: emptyResponse, anthropic: false))
    }

    func testOpenAIConversationPreservesRolesAndTextWhenModelChanges() throws {
        let messages = [AIChatMessage(role: .user, text: "Traduza café"),
                        AIChatMessage(role: .assistant, text: "Coffee"),
                        AIChatMessage(role: .user, text: "Agora para francês")]
        let request = try AIActionClient.makeRequest(messages: messages, model: "gpt-6.2-astra",
                                                    effort: "high", apiKey: "test-key", anthropic: false)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "gpt-6.2-astra")
        XCTAssertEqual((body["reasoning"] as? [String: String])?["effort"], "high")
        XCTAssertEqual(body["input"] as? [[String: String]], [
            ["role": "user", "content": "Traduza café"],
            ["role": "assistant", "content": "Coffee"],
            ["role": "user", "content": "Agora para francês"]
        ])
        XCTAssertNil(body["previous_response_id"])
    }

    func testConversationCanSwitchToAnthropicWithoutLosingMessages() throws {
        let messages = [AIChatMessage(role: .user, text: "Traduza café"),
                        AIChatMessage(role: .assistant, text: "Coffee"),
                        AIChatMessage(role: .user, text: "Agora para francês")]
        let request = try AIActionClient.makeRequest(messages: messages, model: "claude-opus-5-5",
                                                    effort: "", apiKey: "test-key", anthropic: true)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "claude-opus-5-5")
        XCTAssertNil(body["output_config"])
        XCTAssertEqual(body["messages"] as? [[String: String]], [
            ["role": "user", "content": "Traduza café"],
            ["role": "assistant", "content": "Coffee"],
            ["role": "user", "content": "Agora para francês"]
        ])
    }

    func testConversationDefaultEffortOmitsOpenAIReasoning() throws {
        let request = try AIActionClient.makeRequest(messages: [AIChatMessage(role: .user, text: "Olá")],
                                                    model: "gpt-6.2-sol", effort: "",
                                                    apiKey: "test-key", anthropic: false)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertNil(body["reasoning"])
        XCTAssertEqual(body["store"] as? Bool, false)
    }

    func testConversationRejectsEmptyHistoryOrEmptyMessage() {
        XCTAssertThrowsError(try AIActionClient.makeRequest(messages: [], model: "gpt-6.2-sol",
                                                           effort: "low", apiKey: "test-key", anthropic: false))
        XCTAssertThrowsError(try AIActionClient.makeRequest(messages: [AIChatMessage(role: .user, text: "  \n")],
                                                           model: "claude-sonnet-5-5", effort: "low",
                                                           apiKey: "test-key", anthropic: true))
    }

    func testOpenAIReplyReportsActualModelAndReasoningEffort() throws {
        let response = Data(#"{"status":"completed","model":"gpt-6.2-sol-2026-11-12","reasoning":{"effort":"medium"},"output":[{"type":"message","content":[{"type":"output_text","text":"Resposta"}]}]}"#.utf8)
        let reply = try AIActionClient.responseReply(from: response, anthropic: false)
        XCTAssertEqual(reply.text, "Resposta")
        XCTAssertEqual(reply.modelID, "gpt-6.2-sol-2026-11-12")
        XCTAssertEqual(reply.effort, "medium")
    }

    func testAnthropicReplyLeavesUnreportedEffortUnknown() throws {
        let response = Data(#"{"model":"claude-sonnet-5-5","stop_reason":"end_turn","content":[{"type":"text","text":"Resposta"}]}"#.utf8)
        let reply = try AIActionClient.responseReply(from: response, anthropic: true)
        XCTAssertEqual(reply.text, "Resposta")
        XCTAssertEqual(reply.modelID, "claude-sonnet-5-5")
        XCTAssertNil(reply.effort)
    }

    func testReplyDoesNotInferMissingModelOrEffort() throws {
        let response = Data(#"{"status":"completed","reasoning":{"effort":null},"output":[{"type":"message","content":[{"type":"output_text","text":"Resposta"}]}]}"#.utf8)
        let reply = try AIActionClient.responseReply(from: response, anthropic: false)
        XCTAssertNil(reply.modelID)
        XCTAssertNil(reply.effort)
        XCTAssertEqual(try AIActionClient.responseText(from: response, anthropic: false), reply.text)
    }

    func testAnthropicReplyReadsEffortOnlyWhenReported() throws {
        let response = Data(#"{"model":"claude-opus-5-5","output_config":{"effort":"high"},"stop_reason":"end_turn","content":[{"type":"text","text":"Resposta"}]}"#.utf8)
        let reply = try AIActionClient.responseReply(from: response, anthropic: true)
        XCTAssertEqual(reply.effort, "high")
    }
}
