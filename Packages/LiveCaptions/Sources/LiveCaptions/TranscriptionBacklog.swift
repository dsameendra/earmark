import Foundation
import Synchronization

/// Whether live transcription is falling behind, judged from the audio waiting for each lane's engine. Two thresholds, so
/// an engine decoding at its own pace does not flip the answer with every chunk.
///
/// It sees only audio an engine has not taken yet: an engine that buffers audio inside itself looks caught up.
struct TranscriptionBacklog: Equatable {
    /// Behind once this many seconds wait; caught up again only at or below `caughtUp`.
    static let behind: TimeInterval = 2
    static let caughtUp: TimeInterval = 0.5

    private var late: Set<Int> = []
    var isBehind: Bool { !late.isEmpty }

    mutating func report(lane: Int, waiting: TimeInterval) {
        if waiting >= Self.behind {
            late.insert(lane)
        } else if waiting <= Self.caughtUp {
            late.remove(lane)
        }
    }

    mutating func reset() { late = [] }
}

/// The backlog as the capture pumps report it and as the rest of the app follows it.
///
/// Reports carry the session they belong to: a pump can still be emptying its stream after its session has ended, and
/// must not leave the app waiting for a transcript nobody is writing.
final class TranscriptionLoad: Sendable {
    private struct State {
        var backlog = TranscriptionBacklog()
        var session = 0
        /// Lanes whose engine has finished: nothing waits for them any more.
        var closed: Set<Int> = []
    }
    private let state = Mutex(State())
    let changes = Broadcaster<Bool>(initial: false, buffering: 1)

    /// The session reports belong to until the next `reset()`.
    var session: Int { state.withLock { $0.session } }

    func report(lane: Int, waiting: TimeInterval, session: Int) {
        update {
            guard session == $0.session, !$0.closed.contains(lane) else { return }
            $0.backlog.report(lane: lane, waiting: waiting)
        }
    }

    func close(lane: Int, session: Int) {
        update {
            guard session == $0.session else { return }
            $0.closed.insert(lane)
            $0.backlog.report(lane: lane, waiting: 0)
        }
    }

    func reset() {
        update {
            $0.session += 1
            $0.closed = []
            $0.backlog.reset()
        }
    }

    private func update(_ change: (inout State) -> Void) {
        state.withLock { state in
            let before = state.backlog.isBehind
            change(&state)
            // Sent under the lock, so two lanes cannot deliver their changes out of order.
            if state.backlog.isBehind != before { changes.send(state.backlog.isBehind) }
        }
    }
}
