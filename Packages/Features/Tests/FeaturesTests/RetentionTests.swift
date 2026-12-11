import AppCore
import FeatureSupport
import Foundation
import Testing

/// Issue #44: the retention planner (pure, injected clock and file system) and the cleanup service that executes its plan.
final class FakeRetentionFiles: RetentionFileSystem, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Int64]
    private(set) var trashed: [String] = []
    private(set) var deleted: [String] = []
    var hasTrash = true
    var failOn: Set<String> = []
    /// Paths whose move to the Trash fails with an ordinary error (a permission, a lock) while deleting would still work.
    var trashFails: Set<String> = []
    /// When each file was last written (default: long ago).
    var modified: [String: Date] = [:]
    /// Extra copies of a stored path, as other stored names (a second root holding the same video).
    var duplicates: [String: [String]] = [:]
    /// A stored path whose file now lives under another name (a video the mover renamed after the plan was made).
    var relocated: [String: String] = [:]

    init(_ files: [String: Int64]) { self.files = files }

    func file(forRelativePath path: String) -> RetentionFile? {
        allCopies(forRelativePath: path).first
    }

    func allCopies(forRelativePath path: String) -> [RetentionFile] {
        lock.withLock {
            ([relocated[path] ?? path] + (duplicates[path] ?? [])).compactMap { name in
                files[name].map { RetentionFile(url: URL(fileURLWithPath: "/fake/\(name)"), bytes: $0, modified: modified[name]) }
            }
        }
    }

    func moveToTrash(_ url: URL) throws {
        let path = String(url.path.dropFirst("/fake/".count))
        try lock.withLock {
            guard hasTrash else { throw RetentionNoTrashError() }
            guard !failOn.contains(path), !trashFails.contains(path) else { throw CocoaError(.fileWriteNoPermission) }
            files[path] = nil
            trashed.append(path)
        }
    }

    func deletePermanently(_ url: URL) throws {
        let path = String(url.path.dropFirst("/fake/".count))
        try lock.withLock {
            guard !failOn.contains(path) else { throw CocoaError(.fileWriteUnknown) }
            files[path] = nil
            deleted.append(path)
        }
    }

    var remaining: Set<String> { lock.withLock { Set(files.keys) } }

    /// Moves a file to another stored name and points the original path at it.
    func relocate(_ path: String, to name: String) {
        lock.withLock {
            files[name] = files[path]
            files[path] = nil
            relocated[path] = name
        }
    }

    /// Adds a second copy of `path` under another name.
    func add(_ name: String, bytes: Int64, duplicateOf path: String) {
        lock.withLock {
            files[name] = bytes
            duplicates[path, default: []].append(name)
        }
    }
}

private let day: TimeInterval = 86_400
private let now = Date(timeIntervalSince1970: 1_800_000_000)

private struct Fixture {
    var meeting: Meeting
    var transcript: Transcript
    var asset: MediaAsset

    /// A finished meeting that ended `age` seconds before `now`, with video and mix, plus its transcript and video asset.
    init(age: TimeInterval, name: String, audio: Bool = true, pinned: Bool = false) {
        let id = MeetingID()
        let transcriptID = TranscriptID()
        var tracks = [RecordingTrack(role: .video, relativePath: "\(name)/meeting.mov")]
        if audio { tracks.append(RecordingTrack(role: .mix, relativePath: "\(name)/mix.m4a")) }
        asset = MediaAsset(kind: .video, libraryRelativePath: "\(name)/meeting.mov", duration: 60, isOwnedByLibrary: true)
        meeting = Meeting(
            id: id, app: .zoom, startedAt: now.addingTimeInterval(-age - 3600), endedAt: now.addingTimeInterval(-age),
            transcriptID: transcriptID, recording: Recording(tracks: tracks, duration: 60))
        transcript = Transcript(
            id: transcriptID, title: name, source: .meeting, mediaAssetID: asset.id, meetingID: id,
            pinOrder: pinned ? 0 : nil)
    }

    var files: [String: Int64] { ["\(transcript.title)/meeting.mov": 1_000, "\(transcript.title)/mix.m4a": 100] }
}

