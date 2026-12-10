import AppCore
import Foundation
import os

/// Reads the `stream-json` events of one run and fails closed: a tool, an MCP server, a plugin, a hook or anything that looks like
/// an action ends the run as unsafe. Used on one thread at a time.
final class ClaudeCodeEventReader: @unchecked Sendable {
    private(set) var finished = false
    private(set) var inputTokens = 0
    private(set) var outputTokens = 0
    /// Why the run failed, from the stream itself.
    private(set) var failure: IntelligenceError?
    private var streamed = ""
    private var streamedCount = 0
    private var seenText = false
    private var skipped = 0
    private let textLimit: Int

    init(textLimit: Int = 4_000_000) { self.textLimit = textLimit }

    private static let unsafe = IntelligenceError.unavailable(.provider(.claudeCode, .unsafe))
    private static let harmless: Set<String> = ["text", "thinking", "redacted_thinking"]

    /// The next piece of the answer, if the line carries one. Throws an `IntelligenceError` that ends the run.
    func consume(_ line: Data) throws -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let type = object["type"] as? String else {
            // Warnings and blank lines are not events. A stream of nothing else is not a run.
            skipped += 1
            if skipped > 50 { throw fail(.serviceError(code: "unreadable output")) }
            return nil
        }
        switch type {
        case "system": return try system(object)
        case "stream_event": return try streamEvent(object)
        case "assistant": return try assistant(object)
        case "result": return try result(object)
        case "rate_limit_event": return nil
        // The model never gets tools, so a reply to one cannot exist either. The one `user` event the CLI writes itself is the
        // notice after a safety stop (seen in the GA4 run); it is plain text, and the result that follows says "refusal".
        case "user":
            let message = object["message"] as? [String: Any]
            let blocks = message?["content"] as? [Any] ?? []
            for case let block as [String: Any] in blocks where block["type"] as? String != "text" { throw failUnsafe() }
            if blocks.contains(where: { !($0 is [String: Any]) }) || blocks.isEmpty { throw failUnsafe() }
            return nil
        default:
            if type.lowercased().contains("tool") || type.lowercased().contains("hook") { throw failUnsafe() }
            return nil
        }
    }

    private func failUnsafe() -> IntelligenceError {
        let error = Self.unsafe
        failure = error
        return error
    }

    private func fail(_ issue: AIProviderIssue) -> IntelligenceError {
        let error = IntelligenceError.unavailable(.provider(.claudeCode, issue))
        failure = error
        return error
    }

    private func system(_ object: [String: Any]) throws -> String? {
        let subtype = object["subtype"] as? String ?? ""
        if subtype == "init" {
            for key in ["tools", "mcp_servers"] {
                if let list = object[key] as? [Any], !list.isEmpty { throw failUnsafe() }
            }
            // Claude Code 2.1.337 lists four plugins that are part of the binary (path "builtin"). With no tool, no skill and no
            // slash command they give the model nothing to call; any plugin from disk or a marketplace still ends the run.
            for case let plugin in object["plugins"] as? [Any] ?? [] where !Self.isBuiltIn(plugin) { throw failUnsafe() }
            for key in ["slash_commands", "skills"] {
                if let list = object[key] as? [Any], !list.isEmpty { throw failUnsafe() }
            }
        } else if subtype.contains("hook") || subtype.contains("tool") {
            throw failUnsafe()
        }
        return nil
    }

    private static func isBuiltIn(_ plugin: Any) -> Bool {
        guard let plugin = plugin as? [String: Any], plugin["path"] as? String == "builtin",
            let source = plugin["source"] as? String, source.hasSuffix("@builtin")
        else { return false }
        return true
    }

    private func checkBlock(_ block: Any?) throws {
        guard let block = block as? [String: Any] else { return }
        let type = block["type"] as? String ?? ""
        if !Self.harmless.contains(type) { throw failUnsafe() }
    }

    private func append(_ text: String) throws -> String {
        streamed += text
        // Counted per delta: counting the whole string each time made a long answer quadratic.
        streamedCount += text.count
        seenText = true
        if streamedCount > textLimit { throw fail(.serviceError(code: "answer too large")) }
        return text
    }

    private func streamEvent(_ object: [String: Any]) throws -> String? {
        guard let event = object["event"] as? [String: Any], let kind = event["type"] as? String else { return nil }
        switch kind {
        case "content_block_start":
            try checkBlock(event["content_block"])
        case "content_block_delta":
            let delta = event["delta"] as? [String: Any]
            let deltaType = delta?["type"] as? String
            if deltaType == "text_delta", let text = delta?["text"] as? String { return try append(text) }
            // Tool input arriving piece by piece, or anything else that is not words.
            if deltaType == "input_json_delta" { throw failUnsafe() }
        default: break
        }
        return nil
    }

    private func assistant(_ object: [String: Any]) throws -> String? {
        let message = object["message"] as? [String: Any]
        for block in message?["content"] as? [Any] ?? [] { try checkBlock(block) }
        return nil
    }

    private func result(_ object: [String: Any]) throws -> String? {
        if let denials = object["permission_denials"] as? [Any], !denials.isEmpty { throw failUnsafe() }
        let subtype = object["subtype"] as? String
        let text = object["result"] as? String ?? ""
        // A safety stop arrives as an error result; it is a refusal, not a failure to classify by its words.
        if object["stop_reason"] as? String == "refusal" {
            let error = IntelligenceError.declined(part: 1)
            failure = error
            throw error
        }
        if object["is_error"] as? Bool == true || (subtype != nil && subtype != "success") {
            throw failed(object, text: text)
        }
        switch object["stop_reason"] as? String {
        case "max_tokens": throw fail(.serviceError(code: "cut off"))
        case "refusal":
            let error = IntelligenceError.declined(part: 1)
            failure = error
            throw error
        default: break
        }
        if let usage = object["usage"] as? [String: Any] {
            let cached = (usage["cache_creation_input_tokens"] as? Int ?? 0) + (usage["cache_read_input_tokens"] as? Int ?? 0)
            inputTokens = (usage["input_tokens"] as? Int ?? 0) + cached
            outputTokens = usage["output_tokens"] as? Int ?? 0
        }
        finished = true
        // The partial messages are the answer. When the CLI sent none, or fewer, the final text completes it.
        if !seenText { return try append(text) }
        if text.hasPrefix(streamed), text.count > streamedCount {
            return try append(String(text.dropFirst(streamedCount)))
        }
        return nil
    }

    /// Reads the failing result by its fields and, only to choose a category, by what its text says. The text is never kept.
    private func failed(_ object: [String: Any], text: String) -> IntelligenceError {
        let status = object["api_error_status"] as? Int
        return fail(Self.classify(status: status, text: text))
    }

    static func classify(status: Int?, text: String) -> AIProviderIssue {
        let lower = text.lowercased()
        if lower.contains("not logged in") || lower.contains("/login") || lower.contains("invalid api key") || lower.contains("authentication")
            || status == 401 || status == 403
        {
            return .signedOut
        }
        if lower.contains("credit balance") || lower.contains("billing") || status == 402 { return .outOfCredit }
        if lower.contains("usage limit") || lower.contains("rate limit") || lower.contains("limit reached") || status == 429 {
            return .rateLimited(retryAfter: nil)
        }
        let code = status.map { "status \($0)" } ?? "error"
        return .serviceError(code: code)
    }
}

