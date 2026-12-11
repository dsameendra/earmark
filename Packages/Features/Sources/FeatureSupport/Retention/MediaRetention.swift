import AppCore
import Foundation

// Automatic cleanup of old meeting recordings (issue #44, SCR-035). This file is the pure part: the policy, the file system
// it reads through, and the planner. Nothing here touches the disk or the database, so a dry run and a real run share one
// plan and the tests can inject the clock and a fake file system.

/// What cleanup removes.
public enum CleanupScope: String, Codable, CaseIterable, Sendable {
    /// Only the meeting's video; the audio, transcript, notes and slides stay. The default when cleanup is switched on.
    case videoOnly
    /// The meeting's audio and video. The transcript, notes, slides, chat and summaries still stay.
    case allMedia
}

/// The user's cleanup choice. Off by default.
public struct CleanupPolicy: Codable, Equatable, Sendable {
    public static let presetDays = [7, 14, 30, 60, 90, 180]
    public static let customRange = 1...3650
    public static let defaultDays = 30

    public var isEnabled: Bool
    public var days: Int
    public var scope: CleanupScope

    public init(isEnabled: Bool = false, days: Int = CleanupPolicy.defaultDays, scope: CleanupScope = .videoOnly) {
        self.isEnabled = isEnabled
        self.days = Self.clamped(days)
        self.scope = scope
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            isEnabled: try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false,
            days: try c.decodeIfPresent(Int.self, forKey: .days) ?? Self.defaultDays,
            scope: try c.decodeIfPresent(CleanupScope.self, forKey: .scope) ?? .videoOnly)
    }

    /// At least one day, so a typo can never make cleanup remove today's meeting.
    public static func clamped(_ days: Int) -> Int { min(max(days, customRange.lowerBound), customRange.upperBound) }

    public var interval: TimeInterval { TimeInterval(Self.clamped(days)) * 86_400 }

    /// True when `other` removes something this policy would keep (a shorter age or a wider scope). The sheet that explains
    /// the effect is shown again then.
    public func isBroader(than other: CleanupPolicy) -> Bool {
        days < other.days || (scope == .allMedia && other.scope == .videoOnly)
    }
}

/// What the last cleanup did.
public struct CleanupReport: Codable, Equatable, Sendable {
    public var date: Date
    public var scope: CleanupScope
    /// Meetings whose media was removed.
    public var meetings: Int
    /// Video files removed.
    public var videos: Int
    /// Audio files removed (only with ``CleanupScope/allMedia``).
    public var audioFiles: Int
    public var bytes: Int64
    /// Files that went to the Trash, which frees no space until the Trash is emptied.
    public var trashedFiles: Int
    /// Files deleted for good after the user agreed to it.
    public var deletedFiles: Int
    /// Files left alone because the volume has no Trash and permanent deletion was not agreed.
    public var skippedNoTrash: Int
    /// Files that could not be removed for another reason.
    public var failedFiles: Int
    /// Files left alone because they were in use, or had changed, since the plan was made.
    public var skippedChanged: Int

    public init(
        date: Date, scope: CleanupScope, meetings: Int = 0, videos: Int = 0, audioFiles: Int = 0, bytes: Int64 = 0,
        trashedFiles: Int = 0, deletedFiles: Int = 0, skippedNoTrash: Int = 0, failedFiles: Int = 0, skippedChanged: Int = 0
    ) {
        self.skippedChanged = skippedChanged
        self.date = date
        self.scope = scope
        self.meetings = meetings
        self.videos = videos
        self.audioFiles = audioFiles
        self.bytes = bytes
        self.trashedFiles = trashedFiles
        self.deletedFiles = deletedFiles
        self.skippedNoTrash = skippedNoTrash
        self.failedFiles = failedFiles
    }

    public var removedAnything: Bool { videos + audioFiles > 0 }

    private enum CodingKeys: String, CodingKey {
        case date, scope, meetings, videos, audioFiles, bytes, trashedFiles, deletedFiles, skippedNoTrash, failedFiles, skippedChanged
    }

    /// Reports saved before `skippedChanged` existed still load.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            date: try c.decode(Date.self, forKey: .date), scope: try c.decode(CleanupScope.self, forKey: .scope),
            meetings: try c.decode(Int.self, forKey: .meetings), videos: try c.decode(Int.self, forKey: .videos),
            audioFiles: try c.decode(Int.self, forKey: .audioFiles), bytes: try c.decode(Int64.self, forKey: .bytes),
            trashedFiles: try c.decode(Int.self, forKey: .trashedFiles), deletedFiles: try c.decode(Int.self, forKey: .deletedFiles),
            skippedNoTrash: try c.decode(Int.self, forKey: .skippedNoTrash), failedFiles: try c.decode(Int.self, forKey: .failedFiles),
            skippedChanged: try c.decodeIfPresent(Int.self, forKey: .skippedChanged) ?? 0)
    }
}

