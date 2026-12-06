import Foundation
import Testing

@testable import EarmarkIntelligence

@Suite("Child process")
struct ChildProcessTests {
    /// A script whose descendant leaves the process group (setsid) and keeps standard output and error open, the way a daemonised
    /// helper would. Killing the group cannot reach it, so the pipes never reach end of file by themselves.
    @Test func aDescendantOutsideTheGroupThatHoldsThePipesDoesNotHangTheRun() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "child-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pidFile = folder.appending(path: "sleeper.pid")
        let script = folder.appending(path: "run.sh")
        try """
            #!/bin/bash
            /usr/bin/perl -e 'use POSIX; POSIX::setsid(); open(my $f, ">", $ARGV[0]); print $f $$; close $f; exec "/bin/sleep", "60"' "\(pidFile.path)" &
            while [ ! -s "\(pidFile.path)" ]; do :; done
            exit 0
            """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let limits = ChildLimits(
            overall: .seconds(30), idle: .milliseconds(300), stdoutBytes: 10_000, lineBytes: 10_000, stderrBytes: 1000,
            grace: .milliseconds(100))
        let clock = ContinuousClock()
        let started = clock.now
        let result = try await ChildProcess.run(
            executable: script, arguments: [], environment: ["PATH": "/usr/bin:/bin"], directory: folder, input: Data(), limits: limits)
        let elapsed = clock.now - started
        if let text = try? String(contentsOf: pidFile, encoding: .utf8), let pid = Int32(text) { kill(pid, SIGKILL) }
        #expect(result.end == .idle)
        #expect(elapsed < .seconds(20))
    }

    /// Standard output ends and the child is reaped, but a descendant outside the group still holds standard error: the reader
    /// of standard error must give up too, instead of polling for as long as the descendant lives.
    @Test func aDescendantHoldingOnlyStandardErrorDoesNotKeepItsReaderPolling() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "child-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pidFile = folder.appending(path: "sleeper.pid")
        let script = folder.appending(path: "run.sh")
        try """
            #!/bin/bash
            /usr/bin/perl -e 'use POSIX; POSIX::setsid(); open(STDOUT, ">", "/dev/null"); open(my $f, ">", $ARGV[0]); print $f $$; close $f; exec "/bin/sleep", "60"' "\(pidFile.path)" &
            while [ ! -s "\(pidFile.path)" ]; do :; done
            echo "out"
            echo "err" >&2
            exit 0
            """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let limits = ChildLimits(
            overall: .seconds(30), idle: .seconds(30), stdoutBytes: 10_000, lineBytes: 10_000, stderrBytes: 1000,
            grace: .milliseconds(100))
        func openDescriptors() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0 }
        let before = openDescriptors()
        let result = try await ChildProcess.run(
            executable: script, arguments: [], environment: ["PATH": "/usr/bin:/bin"], directory: folder, input: Data(), limits: limits)
        defer { if let text = try? String(contentsOf: pidFile, encoding: .utf8), let pid = Int32(text) { kill(pid, SIGKILL) } }
        #expect(result.end == .exited(0))
        // The reader closes standard error when it gives up; the sleeper lives for a minute, so only giving up can do it.
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(15)
        while openDescriptors() > before, clock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(openDescriptors() <= before)
    }
}
