import AppCore
import AppKit
import FeatureSupport
import Foundation
import Observation

/// Settings > Meetings > Meeting videos: where videos are kept, the full path, Show in Finder, a folder picker, and the offer
/// to move earlier videos (issue #44). Only videos move; the database, audio and the rest of the library stay put.
@MainActor @Observable
public final class MeetingVideoLocationModel {
    public private(set) var chosenFolder: URL?
    /// The recordings folder: where videos are written first, and stay unless a folder is chosen.
    public private(set) var defaultFolder: URL?
    public private(set) var check: VideoFolderCheck?
    /// Why the last video could not be moved to the chosen folder.
    public private(set) var warning: String?
    public private(set) var errorMessage: String?
    public private(set) var existingCount = 0
    public private(set) var existingBytes: Int64 = 0
    public private(set) var isMoving = false
    public private(set) var progress: (done: Int, total: Int)?
    public private(set) var lastMoved: Int?

    @ObservationIgnored private let settings: VideoFolderSettings
    @ObservationIgnored private let mover: MeetingVideoMover?
    @ObservationIgnored private let recordingsRoot: (@Sendable () async -> URL)?
    @ObservationIgnored private let reveal: @MainActor (URL) -> Void
    @ObservationIgnored private var moveTask: Task<Void, Never>?

    public init(
        store: any SettingsStore, mover: MeetingVideoMover?, recordingsRoot: (@Sendable () async -> URL)?,
        reveal: @escaping @MainActor (URL) -> Void = { url in
            // The folder itself when it exists; otherwise the closest folder that does.
            var target = url
            while !FileManager.default.fileExists(atPath: target.path), target.pathComponents.count > 1 { target.deleteLastPathComponent() }
            NSWorkspace.shared.open(target)
        }
    ) {
        settings = VideoFolderSettings(store: store)
        self.mover = mover
        self.recordingsRoot = recordingsRoot
        self.reveal = reveal
    }

    /// The folder videos are in now.
    public var effectiveFolder: URL? { chosenFolder ?? defaultFolder }
    public var isDefault: Bool { chosenFolder == nil }
    public var canMoveExisting: Bool { mover != nil && existingCount > 0 && !isMoving && chosenFolder != nil && (check?.isUsable ?? false) }

    public func load() async {
        chosenFolder = await settings.folder()
        defaultFolder = await recordingsRoot?()
        warning = await settings.warning()
        refreshCheck()
        await refreshExisting()
    }

    /// Re-reads the warning and the folder state (a drive may have come or gone).
    public func refresh() async { await load() }

    private func refreshCheck() {
        check = chosenFolder.map { VideoFolder.validate($0) }
    }

    private func refreshExisting() async {
        guard let mover, chosenFolder != nil else {
            existingCount = 0
            existingBytes = 0
            return
        }
        let pending = await mover.pending(onlyNew: false)
        existingCount = pending.count
        existingBytes = pending.reduce(0) { $0 + $1.bytes }
    }

    /// Chooses a folder after checking it exists, can be written to and has room; refuses with a message otherwise.
    public func choose(_ url: URL) async {
        let result = VideoFolder.validate(url)
        guard result.isUsable else {
            errorMessage = result.message
            return
        }
        errorMessage = nil
        await settings.choose(url)
        await load()
    }

    /// Videos go back to the recordings folder from now on. Videos already in a chosen folder stay and keep playing.
    public func useDefault() async {
        errorMessage = nil
        await settings.reset()
        await load()
    }

    public func showInFinder() {
        guard let folder = effectiveFolder else { return }
        reveal(folder)
    }

    public func dismissError() { errorMessage = nil }

    /// "Move existing videos": runs in the background with progress; `cancelMoving()` stops between files.
    public func moveExisting() {
        guard canMoveExisting, let mover else { return }
        isMoving = true
        lastMoved = nil
        progress = (0, existingCount)
        let owner = self
        moveTask = Task {
            let outcome = await mover.moveExisting { done, total in
                Task { @MainActor in owner.progress = (done, total) }
            }
            owner.isMoving = false
            owner.progress = nil
            owner.lastMoved = outcome.moved
            await owner.load()
        }
    }

