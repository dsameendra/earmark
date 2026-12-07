import AppCore
import Foundation
import Testing

@testable import EarmarkIntelligence

// The sandbox profile and the way every Codex command is wrapped in it. The real `/usr/bin/sandbox-exec` is used only on a harmless
// Mach-O (`/usr/bin/true` stands in for codex); a fake `sandbox-exec` script records how it is called.

private let machO = "/usr/bin/true"

private func paths(root: String = "/private/var/folders/xx/T/earmark-codex-1", auth: String? = "/Users/me/.codex/auth.json") -> CodexSandbox.Paths {
    CodexSandbox.Paths(binary: "/Users/me/.codex/packages/standalone/releases/0.171.0/bin/codex", root: root, authFile: auth, packages: "/Users/me/.codex/packages")
}

@Suite("Codex sandbox: the profile")
struct CodexProfileTests {
    @Test func theProfileDeniesByDefaultAndAllowsOnlyTheOneBinaryToRun() throws {
        let profile = try #require(CodexSandbox.profile(paths()))
        #expect(profile.hasPrefix("(version 1)\n(deny default)\n"))
        let execs = profile.split(separator: "\n").filter { $0.contains("process-exec") }
        #expect(execs == ["(allow process-exec (literal \"/Users/me/.codex/packages/standalone/releases/0.171.0/bin/codex\"))"])
    }

    @Test func nothingInTheHomeFolderIsReadableExceptTheSignInFile() throws {
        let profile = try #require(CodexSandbox.profile(paths()))
        let reads = profile.split(separator: "\n").filter { $0.contains("file-read*") }.joined(separator: "\n")
        for secret in ["/.ssh", "Documents", "Desktop", "/Users/me/Library", "AGENTS.md", "config.toml", "sessions", "(subpath \"/Users\")", "(subpath \"/Users/me\")"] {
            #expect(!reads.contains(secret), "\(secret) is readable")
        }
        #expect(reads.contains("(literal \"/Users/me/.codex/auth.json\")"))
        #expect(!reads.contains("(subpath \"/Users/me/.codex\")"))
        // The sign-in cannot be written back, and nothing outside the private folder can be written.
        #expect(profile.contains("(deny file-write* (literal \"/private/var/folders/xx/T/earmark-codex-1/home/auth.json\"))"))
        let writes = profile.split(separator: "\n").filter { $0.contains("allow file-read* file-write*") || $0.contains("allow file-write*") }
        #expect(writes.count == 2)
        #expect(writes.contains("(allow file-read* file-write* (subpath \"/private/var/folders/xx/T/earmark-codex-1\"))"))
        #expect(writes.contains("(allow file-write* (literal \"/dev/null\") (literal \"/dev/dtracehelper\"))"))
    }

    @Test func onlyOutboundHttpsPortAndNameLookupAreOpenAndLooseGlobalRulesAreAbsent() throws {
        let profile = try #require(CodexSandbox.profile(paths()))
        #expect(profile.contains("(allow network-outbound (remote tcp \"*:443\"))"))
        #expect(!profile.contains("(allow network*)") && !profile.contains("(allow default)") && !profile.contains("(allow file-read*)"))
        #expect(!profile.contains("(allow file-read-metadata)") && !profile.contains("(allow mach-lookup)") && !profile.contains("(allow process-exec)"))
        #expect(!profile.contains("launchservicesd"))
    }

    @Test func nameLookupsAreLimitedToTheWayToTheAllowedPaths() throws {
        let profile = try #require(CodexSandbox.profile(paths()))
        let metadata = try #require(profile.split(separator: "\n").first { $0.hasPrefix("(allow file-read-metadata") }).description
        #expect(metadata.contains("(literal \"/Users/me/.codex\")") && metadata.contains("(literal \"/Users/me\")"))
        #expect(!metadata.contains("/Users/me/.ssh") && !metadata.contains("Documents"))
    }

    @Test func aPathThatCouldChangeTheProfileIsRefused() {
        #expect(CodexSandbox.profile(paths(root: "/tmp/x\") (allow default) (literal \"y")) == nil)
        #expect(CodexSandbox.profile(paths(root: "/tmp/with\nnewline")) == nil)
        #expect(CodexSandbox.profile(paths(root: "relative/path")) == nil)
        #expect(CodexSandbox.profile(paths(auth: "/Users/me/a\\b")) == nil)
        #expect(!CodexSandbox.isSafe("/a(b)") && CodexSandbox.isSafe("/Users/me/Library/Application Support/x"))
    }

