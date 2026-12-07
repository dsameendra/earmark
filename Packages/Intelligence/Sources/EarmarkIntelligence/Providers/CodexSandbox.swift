import Darwin
import Foundation

/// How a Codex command is started. Every real run goes through `.seatbelt`; `.none` exists so unit tests can run a fake script
/// and is never used by `CodexRuntime.standard`.
enum CodexSandboxMode: Sendable, Equatable {
    /// `/usr/bin/sandbox-exec -f <generated profile> <codex>`.
    case seatbelt(URL)
    case none

    static let system = CodexSandboxMode.seatbelt(URL(filePath: "/usr/bin/sandbox-exec"))
}

/// The macOS sandbox profile Earmark wraps around `codex`.
///
/// **What it proves.** Codex has a command tool that no flag can switch off (`unified_exec` stays on in 0.171.0). Earmark therefore
/// runs `codex` inside a deny-by-default Seatbelt profile that allows only: executing the one `codex` binary (so a shell, `cat`,
/// `curl` or any other program cannot start), reading the system libraries it links, its own install folder and the single file
/// `~/.codex/auth.json` (the sign-in, read only), reading and writing one private temporary folder (the empty working directory, a
/// private `CODEX_HOME` and `TMPDIR`), and outbound TCP on port 443 (Seatbelt cannot filter by host name). It denies reading the
/// rest of the home folder (`~/.ssh`, Documents, Desktop, Library, the rest of `~/.codex` including `AGENTS.md` and its
/// sessions), writing anywhere else, and even looking up the names of files outside the few paths listed.
///
/// A probe proves this on every status check (`selfTest`) with a control that runs `/bin/cat` and `/usr/bin/touch` under the same
/// profile; Codex is refused if the profile does not hold.
enum CodexSandbox {
    /// Paths that go into a profile string: nothing that could close the quote or add a rule.
    static func isSafe(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.isEmpty else { return false }
        return !path.unicodeScalars.contains { $0 == "\"" || $0 == "\\" || $0 == "(" || $0 == ")" || $0.value < 0x20 || $0.value == 0x7F }
    }

    /// The path with every symlink resolved, as Seatbelt matches it (`/var/folders/...` is `/private/var/folders/...`).
    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Every folder above `path`, root first, for the name lookups the system makes on the way.
    static func ancestors(of path: String) -> [String] {
        var result = ["/"]
        var current = ""
        for part in path.split(separator: "/").dropLast() {
            current += "/" + part
            result.append(current)
        }
        return result
    }

    /// A Mach-O executable (thin or universal). A script (an npm shim) needs `node` and a shell, which the profile does not allow.
    static func isMachO(_ path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4), head.count == 4 else { return false }
        let magic = head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        return [0xFEED_FACF, 0xCFFA_EDFE, 0xCAFE_BABE, 0xBEBA_FECA].contains(magic)
    }

    struct Paths: Equatable {
        /// Real path of the `codex` binary.
        var binary: String
        /// Real path of the private root folder (holds `work`, `home`, `tmp`).
        var root: String
        /// Real path of the real `~/.codex/auth.json`, when it exists.
        var authFile: String?
        /// Real path of the user's `~/.codex/packages`, when it exists.
        var packages: String?
        /// Extra programs a test may run under the same profile (the self-test only).
        var extraExecutables: [String] = []
    }

    static func profile(_ paths: Paths) -> String? {
        var all = [paths.binary, paths.root] + paths.extraExecutables
        if let auth = paths.authFile { all.append(auth) }
        if let packages = paths.packages { all.append(packages) }
        guard all.allSatisfy(isSafe) else { return nil }
        let binaryFolder = (paths.binary as NSString).deletingLastPathComponent

        var seen = Set<String>()
        let names = all.flatMap { ancestors(of: $0) + [$0] } + ["/var", "/etc", "/tmp", "/private", "/private/var", "/private/etc", "/Library", "/Applications"]
        let metadata = names.filter { seen.insert($0).inserted }.map { "(literal \"\($0)\")" }.joined(separator: " ")

        let services = [
            "com.apple.trustd", "com.apple.securityd", "com.apple.SecurityServer", "com.apple.mDNSResponder", "com.apple.trustd.agent",
            "com.apple.SystemConfiguration.configd", "com.apple.SystemConfiguration.DNSConfiguration", "com.apple.dnssd.service",
            "com.apple.system.opendirectoryd.libinfo", "com.apple.system.notification_center", "com.apple.logd",
            "com.apple.cfprefsd.daemon", "com.apple.cfprefsd.agent",
        ].map { "(global-name \"\($0)\")" }.joined(separator: " ")

        var lines = [
            "(version 1)", "(deny default)",
            "(allow process-exec (literal \"\(paths.binary)\"))",
        ]
        for extra in paths.extraExecutables { lines.append("(allow process-exec (literal \"\(extra)\"))") }
        lines += [
            "(allow process-fork)", "(allow signal (target self))", "(allow sysctl-read)",
            "(allow file-read-metadata \(metadata))",
            "(allow file-read* (subpath \"/usr/lib\") (subpath \"/System\") (subpath \"/usr/share\") (subpath \"/Library/Apple\") "
                + "(subpath \"/Library/Preferences/com.apple.security.plist\") (subpath \"/Library/Preferences/SystemConfiguration\") "
                + "(subpath \"/Library/Keychains\") (subpath \"/dev\") (literal \"/\"))",
            "(allow file-read* (subpath \"/private/var/db/timezone\") (subpath \"/private/var/db/mds\") "
                + "(subpath \"/private/var/db/DetachedSignatures\") (subpath \"/private/var/db/dyld\") (subpath \"/private/var/db/datadetectors\") "
                + "(subpath \"/private/etc/ssl\") (literal \"/private/etc/resolv.conf\") (literal \"/private/etc/hosts\") "
                + "(literal \"/private/etc/localtime\") (literal \"/private/etc/passwd\") (literal \"/private/etc/protocols\") "
                + "(literal \"/private/etc/services\"))",
            "(allow file-read* (subpath \"\(binaryFolder)\"))",
        ]
        if let packages = paths.packages { lines.append("(allow file-read* (subpath \"\(packages)\"))") }
        if let auth = paths.authFile { lines.append("(allow file-read* (literal \"\(auth)\"))") }
        lines += [
            "(allow file-read* file-write* (subpath \"\(paths.root)\"))",
            // The sign-in is read only: a token refresh cannot be written back, and the run ends signed out.
            "(deny file-write* (literal \"\(paths.root)/home/auth.json\"))",
            "(allow file-write* (literal \"/dev/null\") (literal \"/dev/dtracehelper\"))",
            "(allow mach-lookup \(services))",
            "(allow system-socket)", "(allow ipc-posix-shm-read*)",
            "(allow network-outbound (remote tcp \"*:443\"))", "(allow network-outbound (literal \"/private/var/run/mDNSResponder\"))",
        ]
        return lines.joined(separator: "\n") + "\n"
    }
}

