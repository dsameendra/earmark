import AppCore
import Foundation

/// One run of the user's `claude` at a time. A request that is waiting for its turn leaves the queue the moment it is cancelled.
actor ClaudeCodeRunGate {
    private var busy = false
    private var nextTicket = 0
    private var waiters: [(ticket: Int, continuation: CheckedContinuation<Void, any Error>)] = []

    func acquire() async throws {
        try Task.checkCancellation()
        if !busy {
            busy = true
            return
        }
        let ticket = nextTicket
        nextTicket += 1
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append((ticket, continuation))
                }
            }
        } onCancel: {
            Task { await self.leave(ticket) }
        }
    }

    private func leave(_ ticket: Int) {
        guard let index = waiters.firstIndex(where: { $0.ticket == ticket }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }

    /// How many requests wait behind the running one.
    var queued: Int { waiters.count }
}

/// Where Earmark looks for the user's own Claude Code, how long it lets it run and the oldest version it accepts. Earmark never
/// installs, updates, modifies or signs in to it.
public struct ClaudeCodeRuntime: Sendable {
    let home: URL
    /// Folders checked in order when the user has not chosen a path. A Finder-launched app has launchd's short PATH, so the
    /// shell's is not available here.
    let searchFolders: [URL]
    /// The path a login shell finds, when the fixed folders do not have it.
    let shellLookup: @Sendable (URL) async -> URL?
    let limits: ChildLimits
    let probeLimits: ChildLimits
    let minimumVersion: String
    let gate: ClaudeCodeRunGate

    /// The oldest version whose flags were read from `--help` (2.1.336, 2026-12-05). Older ones are not assumed to have them.
    static let oldestSupported = "2.1.336"

    init(
        home: URL, searchFolders: [URL], shellLookup: @escaping @Sendable (URL) async -> URL?, limits: ChildLimits,
        probeLimits: ChildLimits = .probe, minimumVersion: String = ClaudeCodeRuntime.oldestSupported,
        gate: ClaudeCodeRunGate = ClaudeCodeRunGate()
    ) {
        self.home = home
        self.searchFolders = searchFolders
        self.shellLookup = shellLookup
        self.limits = limits
        self.probeLimits = probeLimits
        self.minimumVersion = minimumVersion
        self.gate = gate
    }

    public static let standard: ClaudeCodeRuntime = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let folders = [
            home.appending(path: ".local/bin"), home.appending(path: ".claude/local"), URL(filePath: "/opt/homebrew/bin"),
            URL(filePath: "/usr/local/bin"), home.appending(path: ".npm-global/bin"), home.appending(path: ".bun/bin"),
            home.appending(path: ".volta/bin"),
        ]
        // Ten minutes in all, and a stop if it says nothing for two.
        let limits = ChildLimits(
            overall: .seconds(600), idle: .seconds(120), stdoutBytes: 64_000_000, lineBytes: 8_000_000, stderrBytes: 65_536)
        return ClaudeCodeRuntime(home: home, searchFolders: folders, shellLookup: ClaudeCodeLocator.loginShellLookup, limits: limits)
    }()
}

/// What was found out about the installation, without sending any prompt.
struct ClaudeCodeFacts: Sendable, Equatable {
    var url: URL
    var version: String
    var account: AIProviderStatus.Account
}

enum ProbeOutcome: Sendable, Equatable {
    case found(ClaudeCodeFacts)
    case failed(AIProviderIssue)
}

