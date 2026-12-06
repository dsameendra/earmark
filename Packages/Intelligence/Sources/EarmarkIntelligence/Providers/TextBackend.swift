import AppCore
import Foundation
import os

/// One request to a remote or command-line model. There are never tools.
struct TextRequest: Sendable {
    enum Effort: String, Sendable { case low, medium }
    var system: String
    var user: String
    /// A JSON schema the whole answer must follow.
    var schema: JSONValue?
    var effort: Effort
    /// Pictures sent with the question. Only the Claude API and OpenAI API backends send them; every other backend throws
    /// `imagesNotSupported` if it is ever given one, so a picture is never silently dropped.
    var images: [PreparedImage] = []
}

/// A provider under `PromptedModel`.
protocol TextBackend: Sendable {
    /// Pieces of the answer as they arrive. The stream finishes normally only when the model finished; every other ending
    /// throws (`ModelFailure` or `IntelligenceError`, never carrying response text).
    func deltas(_ request: TextRequest) -> AsyncThrowingStream<String, any Error>
}

extension TextBackend {
    /// The failure for a backend with no image input.
    static func refuseImages(_ request: TextRequest, provider: AIProviderID) throws {
        if !request.images.isEmpty { throw IntelligenceError.unavailable(.provider(provider, .imagesNotSupported)) }
    }

    func complete(_ request: TextRequest) async throws -> String {
        var text = ""
        for try await delta in deltas(request) { text += delta }
        try Task.checkCancellation()
        return text
    }
}

/// Just enough JSON to write schemas and request bodies that are `Sendable`.
indirect enum JSONValue: Sendable, Encodable, Equatable {
    case string(String)
    case int(Int)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    var data: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Strings, numbers, arrays and objects always encode.
        return (try? encoder.encode(self)) ?? Data()
    }
}

/// Tokens used by one user request, which may take several calls.
final class UsageMeter: Sendable {
    private let total = OSAllocatedUnfairLock<AIUsage?>(initialState: nil)

    func add(input: Int, output: Int, requestID: String?) {
        total.withLock { usage in
            var next = usage ?? AIUsage(inputTokens: 0, outputTokens: 0)
            next.inputTokens += input
            next.outputTokens += output
            next.requestID = requestID ?? next.requestID
            usage = next
        }
    }

    var usage: AIUsage? { total.withLock { $0 } }
}