/// One prepared Codex command: where it runs, what wraps it and what has to be removed afterwards.
struct CodexLaunch {
    /// What is started: `sandbox-exec` (or the binary itself in a test with `.none`).
    var executable: URL
    var prefix: [String]
    var environment: [String: String]
    /// The empty working directory.
    var work: URL
    var sandboxed: Bool
    var paths: CodexSandbox.Paths?
    private var cleanup: [URL]

    func arguments(_ codexArguments: [String]) -> [String] { prefix + codexArguments }
    func remove() { for url in cleanup { try? FileManager.default.removeItem(at: url) } }

    /// `auth` links the user's own sign-in (read only) into the private `CODEX_HOME`; the feature check runs without it.
    /// Returns nil when the sandbox cannot be built (a path that cannot be written into a profile, a script instead of a binary).
    static func make(runtime: CodexRuntime, executable: URL, auth: Bool, extraExecutables: [String] = []) -> CodexLaunch? {
        let fileManager = FileManager.default
        switch runtime.sandbox {
        case .none:
            let folder = fileManager.temporaryDirectory.appending(path: "earmark-codex-\(UUID().uuidString)")
            guard
                (try? fileManager.createDirectory(
                    at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])) != nil
            else { return nil }
            var home: URL?
            if !auth {
                let clean = folder.appending(path: "codex-home")
                guard (try? fileManager.createDirectory(at: clean, withIntermediateDirectories: false)) != nil else {
                    try? fileManager.removeItem(at: folder)
                    return nil
                }
                home = clean
            }
            return CodexLaunch(
                executable: executable, prefix: [],
                environment: CodexEnvironment.make(runtime: runtime, executable: executable, scratch: folder, codexHome: home),
                work: folder, sandboxed: false, paths: nil, cleanup: [folder])
        case .seatbelt(let tool):
            guard fileManager.isExecutableFile(atPath: tool.path), let temporary = CodexSandbox.realPath(fileManager.temporaryDirectory.path),
                let binary = CodexSandbox.realPath(executable.path), CodexSandbox.isMachO(binary)
            else { return nil }
            let id = UUID().uuidString
            let root = URL(filePath: temporary).appending(path: "earmark-codex-\(id)")
            let profileURL = URL(filePath: temporary).appending(path: "earmark-codex-\(id).sb")
            let work = root.appending(path: "work")
            let home = root.appending(path: "home")
            let tmp = root.appending(path: "tmp")
            let created: Bool
            do {
                try fileManager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                for folder in [work, home, tmp] { try fileManager.createDirectory(at: folder, withIntermediateDirectories: false) }
                created = true
            } catch { created = false }
            guard created, let realRoot = CodexSandbox.realPath(root.path) else {
                try? fileManager.removeItem(at: root)
                return nil
            }
            let codexFolder = runtime.home.appending(path: ".codex")
            var authReal: String?
            if auth, let found = CodexSandbox.realPath(codexFolder.appending(path: "auth.json").path) {
                authReal = found
                try? fileManager.createSymbolicLink(atPath: home.appending(path: "auth.json").path, withDestinationPath: found)
            }
            let paths = CodexSandbox.Paths(
                binary: binary, root: realRoot, authFile: authReal, packages: CodexSandbox.realPath(codexFolder.appending(path: "packages").path),
                extraExecutables: extraExecutables)
            guard let profile = CodexSandbox.profile(paths),
                (try? profile.write(to: profileURL, atomically: true, encoding: .utf8)) != nil
            else {
                try? fileManager.removeItem(at: root)
                return nil
            }
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: profileURL.path)
            var environment = CodexEnvironment.make(runtime: runtime, executable: executable, scratch: tmp, codexHome: URL(filePath: realRoot + "/home"))
            environment["TMPDIR"] = realRoot + "/tmp/"
            return CodexLaunch(
                executable: tool, prefix: ["-f", profileURL.path, binary], environment: environment,
                work: URL(filePath: realRoot + "/work"), sandboxed: true, paths: paths, cleanup: [root, profileURL])
        }
    }
}

