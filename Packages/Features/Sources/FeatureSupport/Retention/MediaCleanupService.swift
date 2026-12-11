import AppCore
import Foundation
import os

/// Runs automatic cleanup: plans (the dry run), executes that plan, and keeps the transcript honest about what went.
///
/// Files go to the Trash. A volume with no Trash is skipped (and counted) unless the caller says the user agreed to delete
/// for good, which only the "Clean up now" button can do. The transcript, notes, slides, chat and summaries are never
/// touched: only the meeting's media files and the media records that point at them.
public actor MediaCleanupService {
    public enum Trigger: Sendable { case scheduled, manual }

    private let settings: any SettingsStore
    private let transcripts: any TranscriptRepository
    private let meetings: any MeetingRepository
    private let media: any MediaRepository
    private let roots: @Sendable () async -> [URL]
    private let busy: @Sendable () async -> RetentionBusy
    /// True while a meeting is being recorded: scheduled cleanup waits.
    private let isRecording: @Sendable () async -> Bool
    private let makeFileSystem: @Sendable ([URL]) -> any RetentionFileSystem
    private let now: @Sendable () -> Date
    private let changed: @Sendable ([TranscriptID]) async -> Void
    private var isRunning = false
    private static let log = AppLog.logger("meetings.cleanup")

    public init(
        settings: any SettingsStore, transcripts: any TranscriptRepository, meetings: any MeetingRepository,
        media: any MediaRepository, roots: @escaping @Sendable () async -> [URL],
        busy: @escaping @Sendable () async -> RetentionBusy = { RetentionBusy() },
        isRecording: @escaping @Sendable () async -> Bool = { false },
        fileSystem: @escaping @Sendable ([URL]) -> any RetentionFileSystem = { SystemRetentionFileSystem(roots: $0) },
        now: @escaping @Sendable () -> Date = { Date() }, changed: @escaping @Sendable ([TranscriptID]) async -> Void = { _ in }
    ) {
        self.settings = settings
        self.transcripts = transcripts
        self.meetings = meetings
        self.media = media
        self.roots = roots
        self.busy = busy
        self.isRecording = isRecording
        self.makeFileSystem = fileSystem
        self.now = now
        self.changed = changed
    }

    public func policy() async -> CleanupPolicy {
        await settings.value(for: SettingsKey.meetingCleanupPolicy, as: CleanupPolicy.self) ?? CleanupPolicy()
    }

    public func lastReport() async -> CleanupReport? {
        await settings.value(for: SettingsKey.meetingCleanupReport, as: CleanupReport.self)
    }

    /// The dry run: what a run with `policy` would remove right now.
    public func plan(for policy: CleanupPolicy) async -> RetentionPlan {
        let snapshot = await makeSnapshot()
        let system = makeFileSystem(await roots())
        return RetentionPlanner.plan(policy: policy, snapshot: snapshot, now: now(), fileSystem: system)
    }

    /// Runs cleanup if it is switched on, a day has passed since the last run, and no meeting is being recorded.
    @discardableResult
    public func runIfDue() async -> CleanupReport? {
        let current = await policy()
        guard current.isEnabled, !isRunning else { return nil }
        if let last = await lastReport(), now().timeIntervalSince(last.date) < 23 * 3600 { return nil }
        return await run(policy: current, trigger: .scheduled, allowPermanentDelete: false)
    }

    /// Plans afresh (so anything in use right now is skipped) and executes that plan.
    @discardableResult
    public func run(policy: CleanupPolicy, trigger: Trigger, allowPermanentDelete: Bool) async -> CleanupReport? {
        guard !isRunning else { return nil }
        if trigger == .scheduled, await isRecording() { return nil }
        isRunning = true
        defer { isRunning = false }
        let plan = await plan(for: policy)
        let report = await execute(plan, allowPermanentDelete: allowPermanentDelete)
        await settings.set(report, for: SettingsKey.meetingCleanupReport)
        Self.log.info("cleanup removed \(report.videos) videos and \(report.audioFiles) audio files")
        return report
    }

    /// Executes exactly `plan`. A file that has gone since planning is skipped; nothing outside the plan is touched.
    public func execute(_ plan: RetentionPlan, allowPermanentDelete: Bool) async -> CleanupReport {
        let system = makeFileSystem(await roots())
        var report = CleanupReport(date: now(), scope: plan.policy.scope)
        var changedTranscripts: [TranscriptID] = []
        for item in plan.items {
            if Task.isCancelled { break }
            var removed = Set<String>()
            for file in item.files {
                guard system.file(forRelativePath: file.relativePath) != nil else { continue }  // gone since planning
                switch remove(file, with: system, allowPermanentDelete: allowPermanentDelete) {
                case .trashed:
                    report.trashedFiles += 1
                    removed.insert(file.relativePath)
                case .deleted:
                    report.deletedFiles += 1
                    removed.insert(file.relativePath)
                case .noTrash: report.skippedNoTrash += 1
                case .failed: report.failedFiles += 1
                }
                if removed.contains(file.relativePath) {
                    if file.role == .video { report.videos += 1 } else { report.audioFiles += 1 }
                    report.bytes += file.bytes
                }
            }
            guard !removed.isEmpty else { continue }
            report.meetings += 1
            if let id = await record(removed: removed, of: item, scope: plan.policy.scope) { changedTranscripts.append(id) }
        }
        if !changedTranscripts.isEmpty { await changed(changedTranscripts) }
        return report
    }

    private enum Removal { case trashed, deleted, noTrash, failed }

    private func remove(_ file: RetentionPlannedFile, with system: any RetentionFileSystem, allowPermanentDelete: Bool) -> Removal {
        do {
            try system.moveToTrash(file.url)
            return .trashed
        } catch {
            guard allowPermanentDelete else { return .noTrash }
            do {
                try system.deletePermanently(file.url)
                return .deleted
            } catch {
                Self.log.error("could not remove a recording file: \(String(describing: error), privacy: .private)")
                return .failed
            }
        }
    }

    // MARK: Records

    /// Updates the meeting and its media record after files went, so nothing says "missing" for what was removed on purpose.
    /// Video only: the transcript plays the meeting's audio instead and says the video is gone.
    private func record(removed: Set<String>, of item: RetentionItem, scope: CleanupScope) async -> TranscriptID? {
        guard var meeting = try? await meetings.meetings().first(where: { $0.id == item.meetingID }),
            let tracks = meeting.recording?.tracks
        else { return nil }
        let audio = [RecordingTrack.Role.mix, .remote, .mic].lazy.compactMap { role in
            tracks.first { $0.role == role && !removed.contains($0.relativePath) }
        }.first
        let date = now()
        if scope == .videoOnly {
            meeting.recording?.tracks.removeAll { $0.role == .video && removed.contains($0.relativePath) }
            try? await meetings.save(meeting)
        }
        guard let transcriptID = item.transcriptID else { return nil }
        let all = (try? await transcripts.list(LibraryQuery())) ?? []
        let group = all.filter { $0.meetingID == item.meetingID || $0.id == transcriptID }
        for transcript in group {
            guard let assetID = transcript.mediaAssetID, var asset = try? await media.asset(assetID), asset.isOwnedByLibrary,
                let path = asset.libraryRelativePath, removed.contains(path)
            else { continue }
            switch scope {
            case .videoOnly:
                guard let audio else { asset.removal = MediaRemoval(scope: .videoOnly, date: date); break }
                asset.kind = .audio
                asset.libraryRelativePath = audio.relativePath
                asset.removal = MediaRemoval(scope: .videoOnly, date: date)
            case .allMedia:
                asset.removal = MediaRemoval(scope: .allMedia, date: date)
            }
            try? await media.save(asset)
        }
        return transcriptID
    }

    private func makeSnapshot() async -> RetentionSnapshot {
        let meetingList = (try? await meetings.meetings()) ?? []
        let live = (try? await transcripts.list(LibraryQuery())) ?? []
        let deleted = (try? await transcripts.list(LibraryQuery(deletedOnly: true))) ?? []
        var assets: [MediaAssetID: MediaAsset] = [:]
        for id in Set((live + deleted).compactMap(\.mediaAssetID)) {
            if let asset = try? await media.asset(id) { assets[id] = asset }
        }
        return RetentionSnapshot(meetings: meetingList, transcripts: live + deleted, assets: assets, busy: await busy())
    }
}

/// Starts cleanup shortly after launch, then looks once an hour whether a day has passed (a sleeping Mac makes one long
/// timer unreliable). Runs at utility priority off the main thread and waits while a meeting is recorded.
public final class MediaCleanupScheduler: Sendable {
    private let task = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    private let service: MediaCleanupService
    private let launchDelay: Duration
    private let interval: Duration

    public init(service: MediaCleanupService, launchDelay: Duration = .seconds(45), interval: Duration = .seconds(3600)) {
        self.service = service
        self.launchDelay = launchDelay
        self.interval = interval
    }

    public func start() {
        let service = service
        let delay = launchDelay
        let interval = interval
        let new = Task.detached(priority: .utility) {
            try? await Task.sleep(for: delay)
            while !Task.isCancelled {
                await service.runIfDue()
                try? await Task.sleep(for: interval)
            }
        }
        task.withLock {
            $0?.cancel()
            $0 = new
        }
    }

    public func stop() { task.withLock { $0?.cancel(); $0 = nil } }
}
