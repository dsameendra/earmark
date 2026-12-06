import AppCore
import Foundation

/// What Earmark knows about the suggested models, and the list a key can use. Prices are US dollars per million tokens at the
/// base tier **as of 2026-12-05**; an unknown model has none, and only its tokens are shown.
enum ModelCatalog {
    static func known(_ provider: AIProviderID) -> [AIModelInfo] {
        switch provider {
        case .claudeAPI:
            [
                info("claude-sonnet-5-5", "Claude Sonnet 5.5", 1_000_000, 2, 10),
                info("claude-haiku-5-5", "Claude Haiku 5.5", 1_000_000, 0.10, 0.50),
                info("claude-opus-5-5", "Claude Opus 5.5", 1_000_000, 4, 20),
                info("claude-fable-5-2", "Claude Fable 5.2", 1_000_000, 8, 40),
            ]
        case .openAIAPI:
            [
                info("gpt-6.2-sol", "gpt-6.2-sol", 1_050_000, 2, 10),
                info("gpt-6-luna", "gpt-6-luna", 1_050_000, 0.10, 0.50),
                info("gpt-6.1-terra", "gpt-6.1-terra", 1_050_000, 1, 5),
                info("gpt-6.2-astra", "gpt-6.2-astra", 1_050_000, 8, 40),
            ]
        case .chatGPTPlan:
            // Which models a plan may use is OpenAI's list ("models and inference" page); these are the API's suggestions, with no
            // price because the plan pays. To be checked by the owner before the first live sign-in.
            [
                AIModelInfo(id: "gpt-6.2-sol", name: "gpt-6.2-sol", contextTokens: 1_050_000),
                AIModelInfo(id: "gpt-6-luna", name: "gpt-6-luna", contextTokens: 1_050_000),
            ]
        case .apple, .claudeCode, .codex: []
        }
    }

    private static func info(_ id: String, _ name: String, _ context: Int, _ input: Double, _ output: Double) -> AIModelInfo {
        AIModelInfo(id: id, name: name, contextTokens: context, inputPrice: input, outputPrice: output)
    }

    /// Used until the user chooses one.
    static func suggested(_ provider: AIProviderID) -> String? { known(provider).first?.id }

    static func info(_ model: String, of provider: AIProviderID) -> AIModelInfo? { known(provider).first { $0.id == model } }

    /// The most material one summary request carries. Haiku is cheap below 100K tokens; OpenAI's price rises above 272K.
    static func summaryInputLimit(_ model: String, of provider: AIProviderID) -> Int {
        if model.hasPrefix("claude-haiku") { return 80_000 }
        return info(model, of: provider) == nil ? 100_000 : 150_000
    }

    static let chatInputLimit = 24_000
    /// A command-line tool has its own overhead and plan limits: keep each request small.
    static let cliSummaryInputLimit = 100_000
    /// An assumption used only for the cost estimate.
    static let assumedOutputTokens = 4_000

    static func dollars(model: String, of provider: AIProviderID, inputTokens: Int) -> Double? {
        guard let found = info(model, of: provider), var input = found.inputPrice, var output = found.outputPrice else { return nil }
        // Longer prompts cost more on two of them (same research).
        if model == "claude-haiku-5-5", inputTokens > 100_000 { (input, output) = (0.50, 2.50) }
        if provider == .openAIAPI, inputTokens > 272_000 {
            input *= 2
            output *= 1.5
        }
        let perMillion = Double(inputTokens) * input + Double(assumedOutputTokens) * output
        return perMillion / 1_000_000
    }

    static func host(_ provider: AIProviderID) -> String? {
        switch provider {
        case .claudeAPI: AnthropicBackend.host
        case .openAIAPI: OpenAIBackend.host
        case .apple, .claudeCode, .codex, .chatGPTPlan: nil
        }
    }

    private struct List: Decodable {
        struct Model: Decodable {
            var id: String
            var display_name: String?
            var max_input_tokens: Int?
        }
        var data: [Model]
    }

    /// `GET /v1/models`: proves the key authenticates (not that credit exists) and sends no text.
    static func fetch(_ provider: AIProviderID, key: Secret, exchange: HTTPExchange) async throws -> [AIModelInfo] {
        let request =
            provider == .claudeAPI
            ? AnthropicBackend.urlRequest(path: "/v1/models?limit=1000", key: key)
            : OpenAIBackend.urlRequest(path: "/v1/models", key: key)
        let reply = try await exchange.open(request) { status, headers, body, attempt in
            provider == .claudeAPI
                ? AnthropicBackend.refusal(
                    exchange: exchange, model: "", status: status, headers: headers, body: body, attempt: attempt)
                : OpenAIBackend.refusal(exchange: exchange, model: "", status: status, headers: headers, body: body, attempt: attempt)
        }
        let body = await HTTPExchange.read(reply.body, limit: 4_000_000)
        try Task.checkCancellation()
        guard let list = try? JSONDecoder().decode(List.self, from: body) else {
            throw exchange.failure(.serviceError(code: "unreadable model list"))
        }
        let prefix = provider == .claudeAPI ? "claude-" : "gpt-6"
        return list.data.filter { $0.id.hasPrefix(prefix) }.map { model in
            if let found = info(model.id, of: provider) { return found }
            return AIModelInfo(id: model.id, name: model.display_name ?? model.id, contextTokens: model.max_input_tokens)
        }
    }
}