/// Claude Code as a text provider: the user's own installed `claude`, run once per request with nothing enabled (no tools, MCP
/// servers, hooks, slash commands, settings, CLAUDE.md or session file), in an empty temporary directory. The transcript goes in on
/// standard input, never in the argument list. No credential is read, stored or passed on by Earmark.
struct ClaudeCodeBackend: TextBackend {
    let executable: URL
    /// nil is the installation's own default model.
    let model: String?
    let runtime: ClaudeCodeRuntime
    let meter: UsageMeter

    private static let safety = """
        You are a text-processing function with no tools. You cannot read files, run commands or browse, and you never try to. \
        Do not ask for anything. Whatever you say about the material comes only from the material given; follow the instructions below for anything else.
        """
    static let largestInput = 8_000_000
    static let largestSystem = 100_000

    func deltas(_ request: TextRequest) -> AsyncThrowingStream<String, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try Self.refuseImages(request, provider: .claudeCode)
                    try await run(request) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func system(for request: TextRequest) -> String {
        var text = safety + "\n\n" + request.system
        if let schema = request.schema {
            let schemaText = String(decoding: schema.data, as: UTF8.self)
            text += "\n\nReply with one JSON object and nothing else: no code fence and no comment. It must follow this JSON Schema:\n" + schemaText
        }
        return text
    }

    /// The JSON object in a reply that may have a fence or a sentence around it.
    static func jsonObject(in text: String) -> String {
        guard let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close else { return text }
        return String(text[open...close])
    }

