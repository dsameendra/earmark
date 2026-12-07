import AppCore
import Foundation

/// Where Earmark looks for the user's own Codex, how long it lets it run and the oldest version it accepts. Earmark never
/// installs, updates, modifies or signs in to it, and never reads its credential file.
public struct CodexRuntime: Sendable {
    let home: URL
    let searchFolders: [URL]
    let shellLookup: @Sendable (URL) async -> URL?
    let limits: ChildLimits
    let probeLimits: ChildLimits
    let minimumVersion: String
    let gate: ClaudeCodeRunGate
    let sandbox: CodexSandboxMode

    /// The version whose flags were read from `--help` and `features list` (0.171.0, 2026-12-06). Older ones are not assumed to
    /// have them.
    static let oldestSupported = "0.171.0"

    init(
        home: URL, searchFolders: [URL], shellLookup: @escaping @Sendable (URL) async -> URL?, limits: ChildLimits,
        probeLimits: ChildLimits = .probe, minimumVersion: String = CodexRuntime.oldestSupported,
        gate: ClaudeCodeRunGate = ClaudeCodeRunGate(), sandbox: CodexSandboxMode = .system
    ) {
        self.home = home
        self.searchFolders = searchFolders
        self.shellLookup = shellLookup
        self.limits = limits
        self.probeLimits = probeLimits
        self.minimumVersion = minimumVersion
        self.gate = gate
        self.sandbox = sandbox
    }

    public static let standard: CodexRuntime = {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let folders = [
            home.appending(path: ".local/bin"), home.appending(path: ".codex/packages/standalone/current/bin"),
            URL(filePath: "/opt/homebrew/bin"), URL(filePath: "/usr/local/bin"), home.appending(path: ".npm-global/bin"),
            home.appending(path: ".bun/bin"), home.appending(path: ".volta/bin"),
        ]
        // Answers arrive whole, so a long silence is normal while it thinks.
        let limits = ChildLimits(
            overall: .seconds(900), idle: .seconds(300), stdoutBytes: 64_000_000, lineBytes: 8_000_000, stderrBytes: 65_536)
        return CodexRuntime(
            home: home, searchFolders: folders, shellLookup: { await ClaudeCodeLocator.loginShellLookup(name: "codex", home: $0) },
            limits: limits)
    }()
}

/// What was found out about the installation without sending any prompt.
struct CodexFacts: Sendable, Equatable {
    var url: URL
    var version: String
    var account: AIProviderStatus.Account
}

enum CodexProbeOutcome: Sendable, Equatable {
    case found(CodexFacts)
    case failed(AIProviderIssue)
}

/// The environment of a run: built from nothing. No API key, token, base URL, proxy or `CODEX_*` variable of the user's is passed
/// on. `HOME` is the real one because Codex finds its own sign-in under it (Earmark never opens that file).
enum CodexEnvironment {
    /// `codexHome` is set only for the feature check: `features list` has no `--ignore-user-config`, so it reads a Codex home that
    /// holds no `config.toml`, which is what a run sees with that flag. Auth is not needed to list features.
    static func make(runtime: CodexRuntime, executable: URL, scratch: URL, codexHome: URL? = nil) -> [String: String] {
        let folders = [executable.deletingLastPathComponent().path, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var seen = Set<String>()
        let path = folders.filter { seen.insert($0).inserted }.joined(separator: ":")
        var environment = [
            "HOME": runtime.home.path, "USER": NSUserName(), "LOGNAME": NSUserName(), "PATH": path, "TMPDIR": scratch.path + "/",
            "LANG": "en_US.UTF-8", "TERM": "dumb", "NO_COLOR": "1",
        ]
        if let codexHome { environment["CODEX_HOME"] = codexHome.path }
        return environment
    }
}

/// The command lines. Every flag and feature name was read from `codex --help`, `codex exec --help` and `codex features list`
/// (0.171.0). Nothing here grants anything.
///
/// **What flags cannot do** (and what the sandbox does instead, `CodexSandbox`). In 0.171.0 `--disable unified_exec` (the command-running tool) does not turn it off: `codex --disable
/// unified_exec features list` still reports it on. A run is therefore allowed only when `features list`, read with these same
/// flags, shows every feature in `mustBeOff` off (see `CodexProbe.lockdownHolds`). Until then Codex is `unsafe` and stays out of
/// `AIFeatures.releaseDefaults` (plan section 11, GA5).
enum CodexArguments {
    /// Features that let the model act, read, browse, call other programs or keep anything. All are passed to `--disable`.
    static let disabled: [String] = [
        "shell_tool", "unified_exec", "unified_exec_tty", "shell_snapshot", "apps", "plugins", "remote_plugin", "plugin_sharing",
        "hooks", "memories", "browser_use", "browser_use_external", "browser_use_full_cdp_access", "browser_annotation_api",
        "computer_use", "view_image", "image_generation", "in_app_browser", "in_app_chat", "in_app_local_automation", "in_app_voice",
        "in_app_dictation", "multi_agent", "goals", "sleep_tool", "skill_search", "skill_mcp_dependency_install", "tool_suggest",
        "code_mode_host", "code_mode_host_grpc", "daemon_auto_start", "guardian_approval", "workspace_dependencies",
    ]

