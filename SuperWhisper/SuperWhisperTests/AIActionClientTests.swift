import XCTest
@testable import SuperWhisper

final class AIActionClientTests: XCTestCase {
    func testOpenAIRequestUsesResponsesEffortAndDisablesStorage() throws {
        let request = try AIActionClient.makeRequest(prompt: "Texto de teste", model: "gpt-6.2-sol",
                                                    effort: "low", apiKey: "test-key", anthropic: false)
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["input"] as? String, "Texto de teste")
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
}