/// A file a plan would remove, as the file system reports it.
public struct RetentionFile: Sendable, Equatable {
    public var url: URL
    public var bytes: Int64
    /// When the file itself was last written or created; nil when unknown (then only the meeting's age counts).
    public var modified: Date?
    public init(url: URL, bytes: Int64, modified: Date? = nil) {
        self.url = url
        self.bytes = bytes
        self.modified = modified
    }
}

/// The volume has no Trash. The only failure that may lead to the offer to delete for good.
public struct RetentionNoTrashError: Error, Sendable, Equatable {
    public init() {}
}

/// The disk, as cleanup sees it.
public protocol RetentionFileSystem: Sendable {
    /// The existing file for a stored recording path, or nil when it is not there.
    func file(forRelativePath path: String) -> RetentionFile?
    /// Every copy of a stored recording path, one per root that holds it (a video can sit in two folders after an
    /// interrupted move). The first is the one players use.
    func allCopies(forRelativePath path: String) -> [RetentionFile]
    /// Moves a file to the Trash. Throws ``RetentionNoTrashError`` when the volume has no Trash, any other error otherwise.
    func moveToTrash(_ url: URL) throws
    /// Deletes a file for good. Only called after the user agreed.
    func deletePermanently(_ url: URL) throws
}

extension RetentionFileSystem {
    public func allCopies(forRelativePath path: String) -> [RetentionFile] { file(forRelativePath: path).map { [$0] } ?? [] }
}

/// The real disk. Paths resolve against `roots` in order, like every other reader of recordings. A file is only offered when
/// its real location (symbolic links resolved) is inside a root, so a link can never lead cleanup to a file elsewhere.
public struct SystemRetentionFileSystem: RetentionFileSystem {
    private let roots: [URL]
    public init(roots: [URL]) { self.roots = roots }

    public func file(forRelativePath path: String) -> RetentionFile? { allCopies(forRelativePath: path).first }

    public func allCopies(forRelativePath path: String) -> [RetentionFile] {
        guard MediaFiles.isSafe(path) else { return [] }
        var seen = Set<String>()
        var out: [RetentionFile] = []
        for root in roots {
            let resolved = root.appending(path: path).resolvingSymlinksInPath()
            var base = root.resolvingSymlinksInPath().path
            if !base.hasSuffix("/") { base += "/" }
            guard resolved.path.hasPrefix(base), seen.insert(resolved.path).inserted,
                FileManager.default.isReadableFile(atPath: resolved.path)
            else { continue }
            let values = try? resolved.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .creationDateKey, .contentModificationDateKey])
            guard values?.isRegularFile ?? true else { continue }
            let written = [values?.creationDate, values?.contentModificationDate].compactMap { $0 }.max()
            out.append(RetentionFile(url: resolved, bytes: Int64(values?.fileSize ?? 0), modified: written))
        }
        return out
    }

    public func moveToTrash(_ url: URL) throws {
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        } catch let error as CocoaError where error.code == .featureUnsupported {
            throw RetentionNoTrashError()
        }
    }
    public func deletePermanently(_ url: URL) throws { try FileManager.default.removeItem(at: url) }
}

/// Work that must not be disturbed: cleanup skips these meetings.
public struct RetentionBusy: Sendable, Equatable {
    /// Folders a recording or a queued or running job is using (compared as standardized paths).
    public var directories: [URL]
    public var transcripts: Set<TranscriptID>
    public var meetings: Set<MeetingID>
    public init(directories: [URL] = [], transcripts: Set<TranscriptID> = [], meetings: Set<MeetingID> = []) {
        self.directories = directories
        self.transcripts = transcripts
        self.meetings = meetings
    }
}

extension RetentionBusy {
    /// What is in use right now. Failed jobs count as well (the user may retry them, and a retry needs the files), and so does
    /// anything an export has open.
    public static func make(
        jobs: [Job], recordingDirectories: [URL], playing: Set<TranscriptID>, exporting: Set<TranscriptID>, currentMeeting: MeetingID?
    ) -> RetentionBusy {
        let active = jobs.filter { job in
            switch job.state {
            case .pending, .running, .paused: true
            case .failed: job.deletedAt == nil
            case .completed, .cancelled: false
            }
        }
        var directories = recordingDirectories
        for job in active {
            guard let input = job.input else { continue }
            // A finalization job's input is the meeting's folder; any other job's input is a file in some folder.
            directories.append(job.kind == .finalizeMeeting ? input : input.deletingLastPathComponent())
        }
        var transcripts = Set(active.compactMap(\.transcriptID))
        transcripts.formUnion(playing)
        transcripts.formUnion(exporting)
        return RetentionBusy(directories: directories, transcripts: transcripts, meetings: currentMeeting.map { [$0] } ?? [])
    }
}

