import XCTest
import Network
@testable import SuperWhisper

private final class StreamingDeltaRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedDeltas: [String] = []
    private var allBeforeCompletion = true

    func append(_ delta: String, responseFinished: Bool = false) {
        lock.lock()
        recordedDeltas.append(delta)
        allBeforeCompletion = allBeforeCompletion && !responseFinished
        lock.unlock()
    }

    var snapshot: (deltas: [String], allBeforeCompletion: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (recordedDeltas, allBeforeCompletion)
    }
}

private final class LocalStreamingHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "AIActionClientTests.LocalStreamingHTTPServer")
    private let responseChunks: [Data]
    private let delayBetweenChunks: TimeInterval
    private var connections: [NWConnection] = []

    init(responseChunks: [Data], delayBetweenChunks: TimeInterval = 0) throws {
        self.responseChunks = responseChunks
        self.delayBetweenChunks = delayBetweenChunks
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 2) == .success, listener.port != nil else {
            listener.cancel()
            throw URLError(.cannotConnectToHost)
        }
    }

    var endpoint: URL {
        URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/v1/stream")!
    }

    func stop() {
        queue.sync {
            connections.forEach { $0.cancel() }
            connections.removeAll()
            listener.cancel()
        }
    }

    private func accept(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: queue)
        receiveRequest(on: connection, accumulated: Data())
    }

    private func receiveRequest(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, error in
            guard let self, error == nil else { return }
            var requestData = accumulated
            if let data { requestData.append(data) }
            if requestData.range(of: Data("\r\n\r\n".utf8)) != nil {
                self.sendResponse(on: connection)
            } else {
                self.receiveRequest(on: connection, accumulated: requestData)
            }
        }
    }

    private func sendResponse(on connection: NWConnection) {
        let headers = Data(("HTTP/1.1 200 OK\r\n"
                            + "Content-Type: text/event-stream\r\n"
                            + "Cache-Control: no-cache\r\n"
                            + "Transfer-Encoding: chunked\r\n"
                            + "Connection: keep-alive\r\n\r\n").utf8)
        connection.send(content: headers, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { return }
            self.sendResponseChunk(at: 0, on: connection)
        })
    }

    private func sendResponseChunk(at index: Int, on connection: NWConnection) {
        guard responseChunks.indices.contains(index) else { return }
        let body = responseChunks[index]
        var framedChunk = Data(String(body.count, radix: 16).utf8)
        framedChunk.append(Data("\r\n".utf8))
        framedChunk.append(body)
        framedChunk.append(Data("\r\n".utf8))
        connection.send(content: framedChunk, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { return }
            let nextIndex = index + 1
            guard self.responseChunks.indices.contains(nextIndex) else { return }
            self.queue.asyncAfter(deadline: .now() + self.delayBetweenChunks) {
                self.sendResponseChunk(at: nextIndex, on: connection)
            }
        })
    }
}

private final class AIActionStreamingURLProtocol: URLProtocol {
    static var statusCode = 200
    static var responseHeaders = ["Content-Type": "text/event-stream"]
    static var responseChunks: [Data] = []
    static var delayBeforeFinalChunk: TimeInterval = 0

    private static let stateLock = NSLock()
    private static var didFinishResponse = false
    private var stopped = false

    static func reset() {
        stateLock.lock()
        statusCode = 200
        responseHeaders = ["Content-Type": "text/event-stream"]
        responseChunks = []
        delayBeforeFinalChunk = 0
        didFinishResponse = false
        stateLock.unlock()
    }

