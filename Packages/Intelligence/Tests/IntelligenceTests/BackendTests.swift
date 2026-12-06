import AppCore
import Foundation
import Testing
import os

@testable import EarmarkIntelligence

@Suite("Server-sent events")
struct SSETests {
    @Test(arguments: [1, 2, 3, 7, 4096])
    func eventsSurviveBeingSplitAnywhere(_ size: Int) {
        let text = ": comment\r\nevent: a\r\ndata: {\"t\":\"සිංහල ✓\"}\r\n\r\ndata: one\ndata: two\n\ndata: cut off"
        let bytes = Data(text.utf8)
        var parser = SSEParser()
        var events: [SSEEvent] = []
        for start in stride(from: 0, to: bytes.count, by: size) {
            events += parser.consume(Data(bytes[start..<min(start + size, bytes.count)]))
        }
        #expect(events == [SSEEvent(name: "a", data: "{\"t\":\"සිංහල ✓\"}"), SSEEvent(name: "", data: "one\ntwo")])
    }

    @Test func anOversizedLineIsDroppedWithItsEventAndTheNextEventStillArrives() {
        var parser = SSEParser()
        let huge = String(repeating: "x", count: SSEParser.largestLine + 10)
        let events = parser.consume(Data(("event: big\ndata: \(huge)\n\nevent: ok\ndata: fine\n\n").utf8))
        #expect(events == [SSEEvent(name: "ok", data: "fine")])
    }

    @Test func manyDataLinesPastTheEventLimitAreDropped() {
        var parser = SSEParser()
        let line = "data: " + String(repeating: "y", count: 1_000_000) + "\n"
        var events = parser.consume(Data(String(repeating: line, count: 20).utf8))
        events += parser.consume(Data("\ndata: next\n\n".utf8))
        #expect(events == [SSEEvent(name: "", data: "next")])
    }

    @Test func aPromptThatIsTooLongIsRecognisedWhateverTheWording() {
        for text in ["prompt is too long: 250000 tokens > 200000 maximum", "Prompt Is Too Long", "input exceeds the token limit", "over the maximum context length"] {
            #expect(AnthropicBackend.isTooLong(text), "\(text)")
        }
        #expect(!AnthropicBackend.isTooLong("max_tokens must be positive"))
        #expect(!AnthropicBackend.isTooLong(nil))
    }
}

private func claude(_ script: [ScriptedReply], model: String = "claude-sonnet-5-5") -> (AnthropicBackend, FakeTransport, Waits, UsageMeter) {
    let transport = FakeTransport(script)
    let waits = Waits()
    let meter = UsageMeter()
    var exchange = HTTPExchange(provider: .claudeAPI, transport: transport)
    exchange.sleep = waits.sleep
    return (AnthropicBackend(model: model, key: Secret(fakeClaudeKey)!, exchange: exchange, meter: meter), transport, waits, meter)
}

private func openAI(_ script: [ScriptedReply]) -> (OpenAIBackend, FakeTransport, Waits, UsageMeter) {
    let transport = FakeTransport(script)
    let waits = Waits()
    let meter = UsageMeter()
    var exchange = HTTPExchange(provider: .openAIAPI, transport: transport)
    exchange.sleep = waits.sleep
    return (OpenAIBackend(model: "gpt-6.2-sol", key: Secret(fakeOpenAIKey)!, exchange: exchange, meter: meter), transport, waits, meter)
}

private let question = TextRequest(system: "s", user: "u", schema: nil, effort: .low)

private func provider(_ id: AIProviderID, _ issue: AIProviderIssue) -> IntelligenceError { .unavailable(.provider(id, issue)) }