private func snapshot(_ fixtures: [Fixture], busy: RetentionBusy = RetentionBusy(), extra: [Transcript] = []) -> RetentionSnapshot {
    RetentionSnapshot(
        meetings: fixtures.map(\.meeting), transcripts: fixtures.map(\.transcript) + extra,
        assets: Dictionary(uniqueKeysWithValues: fixtures.map { ($0.asset.id, $0.asset) }), busy: busy)
}

private func fakeFiles(_ fixtures: [Fixture]) -> FakeRetentionFiles {
    FakeRetentionFiles(fixtures.reduce(into: [:]) { $0.merge($1.files) { a, _ in a } })
}

@Suite struct RetentionPlannerTests {
    @Test func policyDefaultsAreOffThirtyDaysVideoOnly() {
        let policy = CleanupPolicy()
        #expect(!policy.isEnabled && policy.days == 30 && policy.scope == .videoOnly)
        #expect(CleanupPolicy(days: 0).days == 1 && CleanupPolicy(days: -4).days == 1)
        #expect(CleanupPolicy.presetDays == [7, 14, 30, 60, 90, 180])
    }

    @Test func ageBoundaryRemovesExactlyAtTheLimitAndKeepsOneSecondYounger() {
        let old = Fixture(age: 30 * day, name: "exact")
        let younger = Fixture(age: 30 * day - 1, name: "younger")
        let fixtures = [old, younger]
        let plan = RetentionPlanner.plan(
            policy: CleanupPolicy(isEnabled: true, days: 30), snapshot: snapshot(fixtures), now: now, fileSystem: fakeFiles(fixtures))
        #expect(plan.items.map(\.title) == ["exact"])
        #expect(plan.skipped.isEmpty)
    }

    @Test func videoOnlyPlansTheVideoAndKeepsAudio() {
        let item = Fixture(age: 40 * day, name: "a")
        let plan = RetentionPlanner.plan(
            policy: CleanupPolicy(isEnabled: true, days: 30), snapshot: snapshot([item]), now: now, fileSystem: fakeFiles([item]))
        #expect(plan.items.count == 1)
        #expect(plan.items[0].files.map(\.relativePath) == ["a/meeting.mov"])
        #expect(plan.videoCount == 1 && plan.audioCount == 0 && plan.totalBytes == 1_000)
    }

    @Test func allMediaPlansAudioAndVideo() {
        let item = Fixture(age: 40 * day, name: "a")
        let plan = RetentionPlanner.plan(
            policy: CleanupPolicy(isEnabled: true, days: 30, scope: .allMedia), snapshot: snapshot([item]), now: now,
            fileSystem: fakeFiles([item]))
        #expect(Set(plan.items[0].files.map(\.relativePath)) == ["a/meeting.mov", "a/mix.m4a"])
        #expect(plan.videoCount == 1 && plan.audioCount == 1 && plan.totalBytes == 1_100)
    }

    @Test func videoOnlyNeverStripsAMeetingOfItsOnlyRecording() {
        let item = Fixture(age: 90 * day, name: "silent", audio: false)
        let plan = RetentionPlanner.plan(
            policy: CleanupPolicy(isEnabled: true, days: 30), snapshot: snapshot([item]), now: now, fileSystem: fakeFiles([item]))
        #expect(plan.isEmpty)
        #expect(plan.skipped(for: .noAudioToKeep) == 1)
    }

    @Test func pinnedItemsAreKept() {
        let pinned = Fixture(age: 90 * day, name: "pinned", pinned: true)
        let plain = Fixture(age: 90 * day, name: "plain")
        let plan = RetentionPlanner.plan(
            policy: CleanupPolicy(isEnabled: true, days: 30), snapshot: snapshot([pinned, plain]), now: now,
            fileSystem: fakeFiles([pinned, plain]))
        #expect(plan.items.map(\.title) == ["plain"])
        #expect(plan.skipped(for: .pinned) == 1)
    }

