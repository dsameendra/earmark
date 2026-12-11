import AppCore
import Foundation
import os

// A separate folder for meeting videos (issue #44). The recorder always writes into the normal recordings folder; once the
// meeting is saved, only its finished movie moves to `<video folder>/<same meeting folder>/meeting.mov`. The stored relative
// path never changes, so the video folder (and every one used before) is simply one more place media paths resolve against.
// Audio, transcripts, notes and the database stay where they are. The app is not sandboxed, so a plain path is enough: no
// security-scoped bookmark is needed.

/// What a chosen folder can do.
public struct VideoFolderCheck: Equatable, Sendable {
    public enum Problem: Equatable, Sendable {
        case missing
        case notAFolder
        case notWritable
        case lowSpace(availableBytes: Int64)
    }
    public var problems: [Problem]
    public var availableBytes: Int64?
    public var isUsable: Bool { problems.isEmpty }

    /// One plain sentence for the first problem, or nil.
    public var message: String? {
        switch problems.first {
        case .missing: "This folder cannot be found. If it is on an external drive, connect the drive."
        case .notAFolder: "This is not a folder."
        case .notWritable: "Earmark cannot write to this folder. Choose another one."
        case .lowSpace(let bytes): "Only \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) is free here; Earmark needs at least \(ByteCountFormatter.string(fromByteCount: VideoFolder.minimumFreeBytes, countStyle: .file))."
        case nil: nil
        }
    }
}

public enum VideoFolder {
    /// Below this much free space a folder is not offered (an hour of video is a few hundred megabytes).
    public static let minimumFreeBytes: Int64 = 2_000_000_000