    public func cancelMoving() { moveTask?.cancel() }
}

/// Settings > Meetings > Clean up old recordings (issue #44). Off by default. Switching it on first shows a sheet with a dry
/// run of exactly what would go; the choice is saved only when the user confirms.
@MainActor @Observable
public final class MeetingCleanupModel {
    public private(set) var policy = CleanupPolicy()
    /// The policy waiting for the confirmation sheet, with the dry run for it.
    public private(set) var proposal: CleanupPolicy?
    public private(set) var proposalPlan: RetentionPlan?
    public private(set) var isPlanning = false
    /// The dry run for the saved policy, as "Would remove N videos (X GB) now".
    public private(set) var livePlan: RetentionPlan?
    public private(set) var report: CleanupReport?
    public private(set) var isRunning = false
    /// Files a volume without a Trash would have to delete for good: asks first.
    public private(set) var permanentOffer: Int?
    public var customDaysSelected = false

    @ObservationIgnored private let store: any SettingsStore
    @ObservationIgnored private let service: MediaCleanupService?
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var planTask: Task<Void, Never>?
    @ObservationIgnored private var permanentPlan: RetentionPlan?

    public init(store: any SettingsStore, service: MediaCleanupService?, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.service = service
        self.now = now
    }

    public var isAvailable: Bool { service != nil }

    public func load() async {
        policy = await store.value(for: SettingsKey.meetingCleanupPolicy, as: CleanupPolicy.self) ?? CleanupPolicy()
        customDaysSelected = !CleanupPolicy.presetDays.contains(policy.days)
        report = await service?.lastReport()
        await refreshLivePlan()
    }

    // MARK: Editing

    /// The switch. Turning on asks first; turning off takes effect at once.
    public func setEnabled(_ enabled: Bool) {
        var next = policy
        next.isEnabled = enabled
        if enabled {
            propose(next)
        } else {
            save(next)
            // A run that is under way stops after the file it is on.
            if let service { Task { await service.stop() } }
        }
    }

    public func setDays(_ days: Int) {
        var next = policy
        next.days = CleanupPolicy.clamped(days)
        change(to: next)
    }

    public func setScope(_ scope: CleanupScope) {
        var next = policy
        next.scope = scope
        change(to: next)
    }

    /// A change that would remove more than before asks again; anything gentler is saved at once.
    private func change(to next: CleanupPolicy) {
        guard policy.isEnabled else { return save(next) }
        if next.isBroader(than: policy) { propose(next) } else { save(next) }
    }

    private func propose(_ next: CleanupPolicy) {
        proposal = next
        proposalPlan = nil
        isPlanning = true
        planTask?.cancel()
        planTask = Task { [weak self] in
            guard let self else { return }
            let plan = await service?.plan(for: next) ?? RetentionPlan(policy: next, items: [], skipped: [])
            guard !Task.isCancelled, proposal == next else { return }
            proposalPlan = plan
            isPlanning = false
        }
    }

    /// The user agreed: save, then run once in the background.
    public func confirmProposal() {
        guard let next = proposal else { return }
        // What the sheet listed is what runs (each item is checked again first); nothing the sheet did not show is removed.
        let shown = proposalPlan
        proposal = nil
        proposalPlan = nil
        isPlanning = false
        save(next)
        guard next.isEnabled, let service else { return }
        isRunning = true
        Task { [weak self] in
            let result: CleanupReport?
            if let shown {
                result = await service.run(plan: shown, trigger: .scheduled, allowPermanentDelete: false)
            } else {
                result = await service.run(policy: next, trigger: .scheduled, allowPermanentDelete: false)
            }
            await self?.finish(result)
        }
    }

    public func cancelProposal() {
        planTask?.cancel()
        proposal = nil
        proposalPlan = nil
        isPlanning = false
        // The segmented choice snaps back to what is saved because the view reads `policy`.
        customDaysSelected = !CleanupPolicy.presetDays.contains(policy.days)
    }