    @Test func recordingProcessingExportingAndPlayingItemsAreSkipped() {
        let recording = Fixture(age: 90 * day, name: "recording")
        let job = Fixture(age: 90 * day, name: "job")
        let folder = Fixture(age: 90 * day, name: "folder")
        let fixtures = [recording, job, folder]
        let busy = RetentionBusy(
            directories: [URL(fileURLWithPath: "/fake/folder")], transcripts: [job.transcript.id], meetings: [recording.meeting.id])
        let plan = RetentionPlanner.plan(
            policy: CleanupPolicy(isEnabled: true, days: 30), snapshot: snapshot(fixtures, busy: busy), now: now,
            fileSystem: fakeFiles(fixtures))
        #expect(plan.isEmpty)
        #expect(plan.skipped(for: .inUse) == 3)
    }

    @Test func recentlyDeletedUnfinishedAndSharedItemsAreSkipped() {
        var deleted = Fixture(age: 90 * day, name: "deleted")
        deleted.transcript.deletedAt = now
        var unfinished = Fixture(age: 90 * day, name: "unfinished")
        unfinished.meeting.endedAt = nil
        unfinished.meeting.startedAt = now.addingTimeInterval(-90 * day)
        let shared = Fixture(age: 90 * day, name: "shared")
        let duplicate = Transcript(title: "copy", source: .file, mediaAssetID: shared.asset.id)
        let fixtures = [deleted, unfinished, shared]
        let plan = RetentionPlanner.plan(
            policy: CleanupPolicy(isEnabled: true, days: 30), snapshot: snapshot(fixtures, extra: [duplicate]), now: now,
            fileSystem: fakeFiles(fixtures))
        #expect(plan.isEmpty)
        #expect(plan.skipped(for: .inRecentlyDeleted) == 1)
        #expect(plan.skipped(for: .notFinished) == 1)
        #expect(plan.skipped(for: .shared) == 1)
    }

    @Test func recordingsMadeBeforeTheSettingWasEnabledAreIncludedAndOldestComesFirst() {
        let a = Fixture(age: 50 * day, name: "newer")
        let b = Fixture(age: 400 * day, name: "ancient")
        let c = Fixture(age: 100 * day, name: "middle")
        let plan = RetentionPlanner.plan(
            policy: CleanupPolicy(isEnabled: true, days: 30), snapshot: snapshot([a, b, c]), now: now, fileSystem: fakeFiles([a, b, c]))
        #expect(plan.items.map(\.title) == ["ancient", "middle", "newer"])
    }

    @Test func meetingsWithoutFilesAreIgnored() {
        let gone = Fixture(age: 90 * day, name: "gone")
        let plan = RetentionPlanner.plan(
            policy: CleanupPolicy(isEnabled: true, days: 30), snapshot: snapshot([gone]), now: now, fileSystem: FakeRetentionFiles([:]))
        #expect(plan.isEmpty && plan.skipped.isEmpty)
    }

    @Test func policyBroaderComparison() {
        let base = CleanupPolicy(isEnabled: true, days: 30, scope: .videoOnly)
        #expect(CleanupPolicy(isEnabled: true, days: 14).isBroader(than: base))
        #expect(CleanupPolicy(isEnabled: true, days: 30, scope: .allMedia).isBroader(than: base))
        #expect(!CleanupPolicy(isEnabled: true, days: 60).isBroader(than: base))
        #expect(!base.isBroader(than: base))
    }
}

@Suite struct MediaCleanupServiceTests {
    private func service(
        _ fixtures: [Fixture], files: FakeRetentionFiles, store: InMemorySettingsStore = InMemorySettingsStore(),
        busy: RetentionBusy = RetentionBusy(), recording: Bool = false, extra: [Transcript] = []
    ) -> (MediaCleanupService, InMemoryMedia, InMemoryMeetings, InMemoryTranscripts, InMemorySettingsStore) {
        let media = InMemoryMedia(items: fixtures.map(\.asset))
        let meetings = InMemoryMeetings(items: fixtures.map(\.meeting))
        let transcripts = InMemoryTranscripts(items: fixtures.map(\.transcript) + extra)
        let service = MediaCleanupService(
            settings: store, transcripts: transcripts, meetings: meetings, media: media, roots: { [] }, busy: { busy },
            isRecording: { recording }, fileSystem: { _ in files }, now: { now })
        return (service, media, meetings, transcripts, store)
    }