    /// Checks that `folder` exists, is a folder, can be written to (by writing and removing a small file) and has room.
    public static func validate(_ folder: URL, requiredBytes: Int64 = 0) -> VideoFolderCheck {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder) else {
            return VideoFolderCheck(problems: [.missing])
        }
        guard isFolder.boolValue else { return VideoFolderCheck(problems: [.notAFolder]) }
        let probe = folder.appendingPathComponent(".earmark-write-test-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: probe.path, contents: Data("x".utf8)) else {
            return VideoFolderCheck(problems: [.notWritable])
        }
        try? FileManager.default.removeItem(at: probe)
        let free = availableBytes(at: folder)
        var problems: [VideoFolderCheck.Problem] = []
        if free < max(minimumFreeBytes, requiredBytes + minimumFreeBytes / 2) { problems.append(.lowSpace(availableBytes: free)) }
        return VideoFolderCheck(problems: problems, availableBytes: free)
    }

    public static func availableBytes(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage { return important }
        return Int64(values?.volumeAvailableCapacity ?? 0)
    }

    /// Puts `source` at `destination`: a rename on the same volume, otherwise copy to a temporary name, flush it to the disk,
    /// check the size, rename, check the size and sampled parts of the content again at the final place, and only then delete
    /// the source. A failure at any step leaves the source whole and no partial file behind. When an earlier move copied the
    /// video but could not delete the source, the identical destination is accepted and the source is deleted now.
    public static func moveSafely(from source: URL, to destination: URL) throws {
        try moveSafely(from: source, to: destination, forceCopy: false, copy: { try FileManager.default.copyItem(at: $0, to: $1) })
    }

    static func moveSafely(from source: URL, to destination: URL, forceCopy: Bool, copy: (URL, URL) throws -> Void) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            guard (try? sameContent(source, destination)) == true else { throw CocoaError(.fileWriteFileExists) }
            try fm.removeItem(at: source)
            return
        }
        let sourceVolume = try? source.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        let targetVolume = try? destination.deletingLastPathComponent().resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
            as? NSObject
        if !forceCopy, let sourceVolume, let targetVolume, sourceVolume.isEqual(targetVolume) {
            try fm.moveItem(at: source, to: destination)
            return
        }
        let partial = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).partial")
        try? fm.removeItem(at: partial)
        var placed = false
        do {
            try copy(source, partial)
            try flushToDisk(partial)
            let expected = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize
            let copied = try partial.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard expected == copied else { throw CocoaError(.fileWriteUnknown) }
            try fm.moveItem(at: partial, to: destination)
            placed = true
            // At the final place: the size again, and the content at the start, end and spread through the file, read past
            // the cache so a short or zero-filled copy is seen.
            guard try sameContent(source, destination) else { throw CocoaError(.fileWriteUnknown) }
            if let attributes = try? fm.attributesOfItem(atPath: source.path) {
                var dates: [FileAttributeKey: Any] = [:]
                dates[.creationDate] = attributes[.creationDate]
                dates[.modificationDate] = attributes[.modificationDate]
                try? fm.setAttributes(dates, ofItemAtPath: destination.path)
            }
            try flushToDisk(destination.deletingLastPathComponent())
        } catch {
            try? fm.removeItem(at: partial)
            if placed { try? fm.removeItem(at: destination) }
            throw error
        }
        try fm.removeItem(at: source)
    }

    /// Asks the drive itself (not just the cache) to write the file or folder out. Not every volume supports the strong
    /// form, so the ordinary flush is the fallback.
    static func flushToDisk(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(descriptor) }
        if fcntl(descriptor, F_FULLFSYNC) == 0 { return }
        guard fsync(descriptor) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    /// True when both files have the same size and the same bytes at the start, the end and 32 places in between.
    static func sameContent(_ first: URL, _ second: URL) throws -> Bool {
        let size = try first.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
        guard size >= 0, try second.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else { return false }
        let a = try FileHandle(forReadingFrom: first)
        let b = try FileHandle(forReadingFrom: second)
        defer {
            try? a.close()
            try? b.close()
        }
        _ = fcntl(a.fileDescriptor, F_NOCACHE, 1)
        _ = fcntl(b.fileDescriptor, F_NOCACHE, 1)
        let edge = 1 << 20
        let block = 64 << 10
        var ranges: [(offset: Int, length: Int)] = [(0, min(edge, size)), (max(0, size - edge), min(edge, size))]
        let step = size / 33
        if step > 0 { for index in 1...32 { ranges.append((index * step, min(block, size - index * step))) } }
        for range in ranges where range.length > 0 {
            try a.seek(toOffset: UInt64(range.offset))
            try b.seek(toOffset: UInt64(range.offset))
            guard try a.read(upToCount: range.length) == b.read(upToCount: range.length) else { return false }
        }
        return true
    }

    /// Removes the unfinished copies (`.name.partial`) an interrupted move left behind in the folder or in its meeting folders.
    /// Only files untouched for `age` seconds go, so a copy being written right now is left alone.
    @discardableResult
    public static func sweepStalePartials(in folder: URL, age: TimeInterval = 86_400, now: Date = Date()) -> Int {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey]
        var removed = 0
        func sweep(_ directory: URL, descend: Bool) {
            for url in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [])) ?? [] {
                let values = try? url.resourceValues(forKeys: Set(keys))
                if values?.isDirectory == true {
                    if descend { sweep(url, descend: false) }
                    continue
                }
                let name = url.lastPathComponent
                guard name.hasPrefix("."), name.hasSuffix(".partial"), let modified = values?.contentModificationDate,
                    now.timeIntervalSince(modified) >= age
                else { continue }
                if (try? fm.removeItem(at: url)) != nil { removed += 1 }
            }
        }
        sweep(folder, descend: true)
        return removed
    }
}

/// The saved choice of video folder, and the places videos may be found.
public struct VideoFolderSettings: Sendable {
    private let store: any SettingsStore
    private let now: @Sendable () -> Date

    public init(store: any SettingsStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.now = now
    }

