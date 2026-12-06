import AppCore
import Foundation
import os

@testable import EarmarkIntelligence

/// Nothing in these tests reaches the network, the Keychain or the environment. Keys look like `test-key-claude-0000`.
let fakeClaudeKey = "test-key-claude-0000"
let fakeOpenAIKey = "test-key-openai-0000"

final class MemorySettings: SettingsStore, Sendable {
    private let storage = OSAllocatedUnfairLock<[String: Data]>(initialState: [:])
    func value<T: Codable & Sendable>(for key: String, as type: T.Type) async -> T? {
        guard let data = storage.withLock({ $0[key] }) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
    func set<T: Codable & Sendable>(_ value: T, for key: String) async {
        guard let data = try? JSONEncoder().encode(value) else { return }
        storage.withLock { $0[key] = data }
    }
    func changes(for key: String) -> AsyncStream<Void> { AsyncStream { $0.finish() } }
}

final class MemorySecrets: SecretStore, Sendable {
    private let keys = OSAllocatedUnfairLock<[AIProviderID: Secret]>(initialState: [:])
    private let broken = OSAllocatedUnfairLock(initialState: false)
    init(_ initial: [AIProviderID: String] = [:]) {
        keys.withLock { stored in
            for (provider, raw) in initial { stored[provider] = Secret(raw) }
        }
    }
    func breakReading() { broken.withLock { $0 = true } }
    func key(for provider: AIProviderID) throws -> Secret? {
        if broken.withLock({ $0 }) { throw SecretStoreError.unreadable(-1) }
        return keys.withLock { $0[provider] }
    }
    func set(_ key: Secret, for provider: AIProviderID) throws { keys.withLock { $0[provider] = key } }
    func remove(for provider: AIProviderID) throws { keys.withLock { $0[provider] = nil } }
}

/// One scripted reply per request, in order; a request beyond the script fails.
struct ScriptedReply: Sendable {
    var status = 200
    var headers: [String: String] = ["request-id": "req_test"]
    var chunks: [Data] = []
    var failure: URLError.Code?
    /// Leave the body open after the chunks, as a slow answer does.
    var staysOpen = false

    static func sse(_ events: [(String, String)], split: Int? = nil) -> ScriptedReply {
        let text = events.map { "event: \($0.0)\ndata: \($0.1)\n\n" }.joined()
        let bytes = Data(text.utf8)
        guard let split else { return ScriptedReply(chunks: [bytes]) }
        let chunks = stride(from: 0, to: bytes.count, by: split).map { Data(bytes[$0..<min($0 + split, bytes.count)]) }
        return ScriptedReply(chunks: chunks)
    }

    static func error(_ status: Int, _ body: String = "{}", headers: [String: String] = [:]) -> ScriptedReply {
        ScriptedReply(status: status, headers: headers, chunks: [Data(body.utf8)])
    }
}

final class FakeTransport: HTTPTransport, Sendable {
    private struct State {
        var script: [ScriptedReply]
        var requests: [URLRequest] = []
        var closed = 0
    }
    private let state: OSAllocatedUnfairLock<State>
    init(_ script: [ScriptedReply] = []) { state = OSAllocatedUnfairLock(initialState: State(script: script)) }

    var requests: [URLRequest] { state.withLock { $0.requests } }
    var closed: Int { state.withLock { $0.closed } }

    func send(_ request: URLRequest) async throws -> HTTPReply {
        let next = state.withLock { state -> ScriptedReply? in
            state.requests.append(request)
            return state.script.isEmpty ? nil : state.script.removeFirst()
        }
        guard let next else { throw URLError(.badServerResponse) }
        if let failure = next.failure, next.chunks.isEmpty { throw URLError(failure) }
        let body = AsyncThrowingStream<Data, any Error> { continuation in
            for chunk in next.chunks { continuation.yield(chunk) }
            if let failure = next.failure {
                continuation.finish(throwing: URLError(failure))
            } else if !next.staysOpen {
                continuation.finish()
            }
            continuation.onTermination = { _ in self.state.withLock { $0.closed += 1 } }
        }
        return HTTPReply(status: next.status, headers: next.headers, body: body)
    }

    func body(_ index: Int = 0) -> [String: Any] {
        guard requests.indices.contains(index), let data = requests[index].httpBody else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
}

final class Waits: Sendable {
    private let recorded = OSAllocatedUnfairLock<[Duration]>(initialState: [])
    var all: [Duration] { recorded.withLock { $0 } }
    var sleep: @Sendable (Duration) async throws -> Void {
        { duration in self.recorded.withLock { $0.append(duration) } }
    }
}

func json(_ object: [String: Any]) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    return String(decoding: data, as: UTF8.self)
}

/// A whole Claude stream saying `text`.
func claudeReply(_ text: [String], stop: String = "end_turn", split: Int? = nil, ending: Bool = true) -> ScriptedReply {
    var events: [(String, String)] = [
        ("message_start", json(["type": "message_start", "message": ["usage": ["input_tokens": 100, "output_tokens": 1]]])),
        ("ping", json(["type": "ping"])),
        ("content_block_delta", json(["type": "content_block_delta", "delta": ["type": "thinking_delta", "thinking": "hmm"]])),
        ("something_new", json(["type": "something_new"])),
    ]
    for piece in text {
        events.append(("content_block_delta", json(["type": "content_block_delta", "delta": ["type": "text_delta", "text": piece]])))
    }
    events.append(("message_delta", json(["type": "message_delta", "delta": ["stop_reason": stop], "usage": ["output_tokens": 42]])))
    if ending { events.append(("message_stop", json(["type": "message_stop"]))) }
    return .sse(events, split: split)
}

func openAIReply(_ text: [String], last: String = "response.completed") -> ScriptedReply {
    var events: [(String, String)] = text.map {
        ("response.output_text.delta", json(["type": "response.output_text.delta", "delta": $0]))
    }
    if !last.isEmpty {
        events.append((last, json(["type": last, "response": ["usage": ["input_tokens": 90, "output_tokens": 30]]])))
    }
    return .sse(events)
}
