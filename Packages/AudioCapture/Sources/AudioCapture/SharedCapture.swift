import AppCore
import Foundation
import Synchronization

/// One capture per source for a meeting (plan 4.4, N7): the recorder's sources are shared, and the meeting's live
/// captions take further branches of them. When not enabled, sources pass through untouched and nothing is lent.
public final class SharedCapture: Sendable {
    public enum Lane: Sendable, Hashable { case microphone, computer }

    private struct State {
        var sources: [Lane: SharedAudioSource] = [:]
        var lending = false
    }
    private let isEnabled: Bool
    private let state = Mutex(State())

    public init(isEnabled: Bool) { self.isEnabled = isEnabled }

    /// The recorder's view of `source`, which is now the meeting's capture for `lane`.
    public func share(_ source: any AudioSource, as lane: Lane) -> any AudioSource {
        guard isEnabled else { return source }
        let shared = SharedAudioSource(source)
        state.withLock { $0.sources[lane] = shared }
        return shared.branch()
    }

    /// While true, ``lent(_:)`` hands out branches: the live session starting now is the meeting's own.
    public func lend(_ on: Bool) { state.withLock { $0.lending = on } }

    /// Another consumer of the meeting's capture; nil when none is lent or it has ended, so the caller makes its own.
    public func lent(_ lane: Lane) -> SharedAudioBranch? {
        let shared = state.withLock { $0.lending ? $0.sources[lane] : nil }
        guard let shared, !shared.isClosed else { return nil }
        return shared.branch()
    }

    /// Forgets the meeting's captures. Branches already handed out keep running until they are stopped.
    public func end() { state.withLock { $0 = State() } }
}
