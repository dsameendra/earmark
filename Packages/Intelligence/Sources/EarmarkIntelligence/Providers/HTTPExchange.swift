import AppCore
import Foundation
import os

/// Logs hold the provider, model, status, request ID and token counts. Never a key, a prompt, an answer or response text.
let providerLog = Logger(subsystem: "earmark.intelligence", category: "providers")

/// Sending, retrying and turning failures into Earmark's own errors, shared by the API providers.
struct HTTPExchange: Sendable {
    /// What a refused request means. `retry` is the wait before trying again; nil means do not.
    struct Refusal: Sendable {
        var error: any Error
        var retry: Duration?
    }

    let provider: AIProviderID
    let transport: any HTTPTransport
    /// Injected so tests do not wait.
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    static let retries = 2
    static let longestWait = 60.0

    func failure(_ issue: AIProviderIssue) -> IntelligenceError { .unavailable(.provider(provider, issue)) }

    /// A reply with status 200. Retries happen only here, before any of the answer exists.
    func open(_ request: URLRequest, refusal: @Sendable (Int, [String: String], Data, Int) -> Refusal) async throws -> HTTPReply {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            let reply: HTTPReply
            do {
                reply = try await transport.send(request)
            } catch {
                throw mapped(error)
            }
            if reply.status == 200 { return reply }
            let body = await Self.read(reply.body, limit: 65_536)
            try Task.checkCancellation()
            let refused = refusal(reply.status, reply.headers, body, attempt)
            providerLog.error("\(provider.rawValue, privacy: .public) status \(reply.status, privacy: .public)")
            guard let wait = refused.retry, attempt < Self.retries else { throw refused.error }
            attempt += 1
            try await sleep(wait)
        }
    }

    /// The wait for a retryable status: `retry-after` when given (never for longer than a minute), else a short backoff for
    /// server errors. A rate limit without `retry-after` is not retried.
    static func wait(status: Int, headers: [String: String], attempt: Int) -> Duration? {
        let after = retryAfter(headers)
        if let after, after > longestWait { return nil }
        switch status {
        case 429: return after.map { .seconds($0) }
        case 500, 503, 529: return .seconds(after ?? Double(attempt + 1))
        default: return nil
        }
    }

    static func retryAfter(_ headers: [String: String]) -> TimeInterval? {
        guard let value = headers["retry-after"].flatMap(Double.init), value >= 0, value.isFinite else { return nil }
        return value
    }

    /// A status and request ID, made safe to show and log.
    static func code(_ parts: String?...) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        return parts.compactMap { part in
            let clean = String((part ?? "").filter(allowed.contains).prefix(48))
            return clean.isEmpty ? nil : clean
        }.joined(separator: " ")
    }

    func mapped(_ error: any Error) -> any Error {
        if error is CancellationError || error is IntelligenceError || error is ModelFailure { return error }
        guard let url = error as? URLError else { return failure(.serviceError(code: "transport")) }
        switch url.code {
        case .cancelled: return CancellationError()
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .networkConnectionLost,
            .internationalRoamingOff, .dataNotAllowed:
            return failure(.offline)
        case .timedOut: return failure(.serviceError(code: "timeout"))
        default: return failure(.serviceError(code: "network \(url.errorCode)"))
        }
    }

    static func read(_ stream: AsyncThrowingStream<Data, any Error>, limit: Int) async -> Data {
        var data = Data()
        do {
            for try await chunk in stream {
                data.append(chunk)
                if data.count >= limit { break }
            }
        } catch {}
        return data
    }

    /// Runs the events of a streamed reply. `handle` returns true when the model finished; a stream that ends any other way
    /// is incomplete.
    func events(of reply: HTTPReply, handle: (SSEEvent) throws -> Bool) async throws {
        var parser = SSEParser()
        do {
            for try await chunk in reply.body {
                try Task.checkCancellation()
                for event in parser.consume(chunk) where try handle(event) { return }
            }
        } catch let error as URLError where error.code != .cancelled {
            throw IntelligenceError.incomplete
        } catch {
            throw mapped(error)
        }
        // A cancelled stream just ends.
        try Task.checkCancellation()
        throw IntelligenceError.incomplete
    }
}