/// Everything the planner reads.
public struct RetentionSnapshot: Sendable {
    public var meetings: [Meeting]
    /// Library items and Recently Deleted items alike.
    public var transcripts: [Transcript]
    public var assets: [MediaAssetID: MediaAsset]
    public var busy: RetentionBusy
    public init(
        meetings: [Meeting], transcripts: [Transcript], assets: [MediaAssetID: MediaAsset] = [:], busy: RetentionBusy = RetentionBusy()
    ) {
        self.meetings = meetings
        self.transcripts = transcripts
        self.assets = assets
        self.busy = busy
    }
}

public struct RetentionPlannedFile: Sendable, Equatable {
    public var role: RecordingTrack.Role
    public var relativePath: String
    public var url: URL
    /// Every copy of the file (the first is `url`); all of them go, or the video would survive in another folder.
    public var copies: [URL]
    /// The size of all copies together.
    public var bytes: Int64
    /// When the newest copy was written; nil when unknown.
    public var modified: Date?

    public init(role: RecordingTrack.Role, relativePath: String, url: URL, bytes: Int64, copies: [URL]? = nil, modified: Date? = nil) {
        self.modified = modified
        self.role = role
        self.relativePath = relativePath
        self.url = url
        self.copies = copies ?? [url]
        self.bytes = bytes
    }
}

/// One meeting's media that would go.
public struct RetentionItem: Sendable, Equatable, Identifiable {
    public var id: MeetingID { meetingID }
    public var meetingID: MeetingID
    public var transcriptID: TranscriptID?
    public var title: String
    public var recordedAt: Date
    public var files: [RetentionPlannedFile]
    public var bytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
    public var videoCount: Int { files.filter { $0.role == .video }.count }
}

public enum RetentionSkipReason: String, Sendable, Equatable {
    /// Pinned items are kept.
    case pinned
    /// Recording, being processed, exported, or open in the player.
    case inUse
    /// Another library item uses the same recording.
    case shared
    /// Still in Recently Deleted (that has its own timer).
    case inRecentlyDeleted
    /// Not yet finished or not saved as a transcript.
    case notFinished
    /// "Video only" would leave a meeting with nothing to play, so its video is kept.
    case noAudioToKeep
    /// The file itself is newer than the age limit (for example a video attached to an old meeting a moment ago).
    case recentFile
}

public struct RetentionSkip: Sendable, Equatable {
    public var meetingID: MeetingID
    public var title: String
    public var reason: RetentionSkipReason
}

/// What a run would do (the dry run) and what a run does. The executor consumes exactly this value.
public struct RetentionPlan: Sendable, Equatable {
    public var policy: CleanupPolicy
    /// Oldest first.
    public var items: [RetentionItem]
    public var skipped: [RetentionSkip]
    public init(policy: CleanupPolicy, items: [RetentionItem], skipped: [RetentionSkip]) {
        self.policy = policy
        self.items = items
        self.skipped = skipped
    }
    public var isEmpty: Bool { items.isEmpty }
    public var totalBytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
    public var videoCount: Int { items.reduce(0) { $0 + $1.videoCount } }
    public var audioCount: Int { items.reduce(0) { $0 + $1.files.count - $1.videoCount } }
    public func skipped(for reason: RetentionSkipReason) -> Int { skipped.filter { $0.reason == reason }.count }
}