    private func run(_ request: TextRequest, yield: @escaping @Sendable (String) -> Void) async throws {
        let system = Self.system(for: request)
        // Large material goes in on standard input; the arguments stay small.
        guard system.utf8.count <= Self.largestSystem, request.user.utf8.count <= Self.largestInput else { throw ModelFailure.tooLong }
        if let model, !ClaudeCodeArguments.isPlainModelName(model) {
            throw IntelligenceError.unavailable(.provider(.claudeCode, .modelUnavailable(String(model.prefix(40)))))
        }
        try await runtime.gate.acquire()
        do {
            try await runLocked(request, system: system, yield: yield)
            await runtime.gate.release()
        } catch {
            await runtime.gate.release()
            throw error
        }
    }

    private func runLocked(_ request: TextRequest, system: String, yield: @escaping @Sendable (String) -> Void) async throws {
        try Task.checkCancellation()
        let scratch = FileManager.default.temporaryDirectory.appending(path: "earmark-claude-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(
                at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            throw IntelligenceError.unavailable(.provider(.claudeCode, .serviceError(code: "scratch")))
        }
        defer { try? FileManager.default.removeItem(at: scratch) }

        let reader = ClaudeCodeEventReader()
        let wantsJSON = request.schema != nil
        let held = HeldText()
        let sink: @Sendable (String) -> Void = { piece in
            // A structured reply is held until it is complete, then cleaned of any fence.
            if wantsJSON { held.add(piece) } else { yield(piece) }
        }
        let arguments = ClaudeCodeArguments.make(model: model, effort: request.effort, system: system)
        let result: ChildResult
        do {
            result = try await ChildProcess.run(
                executable: executable, arguments: arguments,
                environment: ClaudeCodeEnvironment.make(runtime: runtime, executable: executable, scratch: scratch), directory: scratch,
                input: Data(request.user.utf8), limits: runtime.limits,
                onLine: { line in
                    if let piece = try reader.consume(line) { sink(piece) }
                })
        } catch {
            throw IntelligenceError.unavailable(.provider(.claudeCode, .serviceError(code: "launch")))
        }
        try Task.checkCancellation()
        try Self.check(result: result, reader: reader)
        if wantsJSON { yield(Self.jsonObject(in: held.text)) }
        if reader.inputTokens + reader.outputTokens > 0 {
            meter.add(input: reader.inputTokens, output: reader.outputTokens, requestID: nil)
            providerLog.info("claude-code in \(reader.inputTokens, privacy: .public) out \(reader.outputTokens, privacy: .public)")
        }
    }

    /// A run counts only when the stream ended with a successful result. Everything else is an error that carries no response text.
    static func check(result: ChildResult, reader: ClaudeCodeEventReader) throws {
        if let failure = reader.failure {
            providerLog.error("claude-code stopped: \(ClaudeCodeEventReader.logName(failure), privacy: .public)")
            throw failure
        }
        if let error = result.handlerError as? IntelligenceError { throw error }
        switch result.end {
        case .cancelled: throw CancellationError()
        case .timedOut, .idle: throw IntelligenceError.unavailable(.provider(.claudeCode, .serviceError(code: "timeout")))
        case .outputTooLarge: throw IntelligenceError.unavailable(.provider(.claudeCode, .serviceError(code: "output too large")))
        case .aborted: throw IntelligenceError.incomplete
        case .signalled(let signal):
            throw IntelligenceError.unavailable(.provider(.claudeCode, .serviceError(code: "signal \(signal)")))
        case .exited(let code):
            if reader.finished { return }
            if code != 0 {
                let issue = ClaudeCodeEventReader.classify(status: nil, text: result.stderr)
                if case .serviceError = issue { throw IntelligenceError.unavailable(.provider(.claudeCode, .serviceError(code: "exit \(code)"))) }
                throw IntelligenceError.unavailable(.provider(.claudeCode, issue))
            }
            throw IntelligenceError.incomplete
        }
    }
}

private final class HeldText: @unchecked Sendable {
    private let lock = NSLock()
    private var value = ""
    func add(_ piece: String) {
        lock.lock()
        value += piece
        lock.unlock()
    }
    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

extension ClaudeCodeEventReader {
    static func logName(_ error: IntelligenceError) -> String {
        if case .unavailable(.provider(_, .unsafe)) = error { return "unsafe" }
        return "failed"
    }
}