    @Test func ancestorsAreListedFromTheRoot() {
        #expect(CodexSandbox.ancestors(of: "/a/b/c") == ["/", "/a", "/a/b"])
        #expect(CodexSandbox.ancestors(of: "/a") == ["/"])
    }

    @Test func realPathsResolveTheTemporaryFolderSymlink() throws {
        let resolved = try #require(CodexSandbox.realPath(FileManager.default.temporaryDirectory.path))
        #expect(resolved.hasPrefix("/private/var/") || resolved.hasPrefix("/private/tmp"))
        #expect(CodexSandbox.realPath("/nonexistent-zz") == nil)
    }

    @Test func aScriptIsNotAnAcceptableBinaryButAMachOIs() throws {
        let fake = try FakeCodex()
        defer { fake.finish() }
        #expect(!CodexSandbox.isMachO(fake.executable.path))
        #expect(CodexSandbox.isMachO(machO))
        #expect(!CodexSandbox.isMachO("/nonexistent-zz"))
    }
}

@Suite("Codex sandbox: the features check")
struct CodexSandboxFeatureTests {
    private func lines(on names: Set<String>) -> [String] { FakeCodex.features(on: names).split(separator: "\n").map(String.init) }

    @Test func theCommandToolMayStayOnOnlyInsideTheSandboxAndNothingElseMay() {
        #expect(!CodexProbe.lockdownHolds(lines(on: ["unified_exec"])))
        #expect(CodexProbe.lockdownHolds(lines(on: ["unified_exec"]), sandboxed: true))
        for other in ["shell_tool", "view_image", "browser_use", "plugins", "apps", "hooks", "multi_agent", "computer_use", "memories"] {
            #expect(!CodexProbe.lockdownHolds(lines(on: ["unified_exec", other]), sandboxed: true), "\(other) must still stop the run")
        }
        // A missing line is still not assumed off.
        #expect(!CodexProbe.lockdownHolds(lines(on: []).filter { !$0.hasPrefix("unified_exec ") }, sandboxed: true))
        #expect(CodexArguments.containedBySandbox == ["unified_exec"])
    }
}

@Suite("Codex sandbox: running inside it")
struct CodexSandboxRunTests {
    private func runtime(tool: URL?, home: URL, in fake: FakeCodex) -> CodexRuntime {
        let limits = ChildLimits(overall: .seconds(20), idle: .seconds(20), stdoutBytes: 4_000_000, lineBytes: 500_000, stderrBytes: 8192, grace: .milliseconds(200))
        return CodexRuntime(
            home: home, searchFolders: [], shellLookup: { _ in nil }, limits: limits,
            probeLimits: ChildLimits(overall: .seconds(10), idle: .seconds(10), stdoutBytes: 65_536, lineBytes: 65_536, stderrBytes: 4096),
            sandbox: tool.map { .seatbelt($0) } ?? .system)
    }

    @Test func theStandardRuntimeAlwaysUsesTheSystemSandbox() {
        #expect(CodexRuntime.standard.sandbox == .seatbelt(URL(filePath: "/usr/bin/sandbox-exec")))
    }

    @Test func aRealSandboxHoldsAgainstCatAndTouchAndTheSelfTestPasses() async throws {
        try #require(FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec"))
        let fake = try FakeCodex()
        defer { fake.finish() }
        let rt = runtime(tool: nil, home: fake.folder, in: fake)
        #expect(await CodexSandboxSelfTest.passes(runtime: rt, executable: URL(filePath: machO)))
    }

    @Test func aSandboxToolThatEnforcesNothingIsCaughtAndCodexIsNotUsed() async throws {
        let fake = try FakeCodex()
        defer { fake.finish() }
        // Skips `-f <profile>` and runs the command unconfined.
        let tool = fake.folder.appending(path: "weak-sandbox")
        try "#!/bin/bash\nshift 2\nexec \"$@\"\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let rt = runtime(tool: tool, home: fake.folder, in: fake)
        #expect(await CodexSandboxSelfTest.passes(runtime: rt, executable: URL(filePath: machO)) == false)
    }

    @Test func aMissingSandboxToolOrANonBinaryMeansNoLaunchAndNothingIsRun() async throws {
        let fake = try FakeCodex()
        defer { fake.finish() }
        let missing = runtime(tool: fake.folder.appending(path: "no-such-tool"), home: fake.folder, in: fake)
        #expect(CodexLaunch.make(runtime: missing, executable: URL(filePath: machO), auth: false) == nil)
        let real = runtime(tool: nil, home: fake.folder, in: fake)
        #expect(CodexLaunch.make(runtime: real, executable: fake.executable, auth: false) == nil)
        #expect(await CodexProbe.inspect(chosen: fake.executable.path, runtime: real) == .failed(.unsafe))
    }