    @Test func dryRunEqualsTheRealRun() async throws {
        let fixtures = [Fixture(age: 90 * day, name: "a"), Fixture(age: 45 * day, name: "b"), Fixture(age: 2 * day, name: "c")]
        let files = fakeFiles(fixtures)
        let (service, _, _, _, _) = service(fixtures, files: files)
        let policy = CleanupPolicy(isEnabled: true, days: 30)
        let plan = await service.plan(for: policy)
        let report = try #require(await service.run(policy: policy, trigger: .manual, allowPermanentDelete: false))
        #expect(Set(files.trashed) == Set(plan.items.flatMap { $0.files.map(\.relativePath) }))
        #expect(report.videos == plan.videoCount && report.bytes == plan.totalBytes && report.meetings == plan.items.count)
        #expect(report.trashedFiles == 2 && report.deletedFiles == 0)
        #expect(files.remaining.contains("c/meeting.mov"))
        // Nothing is left to do the second time.
        #expect(await service.plan(for: policy).isEmpty)
    }

    @Test func videoOnlyRepointsTheAssetToAudioAndMarksIt() async throws {
        let item = Fixture(age: 90 * day, name: "a")
        let files = fakeFiles([item])
        let (service, media, meetings, transcripts, _) = service([item], files: files)
        await service.run(policy: CleanupPolicy(isEnabled: true, days: 30), trigger: .manual, allowPermanentDelete: false)
        let asset = try #require(await media.asset(item.asset.id))
        #expect(asset.kind == .audio && asset.libraryRelativePath == "a/mix.m4a")
        #expect(asset.removal?.scope == .videoOnly && asset.removal?.date == now)
        let tracks = try #require(await meetings.meetings().first?.recording?.tracks)
        #expect(tracks.map(\.role) == [.mix])
        // The transcript row is untouched: nothing but media is removed.
        #expect(try await transcripts.transcript(item.transcript.id) == item.transcript)
        #expect(files.remaining == ["a/mix.m4a"])
    }

    @Test func allMediaKeepsThePathAndMarksTheAsset() async throws {
        let item = Fixture(age: 90 * day, name: "a")
        let files = fakeFiles([item])
        let (service, media, meetings, _, _) = service([item], files: files)
        await service.run(policy: CleanupPolicy(isEnabled: true, days: 30, scope: .allMedia), trigger: .manual, allowPermanentDelete: false)
        let asset = try #require(await media.asset(item.asset.id))
        #expect(asset.libraryRelativePath == "a/meeting.mov" && asset.removal?.scope == .allMedia)
        #expect(files.remaining.isEmpty)
        #expect(try await meetings.meetings().first?.recording?.tracks.count == 2)
    }

    @Test func noTrashSkipsInTheBackgroundAndDeletesOnlyWithConsent() async throws {
        let item = Fixture(age: 90 * day, name: "a")
        let files = fakeFiles([item])
        files.hasTrash = false
        let (service, media, _, _, _) = service([item], files: files)
        let policy = CleanupPolicy(isEnabled: true, days: 30)
        let skipped = try #require(await service.run(policy: policy, trigger: .scheduled, allowPermanentDelete: false))
        #expect(skipped.skippedNoTrash == 1 && skipped.videos == 0 && files.remaining.count == 2)
        #expect(try await media.asset(item.asset.id)?.removal == nil)
        let agreed = try #require(await service.run(policy: policy, trigger: .manual, allowPermanentDelete: true))
        #expect(agreed.deletedFiles == 1 && agreed.trashedFiles == 0 && files.deleted == ["a/meeting.mov"])
    }

