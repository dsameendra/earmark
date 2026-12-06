import Darwin
import Foundation

/// How long a child may run and how much it may write.
struct ChildLimits: Sendable {
    /// Wall-clock limit for the whole run.
    var overall: Duration
    /// The longest the child may stay silent (no byte on standard output).
    var idle: Duration
    var stdoutBytes: Int
    var lineBytes: Int
    var stderrBytes: Int
    /// Between SIGTERM and SIGKILL.
    var grace: Duration = .seconds(2)

    /// Short status commands.
    static let probe = ChildLimits(overall: .seconds(15), idle: .seconds(15), stdoutBytes: 65_536, lineBytes: 65_536, stderrBytes: 16_384)
}

enum ChildEnd: Sendable, Equatable {
    case exited(Int32)
    case signalled(Int32)
    case timedOut
    case idle
    case cancelled
    case outputTooLarge
    /// The line handler threw.
    case aborted
}

struct ChildResult: Sendable {
    var end: ChildEnd
    /// Kept in memory only, capped. Never logged or shown.
    var stderr: String
    /// What the line handler threw, when `end` is `.aborted`.
    var handlerError: (any Error)?
}

extension Duration {
    var nanoseconds: UInt64 {
        let parts = components
        return UInt64(max(0, parts.seconds)) * 1_000_000_000 + UInt64(max(0, parts.attoseconds / 1_000_000_000))
    }
}

enum ChildError: Error, Sendable, Equatable {
    case launch(Int32)
}