    /// The chosen folder, or nil when videos stay with the other recordings.
    public func folder() async -> URL? {
        guard let path = await store.value(for: SettingsKey.meetingVideoFolder, as: String.self), !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// The current folder and every earlier one, so videos moved earlier keep resolving after a change.
    public func roots() async -> [URL] {
        var paths: [String] = []
        if let current = await folder() { paths.append(current.path) }
        for old in await store.value(for: SettingsKey.meetingVideoFolderHistory, as: [String].self) ?? [] where !paths.contains(old) {
            paths.append(old)
        }
        return paths.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    public func since() async -> Date? {
        await store.value(for: SettingsKey.meetingVideoFolderSince, as: Double.self).map { Date(timeIntervalSince1970: $0) }
    }

    public func warning() async -> String? {
        let text = await store.value(for: SettingsKey.meetingVideoFolderWarning, as: String.self)
        return text?.isEmpty == false ? text : nil
    }

    public func setWarning(_ text: String?) async { await store.set(text ?? "", for: SettingsKey.meetingVideoFolderWarning) }

    /// Chooses `url`. Recordings that start from now on go there; older ones stay until the user moves them.
    public func choose(_ url: URL) async {
        var history = await store.value(for: SettingsKey.meetingVideoFolderHistory, as: [String].self) ?? []
        if !history.contains(url.path) { history.append(url.path) }
        await store.set(history, for: SettingsKey.meetingVideoFolderHistory)
        await store.set(url.path, for: SettingsKey.meetingVideoFolder)
        await store.set(now().timeIntervalSince1970, for: SettingsKey.meetingVideoFolderSince)
        await setWarning(nil)
    }

    /// Back to the default. Earlier folders stay in the history so nothing already moved is lost.
    public func reset() async {
        await store.set("", for: SettingsKey.meetingVideoFolder)
        await setWarning(nil)
    }
}

/// Moves finished meeting videos into the chosen folder. Never loses a recording: each move is copy, check, rename, delete
/// (see ``VideoFolder/moveSafely(from:to:)``), a folder that is missing, read-only or full leaves the video where it is and
/// leaves a visible warning, and cancelling between files leaves every video whole in exactly one place.
public actor MeetingVideoMover {
    public struct Pending: Sendable, Equatable, Identifiable {
        public var id: MeetingID { meetingID }
        public var meetingID: MeetingID
        public var relativePath: String
        public var source: URL
        public var bytes: Int64
        public var recordedAt: Date
        public var transcriptID: TranscriptID?
    }

    public struct Outcome: Sendable, Equatable {
        public var moved = 0
        public var bytes: Int64 = 0
        public var remaining = 0
        public var warning: String?
        public var wasCancelled = false
    }

    private let settings: VideoFolderSettings
    private let meetings: any MeetingRepository
    private let otherRoots: @Sendable () async -> [URL]
    private let busy: @Sendable () async -> RetentionBusy
    private let isRecording: @Sendable () async -> Bool
    private let gate: MediaMaintenanceGate
    private let gateTimeout: Duration
    private let move: @Sendable (URL, URL) throws -> Void
    private var isMoving = false
    private static let log = AppLog.logger("meetings.videofolder")

    /// - Parameter otherRoots: where videos are written first and may still be (the recordings folder and older places).
    public init(
        settings: VideoFolderSettings, meetings: any MeetingRepository, otherRoots: @escaping @Sendable () async -> [URL],
        busy: @escaping @Sendable () async -> RetentionBusy = { RetentionBusy() },
        isRecording: @escaping @Sendable () async -> Bool = { false }, gate: MediaMaintenanceGate = MediaMaintenanceGate(),
        gateTimeout: Duration = .seconds(120),
        move: @escaping @Sendable (URL, URL) throws -> Void = { try VideoFolder.moveSafely(from: $0, to: $1) }
    ) {
        self.isRecording = isRecording
        self.gate = gate
        self.gateTimeout = gateTimeout
        self.settings = settings
        self.meetings = meetings
        self.otherRoots = otherRoots
        self.busy = busy
        self.move = move
    }

    /// Videos that are saved and finished but not in the chosen folder. `onlyNew` limits it to meetings that started after the
    /// folder was chosen; the rest are what "Move existing videos" offers.
    public func pending(onlyNew: Bool) async -> [Pending] {
        guard let target = await settings.folder() else { return [] }
        let since = await settings.since()
        let busy = await busy()
        let busyDirectories = Set(busy.directories.map { $0.standardizedFileURL.path })
        // The recordings folder, the default places and every folder used before (moving from folder A to B takes A's videos).
        var sources: [URL] = []
        for root in await otherRoots() + settings.roots() where root.standardizedFileURL != target.standardizedFileURL {
            if !sources.contains(where: { $0.standardizedFileURL == root.standardizedFileURL }) { sources.append(root) }
        }
        var out: [Pending] = []
        for meeting in (try? await meetings.meetings()) ?? [] where meeting.deletedAt == nil {
            guard let transcriptID = meeting.transcriptID, meeting.endedAt != nil, !busy.meetings.contains(meeting.id),
                !busy.transcripts.contains(transcriptID),
                let track = meeting.recording?.tracks.first(where: { $0.role == .video }),
                (track.relativePath as NSString).lastPathComponent == "meeting.mov", MediaFiles.isSafe(track.relativePath)
            else { continue }
            if onlyNew, let since, meeting.startedAt < since { continue }
            guard let source = sources.map({ $0.appending(path: track.relativePath) }).first(where: {
                FileManager.default.isReadableFile(atPath: $0.path)
            }) else { continue }
            if busyDirectories.contains(source.deletingLastPathComponent().standardizedFileURL.path) { continue }
            let bytes = Int64((try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let existing = target.appending(path: track.relativePath)
            if FileManager.default.fileExists(atPath: existing.path) {
                // Already copied by an earlier move that could not delete the source: finish that move, unless it is a different file.
                let copied = Int64((try? existing.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1)
                if copied != bytes { continue }
            }
            out.append(
                Pending(
                    meetingID: meeting.id, relativePath: track.relativePath, source: source, bytes: bytes, recordedAt: meeting.startedAt,
                    transcriptID: transcriptID))
        }
        return out.sorted { $0.recordedAt < $1.recordedAt }
    }

    /// Recordings that finished since the folder was chosen. Called after a meeting is saved and from the maintenance tick.
    @discardableResult
    public func moveNew() async -> Outcome { await run(onlyNew: true, progress: { _, _ in }) }

    /// "Move existing videos": every pending video, with progress `(done, total)`. Cancel the task to stop between files.
    @discardableResult
    public func moveExisting(progress: @escaping @Sendable (Int, Int) -> Void) async -> Outcome {
        await run(onlyNew: false, progress: progress)
    }

    private func run(onlyNew: Bool, progress: @Sendable (Int, Int) -> Void) async -> Outcome {
        var outcome = Outcome()
        // Set before the first await so two callers never both start.
        guard !isMoving else { return outcome }
        isMoving = true
        defer { isMoving = false }
        guard let target = await settings.folder() else { return outcome }
        // Never during a meeting, and never at the same time as cleanup or another move.
        if await isRecording() { return outcome }
        guard await gate.acquire(timeout: gateTimeout) else { return outcome }
        defer { gate.release() }
        _ = await Task.detached(priority: .utility) { VideoFolder.sweepStalePartials(in: target) }.value
        let items = await pending(onlyNew: onlyNew)
        outcome.remaining = items.count
        guard !items.isEmpty else { return outcome }
        for (index, item) in items.enumerated() {
            if Task.isCancelled {
                outcome.wasCancelled = true
                break
            }
            progress(index, items.count)
            // Checked again for each video: a recording may have started, or the video begun playing, since the list was made.
            if await isRecording() { break }
            if isBusy(item, await busy()) { continue }
            let check = VideoFolder.validate(target, requiredBytes: item.bytes)
            guard check.isUsable else {
                outcome.warning = (check.message ?? "The video folder cannot be used.")
                break
            }
            let destination = target.appending(path: item.relativePath)
            let move = move
            do {
                try await Task.detached(priority: .utility) { try move(item.source, destination) }.value
                outcome.moved += 1
                outcome.bytes += item.bytes
                outcome.remaining -= 1
            } catch {
                Self.log.error("could not move a video: \(String(describing: error), privacy: .private)")
                outcome.warning = "A video could not be moved to the chosen folder, so it stays in Earmark's folder."
                break
            }
        }
        progress(items.count - outcome.remaining, items.count)
        if let warning = outcome.warning {
            await settings.setWarning(warning)
        } else if !outcome.wasCancelled {
            await settings.setWarning(nil)
        }
        return outcome
    }

    private func isBusy(_ item: Pending, _ busy: RetentionBusy) -> Bool {
        if busy.meetings.contains(item.meetingID) { return true }
        if let id = item.transcriptID, busy.transcripts.contains(id) { return true }
        let directory = item.source.deletingLastPathComponent().standardizedFileURL.path
        return busy.directories.contains { $0.standardizedFileURL.path == directory }
    }
}