    @Test func aFailedFileLeavesTheRecordsAlone() async throws {
        let item = Fixture(age: 90 * day, name: "a")
        let files = fakeFiles([item])
        files.failOn = ["a/meeting.mov"]
        let (service, media, _, _, _) = service([item], files: files)
        let report = try #require(
            await service.run(policy: CleanupPolicy(isEnabled: true, days: 30), trigger: .manual, allowPermanentDelete: true))
        #expect(report.failedFiles == 1 && !report.removedAnything)
        #expect(try await media.asset(item.asset.id) == item.asset)
    }

    @Test func scheduledRunWaitsForRecordingsAndForADayToPass() async throws {
        let item = Fixture(age: 90 * day, name: "a")
        let files = fakeFiles([item])
        let store = InMemorySettingsStore()
        await store.set(CleanupPolicy(isEnabled: true, days: 30), for: SettingsKey.meetingCleanupPolicy)
        let (waiting, _, _, _, _) = service([item], files: files, store: store, recording: true)
        #expect(await waiting.runIfDue() == nil && files.trashed.isEmpty)
        let (ready, _, _, _, _) = service([item], files: files, store: store)
        #expect(await ready.runIfDue() != nil)
        #expect(await ready.runIfDue() == nil, "a second tick within the day does nothing")
        #expect(await ready.lastReport()?.date == now)
    }

    @Test func offByDefaultMeansNothingRuns() async {
        let item = Fixture(age: 90 * day, name: "a")
        let files = fakeFiles([item])
        let (service, _, _, _, _) = service([item], files: files)
        #expect(await service.runIfDue() == nil && files.trashed.isEmpty)
    }
}

// MARK: Safety review (data safety of cleanup, move and export)

private struct Rig {
    var service: MediaCleanupService
    var media: InMemoryMedia
    var meetings: InMemoryMeetings
    var transcripts: InMemoryTranscripts
    var store: InMemorySettingsStore
}

private func rig(
    _ fixtures: [Fixture], files: FakeRetentionFiles, store: InMemorySettingsStore = InMemorySettingsStore(),
    busy: RetentionBusy = RetentionBusy(), extra: [Transcript] = [], extraAssets: [MediaAsset] = [],
    meetingsOverride: [Meeting]? = nil, gate: MediaMaintenanceGate = MediaMaintenanceGate(),
    isRecording: @escaping @Sendable () async -> Bool = { false }
) -> Rig {
    let media = InMemoryMedia(items: fixtures.map(\.asset) + extraAssets)
    let meetings = InMemoryMeetings(items: meetingsOverride ?? fixtures.map(\.meeting))
    let transcripts = InMemoryTranscripts(items: fixtures.map(\.transcript) + extra)
    let service = MediaCleanupService(
        settings: store, transcripts: transcripts, meetings: meetings, media: media, roots: { [] }, busy: { busy },
        isRecording: isRecording, fileSystem: { _ in files }, now: { now }, gate: gate)
    return Rig(service: service, media: media, meetings: meetings, transcripts: transcripts, store: store)
}

private let policy30 = CleanupPolicy(isEnabled: true, days: 30)

@Suite struct MediaSafetyBusyTests {
    private func job(_ state: JobState, kind: JobKind = .finalizeMeeting, deleted: Bool = false) -> Job {
        Job(kind: kind, state: state, input: URL(fileURLWithPath: "/rec/m1"), transcriptID: nil, deletedAt: deleted ? now : nil)
    }

    @Test func failedFinalizeJobsAndExportsCountAsBusyButFinishedOnesDoNot() {
        let exporting = TranscriptID()
        let busy = RetentionBusy.make(
            jobs: [job(.failed), job(.completed, kind: .finalizeMeeting), job(.cancelled)], recordingDirectories: [], playing: [],
            exporting: [exporting], currentMeeting: nil)
        #expect(busy.directories.map(\.path) == ["/rec/m1"], "a failed job may be retried, so its folder stays")
        #expect(busy.transcripts == [exporting])
        let dismissed = RetentionBusy.make(
            jobs: [job(.failed, deleted: true)], recordingDirectories: [], playing: [], exporting: [], currentMeeting: nil)
        #expect(dismissed.directories.isEmpty)
        let running = RetentionBusy.make(jobs: [job(.running), job(.paused)], recordingDirectories: [], playing: [], exporting: [], currentMeeting: nil)
        #expect(running.directories.count == 2)
    }

