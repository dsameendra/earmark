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

/// Turns what the system reports about one app into signals: only what changed, and everything again after `forget()`.
/// A Mac that slept can have kept the same audio flags while the call's own connection came back, which is not a change
/// to anyone watching, so a wake asks for the full picture.
public struct AppActivityReporter: Sendable {
    private var last: (running: Bool, audio: Bool, inCall: Bool)?
    public init() {}

    public mutating func report(running: Bool, audio: Bool, inCall: Bool) -> [ConnectionSignal] {
        var signals: [ConnectionSignal] = []
        if last?.running != running { signals.append(.appPresent(running)) }
        if last?.audio != audio { signals.append(.appAudio(active: audio)) }
        if last?.inCall != inCall { signals.append(.appInCall(inCall)) }
        last = (running, audio, inCall)
        return signals
    }

    /// The next report says everything again.
    public mutating func forget() { last = nil }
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
