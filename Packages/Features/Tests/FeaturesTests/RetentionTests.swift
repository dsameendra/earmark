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

    init(_ files: [String: Int64]) { self.files = files }

    func file(forRelativePath path: String) -> RetentionFile? {
        lock.withLock { files[path].map { RetentionFile(url: URL(fileURLWithPath: "/fake/\(path)"), bytes: $0) } }
    }

    func moveToTrash(_ url: URL) throws {
        let path = String(url.path.dropFirst("/fake/".count))
        try lock.withLock {
            guard hasTrash, !failOn.contains(path) else { throw CocoaError(.fileWriteUnknown) }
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