    @Test func aMeetingWithoutAFinalTranscriptIsNeverCleaned() {
        var item = Fixture(age: 90 * day, name: "a")
        item.meeting.transcriptID = nil
        let plan = RetentionPlanner.plan(
            policy: policy30, snapshot: snapshot([item]), now: now, fileSystem: fakeFiles([item]))
        #expect(plan.isEmpty && plan.skipped(for: .notFinished) == 1)
    }

    @Test func aFailedJobProtectsItsMeetingFromCleanup() {
        let item = Fixture(age: 90 * day, name: "a")
        let busy = RetentionBusy.make(
            jobs: [Job(kind: .finalizeMeeting, state: .failed, input: URL(fileURLWithPath: "/fake/a"))], recordingDirectories: [],
            playing: [], exporting: [], currentMeeting: nil)
        let plan = RetentionPlanner.plan(
            policy: CleanupPolicy(isEnabled: true, days: 30, scope: .allMedia), snapshot: snapshot([item], busy: busy), now: now,
            fileSystem: fakeFiles([item]))
        #expect(plan.isEmpty && plan.skipped(for: .inUse) == 1)
    }

    @Test func anExportLeaseProtectsUntilItIsDropped() {
        let gate = MediaMaintenanceGate()
        let id = TranscriptID()
        var lease: MediaUseLease? = gate.exportLease(for: [id])
        #expect(gate.exportingTranscripts == [id] && lease != nil)
        lease = nil
        #expect(gate.exportingTranscripts.isEmpty)
    }
}

@Suite struct MediaSafetyPlannerTests {
    @Test func aVideoAttachedTodayToAnOldMeetingIsNotOldEnoughToRemove() {
        let item = Fixture(age: 90 * day, name: "a")
        let files = fakeFiles([item])
        files.modified["a/meeting.mov"] = now.addingTimeInterval(-3600)
        let plan = RetentionPlanner.plan(policy: policy30, snapshot: snapshot([item]), now: now, fileSystem: files)
        #expect(plan.isEmpty && plan.skipped(for: .recentFile) == 1)
        files.modified["a/meeting.mov"] = now.addingTimeInterval(-31 * day)
        #expect(RetentionPlanner.plan(policy: policy30, snapshot: snapshot([item]), now: now, fileSystem: files).items.count == 1)
    }

    @Test func anotherAssetRowPointingAtTheSameFileCountsAsSharing() {
        let item = Fixture(age: 90 * day, name: "a")
        let other = MediaAsset(kind: .video, libraryRelativePath: "a/meeting.mov", duration: 60, isOwnedByLibrary: true)
        let copy = Transcript(title: "copy", source: .file, mediaAssetID: other.id)
        var snap = snapshot([item], extra: [copy])
        snap.assets[other.id] = other
        let plan = RetentionPlanner.plan(policy: policy30, snapshot: snap, now: now, fileSystem: fakeFiles([item]))
        #expect(plan.isEmpty && plan.skipped(for: .shared) == 1)
    }

    @Test func aMeetingSharingATrackPathWithAnotherMeetingIsKept() {
        let item = Fixture(age: 90 * day, name: "a")
        let twin = Fixture(age: 5 * day, name: "a")
        let plan = RetentionPlanner.plan(
            policy: policy30, snapshot: RetentionSnapshot(meetings: [item.meeting, twin.meeting], transcripts: [item.transcript, twin.transcript]),
            now: now, fileSystem: fakeFiles([item]))
        #expect(plan.isEmpty && plan.skipped(for: .shared) == 1)
    }