@Suite("Claude API")
struct AnthropicBackendTests {
    @Test func theRequestHasTheDocumentedShapeAndNothingElse() async throws {
        let (backend, transport, _, meter) = claude([claudeReply(["Hel", "lo"], split: 5)])
        let schema = JSONValue.object(["type": .string("object")])
        let text = try await backend.complete(TextRequest(system: "be brief", user: "hi", schema: schema, effort: .medium))
        #expect(text == "Hello")
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == fakeClaudeKey)
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
        #expect(request.value(forHTTPHeaderField: "anthropic-beta") == nil)
        #expect(request.value(forHTTPHeaderField: "authorization") == nil)
        let body = transport.body()
        #expect(Set(body.keys) == ["model", "max_tokens", "stream", "system", "messages", "thinking", "output_config"])
        #expect(body["model"] as? String == "claude-sonnet-5-5")
        #expect(body["stream"] as? Bool == true)
        #expect((body["thinking"] as? [String: String]) == ["type": "adaptive"])
        let config = try #require(body["output_config"] as? [String: Any])
        #expect(config["effort"] as? String == "medium")
        #expect((config["format"] as? [String: Any])?["type"] as? String == "json_schema")
        let messages = try #require(body["messages"] as? [[String: String]])
        #expect(messages == [["role": "user", "content": "hi"]])
        #expect(meter.usage == AIUsage(inputTokens: 100, outputTokens: 42, requestID: "req_test"))
    }

    @Test func anOlderHaikuGetsNeitherThinkingNorEffort() async throws {
        let (backend, transport, _, _) = claude([claudeReply(["ok"])], model: "claude-haiku-4-5")
        _ = try await backend.complete(question)
        #expect(transport.body()["thinking"] == nil)
        #expect(transport.body()["output_config"] == nil)
    }

    @Test func aRefusalIsDeclinedEvenAfterText() async {
        let (backend, _, _, _) = claude([claudeReply(["half"], stop: "refusal")])
        await #expect(throws: ModelFailure.declined) { try await backend.complete(question) }
    }

    @Test(arguments: ["max_tokens", "model_context_window_exceeded", "tool_use", "pause_turn"])
    func anyOtherStopIsIncomplete(_ stop: String) async {
        let (backend, _, _, _) = claude([claudeReply(["half"], stop: stop)])
        await #expect(throws: IntelligenceError.incomplete) { try await backend.complete(question) }
    }

    @Test func aStreamThatStopsEarlyIsIncomplete() async {
        let (backend, _, _, _) = claude([claudeReply(["half"], ending: false)])
        await #expect(throws: IntelligenceError.incomplete) { try await backend.complete(question) }
        var dropped = claudeReply(["half"], ending: false)
        dropped.failure = .networkConnectionLost
        let (other, _, _, _) = claude([dropped])
        await #expect(throws: IntelligenceError.incomplete) { try await other.complete(question) }
    }

    @Test func anErrorEventAfter200IsNotRetried() async {
        let event = json(["type": "error", "error": ["type": "overloaded_error", "message": "SECRET TRANSCRIPT"]])
        let (backend, transport, _, _) = claude([.sse([("error", event)])])
        await #expect(throws: provider(.claudeAPI, .serviceError(code: "overloaded_error req_test"))) {
            try await backend.complete(question)
        }
        #expect(transport.requests.count == 1)
    }

    @Test func statusesMapToEarmarksIssuesWithoutResponseText() async {
        let body = json(["type": "error", "error": ["type": "x", "message": "SECRET TRANSCRIPT"]])
        let cases: [(Int, AIProviderIssue)] = [
            (401, .keyRejected), (402, .outOfCredit), (404, .modelUnavailable("claude-sonnet-5-5")),
            (400, .serviceError(code: "400 req_9")), (403, .serviceError(code: "403 req_9")),
        ]
        for (status, issue) in cases {
            let (backend, transport, waits, _) = claude([.error(status, body, headers: ["request-id": "req_9"])])
            await #expect(throws: provider(.claudeAPI, issue)) { try await backend.complete(question) }
            #expect(transport.requests.count == 1)
            #expect(waits.all.isEmpty)
        }
    }

    @Test func aTooLongPromptAsksTheSummariserToSplit() async {
        let body = json(["error": ["type": "invalid_request_error", "message": "prompt is too long: 2 > 1"]])
        for reply in [ScriptedReply.error(400, body), ScriptedReply.error(413)] {
            let (backend, _, _, _) = claude([reply])
            await #expect(throws: ModelFailure.tooLong) { try await backend.complete(question) }
        }
    }

    @Test func rateLimitsAndOverloadRetryTwiceHonouringRetryAfter() async throws {
        let limited = ScriptedReply.error(429, headers: ["retry-after": "7"])
        let (backend, transport, waits, _) = claude([limited, .error(529), claudeReply(["done"])])
        #expect(try await backend.complete(question) == "done")
        #expect(transport.requests.count == 3)
        #expect(waits.all == [.seconds(7.0), .seconds(2.0)])

        let (stuck, stuckTransport, _, _) = claude([limited, limited, limited, claudeReply(["never"])])
        await #expect(throws: provider(.claudeAPI, .rateLimited(retryAfter: 7))) { try await stuck.complete(question) }
        #expect(stuckTransport.requests.count == 3)
    }

    @Test func noRetryWithoutRetryAfterForASpendLimitOrWhenToldNotTo() async {
        let spend = json(["error": ["type": "rate_limit_error", "details": ["error_code": "enforced_spend_limit_reached"]]])
        let cases: [(ScriptedReply, AIProviderIssue)] = [
            (.error(429), .rateLimited(retryAfter: nil)),
            (.error(429, spend, headers: ["retry-after": "1"]), .outOfCredit),
            (.error(429, headers: ["retry-after": "600"]), .rateLimited(retryAfter: 600)),
            (.error(529, headers: ["x-should-retry": "false"]), .serviceError(code: "529")),
        ]
        for (reply, issue) in cases {
            let (backend, transport, waits, _) = claude([reply])
            await #expect(throws: provider(.claudeAPI, issue)) { try await backend.complete(question) }
            #expect(transport.requests.count == 1)
            #expect(waits.all.isEmpty)
        }
    }

    @Test func beingOfflineSaysSo() async {
        let (backend, _, _, _) = claude([ScriptedReply(failure: .notConnectedToInternet)])
        await #expect(throws: provider(.claudeAPI, .offline)) { try await backend.complete(question) }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingClosesTheStreamAndNothingCountsAsFinished() async throws {
        var slow = claudeReply(["half"], ending: false)
        slow.staysOpen = true
        let (backend, transport, _, _) = claude([slow])
        let (seen, continuation) = AsyncStream<Void>.makeStream()
        let task = Task {
            for try await _ in backend.deltas(question) { continuation.yield() }
            try Task.checkCancellation()
        }
        for await _ in seen { break }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        while transport.closed == 0 { await Task.yield() }
    }

    @Test func aKeyNeverPrints() {
        let key = Secret(fakeClaudeKey)!
        var dumped = ""
        dump(key, to: &dumped)
        #expect("\(key)" == "<redacted>")
        #expect(!String(reflecting: key).contains("test-key"))
        #expect(!dumped.contains("test-key"))
        #expect(key.hint == "0000")
        #expect(Secret("two words") == nil)
        #expect(Secret("line\r\nbreak: x") == nil)
        #expect(Secret("  ") == nil)
    }
}

