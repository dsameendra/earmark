import AppCore
import Foundation

/// One fact about the connection of a running call, from a source the model does not know (N5).
public enum ConnectionSignal: Sendable, Equatable {
    case network(up: Bool)
    case appPresent(Bool)
    case appAudio(active: Bool)
    case appInCall(Bool)
    case willSleep
    case didWake
    case outputDeviceChanged

    public var input: ConnectionResumeMachine.Input {
        switch self {
        case .network(let up): .network(up: up)
        case .appPresent(let value): .appPresent(value)
        case .appAudio(let active): .appAudio(active: active)
        case .appInCall(let value): .appInCall(value)
        case .willSleep: .willSleep
        case .didWake: .didWake
        case .outputDeviceChanged: .outputDeviceChanged
        }
    }
}

/// Where the signals come from: network reachability, the app's process and audio, sleep and wake, output devices. The
/// app target backs it with system calls; tests use ``ScriptedConnectionSignals``.
public protocol ConnectionSignaling: Sendable {
    /// Facts about `app`'s call: the current values first, then every change, until the stream is cancelled.
    func signals(for app: MeetingApp) -> AsyncStream<ConnectionSignal>
}

/// Signals a test sends by hand.
public final class ScriptedConnectionSignals: ConnectionSignaling, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [AsyncStream<ConnectionSignal>.Continuation] = []
    public private(set) var openStreams = 0
    public init() {}

    public func signals(for app: MeetingApp) -> AsyncStream<ConnectionSignal> {
        let (stream, continuation) = AsyncStream.makeStream(of: ConnectionSignal.self)
        lock.lock()
        continuations.append(continuation)
        openStreams += 1
        lock.unlock()
        return stream
    }

    public func send(_ signal: ConnectionSignal) {
        lock.lock()
        let all = continuations
        lock.unlock()
        for continuation in all { continuation.yield(signal) }
    }
}