    @Test func aSymbolicLinkCanNeverLeadOutsideTheRoots() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("retention-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("root", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 10).write(to: outside.appendingPathComponent("meeting.mov"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("a"), withDestinationURL: outside)
        let system = SystemRetentionFileSystem(roots: [root])
        #expect(system.file(forRelativePath: "a/meeting.mov") == nil)
        #expect(system.allCopies(forRelativePath: "a/meeting.mov").isEmpty)
        // An ordinary file in the root is still found, and carries its own age.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("b"), withIntermediateDirectories: true)
        try Data(repeating: 1, count: 10).write(to: root.appendingPathComponent("b/meeting.mov"))
        let found = try #require(system.file(forRelativePath: "b/meeting.mov"))
        #expect(found.bytes == 10 && found.modified != nil)
    }
}

@Suite struct MediaSafetyServiceTests {
    @Test func anOrdinaryTrashFailureNeverLeadsToDeleting() async throws {
        let item = Fixture(age: 90 * day, name: "a")
        let files = fakeFiles([item])
        files.trashFails = ["a/meeting.mov"]
        let r = rig([item], files: files)
        let report = try #require(await r.service.run(policy: policy30, trigger: .manual, allowPermanentDelete: true))
        #expect(report.failedFiles == 1 && report.deletedFiles == 0 && report.skippedNoTrash == 0)
        #expect(files.deleted.isEmpty && files.remaining.contains("a/meeting.mov"))
        #expect(await r.service.consentPlan() == nil)
    }

    @Test func deletingForGoodExecutesOnlyTheFilesTheUserWasAskedAbout() async throws {
        let first = Fixture(age: 90 * day, name: "a")
        let second = Fixture(age: 80 * day, name: "b")
        let files = fakeFiles([first, second])
        files.hasTrash = false
        let r = rig([first], files: files)
        let report = try #require(await r.service.run(policy: policy30, trigger: .scheduled, allowPermanentDelete: false))
        #expect(report.skippedNoTrash == 1)
        let consent = try #require(await r.service.consentPlan())
        #expect(consent.items.flatMap { $0.files.map(\.relativePath) } == ["a/meeting.mov"])
        // Another old meeting appears while the dialog is open.
        try await r.meetings.save(second.meeting)
        try await r.transcripts.save(second.transcript)
        try await r.media.save(second.asset)
        let agreed = try #require(await r.service.run(plan: consent, trigger: .manual, allowPermanentDelete: true))
        #expect(agreed.deletedFiles == 1)
        #expect(files.deleted == ["a/meeting.mov"], "the new meeting was never part of what the user agreed to")
        #expect(files.remaining.contains("b/meeting.mov"))
    }

    @Test func theRealRunExecutesWhatTheSheetShowedAndSkipsWhatChanged() async throws {
        let shown = Fixture(age: 90 * day, name: "a")
        var pinnedLater = Fixture(age: 80 * day, name: "b")
        let late = Fixture(age: 70 * day, name: "c")
        let files = fakeFiles([shown, pinnedLater, late])
        let r = rig([shown, pinnedLater], files: files)
        let plan = await r.service.plan(for: policy30)
        #expect(plan.items.count == 2)
        // After the sheet opened: one meeting became pinned, another crossed the age limit.
        pinnedLater.transcript.pinOrder = 0
        try await r.transcripts.save(pinnedLater.transcript)
        try await r.meetings.save(late.meeting)
        try await r.transcripts.save(late.transcript)
        let report = try #require(await r.service.run(plan: plan, trigger: .scheduled, allowPermanentDelete: false))
        #expect(files.trashed == ["a/meeting.mov"])
        #expect(report.skippedChanged == 1 && report.videos == 1)
    }

    @Test func urlsAreResolvedAgainWhenTheRunExecutes() async throws {
        let item = Fixture(age: 90 * day, name: "a")
        let files = fakeFiles([item])
        files.hasTrash = true
        let r = rig([item], files: files)
        let plan = await r.service.plan(for: policy30)
        // The mover renamed the video into another folder after planning.
        files.relocate("a/meeting.mov", to: "videos/a/meeting.mov")
        _ = try #require(await r.service.run(plan: plan, trigger: .manual, allowPermanentDelete: false))
        #expect(files.trashed == ["videos/a/meeting.mov"])
    }