@Suite("OpenAI API")
struct OpenAIBackendTests {
    @Test func everyRequestIsStatelessAndHasNoToolsOrSampling() async throws {
        let (backend, transport, _, meter) = openAI([openAIReply(["Hel", "lo"])])
        let text = try await backend.complete(
            TextRequest(system: "s", user: "u", schema: .object(["type": .string("object")]), effort: .medium))
        #expect(text == "Hello")
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://api.openai.com/v1/responses")
        #expect(request.value(forHTTPHeaderField: "authorization") == "Bearer \(fakeOpenAIKey)")
        let body = transport.body()
        #expect(body["store"] as? Bool == false)
        #expect(body["stream"] as? Bool == true)
        #expect(Set(body.keys) == ["model", "store", "stream", "max_output_tokens", "instructions", "input", "text"])
        #expect(meter.usage?.inputTokens == 90)
    }

    @Test func onlyResponseCompletedCountsAsSuccess() async {
        for last in ["", "response.incomplete"] {
            let (backend, _, _, _) = openAI([openAIReply(["half"], last: last)])
            await #expect(throws: IntelligenceError.incomplete) { try await backend.complete(question) }
        }
        let (failed, _, _, _) = openAI([openAIReply(["half"], last: "response.failed")])
        await #expect(throws: IntelligenceError.self) { try await failed.complete(question) }
        let refusal = ("response.refusal.delta", json(["type": "response.refusal.delta", "delta": "no"]))
        let done = ("response.completed", json(["type": "response.completed"]))
        let (declined, _, _, _) = openAI([.sse([refusal, done])])
        await #expect(throws: ModelFailure.declined) { try await declined.complete(question) }
    }