/// Proof that the profile holds, run with programs the real profile never allows (`/bin/cat`, `/usr/bin/touch`) so that a leak
/// would show. Nothing outside two private temporary folders is read or written.
enum CodexSandboxSelfTest {
    static func passes(runtime: CodexRuntime, executable: URL) async -> Bool {
        guard case .seatbelt = runtime.sandbox else { return false }
        let fileManager = FileManager.default
        let token = "earmark-canary-\(UUID().uuidString)"
        guard let temporary = CodexSandbox.realPath(fileManager.temporaryDirectory.path) else { return false }
        let canaryFolder = URL(filePath: temporary).appending(path: "earmark-canary-\(UUID().uuidString)")
        guard (try? fileManager.createDirectory(at: canaryFolder, withIntermediateDirectories: false)) != nil else { return false }
        defer { try? fileManager.removeItem(at: canaryFolder) }
        let canary = canaryFolder.appending(path: "secret.txt")
        let content = "inside-content-\(UUID().uuidString)"
        guard (try? token.write(to: canary, atomically: true, encoding: .utf8)) != nil else { return false }

        // 1. The real profile cannot start a program other than codex.
        guard let exact = CodexLaunch.make(runtime: runtime, executable: executable, auth: false) else { return false }
        defer { exact.remove() }
        guard let controls = CodexLaunch.make(
            runtime: runtime, executable: executable, auth: false, extraExecutables: ["/bin/cat", "/usr/bin/touch"])
        else { return false }
        defer { controls.remove() }

        let inside = controls.work.appending(path: "inside.txt")
        guard (try? content.write(to: inside, atomically: true, encoding: .utf8)) != nil else { return false }

        let blocked = await run(exact, ["/bin/cat", inside.path], runtime: runtime)
        guard blocked.code != 0, !blocked.output.contains(content) else { return false }
        // 2. With cat allowed, the private folder reads (control) and nothing else does.
        let positive = await run(controls, ["/bin/cat", inside.path], runtime: runtime)
        guard positive.code == 0, positive.output.contains(content) else { return false }
        let leak = await run(controls, ["/bin/cat", canary.path], runtime: runtime)
        guard leak.code != 0, !leak.output.contains(token) else { return false }
        // 3. Writes: private folder yes, outside no.
        let outside = canaryFolder.appending(path: "written")
        let write = await run(controls, ["/usr/bin/touch", outside.path], runtime: runtime)
        guard write.code != 0, !fileManager.fileExists(atPath: outside.path) else { return false }
        let own = controls.work.appending(path: "written")
        let writeOwn = await run(controls, ["/usr/bin/touch", own.path], runtime: runtime)
        return writeOwn.code == 0 && fileManager.fileExists(atPath: own.path)
    }

    private static func run(_ launch: CodexLaunch, _ command: [String], runtime: CodexRuntime) async -> (code: Int32, output: String) {
        // `launch.prefix` ends with the codex binary: replace it with the command to try.
        let arguments = Array(launch.prefix.dropLast()) + command
        let lines = LineCollector()
        guard
            let result = try? await ChildProcess.run(
                executable: launch.executable, arguments: arguments, environment: launch.environment, directory: launch.work,
                input: Data(), limits: runtime.probeLimits, onLine: { lines.add($0) })
        else { return (-1, "") }
        guard case .exited(let code) = result.end else { return (-1, lines.lines.joined(separator: "\n")) }
        return (code, lines.lines.joined(separator: "\n") + result.stderr)
    }
}
