import Foundation

/// Edits still waiting for their autosave. Quitting writes them first: a view's `onDisappear` does not run on quit.
@MainActor
public final class PendingWrites {
    public static let shared = PendingWrites()
    private var flushers: [ObjectIdentifier: @MainActor () async -> Void] = [:]
    public init() {}

    public var isEmpty: Bool { flushers.isEmpty }

    /// `flush` is held (with whatever it captures) until ``remove(_:)``.
    public func add(_ owner: AnyObject, flush: @escaping @MainActor () async -> Void) {
        flushers[ObjectIdentifier(owner)] = flush
    }

    public func remove(_ owner: AnyObject) { flushers[ObjectIdentifier(owner)] = nil }

    public func flushAll() async {
        for flush in Array(flushers.values) { await flush() }
    }
}