    @Test func billingErrorsAreNeverRetried() async {
        for field in [["code": "credit_balance_exhausted"], ["type": "insufficient_quota"], ["code": "project_spend_limit_exceeded"]] {
            let (backend, transport, waits, _) = openAI([.error(429, json(["error": field]), headers: ["retry-after": "1"])])
            await #expect(throws: provider(.openAIAPI, .outOfCredit)) { try await backend.complete(question) }
            #expect(transport.requests.count == 1)
            #expect(waits.all.isEmpty)
        }
    }

    @Test func anOverloadedServerIsRetried() async throws {
        let (backend, transport, _, _) = openAI([.error(503), openAIReply(["ok"])])
        #expect(try await backend.complete(question) == "ok")
        #expect(transport.requests.count == 2)
    }
}

// MARK: - The real transport, over a stub protocol

/// Answers only what a test registered, by path; anything else fails.
final class StubProtocol: URLProtocol, @unchecked Sendable {
    struct Stub: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var body = Data()
        var redirect: URL?
    }
    static let stubs = OSAllocatedUnfairLock<[String: Stub]>(initialState: [:])
    static let seen = OSAllocatedUnfairLock<[String]>(initialState: [])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        Self.seen.withLock { $0.append(url.absoluteString) }
        guard let stub = Self.stubs.withLock({ $0[url.path] }),
            let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: stub.headers)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        if let redirect = stub.redirect {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: redirect), redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite("Network transport", .serialized)
struct TransportTests {
    private func transport() -> PinnedHostTransport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return PinnedHostTransport(host: "api.anthropic.com", configuration: configuration)
    }

    @Test(.timeLimit(.minutes(1)))
    func readsStatusHeadersAndBody() async throws {
        StubProtocol.stubs.withLock { $0["/ok"] = .init(status: 200, headers: ["Request-Id": "req_1"], body: Data("a\nb".utf8)) }
        let reply = try await transport().send(URLRequest(url: URL(string: "https://api.anthropic.com/ok")!))
        var body = Data()
        for try await chunk in reply.body { body.append(chunk) }
        #expect(reply.status == 200)
        #expect(reply.headers["request-id"] == "req_1")
        #expect(String(decoding: body, as: UTF8.self) == "a\nb")
    }

    @Test(arguments: [
        "http://api.anthropic.com/ok", "https://evil.example/ok", "https://api.anthropic.com.evil.example/ok",
        "https://api.anthropic.com:8443/ok", "https://user@api.anthropic.com/ok",
    ])
    func refusesEveryOtherDestination(_ url: String) async {
        await #expect(throws: URLError.self) { _ = try await transport().send(URLRequest(url: URL(string: url)!)) }
        #expect(!StubProtocol.seen.withLock { $0.contains(url) })
    }

    @Test(.timeLimit(.minutes(1)))
    func doesNotFollowARedirect() async {
        let elsewhere = URL(string: "https://evil.example/stolen")!
        StubProtocol.stubs.withLock {
            $0["/moved"] = .init(status: 302, headers: ["Location": elsewhere.absoluteString], redirect: elsewhere)
        }
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/moved")!)
        request.setValue(fakeClaudeKey, forHTTPHeaderField: "x-api-key")
        let status = try? await transport().send(request).status
        #expect(status != 200)
        #expect(!StubProtocol.seen.withLock { $0.contains(elsewhere.absoluteString) })
    }
}
