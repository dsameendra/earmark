import AppCore
import Foundation

/// The thumbnails kept on this Mac: one small file per transcript in the user's caches folder (never in the library folder,
/// which may be synced), bounded in size, oldest used first out. Nothing here is ever logged.
public actor ThumbnailDiskCache {
    public let directory: URL
    public let byteLimit: Int64
    /// What the cache is cut back to once it passes the limit, so it does not trim on every write.
    private var knownBytes: Int64?

    public static let defaultByteLimit: Int64 = 200 * 1_000_000

    public init(directory: URL, byteLimit: Int64 = ThumbnailDiskCache.defaultByteLimit) {
        self.directory = directory
        self.byteLimit = byteLimit
    }

    /// `Caches/<app>/Thumbnails`.
    public static var defaultDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        let owner = Bundle.main.bundleIdentifier ?? "Earmark"
        return caches.appending(path: owner, directoryHint: .isDirectory).appending(path: "Thumbnails", directoryHint: .isDirectory)
    }

    private func file(for id: TranscriptID) -> URL { directory.appending(path: "\(id).thumb", directoryHint: .notDirectory) }

    func load(_ id: TranscriptID) -> ThumbnailRecord? {
        let url = file(for: id)
        guard let data = try? Data(contentsOf: url),
            let record = try? JSONDecoder().decode(ThumbnailRecord.self, from: data),
            record.version == ThumbnailRecord.currentVersion
        else { return nil }
        // Used now: it is the last to be removed when the cache is full.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return record
    }

    /// Bumped by every removal. A picture that was being made when its entry was removed carries the number it started with
    /// and is refused, so a cancelled or late piece of work cannot bring back what was just deleted.
    private var removals = 0
    private var removalsByID: [TranscriptID: Int] = [:]

    func generation(for id: TranscriptID) -> Int { removals + removalsByID[id, default: 0] }

    func store(_ record: ThumbnailRecord, for id: TranscriptID, ifGeneration generation: Int? = nil) {
        if let generation, generation != self.generation(for: id) { return }
        guard let data = try? JSONEncoder().encode(record) else { return }
        let url = file(for: id)
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let before = size(of: url)
        guard (try? data.write(to: url, options: .atomic)) != nil else { return }
        if let known = knownBytes { knownBytes = known - before + Int64(data.count) }
        evictIfNeeded()
    }

    /// Removes the entries of transcripts that are gone (permanent delete) or changed.
    public func remove(_ ids: [TranscriptID]) {
        for id in ids {
            removalsByID[id, default: 0] += 1
            let url = file(for: id)
            let bytes = size(of: url)
            guard (try? FileManager.default.removeItem(at: url)) != nil else { continue }
            if let known = knownBytes { knownBytes = max(0, known - bytes) }
        }
    }

    /// Removes everything and returns the bytes freed.
    @discardableResult
    public func removeAll() -> Int64 {
        removals += 1
        let freed = totalBytes()
        try? FileManager.default.removeItem(at: directory)
        knownBytes = 0
        return freed
    }

    public func totalBytes() -> Int64 {
        if let knownBytes { return knownBytes }
        let total = entries().reduce(Int64(0)) { $0 + $1.bytes }
        knownBytes = total
        return total
    }

    /// The ids that have an entry.
    public func storedIDs() -> Set<String> {
        Set(entries().map { $0.url.deletingPathExtension().lastPathComponent })
    }

    // MARK: Eviction

    private struct Entry {
        var url: URL
        var bytes: Int64
        var used: Date
    }

    private func entries() -> [Entry] {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
        return urls.filter { $0.pathExtension == "thumb" }.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
            return Entry(url: url, bytes: Int64(values.fileSize ?? 0), used: values.contentModificationDate ?? .distantPast)
        }
    }

    private func size(of url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    /// Cuts the cache to nine tenths of the limit, oldest used first, once it is over the limit.
    private func evictIfNeeded() {
        guard totalBytes() > byteLimit else { return }
        let target = byteLimit / 10 * 9
        var all = entries()
        var total = all.reduce(Int64(0)) { $0 + $1.bytes }
        all.sort { $0.used < $1.used }
        for entry in all where total > target {
            if (try? FileManager.default.removeItem(at: entry.url)) != nil { total -= entry.bytes }
        }
        knownBytes = total
    }
}