    /// The subset whose being on after `--disable` means a tool can exist, so the run must not start.
    static let mustBeOff: Set<String> = [
        "shell_tool", "unified_exec", "apps", "plugins", "remote_plugin", "hooks", "memories", "browser_use", "computer_use",
        "view_image", "image_generation", "multi_agent", "goals", "skill_search", "tool_suggest", "code_mode_host", "daemon_auto_start",
    ]

    /// Features that may stay on only inside the sandbox profile (see `CodexSandbox`): the command tool. `shell_tool` is not here:
    /// it does turn off.
    static let containedBySandbox: Set<String> = ["unified_exec"]

    /// Configuration passed with `-c`. Keys not confirmed by `--help` are listed in the plan as GA5 items.
    static func configuration(effort: TextRequest.Effort?) -> [String] {
        var values = [
            #"approval_policy="never""#, #"web_search="disabled""#, #"shell_environment_policy.inherit="none""#,
            "project_doc_max_bytes=0", #"history.persistence="none""#, "analytics.enabled=false", "include_apply_patch_tool=false",
            "check_for_update_on_startup=false",
        ]
        if let effort { values.append("model_reasoning_effort=\"\(effort.rawValue)\"") }
        return values
    }

    /// The flags every Codex command Earmark runs carries (the status check of the features too).
    static func lockdown(effort: TextRequest.Effort?) -> [String] {
        var flags = ["--no-daemon"]
        for name in disabled { flags += ["--disable", name] }
        for value in configuration(effort: effort) { flags += ["-c", value] }
        return flags
    }

    /// Flags that must never appear in a run, whatever else changes. The gate test checks the real argument list against this.
    static let forbidden: Set<String> = [
        "--trust", "--dangerously-bypass-approvals-and-sandbox", "--dangerously-bypass-hook-trust", "--add-dir", "--worktree",
        "--search", "--approve-for-me", "--enable", "-i", "--image", "--oss", "--local-provider", "-p", "--profile", "--remote",
        "--remote-auth-token-env", "--cyber-access-program", "-o", "--output-last-message", "--output-schema", "resume", "fork",
        "review", "--full-auto", "-a", "--ask-for-approval", "--thread-source",
    ]

    /// `model` is nil for the installation's own default. `scratch` is the empty working directory.
    static func make(model: String?, effort: TextRequest.Effort, scratch: URL) -> [String] {
        var arguments = lockdown(effort: effort)
        arguments += [
            "exec", "-", "--json", "--ephemeral", "--sandbox", "read-only", "--skip-git-repo-check", "-C", scratch.path,
            "--ignore-user-config", "--ignore-rules", "--color", "never",
        ]
        if let model { arguments += ["-m", model] }
        return arguments
    }

    /// `codex features list` read with the lockdown flags: what a run would really have on.
    static func featureCheck() -> [String] { lockdown(effort: nil) + ["features", "list"] }

    static func isPlainModelName(_ name: String) -> Bool { ClaudeCodeArguments.isPlainModelName(name) }
}

/// Finds the installation and reads its version, sign-in method and effective features. Runs only `--version`, `login status` and
/// `features list`; none sends a prompt. A status line may hold a masked key, so it is read for the method and dropped.
enum CodexProbe {
    static func locate(chosen: String?, runtime: CodexRuntime) async -> URL? {
        await ClaudeCodeLocator.locate(
            name: "codex", chosen: chosen, folders: runtime.searchFolders, home: runtime.home, shellLookup: runtime.shellLookup)
    }

    private static func run(_ arguments: [String], url: URL, runtime: CodexRuntime, launch: CodexLaunch) async -> (ChildResult, [String])? {
        let lines = LineCollector()
        guard
            let result = try? await ChildProcess.run(
                executable: launch.executable, arguments: launch.arguments(arguments), environment: launch.environment,
                directory: launch.work, input: Data(), limits: runtime.probeLimits, onLine: { lines.add($0) })
        else { return nil }
        return (result, lines.lines)
    }

