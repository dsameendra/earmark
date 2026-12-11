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
    private let gate: MediaMaintenanceGate
    private var isRunning = false
    private var stopRequested = false
    private var consent: RetentionPlan?
    private static let log = AppLog.logger("meetings.cleanup")

    public init(
        settings: any SettingsStore, transcripts: any TranscriptRepository, meetings: any MeetingRepository,
        media: any MediaRepository, roots: @escaping @Sendable () async -> [URL],
        busy: @escaping @Sendable () async -> RetentionBusy = { RetentionBusy() },
        isRecording: @escaping @Sendable () async -> Bool = { false },
        fileSystem: @escaping @Sendable ([URL]) -> any RetentionFileSystem = { SystemRetentionFileSystem(roots: $0) },
        now: @escaping @Sendable () -> Date = { Date() }, changed: @escaping @Sendable ([TranscriptID]) async -> Void = { _ in },
        gate: MediaMaintenanceGate = MediaMaintenanceGate()
    ) {
        self.gate = gate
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
        // A report dated in the future (a wrong clock) never holds cleanup back.
        if let last = await lastReport() {
            let elapsed = now().timeIntervalSince(last.date)
            if elapsed >= 0, elapsed < 23 * 3600 { return nil }
        }
        return await start(policy: current, plan: nil, allowPermanentDelete: false, requireEnabled: true)
    }

    /// Plans afresh (so anything in use right now is skipped) and executes that plan.
    @discardableResult
    public func run(policy: CleanupPolicy, trigger: Trigger, allowPermanentDelete: Bool) async -> CleanupReport? {
        await start(policy: policy, plan: nil, allowPermanentDelete: allowPermanentDelete, requireEnabled: false)
    }

    /// Executes a plan the user has seen (the sheet's list, or the one they agreed to delete for good). Nothing outside
    /// `plan` is touched, and each item is checked again first: what is in use, newer, pinned or gone by now is skipped
    /// and counted in the report.
    @discardableResult
    public func run(plan: RetentionPlan, trigger: Trigger, allowPermanentDelete: Bool) async -> CleanupReport? {
        await start(policy: plan.policy, plan: plan, allowPermanentDelete: allowPermanentDelete, requireEnabled: false)
    }

    /// What the last run left because the volume has no Trash: the exact files the user is asked about.
    public func consentPlan() -> RetentionPlan? { consent }

    /// Stops a run in progress after the file it is on (the user switched cleanup off).
    public func stop() { if isRunning { stopRequested = true } }

    private func start(policy: CleanupPolicy, plan given: RetentionPlan?, allowPermanentDelete: Bool, requireEnabled: Bool) async -> CleanupReport? {
        // Taken before the first await, so two callers can never both get in.
        guard !isRunning else { return nil }
        isRunning = true
        stopRequested = false
        defer { isRunning = false }
        guard gate.tryAcquire() else { return nil }
        defer { gate.release() }
        if await isRecording() { return nil }
        if requireEnabled, await !self.policy().isEnabled { return nil }
        let plan: RetentionPlan
        if let given { plan = given } else { plan = await self.plan(for: policy) }
        consent = nil
        let (report, noTrash) = await perform(
            plan, revalidate: given != nil, allowPermanentDelete: allowPermanentDelete, requireEnabled: requireEnabled)
        consent = noTrash
        await settings.set(report, for: SettingsKey.meetingCleanupReport)
        Self.log.info("cleanup removed \(report.videos) videos and \(report.audioFiles) audio files")
        return report
    }

    private func perform(
        _ plan: RetentionPlan, revalidate: Bool, allowPermanentDelete: Bool, requireEnabled: Bool
    ) async -> (CleanupReport, RetentionPlan?) {
        let system = makeFileSystem(await roots())
        let fresh: RetentionPlan? = revalidate ? await self.plan(for: plan.policy) : nil
        var report = CleanupReport(date: now(), scope: plan.policy.scope)
        var changedTranscripts: [TranscriptID] = []
        var noTrashItems: [RetentionItem] = []
        for item in plan.items {
            if Task.isCancelled || stopRequested { break }
            if requireEnabled, await !policy().isEnabled { break }
            if await isRecording() { break }  // a meeting started meanwhile
            var wanted = item.files
            if let fresh {
                let current = fresh.items.first { $0.meetingID == item.meetingID }
                let allowed = Set(current?.files.map(\.relativePath) ?? [])
                wanted = item.files.filter { allowed.contains($0.relativePath) }
                report.skippedChanged += item.files.count - wanted.count
            }
            var removed = Set<String>()
            var left: [RetentionPlannedFile] = []
            for file in wanted {
                let copies = system.allCopies(forRelativePath: file.relativePath)
                guard !copies.isEmpty else { continue }  // gone since planning
                var needsConsent = false
                var failed = false
                for copy in copies {
                    switch remove(copy.url, with: system, allowPermanentDelete: allowPermanentDelete) {
                    case .trashed: report.trashedFiles += 1
                    case .deleted: report.deletedFiles += 1
                    case .gone: break
                    case .noTrash: needsConsent = true
                    case .failed: failed = true
                    }
                }
                if needsConsent {
                    report.skippedNoTrash += 1
                    left.append(file)
                }
                if failed { report.failedFiles += 1 }
                guard !needsConsent, !failed else { continue }
                removed.insert(file.relativePath)
                if file.role == .video { report.videos += 1 } else { report.audioFiles += 1 }
                report.bytes += copies.reduce(0) { $0 + $1.bytes }
            }
            if !left.isEmpty {
                var rest = item
                rest.files = left
                noTrashItems.append(rest)
            }
            guard !removed.isEmpty else { continue }
            report.meetings += 1
            if let id = await record(removed: removed, of: item, scope: plan.policy.scope, system: system) { changedTranscripts.append(id) }
        }
        if !changedTranscripts.isEmpty { await changed(changedTranscripts) }
        let consent = noTrashItems.isEmpty ? nil : RetentionPlan(policy: plan.policy, items: noTrashItems, skipped: [])
        return (report, consent)
    }

    private enum Removal { case trashed, deleted, gone, noTrash, failed }

    private func remove(_ url: URL, with system: any RetentionFileSystem, allowPermanentDelete: Bool) -> Removal {
        do {
            try system.moveToTrash(url)
            return .trashed
        } catch is RetentionNoTrashError {
            // Only a volume that really has no Trash leads to the offer; any other failure is just a failure.
            guard allowPermanentDelete else { return .noTrash }
            do {
                try system.deletePermanently(url)
                return .deleted
            } catch {
                return failure(error)
            }
        } catch {
            return failure(error)
        }
    }

    private func failure(_ error: any Error) -> Removal {
        if let cocoa = error as? CocoaError, cocoa.code == .fileNoSuchFile || cocoa.code == .fileReadNoSuchFile { return .gone }
        Self.log.error("could not remove a recording file: \(String(describing: error), privacy: .private)")
        return .failed
    }

    // MARK: Records

    /// Updates the meeting and its media record after files went, so nothing says "missing" for what was removed on purpose.
    /// Video only: the transcript plays the meeting's audio instead and says the video is gone.
    private func record(
        removed: Set<String>, of item: RetentionItem, scope: CleanupScope, system: any RetentionFileSystem
    ) async -> TranscriptID? {
        guard var meeting = try? await meetings.meetings().first(where: { $0.id == item.meetingID }),
            let tracks = meeting.recording?.tracks
        else { return nil }
        // Only audio that is really on the disk can take over from the video.
        let audio = [RecordingTrack.Role.mix, .remote, .mic].lazy.compactMap { role in
            tracks.first { track in
                track.role == role && !removed.contains(track.relativePath) && system.file(forRelativePath: track.relativePath) != nil
            }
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
