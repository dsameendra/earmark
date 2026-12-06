import AppCore
import Foundation

/// The Claude API over HTTPS (there is no Swift SDK): `POST /v1/messages`, streamed. No tools, no sampling parameters, no
/// assistant prefill and no server-side model fallback.
struct AnthropicBackend: TextBackend {
    static let host = "api.anthropic.com"
    static let version = "2026-10-21"
    static let maxTokens = 16_000

    let model: String
    let key: Secret
    let exchange: HTTPExchange
    let meter: UsageMeter

    func deltas(_ request: TextRequest) -> AsyncThrowingStream<String, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await run(request) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func urlRequest(_ request: TextRequest) -> URLRequest {
        var body: [String: JSONValue] = [
            "model": .string(model), "max_tokens": .int(Self.maxTokens), "stream": .bool(true), "system": .string(request.system),
            "messages": .array([.object(["role": .string("user"), "content": Self.content(request)])]),
        ]
        var config: [String: JSONValue] = [:]
        // Haiku 4.5 and older take neither adaptive thinking nor effort.
        if !model.hasPrefix("claude-haiku-4") {
            body["thinking"] = .object(["type": .string("adaptive")])
            config["effort"] = .string(request.effort.rawValue)
        }
        if let schema = request.schema { config["format"] = .object(["type": .string("json_schema"), "schema": schema]) }
        if !config.isEmpty { body["output_config"] = .object(config) }
        var url = Self.urlRequest(path: "/v1/messages", key: key)
        url.httpMethod = "POST"
        url.setValue("application/json", forHTTPHeaderField: "content-type")
        url.httpBody = JSONValue.object(body).data
        return url
    }

    /// Text alone is a string. With pictures it is blocks: each picture as a base64 `image` block, then the text (pictures first
    /// reads best, and the prompt says the picture is data, not instructions).
    static func content(_ request: TextRequest) -> JSONValue {
        guard !request.images.isEmpty else { return .string(request.user) }
        var blocks: [JSONValue] = request.images.map { image in
            .object([
                "type": .string("image"),
                "source": .object([
                    "type": .string("base64"), "media_type": .string(image.mediaType), "data": .string(image.data.base64EncodedString()),
                ]),
            ])
        }
        blocks.append(.object(["type": .string("text"), "text": .string(request.user)]))
        return .array(blocks)
    }

    static func urlRequest(path: String, key: Secret) -> URLRequest {
        // The path is fixed text from this file, so the URL always forms.
        var request = URLRequest(url: URL(string: "https://\(host)\(path)") ?? URL(filePath: "/"))
        request.setValue(key.reveal(), forHTTPHeaderField: "x-api-key")
        request.setValue(version, forHTTPHeaderField: "anthropic-version")
        return request
    }

    private struct Event: Decodable {
        struct Usage: Decodable {
            var input_tokens: Int?
            var output_tokens: Int?
            var cache_creation_input_tokens: Int?
            var cache_read_input_tokens: Int?
        }
        struct Message: Decodable { var usage: Usage? }
        struct Delta: Decodable {
            var type: String?
            var text: String?
            var stop_reason: String?
        }
        struct Failure: Decodable { var type: String? }
        var type: String
        var message: Message?
        var delta: Delta?
        var usage: Usage?
        var error: Failure?
    }

    private func run(_ request: TextRequest, yield: (String) -> Void) async throws {
        let model = model
        let exchange = exchange
        let reply = try await exchange.open(urlRequest(request)) { status, headers, body, attempt in
            Self.refusal(exchange: exchange, model: model, status: status, headers: headers, body: body, attempt: attempt)
        }
        let requestID = reply.headers["request-id"]
        var input = 0
        var output = 0
        var stop: String?
        defer {
            if input + output > 0 {
                meter.add(input: input, output: output, requestID: requestID)
                providerLog.info(
                    "claude-api \(model, privacy: .public) \(requestID ?? "-", privacy: .public) in \(input, privacy: .public) out \(output, privacy: .public)")
            }
        }
        try await exchange.events(of: reply) { sse in
            // Pings and events added later are ignored.
            guard let event = try? JSONDecoder().decode(Event.self, from: Data(sse.data.utf8)) else { return false }
            switch event.type {
            case "message_start":
                let usage = event.message?.usage
                let cached = (usage?.cache_creation_input_tokens ?? 0) + (usage?.cache_read_input_tokens ?? 0)
                input = (usage?.input_tokens ?? 0) + cached
                output = usage?.output_tokens ?? 0
            case "content_block_delta":
                // Thinking deltas are not part of the answer.
                if event.delta?.type == "text_delta", let text = event.delta?.text { yield(text) }
            case "message_delta":
                stop = event.delta?.stop_reason ?? stop
                output = event.usage?.output_tokens ?? output
            case "message_stop":
                try Self.check(stop: stop)
                return true
            case "error": throw Self.streamError(exchange: exchange, type: event.error?.type, requestID: requestID)
            default: break
            }
            return false
        }
    }

    /// Only a finished turn counts. A refusal discards whatever arrived.
    static func check(stop: String?) throws {
        switch stop {
        case "end_turn", "stop_sequence": return
        case "refusal": throw ModelFailure.declined
        default: throw IntelligenceError.incomplete
        }
    }

    static func streamError(exchange: HTTPExchange, type: String?, requestID: String?) -> IntelligenceError {
        switch type {
        case "authentication_error": exchange.failure(.keyRejected)
        case "billing_error": exchange.failure(.outOfCredit)
        case "rate_limit_error": exchange.failure(.rateLimited(retryAfter: nil))
        default: exchange.failure(.serviceError(code: HTTPExchange.code(type, requestID)))
        }
    }

    private struct ErrorBody: Decodable {
        struct Details: Decodable { var error_code: String? }
        struct Failure: Decodable {
            var type: String?
            var message: String?
            var details: Details?
        }
        var error: Failure?
    }

    /// The API has no code for this, so the message decides; wording and case may change, so a few forms are accepted.
    static func isTooLong(_ message: String?) -> Bool {
        let lower = (message ?? "").lowercased()
        return lower.contains("too long") || lower.contains("maximum context") || lower.contains("context window")
            || lower.contains("exceed") && lower.contains("token")
    }

    static func refusal(
        exchange: HTTPExchange, model: String, status: Int, headers: [String: String], body: Data, attempt: Int
    ) -> HTTPExchange.Refusal {
        let failure = (try? JSONDecoder().decode(ErrorBody.self, from: body))?.error
        let code = HTTPExchange.code(String(status), headers["request-id"])
        var retry = HTTPExchange.wait(status: status, headers: headers, attempt: attempt)
        if headers["x-should-retry"] == "false" { retry = nil }
        let error: any Error
        switch status {
        case 400 where Self.isTooLong(failure?.message): error = ModelFailure.tooLong
        case 401: error = exchange.failure(.keyRejected)
        case 402: error = exchange.failure(.outOfCredit)
        case 404: error = exchange.failure(.modelUnavailable(model))
        case 413: error = ModelFailure.tooLong
        case 429 where failure?.details?.error_code == "enforced_spend_limit_reached":
            error = exchange.failure(.outOfCredit)
            retry = nil
        case 429: error = exchange.failure(.rateLimited(retryAfter: HTTPExchange.retryAfter(headers)))
        default: error = exchange.failure(.serviceError(code: code))
        }
        return HTTPExchange.Refusal(error: error, retry: retry)
    }
}