    @Test func everyCopyOfAVideoIsRemoved() async throws {
        let item = Fixture(age: 90 * day, name: "a")
        let files = fakeFiles([item])
        files.add("videos/a/meeting.mov", bytes: 1_000, duplicateOf: "a/meeting.mov")
        let r = rig([item], files: files)
        let report = try #require(await r.service.run(policy: policy30, trigger: .manual, allowPermanentDelete: false))
        #expect(Set(files.trashed) == ["a/meeting.mov", "videos/a/meeting.mov"])
        #expect(report.videos == 1 && report.bytes == 2_000)
    }

    @Test func videoOnlyRepointsOnlyToAudioThatExists() async throws {
        var item = Fixture(age: 90 * day, name: "a")
        item.meeting.recording?.tracks.append(RecordingTrack(role: .mic, relativePath: "a/mic.m4a"))
        let files = FakeRetentionFiles(["a/meeting.mov": 1_000, "a/mic.m4a": 50])  // the mix is gone
        let r = rig([item], files: files)
        await r.service.run(policy: policy30, trigger: .manual, allowPermanentDelete: false)
        #expect(try await r.media.asset(item.asset.id)?.libraryRelativePath == "a/mic.m4a")
    }

    @Test func cleanUpNowAlsoWaitsForAnUnfinishedRecording() async throws {
        let item = Fixture(age: 90 * day, name: "a")
        let files = fakeFiles([item])
        let r = rig([item], files: files, isRecording: { true })
        #expect(await r.service.run(policy: policy30, trigger: .manual, allowPermanentDelete: false) == nil)
        #expect(files.trashed.isEmpty)
    }

    @Test func aReportDatedInTheFutureDoesNotStallCleanup() async throws {
        let item = Fixture(age: 90 * day, name: "a")
        let files = fakeFiles([item])
        let store = InMemorySettingsStore()
        await store.set(policy30, for: SettingsKey.meetingCleanupPolicy)
        await store.set(CleanupReport(date: now.addingTimeInterval(10 * day), scope: .videoOnly), for: SettingsKey.meetingCleanupReport)
        let r = rig([item], files: files, store: store)
        #expect(await r.service.runIfDue() != nil && files.trashed == ["a/meeting.mov"])
    }

    @Test func twoCallersNeverRunAtOnce() async throws {
        let item = Fixture(age: 90 * day, name: "a")
        let r = rig([item], files: fakeFiles([item]), isRecording: {
            try? await Task.sleep(for: .milliseconds(80))
            return false
        })
        async let one = r.service.run(policy: policy30, trigger: .scheduled, allowPermanentDelete: false)
        async let two = r.service.run(policy: policy30, trigger: .scheduled, allowPermanentDelete: false)
        let results = await [one, two].compactMap { $0 }
        #expect(results.count == 1)
    }

    @Test func aHeldGateKeepsCleanupAway() async throws {
        let item = Fixture(age: 90 * day, name: "a")
        let files = fakeFiles([item])
        let gate = MediaMaintenanceGate()
        let r = rig([item], files: files, gate: gate)
        #expect(gate.tryAcquire())
        #expect(await r.service.run(policy: policy30, trigger: .manual, allowPermanentDelete: false) == nil && files.trashed.isEmpty)
        gate.release()
        #expect(await r.service.run(policy: policy30, trigger: .manual, allowPermanentDelete: false) != nil)
    }

    @Test func turningCleanupOffStopsARunBetweenItems() async throws {
        let first = Fixture(age: 90 * day, name: "a")
        let second = Fixture(age: 80 * day, name: "b")
        let files = fakeFiles([first, second])
        let store = InMemorySettingsStore()
        await store.set(policy30, for: SettingsKey.meetingCleanupPolicy)
        let calls = OSCounter()
        let r = rig([first, second], files: files, store: store, isRecording: {
            // The user switches cleanup off while the first meeting is being handled.
            if calls.next() == 2 { await store.set(CleanupPolicy(isEnabled: false, days: 30), for: SettingsKey.meetingCleanupPolicy) }
            return false
        })
        _ = await r.service.runIfDue()
        #expect(files.trashed == ["a/meeting.mov"])
    }
}

final class OSCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}