enum ClaudeCodeLocator {
    private static func usable(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: url.path)
    }

    /// The user's choice if there is one (and nothing else then), else the first fixed folder with a `claude`, else the login
    /// shell's answer. Never cached: a versioned install moves its link when it updates.
    static func locate(chosen: String?, runtime: ClaudeCodeRuntime) async -> URL? {
        await locate(
            name: "claude", chosen: chosen, folders: runtime.searchFolders, home: runtime.home, shellLookup: runtime.shellLookup)
    }

    /// The same search for any command-line tool (Codex uses it too).
    static func locate(
        name: String, chosen: String?, folders: [URL], home: URL, shellLookup: @Sendable (URL) async -> URL?
    ) async -> URL? {
        if let chosen, !chosen.isEmpty {
            let url = URL(filePath: chosen)
            return usable(url) ? url : nil
        }
        for folder in folders {
            let url = folder.appending(path: name)
            if usable(url) { return url }
        }
        if let found = await shellLookup(home), usable(found) { return found }
        return nil
    }

    /// Asks the login shell where `claude` is (`command -v`), because a user's PATH is built in their shell profile. It runs the
    /// user's own profile and nothing of Earmark's.
    @Sendable static func loginShellLookup(_ home: URL) async -> URL? { await loginShellLookup(name: "claude", home: home) }

    static func loginShellLookup(name: String, home: URL) async -> URL? {
        guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        let folder = FileManager.default.temporaryDirectory.appending(path: "earmark-lookup-\(UUID().uuidString)")
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = LineCollector()
        let environment = [
            "HOME": home.path, "USER": NSUserName(), "TERM": "dumb", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        ]
        let result = try? await ChildProcess.run(
            executable: URL(filePath: "/bin/zsh"), arguments: ["-l", "-c", "command -v \(name)"], environment: environment,
            directory: folder, input: Data(),
            limits: ChildLimits(overall: .seconds(5), idle: .seconds(5), stdoutBytes: 65_536, lineBytes: 65_536, stderrBytes: 4096),
            onLine: { output.add($0) })
        guard let result, result.end == .exited(0) else { return nil }
        // A profile may print things first; the answer is the last line, and it must be a path.
        guard let last = output.lines.last(where: { !$0.isEmpty }), last.hasPrefix("/") else { return nil }
        return URL(filePath: last)
    }
}

final class LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func add(_ line: Data) {
        lock.lock()
        stored.append(String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        lock.unlock()
    }
    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// The environment a run gets: built from nothing. No API key, token, base URL, proxy or anything else from the user's
/// environment is passed on; Claude Code finds its own sign-in as it normally does.
enum ClaudeCodeEnvironment {
    static func make(runtime: ClaudeCodeRuntime, executable: URL, scratch: URL) -> [String: String] {
        let folders = [executable.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        let path = folders.filter { seen.insert($0).inserted }.joined(separator: ":")
        return [
            "HOME": runtime.home.path, "USER": NSUserName(), "LOGNAME": NSUserName(), "PATH": path, "TMPDIR": scratch.path + "/",
            "LANG": "en_US.UTF-8", "TERM": "dumb", "NO_COLOR": "1",
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "DISABLE_TELEMETRY": "1", "DISABLE_ERROR_REPORTING": "1",
        ]
    }
}

/// The command line of a run. Every flag was read from `claude --help` (2.1.336); none grants anything.
enum ClaudeCodeArguments {
    /// Flags that must never appear in a run, whatever else changes. The gate test checks the real argument list against this.
    static let forbidden: Set<String> = [
        "--allowedTools", "--allowed-tools", "--dangerously-skip-permissions", "--allow-dangerously-skip-permissions", "--bare",
        "--mcp-config", "--add-dir", "--plugin-dir", "--plugin-url", "--agents", "--agent", "--settings", "--file", "--resume", "-r",
        "--continue", "-c", "--chrome", "--ide", "--worktree", "-w", "--betas", "--fallback-model", "--include-hook-events",
        "--json-schema", "--input-format", "--session-id", "--fork-session", "--from-pr", "--teleport", "--cloud", "--remote-control",
        "--bg", "--background", "--debug", "-d", "--debug-file", "--brief", "--max-budget-usd",
    ]

    /// `model` is nil for the installation's own default.
    static func make(model: String?, effort: TextRequest.Effort, system: String) -> [String] {
        var arguments = [
            "-p", "--safe-mode", "--tools", "", "--strict-mcp-config", "--setting-sources", "", "--disable-slash-commands",
            "--no-session-persistence", "--no-chrome", "--permission-mode", "dontAsk", "--permission-prompts", "none",
            "--system-prompt", system, "--effort", effort.rawValue, "--output-format", "stream-json", "--verbose",
            "--include-partial-messages",
        ]
        if let model { arguments += ["--model", model] }
        return arguments
    }