public enum RetentionPlanner {
    /// The meetings older than the policy's age whose media may go. A meeting is removed once `now - end` is **at least**
    /// `days` days (exactly N days old is removed). The age counts from the end of the meeting, or its start if it has none.
    public static func plan(
        policy: CleanupPolicy, snapshot: RetentionSnapshot, now: Date, fileSystem: any RetentionFileSystem
    ) -> RetentionPlan {
        var items: [RetentionItem] = []
        var skipped: [RetentionSkip] = []
        let busyDirectories = Set(snapshot.busy.directories.map { $0.standardizedFileURL.path })
        let paths = pathOwners(in: snapshot)
        for meeting in snapshot.meetings where meeting.deletedAt == nil {
            guard let recording = meeting.recording else { continue }
            let recordedAt = meeting.endedAt ?? meeting.startedAt
            guard now.timeIntervalSince(recordedAt) >= policy.interval else { continue }
            let files = existingFiles(of: recording, fileSystem: fileSystem)
            let inScope = files.filter { policy.scope == .allMedia || $0.role == .video }
            guard !inScope.isEmpty else { continue }
            // The file's own age counts too: a video attached today to an old meeting is not old.
            let removable = inScope.filter { file in file.modified.map { now.timeIntervalSince($0) >= policy.interval } ?? true }
            let group = transcripts(of: meeting, in: snapshot.transcripts)
            let title = group.final?.title ?? meeting.title ?? "Meeting"
            func skip(_ reason: RetentionSkipReason) { skipped.append(RetentionSkip(meetingID: meeting.id, title: title, reason: reason)) }
            guard let final = group.final, meeting.endedAt != nil else { skip(.notFinished); continue }
            if removable.isEmpty { skip(.recentFile); continue }
            if final.deletedAt != nil { skip(.inRecentlyDeleted); continue }
            if group.all.contains(where: { $0.pinOrder != nil }) { skip(.pinned); continue }
            let busyHere = snapshot.busy.meetings.contains(meeting.id) || group.all.contains { snapshot.busy.transcripts.contains($0.id) }
            let inBusyFolder = removable.contains { busyDirectories.contains($0.url.deletingLastPathComponent().standardizedFileURL.path) }
            if busyHere || inBusyFolder { skip(.inUse); continue }
            if isShared(group: group.all, in: snapshot) || sharesPath(meeting, files: removable, owners: paths) { skip(.shared); continue }
            if policy.scope == .videoOnly, !files.contains(where: { $0.role != .video }) {
                // The audio is what keeps the meeting playable once the video is gone.
                skip(.noAudioToKeep)
                continue
            }
            items.append(
                RetentionItem(
                    meetingID: meeting.id, transcriptID: final.id, title: title, recordedAt: recordedAt, files: removable))
        }
        items.sort { ($0.recordedAt, $0.meetingID.rawValue.uuidString) < ($1.recordedAt, $1.meetingID.rawValue.uuidString) }
        return RetentionPlan(policy: policy, items: items, skipped: skipped)
    }

    /// Every track file that exists, once each (video, then audio).
    private static func existingFiles(
        of recording: Recording, fileSystem: any RetentionFileSystem
    ) -> [RetentionPlannedFile] {
        var seen = Set<String>()
        var out: [RetentionPlannedFile] = []
        for track in recording.tracks where seen.insert(track.relativePath).inserted {
            let copies = fileSystem.allCopies(forRelativePath: track.relativePath)
            guard let file = copies.first else { continue }
            // The newest copy decides how old the file is.
            let modified = copies.compactMap(\.modified).max()
            out.append(
                RetentionPlannedFile(
                    role: track.role, relativePath: track.relativePath, url: file.url, bytes: copies.reduce(0) { $0 + $1.bytes },
                    copies: copies.map(\.url), modified: modified))
        }
        return out
    }

    /// Which meetings and library items name each recording path (by track, and by media asset).
    private static func pathOwners(in snapshot: RetentionSnapshot) -> [String: Set<MeetingID>] {
        var owners: [String: Set<MeetingID>] = [:]
        for meeting in snapshot.meetings {
            for track in meeting.recording?.tracks ?? [] { owners[track.relativePath, default: []].insert(meeting.id) }
        }
        return owners
    }

    /// Another meeting's track, or another library item's media asset, uses one of these files.
    private static func sharesPath(_ meeting: Meeting, files: [RetentionPlannedFile], owners: [String: Set<MeetingID>]) -> Bool {
        files.contains { file in owners[file.relativePath]?.contains { $0 != meeting.id } == true }
    }

    private static func transcripts(of meeting: Meeting, in all: [Transcript]) -> (final: Transcript?, all: [Transcript]) {
        let final = meeting.transcriptID.flatMap { id in all.first { $0.id == id } }
        let group = all.filter { $0.meetingID == meeting.id || $0.id == meeting.transcriptID || $0.id == final?.revisionOf }
        return (final, group)
    }

    /// Another library item outside this meeting points at the same media asset (for example a duplicate).
    private static func isShared(group: [Transcript], in snapshot: RetentionSnapshot) -> Bool {
        let own = Set(group.map(\.id))
        let assets = Set(group.compactMap(\.mediaAssetID))
        guard !assets.isEmpty else { return false }
        let paths = Set(assets.compactMap { snapshot.assets[$0]?.libraryRelativePath })
        return snapshot.transcripts.contains { other in
            guard !own.contains(other.id), let id = other.mediaAssetID else { return false }
            if assets.contains(id) { return true }
            // Another asset row can point at the very same file.
            return snapshot.assets[id]?.libraryRelativePath.map(paths.contains) == true
        }
    }
}
