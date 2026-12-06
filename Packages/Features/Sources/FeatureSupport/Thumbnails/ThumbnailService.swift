import AppCore
import Foundation

/// The Library's thumbnails: a small in-memory cache read synchronously (so a card that scrolls back appears at once), the
/// bounded disk cache, one piece of work per transcript however many views ask, and removal when a transcript goes.
///
/// Thumbnails are made only when something asks for one; nothing runs in the background and nothing leaves the Mac.
@MainActor
public final class ThumbnailService {
    private struct Remembered {
        var thumbnail: Thumbnail
        var preferVideoFrame: Bool
        var touched: Int
    }

    private struct Flight {
        var token = UUID()
        var task: Task<Thumbnail?, Never>
        var waiters: Set<UUID>
    }

    private let engine: ThumbnailEngine
    private let cache: ThumbnailDiskCache
    private let memoryLimit: Int
    private var memory: [TranscriptID: Remembered] = [:]
    private var flights: [String: Flight] = [:]
    private var tick = 0

    public init(
        resolver: any ThumbnailResolving, generator: any ThumbnailGenerating = SystemThumbnailGenerator(),
        cache: ThumbnailDiskCache = ThumbnailDiskCache(directory: ThumbnailDiskCache.defaultDirectory), maxConcurrent: Int = 3,
        memoryLimit: Int = 100
    ) {
        self.cache = cache
        self.memoryLimit = max(1, memoryLimit)
        engine = ThumbnailEngine(resolver: resolver, generator: generator, cache: cache, gate: ConcurrencyGate(limit: maxConcurrent))
    }

    // MARK: Asking

    /// A thumbnail already in memory, or nil. Never does any work.
    public func cached(_ id: TranscriptID, preferVideoFrame: Bool) -> Thumbnail? {
        guard var entry = memory[id], entry.preferVideoFrame == preferVideoFrame else { return nil }
        tick += 1
        entry.touched = tick
        memory[id] = entry
        return entry.thumbnail
    }

    /// The thumbnail for `transcript`, made if it has to be. Returns nil when the caller is cancelled first (the card scrolled
    /// away): the work stops once nobody is waiting for it.
    public func load(_ transcript: Transcript, preferVideoFrame: Bool) async -> Thumbnail? {
        if let hit = cached(transcript.id, preferVideoFrame: preferVideoFrame) { return hit }
        guard !Task.isCancelled else { return nil }
        let key = "\(transcript.id)|\(preferVideoFrame)"
        let waiter = UUID()
        let task: Task<Thumbnail?, Never>
        if var flight = flights[key] {
            flight.waiters.insert(waiter)
            flights[key] = flight
            task = flight.task
        } else {
            let engine = engine
            let started = Task { await engine.produce(transcript, preferVideoFrame: preferVideoFrame) }
            let flight = Flight(task: started, waiters: [waiter])
            flights[key] = flight
            task = started
            let token = flight.token
            let id = transcript.id
            Task { [weak self] in
                let result = await started.value
                self?.finish(key: key, token: token, transcript: id, preferVideoFrame: preferVideoFrame, result: result)
            }
        }
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor [weak self] in self?.leave(key: key, waiter: waiter) }
        }
        leave(key: key, waiter: waiter)
        return result
    }

    /// How many pieces of work are running or waiting (tests, and a guard that cancelled cards do not pile up).
    public var pendingWork: Int { flights.count }

    private func leave(key: String, waiter: UUID) {
        guard var flight = flights[key] else { return }
        flight.waiters.remove(waiter)
        if flight.waiters.isEmpty {
            flight.task.cancel()
            flights[key] = nil
        } else {
            flights[key] = flight
        }
    }

    private func finish(key: String, token: UUID, transcript: TranscriptID, preferVideoFrame: Bool, result: Thumbnail?) {
        // A flight that was cancelled and replaced is not this one: its result must not end the new flight.
        // Not this flight any more (clearAll or remove dropped it): its picture must not come back into memory.
        guard flights[key]?.token == token else { return }
        flights[key] = nil
        guard let result else { return }
        remember(result, for: transcript, preferVideoFrame: preferVideoFrame)
    }

    private func remember(_ thumbnail: Thumbnail, for id: TranscriptID, preferVideoFrame: Bool) {
        tick += 1
        memory[id] = Remembered(thumbnail: thumbnail, preferVideoFrame: preferVideoFrame, touched: tick)
        while memory.count > memoryLimit, let oldest = memory.min(by: { $0.value.touched < $1.value.touched })?.key { memory[oldest] = nil }
    }

    /// Entries in memory (tests).
    public var memoryCount: Int { memory.count }

    // MARK: Removing

    /// Forgets these transcripts' thumbnails, in memory and on disk: a permanent delete, or media or slides that changed.
    public func remove(_ ids: [TranscriptID]) async {
        for id in ids {
            memory[id] = nil
            for key in flights.keys where key.hasPrefix("\(id)|") {
                flights[key]?.task.cancel()
                flights[key] = nil
            }
        }
        await cache.remove(ids)
    }

    /// Removes every thumbnail and returns the bytes freed.
    @discardableResult
    public func clearAll() async -> Int64 {
        memory = [:]
        for flight in flights.values { flight.task.cancel() }
        flights = [:]
        return await cache.removeAll()
    }

    /// What the thumbnails take on disk.
    public func cacheBytes() async -> Int64 { await cache.totalBytes() }

    public var cacheByteLimit: Int64 { cache.byteLimit }
}