    /// `--version`, `login status` and `features list` all run inside the same sandbox as a real run, so that what is reported
    /// (the sign-in in particular) is what a run would see. With the sandbox, the one feature the flags cannot switch off
    /// (`unified_exec`) is accepted only after `CodexSandboxSelfTest` has shown the profile holds.
    static func inspect(chosen: String?, runtime: CodexRuntime) async -> CodexProbeOutcome {
        guard let url = await locate(chosen: chosen, runtime: runtime) else { return .failed(.notInstalled) }
        let sandboxed = runtime.sandbox != .none
        if sandboxed {
            guard await CodexSandboxSelfTest.passes(runtime: runtime, executable: url) else { return .failed(.unsafe) }
        }
        guard let plain = CodexLaunch.make(runtime: runtime, executable: url, auth: true) else {
            return .failed(sandboxed ? .unsafe : .serviceError(code: "scratch"))
        }
        defer { plain.remove() }

        guard let (versionRun, versionLines) = await run(["--version"], url: url, runtime: runtime, launch: plain),
            versionRun.end == .exited(0), let first = versionLines.first(where: { !$0.isEmpty }),
            let version = ClaudeCodeVersion.parse(first)
        else { return .failed(.serviceError(code: "version")) }
        guard ClaudeCodeVersion.isAtLeast(version, runtime.minimumVersion) else { return .failed(.unsupportedVersion(found: version)) }

        guard let (statusRun, statusLines) = await run(["login", "status"], url: url, runtime: runtime, launch: plain) else {
            return .failed(.serviceError(code: "status"))
        }
        // The line is printed on standard output or error; read both, keep neither. Inside the sandbox an unreadable sign-in
        // (a key-chain sign-in, an unreadable file) is reported as signed out.
        let account: AIProviderStatus.Account
        switch parseStatus(statusLines + [statusRun.stderr], exit: statusRun.end) {
        case .signedOut: return .failed(.signedOut)
        case .signedIn(let found): account = found
        case .unreadable: return .failed(.serviceError(code: "status"))
        }

        // The run passes --ignore-user-config; `features list` cannot, so it reads an empty Codex home instead (same effect).
        guard let clean = CodexLaunch.make(runtime: runtime, executable: url, auth: false) else {
            return .failed(sandboxed ? .unsafe : .serviceError(code: "scratch"))
        }
        defer { clean.remove() }
        guard
            let (featureRun, featureLines) = await run(CodexArguments.featureCheck(), url: url, runtime: runtime, launch: clean),
            featureRun.end == .exited(0)
        else { return .failed(.serviceError(code: "features")) }
        guard lockdownHolds(featureLines, sandboxed: sandboxed) else { return .failed(.unsafe) }
        return .found(CodexFacts(url: url, version: version, account: account))
    }

    enum Status: Equatable {
        case signedIn(AIProviderStatus.Account)
        case signedOut
        case unreadable
    }

    /// "Logged in using ChatGPT" or "... an API key" (the latter may carry a masked key: never kept). A non-zero exit is signed
    /// out. Confirmed by the owner's live check (plan GA5, step 2).
    static func parseStatus(_ output: [String], exit: ChildEnd) -> Status {
        let text = output.joined(separator: " ").lowercased()
        if text.contains("not logged in") { return .signedOut }
        guard case .exited(let code) = exit else { return .unreadable }
        if code != 0 { return .signedOut }
        guard text.contains("logged in") else { return .unreadable }
        if text.contains("chatgpt") { return .signedIn(.subscription) }
        if text.contains("api key") || text.contains("api-key") { return .signedIn(.apiKey) }
        return .signedIn(.unknown)
    }

    /// Reads `name  stage  true|false` lines. True only when every `mustBeOff` feature is listed and reads false: a feature that
    /// is missing (renamed in a newer version) is not assumed off.
    ///
    /// `sandboxed` (the profile has just passed its self-test) excuses `containedBySandbox` only: those features give the model a
    /// command tool, and every program that tool could start is refused by the profile. Anything else still on stops the run.
    static func lockdownHolds(_ lines: [String], sandboxed: Bool = false) -> Bool {
        var state: [String: Bool] = [:]
        for line in lines {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 3, let value = parts.last.flatMap({ Bool($0) }) else { continue }
            state[parts[0]] = value
        }
        for name in CodexArguments.mustBeOff where state[name] != false {
            if sandboxed, CodexArguments.containedBySandbox.contains(name), state[name] == true { continue }
            return false
        }
        return true
    }
}