    @Test func aLaunchWrapsTheBinaryInTheProfileAndGivesItAPrivateHomeAndEmptyWorkFolder() throws {
        try #require(FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec"))
        let home = FileManager.default.temporaryDirectory.appending(path: "fake-home-\(UUID().uuidString)")
        let codex = home.appending(path: ".codex")
        try FileManager.default.createDirectory(at: codex, withIntermediateDirectories: true)
        try "{}".write(to: codex.appending(path: "auth.json"), atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: home) }
        let rt = CodexRuntime(home: home, searchFolders: [], shellLookup: { _ in nil }, limits: .probe)
        let launch = try #require(CodexLaunch.make(runtime: rt, executable: URL(filePath: machO), auth: true))
        let work = launch.work.path
        #expect(launch.executable.path == "/usr/bin/sandbox-exec")
        #expect(launch.sandboxed)
        #expect(launch.prefix.count == 3 && launch.prefix[0] == "-f" && launch.prefix[2] == CodexSandbox.realPath(machO))
        #expect(FileManager.default.fileExists(atPath: launch.prefix[1]))
        #expect(launch.arguments(["--version"]).suffix(2) == [launch.prefix[2], "--version"])
        let root = (work as NSString).deletingLastPathComponent
        #expect(launch.environment["CODEX_HOME"] == root + "/home" && launch.environment["TMPDIR"] == root + "/tmp/")
        #expect(launch.environment["HOME"] == home.path)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: work)) == [])
        // The sign-in is linked, not copied.
        let link = try FileManager.default.destinationOfSymbolicLink(atPath: root + "/home/auth.json")
        #expect(link == CodexSandbox.realPath(codex.appending(path: "auth.json").path))
        let attributes = try FileManager.default.attributesOfItem(atPath: root)
        #expect((attributes[.posixPermissions] as? Int) == 0o700)
        let profile = launch.prefix[1]
        launch.remove()
        #expect(!FileManager.default.fileExists(atPath: root) && !FileManager.default.fileExists(atPath: profile))
        // Without `auth` nothing is linked.
        let bare = try #require(CodexLaunch.make(runtime: rt, executable: URL(filePath: machO), auth: false))
        defer { bare.remove() }
        let bareRoot = (bare.work.path as NSString).deletingLastPathComponent
        #expect(!FileManager.default.fileExists(atPath: bareRoot + "/home/auth.json"))
    }

    @Test func aRunStartsTheSandboxToolWithTheProfileAndTheLockdownFlags() async throws {
        let fake = try FakeCodex()
        defer { fake.finish() }
        // A stand-in sandbox tool that records its arguments and the profile it was given, then answers like codex.
        let tool = fake.folder.appending(path: "recording-sandbox")
        let script = """
            #!/bin/bash
            here="\(fake.folder.path)"
            mkdir -p "$here/capture"
            printf '%s\\0' "$@" > "$here/capture/argv"
            cp "$2" "$here/capture/profile"
            env > "$here/capture/env"
            cat > "$here/capture/stdin"
            cat "$here/output"
            """
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        fake.lines(CodexLines.answer("Done."))
        let rt = runtime(tool: tool, home: fake.folder, in: fake)
        let backend = CodexBackend(executable: URL(filePath: machO), model: nil, runtime: rt, meter: UsageMeter())
        let text = try await backend.complete(TextRequest(system: "Summarise.", user: "Ana will send the notes.", schema: nil, effort: .low))
        #expect(text == "Done.")
        let argv = fake.arguments()
        #expect(argv.first == "-f" && argv.count > 4)
        #expect(argv[2] == CodexSandbox.realPath(machO))
        #expect(Array(argv.dropFirst(3)).contains("--sandbox") && argv.contains("--ignore-user-config") && argv.contains("--no-daemon"))
        for flag in CodexArguments.forbidden { #expect(!argv.contains(flag)) }
        let profile = fake.read("profile")
        #expect(profile.contains("(deny default)") && !profile.contains(".ssh"))
        let environment = fake.read("env")
        #expect(environment.contains("CODEX_HOME=") && !environment.contains("OPENAI") && !environment.contains("API_KEY"))
        #expect(fake.read("stdin").contains("Ana will send the notes."))
    }
}