/// A child process in its own process group. Standard input is the given bytes and then closed; standard output is split into
/// lines for `onLine`; standard error is kept in memory. Every other file descriptor is closed in the child. A stop (timeout,
/// cancellation, a handler that throws, too much output) sends SIGTERM to the whole group and SIGKILL after the grace period; the
/// group is always killed once standard output ends, so nothing the child started stays behind.
final class ChildProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t = 0
    private var reaped = false
    private var stopReason: ChildEnd?
    private var stoppedAt: UInt64?
    private var lastActivity = DispatchTime.now().uptimeNanoseconds
    private var handlerError: (any Error)?

    private let limits: ChildLimits
    private let onLine: @Sendable (Data) throws -> Void

    private init(limits: ChildLimits, onLine: @escaping @Sendable (Data) throws -> Void) {
        self.limits = limits
        self.onLine = onLine
    }

    /// Runs to the end. Throws `ChildError.launch` if the process could not start, `CancellationError` never (a cancelled run
    /// returns `.cancelled`).
    static func run(
        executable: URL, arguments: [String], environment: [String: String], directory: URL, input: Data, limits: ChildLimits,
        onLine: @escaping @Sendable (Data) throws -> Void = { _ in }
    ) async throws -> ChildResult {
        let child = ChildProcess(limits: limits, onLine: onLine)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                child.start(
                    executable: executable, arguments: arguments, environment: environment, directory: directory, input: input,
                    completion: { continuation.resume(with: $0) })
            }
        } onCancel: {
            child.stop(.cancelled)
        }
    }

    // MARK: Stopping

    private func stop(_ reason: ChildEnd) {
        lock.lock()
        defer { lock.unlock() }
        if stopReason == nil {
            stopReason = reason
            stoppedAt = DispatchTime.now().uptimeNanoseconds
        }
        guard pid > 0, !reaped else { return }
        kill(-pid, SIGTERM)
        let group = pid
        let grace = Int(limits.grace.nanoseconds)
        DispatchQueue.global().asyncAfter(deadline: .now() + .nanoseconds(grace)) { [self] in
            lock.lock()
            defer { lock.unlock() }
            if !reaped { kill(-group, SIGKILL) }
        }
    }

    /// Waits for `descriptor` to have something to read. False when the run was stopped, the grace period and a little more have
    /// passed and the pipe is still silent: something that left the process group (a `setsid` descendant) holds it open, so its end
    /// of file may never come and the run must finish without it.
    private func readable(_ descriptor: Int32) -> Bool {
        var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        while true {
            let ready = poll(&request, 1, 100)
            if ready > 0 { return true }
            if ready < 0, errno != EINTR { return true }
            lock.lock()
            let since = stoppedAt
            lock.unlock()
            guard let since else { continue }
            let patience = limits.grace.nanoseconds + 500_000_000
            if DispatchTime.now().uptimeNanoseconds &- since > patience { return false }
        }
    }

    private func touch() {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        lastActivity = now
        lock.unlock()
    }

    private func recordHandlerError(_ error: any Error) {
        lock.lock()
        handlerError = error
        lock.unlock()
    }

    // MARK: Starting

    private func start(
        executable: URL, arguments: [String], environment: [String: String], directory: URL, input: Data,
        completion: @escaping @Sendable (Result<ChildResult, any Error>) -> Void
    ) {
        var inPipe: [Int32] = [0, 0]
        var outPipe: [Int32] = [0, 0]
        var errPipe: [Int32] = [0, 0]
        guard pipe(&inPipe) == 0, pipe(&outPipe) == 0, pipe(&errPipe) == 0 else {
            completion(.failure(ChildError.launch(errno)))
            return
        }
        // The ends the parent keeps must not leak into anything else the app starts; the child's ends are closed in the child.
        for descriptor in inPipe + outPipe + errPipe { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(inPipe[1], F_SETNOSIGPIPE, 1)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, inPipe[0], 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)
        posix_spawn_file_actions_addchdir(&actions, directory.path)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attributes, Int16(flags))
        posix_spawnattr_setpgroup(&attributes, 0)
        var defaults = sigset_t()
        sigfillset(&defaults)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)

        var argv: [UnsafeMutablePointer<CChar>?] = ([executable.path] + arguments).map { strdup($0) }
        argv.append(nil)
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer {
            for pointer in argv { free(pointer) }
            for pointer in envp { free(pointer) }
        }

        var child: pid_t = 0
        let status = posix_spawn(&child, executable.path, &actions, &attributes, argv, envp)
        close(inPipe[0])
        close(outPipe[1])
        close(errPipe[1])
        guard status == 0 else {
            close(inPipe[1])
            close(outPipe[0])
            close(errPipe[0])
            completion(.failure(ChildError.launch(status)))
            return
        }
        let (stdinWrite, stdoutRead, stderrRead, group) = (inPipe[1], outPipe[0], errPipe[0], child)
        lock.lock()
        pid = child
        let early = stopReason != nil
        lock.unlock()
        // A cancellation that arrived before the process existed.
        if early { stop(stopReason ?? .cancelled) }

        let done = DispatchGroup()
        let errorBytes = ErrorBuffer()
        done.enter()
        Thread.detachNewThread {
            Self.write(input, to: stdinWrite)
            close(stdinWrite)
            done.leave()
        }
        done.enter()
        Thread.detachNewThread { [self, limits] in
            drain(stderrRead, into: errorBytes, limit: limits.stderrBytes)
            close(stderrRead)
            done.leave()
        }
        let watchdog = startWatchdog()
        Thread.detachNewThread { [self] in
            readStandardOutput(stdoutRead)
            close(stdoutRead)
            // Whatever the child started is finished with now, whatever it was.
            lock.lock()
            kill(-group, SIGKILL)
            lock.unlock()
            var wait: Int32 = 0
            while waitpid(group, &wait, 0) < 0, errno == EINTR {}
            lock.lock()
            reaped = true
            // A reader still waiting on a pipe something outside the group holds open gets the same patience as after a stop.
            if stoppedAt == nil { stoppedAt = DispatchTime.now().uptimeNanoseconds }
            lock.unlock()
            watchdog.cancel()
            // Bounded: a reader or the input writer that something outside the group keeps blocked is left behind.
            _ = done.wait(timeout: .now() + .seconds(3))
            completion(.success(result(waitStatus: wait, stderr: errorBytes.text)))
        }
    }

    private func result(waitStatus: Int32, stderr: String) -> ChildResult {
        lock.lock()
        defer { lock.unlock() }
        let end: ChildEnd
        if let stopReason {
            end = stopReason
        } else if waitStatus & 0x7f == 0 {
            end = .exited((waitStatus >> 8) & 0xff)
        } else {
            end = .signalled(waitStatus & 0x7f)
        }
        return ChildResult(end: end, stderr: stderr, handlerError: handlerError)
    }

    private func startWatchdog() -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
        let started = DispatchTime.now().uptimeNanoseconds
        let overall = limits.overall.nanoseconds
        let idle = limits.idle.nanoseconds
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        timer.setEventHandler { [self] in
            let now = DispatchTime.now().uptimeNanoseconds
            lock.lock()
            let silent = now &- lastActivity
            lock.unlock()
            if now &- started > overall {
                stop(.timedOut)
            } else if silent > idle {
                stop(.idle)
            }
        }
        timer.resume()
        return timer
    }

    // MARK: Pipes

    private static func write(_ data: Data, to descriptor: Int32) {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(descriptor, raw.baseAddress.map { $0 + offset }, raw.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    return
                }
                offset += count
            }
        }
    }

    private final class ErrorBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func append(_ bytes: UnsafeRawBufferPointer, limit: Int) {
            lock.lock()
            defer { lock.unlock() }
            let room = max(0, limit - data.count)
            if room > 0 { data.append(bytes.prefix(room).withUnsafeBytes { Data($0) }) }
        }
        var text: String {
            lock.lock()
            defer { lock.unlock() }
            return String(decoding: data, as: UTF8.self)
        }
    }

    private func drain(_ descriptor: Int32, into buffer: ErrorBuffer, limit: Int) {
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            guard readable(descriptor) else { return }
            let count = chunk.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            if count <= 0 { return }
            chunk.withUnsafeBytes { buffer.append(UnsafeRawBufferPointer(rebasing: $0.prefix(count)), limit: limit) }
        }
    }

    private func readStandardOutput(_ descriptor: Int32) {
        var chunk = [UInt8](repeating: 0, count: 65_536)
        var pending = Data()
        var total = 0
        while true {
            guard readable(descriptor) else { break }
            let count = chunk.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            if count <= 0 { break }
            touch()
            total += count
            if total > limits.stdoutBytes {
                stop(.outputTooLarge)
                return
            }
            pending.append(contentsOf: chunk[0..<count])
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[pending.startIndex..<newline])
                pending = Data(pending[pending.index(after: newline)...])
                if !deliver(line) { return }
            }
            if pending.count > limits.lineBytes {
                stop(.outputTooLarge)
                return
            }
        }
        if !pending.isEmpty { _ = deliver(pending) }
    }

    /// False when the handler refused the line; the child has been stopped.
    private func deliver(_ line: Data) -> Bool {
        do {
            try onLine(line)
            return true
        } catch {
            recordHandlerError(error)
            stop(.aborted)
            return false
        }
    }
}