    private func save(_ next: CleanupPolicy) {
        policy = next
        let store = store
        Task { [weak self] in
            await store.set(next, for: SettingsKey.meetingCleanupPolicy)
            await self?.refreshLivePlan()
        }
    }

    // MARK: Running

    /// "Clean up now": one run with the saved policy.
    public func cleanUpNow() {
        guard let service, policy.isEnabled, !isRunning else { return }
        isRunning = true
        let current = policy
        Task { [weak self] in
            let result = await service.run(policy: current, trigger: .manual, allowPermanentDelete: false)
            await self?.finish(result)
        }
    }

    /// After the user agreed to delete for good what could not go to the Trash.
    /// Only the files the user was asked about are deleted, not a fresh list.
    public func deletePermanently() {
        guard let service, !isRunning, let agreed = permanentPlan else { return }
        permanentOffer = nil
        permanentPlan = nil
        isRunning = true
        Task { [weak self] in
            let result = await service.run(plan: agreed, trigger: .manual, allowPermanentDelete: true)
            await self?.finish(result)
        }
    }

    public func declinePermanentDelete() {
        permanentOffer = nil
        permanentPlan = nil
    }

    private func finish(_ result: CleanupReport?) async {
        isRunning = false
        if let result {
            report = result
            if result.skippedNoTrash > 0, let consent = await service?.consentPlan() {
                permanentPlan = consent
                permanentOffer = consent.items.reduce(0) { $0 + $1.files.count }
            }
        }
        Task { await refreshLivePlan() }
    }

    private func refreshLivePlan() async {
        guard let service, policy.isEnabled else {
            livePlan = nil
            return
        }
        livePlan = await service.plan(for: policy)
    }

    // MARK: Words

    public static func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }

    /// "Last cleanup: 12 Dec 2026, 3 videos moved to the Trash (4.2 GB)". Says "freed" only for files deleted for good: a file
    /// in the Trash still takes its space until the Trash is emptied.
    public var lastCleanupLine: String {
        guard let report else { return "No cleanup has run yet." }
        let date = report.date.formatted(date: .abbreviated, time: .shortened)
        guard report.removedAnything else {
            return report.skippedNoTrash > 0
                ? "Last cleanup: \(date). Nothing was removed: this disk has no Trash."
                : "Last cleanup: \(date). Nothing needed removing."
        }
        let what = Self.noun(report)
        let size = Self.bytes(report.bytes)
        let kept = report.skippedChanged > 0 ? " \(report.skippedChanged) in use or changed since the list was made were left alone." : ""
        if report.deletedFiles > 0, report.trashedFiles == 0 { return "Last cleanup: \(date), \(what) deleted, \(size) freed.\(kept)" }
        if report.deletedFiles > 0 { return "Last cleanup: \(date), \(what) removed, \(size) (some deleted for good, the rest in the Trash).\(kept)" }
        return "Last cleanup: \(date), \(what) moved to the Trash, \(size). Empty the Trash to free the space.\(kept)"
    }

    private static func noun(_ report: CleanupReport) -> String {
        let videos = report.videos == 1 ? "1 video" : "\(report.videos) videos"
        guard report.audioFiles > 0 else { return videos }
        let audio = report.audioFiles == 1 ? "1 audio file" : "\(report.audioFiles) audio files"
        return report.videos > 0 ? "\(videos) and \(audio)" : audio
    }

    /// "Would remove 3 videos (4.2 GB) right now" for the saved policy.
    public var wouldRemoveLine: String? {
        guard policy.isEnabled, let plan = livePlan else { return nil }
        guard !plan.isEmpty else { return "Nothing is old enough to remove right now." }
        let count = plan.videoCount + plan.audioCount
        let items = count == 1 ? "1 file" : "\(count) files"
        let meetings = plan.items.count == 1 ? "1 meeting" : "\(plan.items.count) meetings"
        return "Right now this would remove \(items) from \(meetings) (\(Self.bytes(plan.totalBytes)))."
    }
}
