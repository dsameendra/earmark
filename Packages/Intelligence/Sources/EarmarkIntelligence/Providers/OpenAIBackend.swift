import AppCore
import Foundation

/// The OpenAI API: Responses, `store: false` on every request, streamed, no tools and no reasoning parameters.
///
/// Verified in the 2026-12-05 research: the endpoint, bearer authentication, `store`, `stream`, `text.format` for structured
/// output, the event names `response.output_text.delta`, `response.completed`, `response.failed`, `response.incomplete` and
/// `error`, and the 401, 429 and 503 meanings.
/// NOT verified against documentation (check before the first live run): the `instructions` and `input` shapes, the fields
/// inside `text.format` (`name`, `strict`, `schema`), `max_output_tokens`, the refusal event names, the usage and
/// `incomplete_details` field names, and the `context_length_exceeded` code.
struct OpenAIBackend: TextBackend {
    static let host = "api.openai.com"
    static let maxOutputTokens = 16_000

    let model: String
    let key: Secret
    let exchange: HTTPExchange
    let meter: UsageMeter
    /// Sign in with ChatGPT uses another host and takes no `max_output_tokens` (preview limits, research 2026-12-05).
    var host = OpenAIBackend.host
    var outputCap: Int? = OpenAIBackend.maxOutputTokens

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
            "model": .string(model), "store": .bool(false), "stream": .bool(true),
            "instructions": .string(request.system),
            "input": .array([.object(["role": .string("user"), "content": Self.content(request)])]),
        ]
        if let outputCap { body["max_output_tokens"] = .int(outputCap) }
        if let schema = request.schema {
            let format: JSONValue = .object([
                "type": .string("json_schema"), "name": .string("earmark"), "strict": .bool(true), "schema": schema,
            ])
            body["text"] = .object(["format": format])
        }
        var url = Self.urlRequest(path: "/v1/responses", key: key, host: host)
        url.httpMethod = "POST"
        url.setValue("application/json", forHTTPHeaderField: "content-type")
        url.httpBody = JSONValue.object(body).data
        return url
    }

    /// Text alone is a string. With pictures it is parts: each picture as an `input_image` data URL, then the text.
    /// NOT verified against OpenAI's documentation (check before the first live run): the part names and `image_url` as a data URL.
    static func content(_ request: TextRequest) -> JSONValue {
        guard !request.images.isEmpty else { return .string(request.user) }
        var parts: [JSONValue] = request.images.map { image in
            .object([
                "type": .string("input_image"),
                "image_url": .string("data:\(image.mediaType);base64,\(image.data.base64EncodedString())"),
            ])
        }
        parts.append(.object(["type": .string("input_text"), "text": .string(request.user)]))
        return .array(parts)
    }

    static func urlRequest(path: String, key: Secret, host: String = OpenAIBackend.host) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://\(host)\(path)") ?? URL(filePath: "/"))
        request.setValue("Bearer \(key.reveal())", forHTTPHeaderField: "authorization")
        return request
    }

    private struct Event: Decodable {
        struct Usage: Decodable {
            var input_tokens: Int?
            var output_tokens: Int?
        }
        struct Failure: Decodable { var code: String? }
        struct Details: Decodable { var reason: String? }
        struct Response: Decodable {
            var usage: Usage?
            var error: Failure?
            var incomplete_details: Details?
        }
        var type: String
        var delta: String?
        var response: Response?
        var code: String?
    }

    private func run(_ request: TextRequest, yield: (String) -> Void) async throws {
        let model = model
        let exchange = exchange
        let reply = try await exchange.open(urlRequest(request)) { status, headers, body, attempt in
            Self.refusal(exchange: exchange, model: model, status: status, headers: headers, body: body, attempt: attempt)
        }
        let requestID = reply.headers["x-request-id"]
        var refused = false
        try await exchange.events(of: reply) { sse in
            guard let event = try? JSONDecoder().decode(Event.self, from: Data(sse.data.utf8)) else { return false }
            if let usage = event.response?.usage {
                let input = usage.input_tokens ?? 0
                let output = usage.output_tokens ?? 0
                meter.add(input: input, output: output, requestID: requestID)
                providerLog.info(
                    "openai-api \(model, privacy: .public) \(requestID ?? "-", privacy: .public) in \(input, privacy: .public) out \(output, privacy: .public)")
            }
            switch event.type {
            case "response.output_text.delta":
                if let delta = event.delta { yield(delta) }
            case "response.refusal.delta", "response.refusal.done": refused = true
            case "response.completed":
                if refused { throw ModelFailure.declined }
                return true
            case "response.incomplete":
                if event.response?.incomplete_details?.reason == "content_filter" { throw ModelFailure.declined }
                throw IntelligenceError.incomplete
            case "response.failed", "error":
                throw Self.streamError(exchange: exchange, code: event.response?.error?.code ?? event.code, requestID: requestID)
            default: break
            }
            return false
        }
    }

    /// Sign in with ChatGPT: the plan's own limit, which can arrive in the middle of a stream.
    static let usageLimitCode = "subscription_sharing_usage_limit_exceeded"
    static let billingCodes: Set<String> = ["credit_balance_exhausted", "insufficient_quota", "billing_hard_limit_reached"]

    static func isBilling(_ code: String?, type: String?) -> Bool {
        if type == "insufficient_quota" { return true }
        guard let code else { return false }
        return billingCodes.contains(code) || code.contains("spend_limit")
    }

    static func streamError(exchange: HTTPExchange, code: String?, requestID: String?) -> any Error {
        if code == "context_length_exceeded" { return ModelFailure.tooLong }
        if code == usageLimitCode { return exchange.failure(.rateLimited(retryAfter: nil)) }
        if isBilling(code, type: nil) { return exchange.failure(.outOfCredit) }
        if code == "rate_limit_exceeded" { return exchange.failure(.rateLimited(retryAfter: nil)) }
        return exchange.failure(.serviceError(code: HTTPExchange.code(code, requestID)))
    }

    private struct ErrorBody: Decodable {
        struct Failure: Decodable {
            var type: String?
            var code: String?
        }
        var error: Failure?
    }

    static func refusal(
        exchange: HTTPExchange, model: String, status: Int, headers: [String: String], body: Data, attempt: Int
    ) -> HTTPExchange.Refusal {
        let failure = (try? JSONDecoder().decode(ErrorBody.self, from: body))?.error
        var retry = HTTPExchange.wait(status: status, headers: headers, attempt: attempt)
        let error: any Error
        switch status {
        case _ where failure?.code == usageLimitCode:
            error = exchange.failure(.rateLimited(retryAfter: HTTPExchange.retryAfter(headers)))
            retry = nil
        case 400 where failure?.code == "context_length_exceeded": error = ModelFailure.tooLong
        // With a sign-in there is no key to reject: the token is no longer accepted.
        case 401: error = exchange.failure(exchange.provider == .chatGPTPlan ? .signedOut : .keyRejected)
        case 404: error = exchange.failure(.modelUnavailable(model))
        case 429 where isBilling(failure?.code, type: failure?.type):
            error = exchange.failure(.outOfCredit)
            retry = nil
        case 429: error = exchange.failure(.rateLimited(retryAfter: HTTPExchange.retryAfter(headers)))
        default: error = exchange.failure(.serviceError(code: HTTPExchange.code(String(status), headers["x-request-id"])))
        }
        return HTTPExchange.Refusal(error: error, retry: retry)
    }
}
