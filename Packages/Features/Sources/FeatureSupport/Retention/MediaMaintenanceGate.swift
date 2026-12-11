import AppCore
import Foundation
import os

/// One lock shared by everything that moves or removes meeting media: the video mover, cleanup and (as leases) export. Only
/// one mover or cleanup run happens at a time, so a plan made by one is never executed against files the other just moved,
/// and a file an export has open is never removed under it.
public final class MediaMaintenanceGate: Sendable {
    private struct State {
        var held = false
        var exports: [UUID: Set<TranscriptID>] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// Takes the maintenance lock if it is free.
    public func tryAcquire() -> Bool {
        state.withLock { state in
            guard !state.held else { return false }
            state.held = true
            return true
        }
    }

    /// Waits (politely, off any actor) until the lock is free or `timeout` has passed or the task is cancelled.
    public func acquire(timeout: Duration = .seconds(120)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            if tryAcquire() { return true }
            if Task.isCancelled || ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    public func release() { state.withLock { $0.held = false } }

    public var isHeld: Bool { state.withLock { $0.held } }

    /// Transcripts an export is using right now; their media is not moved or removed.
    public var exportingTranscripts: Set<TranscriptID> {
        state.withLock { $0.exports.values.reduce(into: Set<TranscriptID>()) { $0.formUnion($1) } }
    }

    /// Marks these transcripts as being exported until the lease is released or dropped.
    public func exportLease(for transcripts: [TranscriptID]) -> MediaUseLease {
        let id = UUID()
        state.withLock { $0.exports[id] = Set(transcripts) }
        return MediaUseLease { [state] in state.withLock { _ = $0.exports.removeValue(forKey: id) } }
    }
}

/// Keeps media protected while it is alive.
public final class MediaUseLease: Sendable {
    private let onRelease: @Sendable () -> Void
    fileprivate init(_ onRelease: @escaping @Sendable () -> Void) { self.onRelease = onRelease }
    deinit { onRelease() }
}
