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
final class TranscriptionLoad: Sendable {
    private let state = Mutex(TranscriptionBacklog())
    let changes = Broadcaster<Bool>(initial: false, buffering: 1)

    func report(lane: Int, waiting: TimeInterval) { update { $0.report(lane: lane, waiting: waiting) } }
    func reset() { update { $0.reset() } }

    private func update(_ change: (inout TranscriptionBacklog) -> Void) {
        state.withLock { backlog in
            let before = backlog.isBehind
            change(&backlog)
            // Sent under the lock, so two lanes cannot deliver their changes out of order.
            if backlog.isBehind != before { changes.send(backlog.isBehind) }
        }
    }
}
