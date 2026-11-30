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

    static func makeRequest(prompt: String, model: String, effort: String,
                            apiKey: String, anthropic: Bool) throws -> URLRequest {
        try makeRequest(messages: [AIChatMessage(role: .user, text: prompt)], model: model,
                        effort: effort, apiKey: apiKey, anthropic: anthropic)
    }

    static func makeRequest(messages: [AIChatMessage], model: String, effort: String,
                            apiKey: String, anthropic: Bool) throws -> URLRequest {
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
}

enum AIActionError: LocalizedError {
    case missingAPIKey, missingModel, emptyPrompt, unsupportedEffort
    case invalidResponse, incompleteResponse, emptyResponse
    case providerFailure(Int, String?)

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
        }
    }
}
