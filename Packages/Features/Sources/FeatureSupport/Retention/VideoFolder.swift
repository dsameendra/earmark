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

    /// Puts `source` at `destination`: a rename on the same volume, otherwise copy to a temporary name, check the size,
    /// rename, then delete the source. A failure at any step leaves the source whole and no partial file behind.
    public static func moveSafely(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard !fm.fileExists(atPath: destination.path) else { throw CocoaError(.fileWriteFileExists) }
        let sourceVolume = try? source.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        let targetVolume = try? destination.deletingLastPathComponent().resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
            as? NSObject
        if let sourceVolume, let targetVolume, sourceVolume.isEqual(targetVolume) {
            try fm.moveItem(at: source, to: destination)
            return
        }
        let partial = destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).partial")
        try? fm.removeItem(at: partial)
        do {
            try fm.copyItem(at: source, to: partial)
            let expected = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize
            let copied = try partial.resourceValues(forKeys: [.fileSizeKey]).fileSize
            guard expected == copied else { throw CocoaError(.fileWriteUnknown) }
            try fm.moveItem(at: partial, to: destination)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
        try fm.removeItem(at: source)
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
    private let move: @Sendable (URL, URL) throws -> Void
    private var isMoving = false
    private static let log = AppLog.logger("meetings.videofolder")

    /// - Parameter otherRoots: where videos are written first and may still be (the recordings folder and older places).
    public init(
        settings: VideoFolderSettings, meetings: any MeetingRepository, otherRoots: @escaping @Sendable () async -> [URL],
        busy: @escaping @Sendable () async -> RetentionBusy = { RetentionBusy() },
        move: @escaping @Sendable (URL, URL) throws -> Void = { try VideoFolder.moveSafely(from: $0, to: $1) }
    ) {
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
        let sources = await otherRoots().filter { $0.standardizedFileURL != target.standardizedFileURL }
        var out: [Pending] = []
        for meeting in (try? await meetings.meetings()) ?? [] where meeting.deletedAt == nil {
            guard meeting.transcriptID != nil, meeting.endedAt != nil, !busy.meetings.contains(meeting.id),
                let track = meeting.recording?.tracks.first(where: { $0.role == .video }),
                (track.relativePath as NSString).lastPathComponent == "meeting.mov", MediaFiles.isSafe(track.relativePath)
            else { continue }
            if onlyNew, let since, meeting.startedAt < since { continue }
            if FileManager.default.fileExists(atPath: target.appending(path: track.relativePath).path) { continue }
            guard let source = sources.map({ $0.appending(path: track.relativePath) }).first(where: {
                FileManager.default.isReadableFile(atPath: $0.path)
            }) else { continue }
            if busyDirectories.contains(source.deletingLastPathComponent().standardizedFileURL.path) { continue }
            let bytes = Int64((try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            out.append(Pending(meetingID: meeting.id, relativePath: track.relativePath, source: source, bytes: bytes, recordedAt: meeting.startedAt))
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
        guard !isMoving, let target = await settings.folder() else { return outcome }
        isMoving = true
        defer { isMoving = false }
        let items = await pending(onlyNew: onlyNew)
        outcome.remaining = items.count
        guard !items.isEmpty else { return outcome }
        for (index, item) in items.enumerated() {
            if Task.isCancelled {
                outcome.wasCancelled = true
                break
            }
            progress(index, items.count)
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
}
