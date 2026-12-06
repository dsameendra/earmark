import Foundation

/// A counting gate: at most `limit` pieces of work run at once, the rest wait in order. A waiter that is cancelled leaves the
/// line without running, so thumbnails for cards that scrolled away never start.
public actor ConcurrencyGate {
    private let limit: Int
    private var running = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    /// The most work that ever ran together (tests check it never passes the limit).
    public private(set) var highWater = 0

    public init(limit: Int) { self.limit = max(1, limit) }

    public var waitingCount: Int { waiters.count }
    public var runningCount: Int { running }

    /// Runs `work` when there is room. Returns nil when the caller was cancelled before it got a turn.
    public func run<T: Sendable>(_ work: @Sendable () async -> T) async -> T? {
        guard await acquire() else { return nil }
        let result = await work()
        release()
        return result
    }

    private func acquire() async -> Bool {
        if Task.isCancelled { return false }
        if running < limit {
            running += 1
            highWater = max(highWater, running)
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                // Cancelled before the line was joined: the handler below found nobody to remove.
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }

    private func release() {
        if waiters.isEmpty {
            running -= 1
        } else {
            // The turn passes to the next in line; the count of running work stays the same.
            waiters.removeFirst().continuation.resume(returning: true)
        }
    }
}