    /// A model name goes into the argument list, so only plain names pass.
    static func isPlainModelName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 80 && !name.hasPrefix("-")
            && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || ".-_[]:".unicodeScalars.contains($0) }
    }
}

enum ClaudeCodeVersion {
    /// "2.1.336 (Claude Code)" gives "2.1.336".
    static func parse(_ line: String) -> String? {
        guard let range = line.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression) else { return nil }
        return String(line[range])
    }

    static func isAtLeast(_ found: String, _ minimum: String) -> Bool {
        let a = found.split(separator: ".").compactMap { Int($0) }
        let b = minimum.split(separator: ".").compactMap { Int($0) }
        for index in 0..<max(a.count, b.count) {
            let left = index < a.count ? a[index] : 0
            let right = index < b.count ? b[index] : 0
            if left != right { return left > right }
        }
        return true
    }
}

/// Finds the installation and reads its version and sign-in method. Runs only `--version` and `auth status --json`; neither sends a
/// prompt. Of the status it reads only whether a login exists and which method: never an e-mail address, organisation or token.
enum ClaudeCodeProbe {
    static func locate(chosen: String?, runtime: ClaudeCodeRuntime) async -> URL? {
        await ClaudeCodeLocator.locate(chosen: chosen, runtime: runtime)
    }

    static func inspect(chosen: String?, runtime: ClaudeCodeRuntime) async -> ProbeOutcome {
        guard let url = await locate(chosen: chosen, runtime: runtime) else { return .failed(.notInstalled) }
        let folder = FileManager.default.temporaryDirectory.appending(path: "earmark-claude-\(UUID().uuidString)")
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)) != nil else {
            return .failed(.serviceError(code: "scratch"))
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        let environment = ClaudeCodeEnvironment.make(runtime: runtime, executable: url, scratch: folder)

        let versionLines = LineCollector()
        let versionRun = try? await ChildProcess.run(
            executable: url, arguments: ["--version"], environment: environment, directory: folder, input: Data(),
            limits: runtime.probeLimits, onLine: { versionLines.add($0) })
        guard let versionRun, versionRun.end == .exited(0), let first = versionLines.lines.first(where: { !$0.isEmpty }),
            let version = ClaudeCodeVersion.parse(first)
        else { return .failed(.serviceError(code: "version")) }
        guard ClaudeCodeVersion.isAtLeast(version, runtime.minimumVersion) else { return .failed(.unsupportedVersion(found: version)) }

        let statusLines = LineCollector()
        let statusRun = try? await ChildProcess.run(
            executable: url, arguments: ["auth", "status", "--json"], environment: environment, directory: folder, input: Data(),
            limits: runtime.probeLimits, onLine: { statusLines.add($0) })
        guard let statusRun else { return .failed(.serviceError(code: "status")) }
        let parsed = parseStatus(statusLines.lines.joined(separator: "\n"))
        switch (parsed, statusRun.end) {
        case (.some(let status), _) where !status.loggedIn: return .failed(.signedOut)
        case (.some(let status), _): return .found(ClaudeCodeFacts(url: url, version: version, account: status.account))
        // Nothing readable and a failing exit: signed out is the likely reason. Confirmed by the owner's live check (plan GA4).
        case (nil, .exited(let code)) where code != 0: return .failed(.signedOut)
        default: return .failed(.serviceError(code: "status"))
        }
    }

    struct Status: Equatable {
        var loggedIn: Bool
        var account: AIProviderStatus.Account
    }

    static func parseStatus(_ text: String) -> Status? {
        guard let data = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let loggedIn = object["loggedIn"] as? Bool
        else { return nil }
        let method = object["authMethod"] as? String
        let provider = object["apiProvider"] as? String
        var account = AIProviderStatus.Account.unknown
        if provider == nil || provider == "firstParty" {
            if method == "claude.ai" { account = .subscription }
            if method == "api_key" || method == "apiKey" || method == "api-key" { account = .apiKey }
        }
        return Status(loggedIn: loggedIn, account: account)
    }
}