    static var responseFinished: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return didFinishResponse
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.statusCode,
                                       httpVersion: "HTTP/1.1", headerFields: Self.responseHeaders)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        guard !Self.responseChunks.isEmpty else {
            finishLoading()
            return
        }
        for responseChunk in Self.responseChunks.dropLast() {
            client?.urlProtocol(self, didLoad: responseChunk)
        }
        let finalChunk = Self.responseChunks.last!
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.delayBeforeFinalChunk) { [weak self] in
            guard let self, !self.stopped else { return }
            self.client?.urlProtocol(self, didLoad: finalChunk)
            self.finishLoading()
        }
    }

    override func stopLoading() { stopped = true }

    private func finishLoading() {
        Self.stateLock.lock()
        Self.didFinishResponse = true
        Self.stateLock.unlock()
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class AIActionClientTests: XCTestCase {
    override func setUp() {
        super.setUp()
        AIActionStreamingURLProtocol.reset()
    }

    private func streamingSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AIActionStreamingURLProtocol.self]
        return URLSession(configuration: configuration)
    }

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

    func testStreamingRequestsEnableSSEWithoutChangingProviderOptions() throws {
        let openAIRequest = try AIActionClient.makeStreamingRequest(
            messages: [AIChatMessage(role: .user, text: "Explique")], model: "gpt-6.2-sol",
            effort: "high", apiKey: "openai-key", anthropic: false)
        let openAIBody = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(openAIRequest.httpBody)) as? [String: Any])
        XCTAssertEqual(openAIBody["stream"] as? Bool, true)
        XCTAssertEqual(openAIBody["store"] as? Bool, false)
        XCTAssertEqual((openAIBody["reasoning"] as? [String: String])?["effort"], "high")
        XCTAssertEqual(openAIRequest.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        XCTAssertEqual(openAIRequest.timeoutInterval, 600)

        let anthropicRequest = try AIActionClient.makeStreamingRequest(
            messages: [AIChatMessage(role: .user, text: "Explique")], model: "claude-opus-5-5",
            effort: "xhigh", apiKey: "anthropic-key", anthropic: true)
        let anthropicBody = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(anthropicRequest.httpBody)) as? [String: Any])
        XCTAssertEqual(anthropicBody["stream"] as? Bool, true)
        XCTAssertEqual((anthropicBody["output_config"] as? [String: String])?["effort"], "xhigh")
        XCTAssertEqual(anthropicRequest.value(forHTTPHeaderField: "Accept"), "text/event-stream")
    }

    func testOpenAIStreamingDeliversBufferedUnicodeAndMultilineDeltasBeforeCompletion() async throws {
        let stream = Data("""
        event: response.output_text.delta\r
        data: {"type":"response.output_text.delta",\r
        data: "delta":"Olá 👋\\n"}\r
        \r
        data: {"type":"response.output_text.delta","delta":"Mundo"}\r
        \r
        data: {"type":"response.completed","response":{"status":"completed","model":"gpt-6.2-sol-2026-11-12","reasoning":{"effort":"high"},"output":[{"type":"message","content":[{"type":"output_text","text":"Olá 👋\\nMundo"}]}]}}\r
        \r
        """.utf8)
        let emojiStart = try XCTUnwrap(stream.firstIndex(of: 0xF0))
        let emojiContinuationByte = stream.index(emojiStart, offsetBy: 2)
        let terminalEvent = try XCTUnwrap(stream.range(of: Data("data: {\"type\":\"response.completed\"".utf8))).lowerBound
        AIActionStreamingURLProtocol.responseChunks = [
            Data(stream[..<emojiContinuationByte]),
            Data(stream[emojiContinuationByte..<terminalEvent]),
            Data(stream[terminalEvent...])
        ]
        AIActionStreamingURLProtocol.delayBeforeFinalChunk = 0.05

        let deltaRecorder = StreamingDeltaRecorder()
        let reply = try await AIActionClient.streamReply(
            messages: [AIChatMessage(role: .user, text: "Explique")], model: "gpt-6.2-sol",
            effort: "high", apiKey: "fixture-key", anthropic: false,
            session: streamingSession()) { delta in
                deltaRecorder.append(delta, responseFinished: AIActionStreamingURLProtocol.responseFinished)
            }

        XCTAssertEqual(deltaRecorder.snapshot.deltas, ["Olá 👋\n", "Mundo"])
        XCTAssertTrue(deltaRecorder.snapshot.allBeforeCompletion)
        XCTAssertEqual(reply, AIActionReply(text: "Olá 👋\nMundo",
                                            modelID: "gpt-6.2-sol-2026-11-12", effort: "high"))
    }

    func testAnthropicStreamingIgnoresThinkingAndReturnsTerminalMetadata() async throws {
        let stream = Data("""
        event: message_start
        data: {"type":"message_start","message":{"model":"claude-opus-5-5","output_config":{"effort":"max"}}}

        event: content_block_start
        data: {"type":"content_block_start","content_block":{"type":"text","text":"Linha 0\\n"}}

        event: content_block_delta
        data: {"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"privado"}}

        event: content_block_delta
        data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Linha 1\\n"}}

        event: content_block_delta
        data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Linha 2"}}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}

        event: message_stop
        data: {"type":"message_stop"}

        """.utf8)
        AIActionStreamingURLProtocol.responseChunks = [stream]
        let deltaRecorder = StreamingDeltaRecorder()

        let reply = try await AIActionClient.streamReply(
            messages: [AIChatMessage(role: .user, text: "Explique")], model: "claude-opus-5-5",
            effort: "max", apiKey: "fixture-key", anthropic: true,
            session: streamingSession()) { deltaRecorder.append($0) }

        XCTAssertEqual(deltaRecorder.snapshot.deltas, ["Linha 0\n", "Linha 1\n", "Linha 2"])
        XCTAssertEqual(reply, AIActionReply(text: "Linha 0\nLinha 1\nLinha 2",
                                            modelID: "claude-opus-5-5", effort: "max"))
    }

    func testStreamingAcceptsCarriageReturnOnlySSEFraming() async throws {
        AIActionStreamingURLProtocol.responseChunks = [Data(
            ("data: {\"type\":\"response.output_text.delta\",\"delta\":\"Olá\"}\r\r"
             + "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\","
             + "\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\","
             + "\"text\":\"Olá\"}]}]}}\r\r").utf8)]
        let deltaRecorder = StreamingDeltaRecorder()

        let reply = try await AIActionClient.streamReply(
            messages: [AIChatMessage(role: .user, text: "Explique")], model: "gpt-6.2-sol",
            effort: "", apiKey: "fixture-key", anthropic: false,
            session: streamingSession()) { deltaRecorder.append($0) }

        XCTAssertEqual(deltaRecorder.snapshot.deltas, ["Olá"])
        XCTAssertEqual(reply.text, "Olá")
    }

    func testStreamingRejectsIncompleteTerminalResponseAfterDeliveringAvailableDelta() async throws {
        AIActionStreamingURLProtocol.responseChunks = [Data("""
        data: {"type":"response.output_text.delta","delta":"Cortado"}

        data: {"type":"response.incomplete","response":{"status":"incomplete"}}

        """.utf8)]
        let deltaRecorder = StreamingDeltaRecorder()

        do {
            _ = try await AIActionClient.streamReply(
                messages: [AIChatMessage(role: .user, text: "Explique")], model: "gpt-6.2-sol",
                effort: "", apiKey: "fixture-key", anthropic: false,
                session: streamingSession()) { deltaRecorder.append($0) }
            XCTFail("A resposta incompleta deveria falhar")
        } catch AIActionError.incompleteResponse {
            XCTAssertEqual(deltaRecorder.snapshot.deltas, ["Cortado"])
        } catch {
            XCTFail("Erro inesperado: \(error)")
        }
    }

    func testStreamingPreservesProviderFailureMessage() async throws {
        AIActionStreamingURLProtocol.statusCode = 429
        AIActionStreamingURLProtocol.responseHeaders = ["Content-Type": "application/json"]
        AIActionStreamingURLProtocol.responseChunks = [Data(#"{"error":{"message":"Limite atingido"}}"#.utf8)]

        do {
            _ = try await AIActionClient.streamReply(
                messages: [AIChatMessage(role: .user, text: "Explique")], model: "gpt-6.2-sol",
                effort: "", apiKey: "fixture-key", anthropic: false,
                session: streamingSession()) { _ in }
            XCTFail("O status 429 deveria falhar")
        } catch AIActionError.providerFailure(let status, let message) {
            XCTAssertEqual(status, 429)
            XCTAssertEqual(message, "Limite atingido")
        } catch {
            XCTFail("Erro inesperado: \(error)")
        }
    }

    func testStreamingReturnsOnTerminalEventWithoutWaitingForConnectionEOF() async throws {
        let response = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Concluído\"}\n\n"
            + "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\","
            + "\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\","
            + "\"text\":\"Concluído\"}]}]}}\n\n"
        let server = try LocalStreamingHTTPServer(responseChunks: [Data(response.utf8)])
        defer { server.stop() }

        let reply = try await AIActionClient.streamReply(
            messages: [AIChatMessage(role: .user, text: "Explique")], model: "gpt-6.2-sol",
            effort: "", apiKey: "fixture-key", anthropic: false,
            endpointOverride: server.endpoint) { _ in }

        XCTAssertEqual(reply.text, "Concluído")
    }

    func testStreamingCancellationStopsBeforeDelayedTerminalEvent() async throws {
        let server = try LocalStreamingHTTPServer(responseChunks: [
            Data("data: {\"type\":\"response.output_text.delta\",\"delta\":\"Parcial\"}\n\n".utf8),
            Data(("data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\","
                  + "\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\","
                  + "\"text\":\"Parcial concluído\"}]}]}}\n\n").utf8)
        ], delayBetweenChunks: 5)
        defer { server.stop() }
        let receivedFirstDelta = expectation(description: "Recebe o primeiro delta")
        let streamingTask = Task {
            try await AIActionClient.streamReply(
                messages: [AIChatMessage(role: .user, text: "Explique")], model: "gpt-6.2-sol",
                effort: "", apiKey: "fixture-key", anthropic: false,
                endpointOverride: server.endpoint) { delta in
                    if delta == "Parcial" { receivedFirstDelta.fulfill() }
                }
        }
        await fulfillment(of: [receivedFirstDelta], timeout: 1)

        streamingTask.cancel()
        do {
            _ = try await streamingTask.value
            XCTFail("A tarefa cancelada deveria lançar CancellationError")
        } catch is CancellationError {
            // Esperado: a conexão não precisa produzir o evento terminal atrasado.
        } catch {
            XCTFail("Erro inesperado: \(error)")
        }
    }

    func testStreamingRejectsEOFWithoutTerminalEvent() async throws {
        AIActionStreamingURLProtocol.responseChunks = [Data("""
        data: {"type":"response.output_text.delta","delta":"Sem término"}

        """.utf8)]

        do {
            _ = try await AIActionClient.streamReply(
                messages: [AIChatMessage(role: .user, text: "Explique")], model: "gpt-6.2-sol",
                effort: "", apiKey: "fixture-key", anthropic: false,
                session: streamingSession()) { _ in }
            XCTFail("EOF sem evento terminal deveria falhar")
        } catch AIActionError.incompleteResponse {
            // Esperado: texto parcial nunca é promovido a resposta completa.
        } catch {
            XCTFail("Erro inesperado: \(error)")
        }
    }
}
