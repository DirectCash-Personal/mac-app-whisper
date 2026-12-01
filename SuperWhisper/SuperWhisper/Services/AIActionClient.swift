import Foundation

struct AIChatMessage: Equatable {
    enum Role: String {
        case user
        case assistant
    }

    let role: Role
    let text: String
}

struct AIActionReply: Equatable {
    let text: String
    let modelID: String?
    let effort: String?
}

/// Executes a text action using the provider selected for that action.
enum AIActionClient {
    static func availableModels(anthropic: Bool) -> [String] {
        if anthropic {
            return ["claude-sonnet-5-5", "claude-opus-5-5", "claude-haiku-5-5",
                    "claude-sonnet-4-6", "claude-opus-4-6", "claude-haiku-4-5"]
        }
        return ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-terra", "gpt-6-luna",
                "gpt-5.4", "gpt-5.2", "gpt-4.1"]
    }

    /// An empty value uses the provider's default. Unknown model IDs remain usable.
    static func availableEfforts(model: String, anthropic: Bool) -> [String] {
        if anthropic {
            if model.hasPrefix("claude-haiku-4") || model.hasPrefix("claude-sonnet-4-5") {
                return [""]
            }
            if model.hasPrefix("claude-opus-4-5") { return ["", "low", "medium", "high"] }
            if model.hasPrefix("claude-opus-4-6") || model.hasPrefix("claude-sonnet-4-6") {
                return ["", "low", "medium", "high", "max"]
            }
            return ["", "low", "medium", "high", "xhigh", "max"]
        }
        if model.hasPrefix("gpt-4") { return [""] }
        if model.hasPrefix("gpt-6") || model.hasPrefix("gpt-5.6") {
            return ["", "low", "medium", "high", "xhigh", "max"]
        }
        if model.hasPrefix("gpt-5.2") || model.hasPrefix("gpt-5.4") || model.hasPrefix("gpt-5.5") {
            return ["", "none", "low", "medium", "high", "xhigh"]
        }
        if model == "gpt-5" || model.hasPrefix("gpt-5-mini") || model.hasPrefix("gpt-5-nano") {
            return ["", "minimal", "low", "medium", "high"]
        }
        if model.hasPrefix("o") { return ["", "low", "medium", "high"] }
        return ["", "none", "minimal", "low", "medium", "high", "xhigh", "max"]
    }

    static func run(prompt: String, model: String, effort: String, apiKey: String,
                    anthropic: Bool) async throws -> String {
        try await run(messages: [AIChatMessage(role: .user, text: prompt)], model: model,
                      effort: effort, apiKey: apiKey, anthropic: anthropic)
    }

    static func run(messages: [AIChatMessage], model: String, effort: String, apiKey: String,
                    anthropic: Bool) async throws -> String {
        try await reply(messages: messages, model: model, effort: effort,
                        apiKey: apiKey, anthropic: anthropic).text
    }

    static func reply(messages: [AIChatMessage], model: String, effort: String, apiKey: String,
                      anthropic: Bool) async throws -> AIActionReply {
        let request = try makeRequest(messages: messages, model: model, effort: effort,
                                      apiKey: apiKey, anthropic: anthropic)
        let (responseData, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw AIActionError.invalidResponse
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            let providerError = try? JSONDecoder().decode(ProviderErrorEnvelope.self, from: responseData)
            throw AIActionError.providerFailure(httpResponse.statusCode, providerError?.error.message)
        }
        return try responseReply(from: responseData, anthropic: anthropic)
    }

    /// Streams visible text as the provider emits it and returns the provider's complete reply metadata.
    static func streamReply(messages: [AIChatMessage], model: String, effort: String, apiKey: String,
                            anthropic: Bool, session: URLSession = .shared,
                            endpointOverride: URL? = nil,
                            onDelta: @escaping @Sendable (String) async -> Void) async throws -> AIActionReply {
        var request = try makeStreamingRequest(messages: messages, model: model, effort: effort,
                                               apiKey: apiKey, anthropic: anthropic)
        if let endpointOverride { request.url = endpointOverride }
        do {
            let (responseBytes, response) = try await session.bytes(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw AIActionError.invalidResponse
            }
            guard (200..<300).contains(httpResponse.statusCode) else {
                var responseData = Data()
                for try await responseByte in responseBytes {
                    guard responseData.count < 65_536 else { break }
                    responseData.append(responseByte)
                }
                let providerError = try? JSONDecoder().decode(ProviderErrorEnvelope.self, from: responseData)
                throw AIActionError.providerFailure(httpResponse.statusCode, providerError?.error.message)
            }

            var eventDecoder = ServerSentEventDecoder()
            var replyAccumulator = StreamingReplyAccumulator(anthropic: anthropic)
            responseStream: for try await responseByte in responseBytes {
                try Task.checkCancellation()
                for event in try eventDecoder.append(responseByte) {
                    if let visibleDelta = try replyAccumulator.consume(event) {
                        try Task.checkCancellation()
                        await onDelta(visibleDelta)
                    }
                    if replyAccumulator.hasTerminalReply { break responseStream }
                }
            }
            if !replyAccumulator.hasTerminalReply {
                for event in try eventDecoder.finish() {
                    if let visibleDelta = try replyAccumulator.consume(event) {
                        try Task.checkCancellation()
                        await onDelta(visibleDelta)
                    }
                    if replyAccumulator.hasTerminalReply { break }
                }
            }
            try Task.checkCancellation()
            return try replyAccumulator.reply()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    static func makeRequest(prompt: String, model: String, effort: String,
                            apiKey: String, anthropic: Bool) throws -> URLRequest {
        try makeRequest(messages: [AIChatMessage(role: .user, text: prompt)], model: model,
                        effort: effort, apiKey: apiKey, anthropic: anthropic)
    }

    static func makeRequest(messages: [AIChatMessage], model: String, effort: String,
                            apiKey: String, anthropic: Bool) throws -> URLRequest {
        try makeRequest(messages: messages, model: model, effort: effort, apiKey: apiKey,
                        anthropic: anthropic, streaming: false)
    }

    static func makeStreamingRequest(messages: [AIChatMessage], model: String, effort: String,
                                     apiKey: String, anthropic: Bool) throws -> URLRequest {
        try makeRequest(messages: messages, model: model, effort: effort, apiKey: apiKey,
                        anthropic: anthropic, streaming: true)
    }

    private static func makeRequest(messages: [AIChatMessage], model: String, effort: String,
                                    apiKey: String, anthropic: Bool, streaming: Bool) throws -> URLRequest {
        guard !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIActionError.missingAPIKey
        }
        guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIActionError.missingModel
        }
        guard !messages.isEmpty,
              messages.allSatisfy({ !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw AIActionError.emptyPrompt
        }
        guard availableEfforts(model: model, anthropic: anthropic).contains(effort) else {
            throw AIActionError.unsupportedEffort
        }
        let endpoint = anthropic ? "https://api.anthropic.com/v1/messages" : "https://api.openai.com/v1/responses"
        var request = URLRequest(url: URL(string: endpoint)!)
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if streaming { request.setValue("text/event-stream", forHTTPHeaderField: "Accept") }
        var requestBody: [String: Any] = ["model": model]
        if anthropic {
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            requestBody["messages"] = messages.map { ["role": $0.role.rawValue, "content": $0.text] }
            requestBody["max_tokens"] = 32768
            if !effort.isEmpty { requestBody["output_config"] = ["effort": effort] }
            // Older models default to disabled thinking. Enable their adaptive mode explicitly.
            if model.hasPrefix("claude-opus-4-6") || model.hasPrefix("claude-sonnet-4-6") {
                requestBody["thinking"] = ["type": "adaptive"]
            }
        } else {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            requestBody["input"] = messages.map { ["role": $0.role.rawValue, "content": $0.text] }
            requestBody["store"] = false
            if !effort.isEmpty { requestBody["reasoning"] = ["effort": effort] }
        }
        if streaming { requestBody["stream"] = true }
        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        return request
    }

    static func responseText(from responseData: Data, anthropic: Bool) throws -> String {
        try responseReply(from: responseData, anthropic: anthropic).text
    }

    /// Optional execution metadata comes exclusively from the provider's response.
    static func responseReply(from responseData: Data, anthropic: Bool) throws -> AIActionReply {
        let resultText: String
        let reportedModel: String?
        let reportedEffort: String?
        if anthropic {
            let message = try JSONDecoder().decode(AnthropicMessage.self, from: responseData)
            guard message.stop_reason == "end_turn" || message.stop_reason == "stop_sequence" else {
                throw AIActionError.incompleteResponse
            }
            resultText = message.content.filter { $0.type == "text" }.compactMap(\.text).joined()
            reportedModel = message.model
            reportedEffort = message.output_config?.effort
        } else {
            let response = try JSONDecoder().decode(OpenAIResponse.self, from: responseData)
            guard response.status == "completed" else { throw AIActionError.incompleteResponse }
            resultText = response.output.filter { $0.type == "message" }
                .flatMap { $0.content ?? [] }.filter { $0.type == "output_text" }
                .compactMap(\.text).joined()
            reportedModel = response.model
            reportedEffort = response.reasoning?.effort
        }
        guard !resultText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIActionError.emptyResponse
        }
        return AIActionReply(text: resultText, modelID: reportedModel, effort: reportedEffort)
    }

    private struct ProviderErrorEnvelope: Decodable {
        let error: ProviderError
        struct ProviderError: Decodable { let message: String? }
    }

    private struct TextBlock: Decodable {
        let type: String
        let text: String?
    }

    private struct AnthropicMessage: Decodable {
        let content: [TextBlock]
        let stop_reason: String?
        let model: String?
        let output_config: ReportedEffort?
    }

    private struct OpenAIResponse: Decodable {
        let status: String
        let output: [OutputMessage]
        let model: String?
        let reasoning: ReportedEffort?
        struct OutputMessage: Decodable {
            let type: String
            let content: [TextBlock]?
        }
    }

    private struct ReportedEffort: Decodable {
        let effort: String?
    }

    private struct ServerSentEvent {
        let name: String?
        let data: String
    }

    private struct ServerSentEventDecoder {
        private var lineBuffer = Data()
        private var eventName: String?
        private var dataLines: [String] = []
        private var previousByteWasCarriageReturn = false

        mutating func append(_ byte: UInt8) throws -> [ServerSentEvent] {
            if previousByteWasCarriageReturn {
                previousByteWasCarriageReturn = false
                if byte == 0x0A { return [] }
            }
            if byte == 0x0D {
                previousByteWasCarriageReturn = true
                return try consumeBufferedLine()
            }
            if byte == 0x0A { return try consumeBufferedLine() }
            lineBuffer.append(byte)
            return []
        }

        mutating func finish() throws -> [ServerSentEvent] {
            var events: [ServerSentEvent] = []
            if !lineBuffer.isEmpty { events.append(contentsOf: try consumeBufferedLine()) }
            if let pendingEvent = dispatchEvent() { events.append(pendingEvent) }
            return events
        }

        private mutating func consumeBufferedLine() throws -> [ServerSentEvent] {
            if lineBuffer.last == 0x0D { lineBuffer.removeLast() }
            guard let decodedLine = String(data: lineBuffer, encoding: .utf8) else {
                throw AIActionError.invalidResponse
            }
            lineBuffer.removeAll(keepingCapacity: true)
            let line = decodedLine.hasPrefix("\u{FEFF}") ? String(decodedLine.dropFirst()) : decodedLine
            guard !line.isEmpty else {
                return dispatchEvent().map { [$0] } ?? []
            }
            guard !line.hasPrefix(":") else { return [] }
            let fieldParts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let fieldName = String(fieldParts[0])
            var fieldValue = fieldParts.count == 2 ? String(fieldParts[1]) : ""
            if fieldValue.hasPrefix(" ") { fieldValue.removeFirst() }
            if fieldName == "event" {
                eventName = fieldValue
            } else if fieldName == "data" {
                dataLines.append(fieldValue)
            }
            return []
        }

        private mutating func dispatchEvent() -> ServerSentEvent? {
            defer {
                eventName = nil
                dataLines.removeAll(keepingCapacity: true)
            }
            guard !dataLines.isEmpty else { return nil }
            return ServerSentEvent(name: eventName, data: dataLines.joined(separator: "\n"))
        }
    }

    private struct StreamingReplyAccumulator {
        let anthropic: Bool
        private var streamedText = ""
        private var modelID: String?
        private var effort: String?
        private var anthropicStopReason: String?
        private var terminalReply: AIActionReply?
        private var didReceiveTerminalEvent = false

        var hasTerminalReply: Bool { didReceiveTerminalEvent }

        mutating func consume(_ event: ServerSentEvent) throws -> String? {
            if event.data == "[DONE]" { return nil }
            guard let jsonData = event.data.data(using: .utf8),
                  let payload = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
                throw AIActionError.invalidResponse
            }
            let eventType = payload["type"] as? String ?? event.name
            return anthropic
                ? try consumeAnthropic(payload: payload, eventType: eventType)
                : try consumeOpenAI(payload: payload, eventType: eventType)
        }

        func reply() throws -> AIActionReply {
            if anthropic {
                guard didReceiveTerminalEvent,
                      anthropicStopReason == "end_turn" || anthropicStopReason == "stop_sequence" else {
                    throw AIActionError.incompleteResponse
                }
                guard !streamedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AIActionError.emptyResponse
                }
                return AIActionReply(text: streamedText, modelID: modelID, effort: effort)
            }
            guard didReceiveTerminalEvent, let terminalReply else {
                throw AIActionError.incompleteResponse
            }
            return terminalReply
        }

        private mutating func consumeOpenAI(payload: [String: Any], eventType: String?) throws -> String? {
            switch eventType {
            case "response.output_text.delta":
                guard let delta = payload["delta"] as? String else { throw AIActionError.invalidResponse }
                streamedText.append(delta)
                return delta
            case "response.completed":
                guard let response = payload["response"] as? [String: Any] else {
                    throw AIActionError.invalidResponse
                }
                let responseData = try JSONSerialization.data(withJSONObject: response)
                terminalReply = try AIActionClient.responseReply(from: responseData, anthropic: false)
                didReceiveTerminalEvent = true
            case "response.incomplete":
                throw AIActionError.incompleteResponse
            case "response.failed", "error":
                throw AIActionError.providerStreamFailure(Self.errorMessage(from: payload))
            default:
                break
            }
            return nil
        }

        private mutating func consumeAnthropic(payload: [String: Any], eventType: String?) throws -> String? {
            switch eventType {
            case "message_start":
                guard let message = payload["message"] as? [String: Any] else {
                    throw AIActionError.invalidResponse
                }
                modelID = message["model"] as? String
                effort = (message["output_config"] as? [String: Any])?["effort"] as? String
            case "content_block_start":
                guard let contentBlock = payload["content_block"] as? [String: Any],
                      let contentType = contentBlock["type"] as? String else {
                    throw AIActionError.invalidResponse
                }
                guard contentType == "text" else { return nil }
                guard let text = contentBlock["text"] as? String else { throw AIActionError.invalidResponse }
                guard !text.isEmpty else { return nil }
                streamedText.append(text)
                return text
            case "content_block_delta":
                guard let delta = payload["delta"] as? [String: Any],
                      let deltaType = delta["type"] as? String else {
                    throw AIActionError.invalidResponse
                }
                guard deltaType == "text_delta" else { return nil }
                guard let text = delta["text"] as? String else { throw AIActionError.invalidResponse }
                streamedText.append(text)
                return text
            case "message_delta":
                guard let delta = payload["delta"] as? [String: Any] else {
                    throw AIActionError.invalidResponse
                }
                anthropicStopReason = delta["stop_reason"] as? String
                if let reportedEffort = (delta["output_config"] as? [String: Any])?["effort"] as? String {
                    effort = reportedEffort
                }
            case "message_stop":
                guard anthropicStopReason == "end_turn" || anthropicStopReason == "stop_sequence" else {
                    throw AIActionError.incompleteResponse
                }
                didReceiveTerminalEvent = true
            case "error":
                throw AIActionError.providerStreamFailure(Self.errorMessage(from: payload))
            default:
                break
            }
            return nil
        }

        private static func errorMessage(from payload: [String: Any]) -> String? {
            if let error = payload["error"] as? [String: Any] { return error["message"] as? String }
            if let response = payload["response"] as? [String: Any],
               let error = response["error"] as? [String: Any] {
                return error["message"] as? String
            }
            return payload["message"] as? String
        }
    }
}

enum AIActionError: LocalizedError {
    case missingAPIKey, missingModel, emptyPrompt, unsupportedEffort
    case invalidResponse, incompleteResponse, emptyResponse
    case providerFailure(Int, String?)
    case providerStreamFailure(String?)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey: return "Configure a chave de API nos ajustes de Ações de IA."
        case .missingModel: return "Escolha o modelo desta ação."
        case .emptyPrompt: return "Preencha o prompt desta ação."
        case .unsupportedEffort: return "Escolha um esforço compatível com o modelo desta ação."
        case .invalidResponse: return "A API retornou uma resposta inválida."
        case .incompleteResponse: return "A API interrompeu a resposta antes de concluir. Tente novamente."
        case .emptyResponse: return "A API concluiu sem retornar texto."
        case .providerFailure(let status, let message):
            return "Falha da API (\(status)). \(message ?? "Tente novamente.")"
        case .providerStreamFailure(let message):
            return "Falha da API. \(message ?? "Tente novamente.")"
        }
    }
}
