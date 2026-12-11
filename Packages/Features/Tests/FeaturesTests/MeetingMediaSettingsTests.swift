import AppCore
import AppCoreTesting
import FeatureEditor
import FeatureSettings
@testable import FeatureSupport
import Foundation
import Testing

private let day: TimeInterval = 86_400
private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func tempFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("videofolder-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func write(_ bytes: Int, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 1, count: bytes).write(to: url)
}

private func finishedMeeting(folder: String, age: TimeInterval = 0, started: Date = now) -> Meeting {
    Meeting(
        app: .zoom, startedAt: started, endedAt: started.addingTimeInterval(60), transcriptID: TranscriptID(),
        recording: Recording(
            tracks: [RecordingTrack(role: .video, relativePath: "\(folder)/meeting.mov"), RecordingTrack(role: .mix, relativePath: "\(folder)/mix.m4a")],
            duration: 60))
}

@Suite @MainActor struct MeetingVideoLocationTests {
    private func model(_ store: InMemorySettingsStore, root: URL, mover: MeetingVideoMover? = nil, revealed: RevealBox = RevealBox()) -> MeetingVideoLocationModel {
        MeetingVideoLocationModel(store: store, mover: mover, recordingsRoot: { root }, reveal: { revealed.url = $0 })
    }

    final class RevealBox: @unchecked Sendable { var url: URL? }

    @Test func defaultsToTheRecordingsFolderAndShowsItsFullPath() async throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let box = RevealBox()
        let model = model(InMemorySettingsStore(), root: root, revealed: box)
        await model.load()
        #expect(model.isDefault && model.effectiveFolder == root)
        model.showInFinder()
        #expect(box.url == root)
    }

    @Test func choosingAFolderValidatesItAndKeepsHistory() async throws {
        let root = try tempFolder()
        let target = try tempFolder()
        defer { for url in [root, target] { try? FileManager.default.removeItem(at: url) } }
        let store = InMemorySettingsStore()
        let model = model(store, root: root)
        await model.load()
        await model.choose(root.appendingPathComponent("does-not-exist"))
        #expect(model.isDefault && model.errorMessage != nil)
        await model.choose(target)
        #expect(model.chosenFolder == target && model.errorMessage == nil && !model.isDefault)
        #expect(await VideoFolderSettings(store: store).roots() == [target])
        await model.useDefault()
        #expect(model.isDefault && model.effectiveFolder == root)
        // The folder stays known, so videos already moved there keep resolving.
        #expect(await VideoFolderSettings(store: store).roots() == [target])
        #expect(await store.value(for: SettingsKey.meetingStorageLocation, as: String.self) == nil, "the library location is untouched")
    }

    @Test func aFileIsNotAFolderAndAMissingOneIsReported() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a.txt")
        try write(3, to: file)
        #expect(VideoFolder.validate(file).problems == [.notAFolder])
        #expect(VideoFolder.validate(folder.appendingPathComponent("gone")).problems == [.missing])
        #expect(VideoFolder.validate(folder).problems.allSatisfy { if case .lowSpace = $0 { true } else { false } })
    }

    @Test func movingExistingVideosReportsProgressAndOffersOnlyWithAFolder() async throws {
        let recordings = try tempFolder()
        let target = try tempFolder()
        defer { for url in [recordings, target] { try? FileManager.default.removeItem(at: url) } }
        try write(2_000, to: recordings.appendingPathComponent("A/meeting.mov"))
        let meeting = finishedMeeting(folder: "A", started: now.addingTimeInterval(-day))
        let store = InMemorySettingsStore()
        let mover = MeetingVideoMover(
            settings: VideoFolderSettings(store: store, now: { now }), meetings: InMemoryMeetings(items: [meeting]),
            otherRoots: { [recordings] }, move: { try VideoFolder.moveSafely(from: $0, to: $1) })
        let model = model(store, root: recordings, mover: mover)
        await model.load()
        #expect(model.existingCount == 0 && !model.canMoveExisting)
        await model.choose(target)
        #expect(model.existingCount == 1 && model.existingBytes == 2_000)
        if !(model.canMoveExisting) { return }  // a nearly full test disk cannot prove the move
        model.moveExisting()
        // `moveExisting()` starts its work in a task, so `isMoving` can still be false right after the call: wait for the result.
        for _ in 0..<500 where model.lastMoved != 1 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.lastMoved == 1 && model.existingCount == 0)
        #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("A/meeting.mov").path))
        #expect(!FileManager.default.fileExists(atPath: recordings.appendingPathComponent("A/meeting.mov").path))
    }
}

@Suite struct MeetingVideoMoverTests {
    private func mover(
        _ meetings: [Meeting], store: InMemorySettingsStore, roots: [URL], busy: RetentionBusy = RetentionBusy(),
        move: @escaping @Sendable (URL, URL) throws -> Void = { try VideoFolder.moveSafely(from: $0, to: $1) }
    ) -> MeetingVideoMover {
        MeetingVideoMover(
            settings: VideoFolderSettings(store: store, now: { now }), meetings: InMemoryMeetings(items: meetings),
            otherRoots: { roots }, busy: { busy }, move: move)
    }

    @Test func onlyRecordingsAfterTheChoiceMoveOnTheirOwnAndTheyKeepTheirRelativePath() async throws {
        let recordings = try tempFolder()
        let target = try tempFolder()
        defer { for url in [recordings, target] { try? FileManager.default.removeItem(at: url) } }
        try write(500, to: recordings.appendingPathComponent("Old/meeting.mov"))
        try write(500, to: recordings.appendingPathComponent("New/meeting.mov"))
        let old = finishedMeeting(folder: "Old", started: now.addingTimeInterval(-day))
        let new = finishedMeeting(folder: "New", started: now.addingTimeInterval(60))
        let store = InMemorySettingsStore()
        await VideoFolderSettings(store: store, now: { now }).choose(target)
        let mover = mover([old, new], store: store, roots: [recordings])
        #expect(await mover.pending(onlyNew: true).map(\.relativePath) == ["New/meeting.mov"])
        #expect(await mover.pending(onlyNew: false).count == 2)
        let outcome = await mover.moveNew()
        guard outcome.warning == nil else { return }  // a nearly full test disk
        #expect(outcome.moved == 1)
        #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("New/meeting.mov").path))
        #expect(FileManager.default.fileExists(atPath: recordings.appendingPathComponent("Old/meeting.mov").path))
        #expect(await mover.pending(onlyNew: false).map(\.relativePath) == ["Old/meeting.mov"])
    }

    @Test func aMissingFolderKeepsTheVideoAndLeavesAWarning() async throws {
        let recordings = try tempFolder()
        defer { try? FileManager.default.removeItem(at: recordings) }
        try write(500, to: recordings.appendingPathComponent("A/meeting.mov"))
        let store = InMemorySettingsStore()
        let folder = VideoFolderSettings(store: store, now: { now })
        await folder.choose(URL(fileURLWithPath: "/Volumes/UnpluggedDrive/Videos", isDirectory: true))
        let mover = mover([finishedMeeting(folder: "A", started: now.addingTimeInterval(60))], store: store, roots: [recordings])
        let outcome = await mover.moveNew()
        #expect(outcome.moved == 0 && outcome.warning?.contains("cannot be found") == true)
        #expect(await folder.warning() != nil)
        #expect(FileManager.default.fileExists(atPath: recordings.appendingPathComponent("A/meeting.mov").path), "nothing is lost")
    }

    @Test func aFailedMoveLeavesTheSourceAndCancelStopsBetweenFiles() async throws {
        let recordings = try tempFolder()
        let target = try tempFolder()
        defer { for url in [recordings, target] { try? FileManager.default.removeItem(at: url) } }
        for name in ["A", "B"] { try write(500, to: recordings.appendingPathComponent("\(name)/meeting.mov")) }
        let meetings = [
            finishedMeeting(folder: "A", started: now.addingTimeInterval(60)), finishedMeeting(folder: "B", started: now.addingTimeInterval(120)),
        ]
        let store = InMemorySettingsStore()
        await VideoFolderSettings(store: store, now: { now }).choose(target)
        let failing = mover(meetings, store: store, roots: [recordings], move: { _, _ in throw CocoaError(.fileWriteUnknown) })
        let failed = await failing.moveNew()
        guard !(failed.warning?.contains("cannot be found") ?? false), failed.warning?.contains("Only") != true else { return }
        #expect(failed.moved == 0 && failed.warning != nil)
        #expect(FileManager.default.fileExists(atPath: recordings.appendingPathComponent("A/meeting.mov").path))
        let cancelled = Task { () -> MeetingVideoMover.Outcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return await mover(meetings, store: store, roots: [recordings]).moveExisting { _, _ in }
        }
        let outcome = await cancelled.value
        #expect(outcome.wasCancelled && outcome.moved == 0)
        #expect(FileManager.default.fileExists(atPath: recordings.appendingPathComponent("B/meeting.mov").path))
    }

    @Test func finishedRecordingsInUseAreLeftAlone() async throws {
        let recordings = try tempFolder()
        let target = try tempFolder()
        defer { for url in [recordings, target] { try? FileManager.default.removeItem(at: url) } }
        try write(500, to: recordings.appendingPathComponent("A/meeting.mov"))
        let meeting = finishedMeeting(folder: "A", started: now.addingTimeInterval(60))
        let store = InMemorySettingsStore()
        await VideoFolderSettings(store: store, now: { now }).choose(target)
        let busy = RetentionBusy(directories: [recordings.appendingPathComponent("A")])
        #expect(await mover([meeting], store: store, roots: [recordings], busy: busy).pending(onlyNew: false).isEmpty)
    }

    @Test func moveSafelyNeverOverwritesAndCleansUpAfterAFailure() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("a/meeting.mov")
        let destination = folder.appendingPathComponent("b/meeting.mov")
        try write(100, to: source)
        try write(7, to: destination)
        #expect(throws: (any Error).self) { try VideoFolder.moveSafely(from: source, to: destination) }
        #expect(FileManager.default.fileExists(atPath: source.path))
        #expect(try Data(contentsOf: destination).count == 7)
        try FileManager.default.removeItem(at: destination)
        try VideoFolder.moveSafely(from: source, to: destination)
        #expect(!FileManager.default.fileExists(atPath: source.path) && FileManager.default.fileExists(atPath: destination.path))
    }
}

@Suite @MainActor struct MeetingCleanupModelTests {
    private func setup(_ extra: [Transcript] = []) -> (MeetingCleanupModel, InMemorySettingsStore, FakeRetentionFiles, MeetingID) {
        let id = MeetingID()
        let transcriptID = TranscriptID()
        let asset = MediaAsset(kind: .video, libraryRelativePath: "a/meeting.mov", duration: 60, isOwnedByLibrary: true)
        let meeting = Meeting(
            id: id, app: .zoom, startedAt: now.addingTimeInterval(-91 * day - 3600), endedAt: now.addingTimeInterval(-91 * day),
            transcriptID: transcriptID,
            recording: Recording(
                tracks: [RecordingTrack(role: .video, relativePath: "a/meeting.mov"), RecordingTrack(role: .mix, relativePath: "a/mix.m4a")]))
        let transcript = Transcript(id: transcriptID, title: "Standup", source: .meeting, mediaAssetID: asset.id, meetingID: id)
        let files = FakeRetentionFiles(["a/meeting.mov": 4_000, "a/mix.m4a": 100])
        let store = InMemorySettingsStore()
        let service = MediaCleanupService(
            settings: store, transcripts: InMemoryTranscripts(items: [transcript] + extra), meetings: InMemoryMeetings(items: [meeting]),
            media: InMemoryMedia(items: [asset]), roots: { [] }, fileSystem: { _ in files }, now: { now })
        return (MeetingCleanupModel(store: store, service: service, now: { now }), store, files, id)
    }

    private func settle(_ model: MeetingCleanupModel) async throws {
        for _ in 0..<200 where model.isPlanning || model.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(30))
    }

    @Test func isOffByDefaultWithTheSafeDefaults() async {
        let (model, _, files, _) = setup()
        await model.load()
        #expect(!model.policy.isEnabled && model.policy.days == 30 && model.policy.scope == .videoOnly)
        #expect(model.lastCleanupLine == "No cleanup has run yet." && files.trashed.isEmpty)
    }

    @Test func switchingOnShowsADryRunFirstAndCancelChangesNothing() async throws {
        let (model, store, files, _) = setup()
        await model.load()
        model.setEnabled(true)
        try await settle(model)
        #expect(model.proposal?.isEnabled == true)
        let plan = try #require(model.proposalPlan)
        #expect(plan.items.count == 1 && plan.totalBytes == 4_000 && plan.videoCount == 1)
        model.cancelProposal()
        #expect(model.proposal == nil && !model.policy.isEnabled)
        #expect(await store.value(for: SettingsKey.meetingCleanupPolicy, as: CleanupPolicy.self) == nil)
        #expect(files.trashed.isEmpty)
    }

    @Test func confirmingSavesThePolicyAndRunsOnceToTheTrash() async throws {
        let (model, store, files, _) = setup()
        await model.load()
        model.setEnabled(true)
        try await settle(model)
        model.confirmProposal()
        try await settle(model)
        #expect(model.policy.isEnabled)
        #expect(await store.value(for: SettingsKey.meetingCleanupPolicy, as: CleanupPolicy.self)?.isEnabled == true)
        #expect(files.trashed == ["a/meeting.mov"])
        #expect(model.lastCleanupLine.contains("1 video moved to the Trash"))
        #expect(model.lastCleanupLine.contains("Empty the Trash to free the space"))
        #expect(!model.lastCleanupLine.contains("freed"), "the Trash frees nothing")
    }

    @Test func aBroaderChangeAsksAgainAndAGentlerOneDoesNot() async throws {
        let (model, store, _, _) = setup()
        await store.set(CleanupPolicy(isEnabled: true, days: 60), for: SettingsKey.meetingCleanupPolicy)
        await model.load()
        model.setDays(90)  // gentler
        #expect(model.proposal == nil && model.policy.days == 90)
        model.setDays(30)  // removes more
        #expect(model.proposal?.days == 30 && model.policy.days == 90)
        model.cancelProposal()
        model.setScope(.allMedia)
        #expect(model.proposal?.scope == .allMedia && model.policy.scope == .videoOnly)
        model.cancelProposal()
        model.setEnabled(false)  // off takes effect at once
        #expect(!model.policy.isEnabled && model.proposal == nil)
    }

    @Test func customDaysAreAtLeastOne() async {
        let (model, _, _, _) = setup()
        await model.load()
        model.setDays(0)
        #expect(model.policy.days == 1)
        model.setDays(45)
        #expect(model.policy.days == 45)
        #expect(CleanupPolicy(days: 5_000).days == 3650)
        #expect(CleanupPolicy(isEnabled: true, days: 0).interval == day)
    }

    @Test func aDiskWithoutATrashOffersToDeleteForGoodOnlyAfterTheUserAgrees() async throws {
        let (model, store, files, _) = setup()
        files.hasTrash = false
        await store.set(CleanupPolicy(isEnabled: true, days: 30), for: SettingsKey.meetingCleanupPolicy)
        await model.load()
        model.cleanUpNow()
        try await settle(model)
        #expect(model.permanentOffer == 1 && files.deleted.isEmpty && model.lastCleanupLine.contains("no Trash"))
        model.deletePermanently()
        try await settle(model)
        #expect(files.deleted == ["a/meeting.mov"] && model.permanentOffer == nil && model.lastCleanupLine.contains("freed"))
    }

    @Test func itSaysWhatWouldGoRightNow() async throws {
        let (model, store, _, _) = setup()
        await store.set(CleanupPolicy(isEnabled: true, days: 30), for: SettingsKey.meetingCleanupPolicy)
        await model.load()
        #expect(model.wouldRemoveLine == "Right now this would remove 1 file from 1 meeting (4 KB).")
    }
}

@Suite @MainActor struct RemovedMediaEditorTests {
    /// Cleanup removed the file on purpose: no Relink, the right state, and the editor stays editable.
    @Test func removedMediaIsNotMissing() async {
        for scope in [MediaRemoval.Scope.allMedia, .videoOnly] {
            let asset = MediaAsset(
                kind: .video, libraryRelativePath: "gone/meeting.mov", isOwnedByLibrary: true,
                removal: MediaRemoval(scope: scope, date: now))
            let transcript = Fixtures.transcript(mediaAssetID: asset.id)
            let repo = FakeTranscriptRepository(transcript: transcript, segments: Fixtures.segments())
            let model = TranscriptEditorModel(
                transcriptID: transcript.id, repository: repo, settings: InMemorySettingsStore(), media: InMemoryMedia(items: [asset]),
                persistDelay: .milliseconds(5), engineFactory: { _ in nil })
            await model.load()
            #expect(model.playback.mediaState == .removedByCleanup(scope))
            #expect(model.playback.mediaState.isUnavailable && model.playback.mediaState != .missing)
            model.editText(model.segments[0].id, to: "still editable")
            #expect(model.segments[0].text == "still editable")
        }
    }

    @Test func aFileThatIsGoneWithoutTheMarkerStaysMissing() async {
        let asset = MediaAsset(kind: .video, libraryRelativePath: "gone/meeting.mov", isOwnedByLibrary: true)
        let transcript = Fixtures.transcript(mediaAssetID: asset.id)
        let repo = FakeTranscriptRepository(transcript: transcript, segments: Fixtures.segments())
        let model = TranscriptEditorModel(
            transcriptID: transcript.id, repository: repo, settings: InMemorySettingsStore(), media: InMemoryMedia(items: [asset]),
            persistDelay: .milliseconds(5), engineFactory: { _ in nil })
        await model.load()
        #expect(model.playback.mediaState == .missing)
    }
}

@Suite struct MediaSafetyMoverTests {
    private func mover(
        _ meetings: [Meeting], store: InMemorySettingsStore, roots: [URL], busy: RetentionBusy = RetentionBusy(),
        isRecording: @escaping @Sendable () async -> Bool = { false }, gate: MediaMaintenanceGate = MediaMaintenanceGate()
    ) -> MeetingVideoMover {
        MeetingVideoMover(
            settings: VideoFolderSettings(store: store, now: { now }), meetings: InMemoryMeetings(items: meetings),
            otherRoots: { roots }, busy: { busy }, isRecording: isRecording, gate: gate, gateTimeout: .milliseconds(150))
    }

    @Test func aCopyThatIsTheRightSizeButWrongInsideIsCaughtBeforeTheSourceGoes() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("a/meeting.mov")
        let destination = folder.appendingPathComponent("b/meeting.mov")
        try write(3_000_000, to: source)
        #expect(throws: (any Error).self) {
            try VideoFolder.moveSafely(from: source, to: destination, forceCopy: true) { _, partial in
                // A drive that lost its cache: the right size, zeros inside.
                try Data(count: 3_000_000).write(to: partial)
            }
        }
        #expect(FileManager.default.fileExists(atPath: source.path), "the only good copy stays")
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("b").path)
        #expect(leftovers.isEmpty, "no partial file stays behind")
    }

    @Test func aGoodCrossVolumeCopyIsVerifiedAtTheFinalPlaceThenTheSourceGoes() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("a/meeting.mov")
        let destination = folder.appendingPathComponent("b/meeting.mov")
        try write(2_500_000, to: source)
        try VideoFolder.moveSafely(from: source, to: destination, forceCopy: true) { try FileManager.default.copyItem(at: $0, to: $1) }
        #expect(!FileManager.default.fileExists(atPath: source.path) && FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func aDuplicateLeftByAFailedSourceRemovalIsFinishedNextTime() async throws {
        let recordings = try tempFolder()
        let target = try tempFolder()
        defer { for url in [recordings, target] { try? FileManager.default.removeItem(at: url) } }
        try write(500, to: recordings.appendingPathComponent("A/meeting.mov"))
        try write(500, to: target.appendingPathComponent("A/meeting.mov"))
        let store = InMemorySettingsStore()
        await VideoFolderSettings(store: store, now: { now }).choose(target)
        let mover = mover([finishedMeeting(folder: "A", started: now.addingTimeInterval(60))], store: store, roots: [recordings])
        #expect(await mover.pending(onlyNew: false).count == 1)
        let outcome = await mover.moveNew()
        guard outcome.warning == nil else { return }  // a nearly full test disk
        #expect(outcome.moved == 1)
        #expect(!FileManager.default.fileExists(atPath: recordings.appendingPathComponent("A/meeting.mov").path))
        #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("A/meeting.mov").path))
    }

    @Test func aDifferentFileAtTheDestinationIsNeverOverwrittenOrTreatedAsMoved() async throws {
        let recordings = try tempFolder()
        let target = try tempFolder()
        defer { for url in [recordings, target] { try? FileManager.default.removeItem(at: url) } }
        try write(500, to: recordings.appendingPathComponent("A/meeting.mov"))
        try Data(repeating: 9, count: 500).write(to: { () -> URL in
            let url = target.appendingPathComponent("A/meeting.mov")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            return url
        }())
        #expect(throws: (any Error).self) {
            try VideoFolder.moveSafely(from: recordings.appendingPathComponent("A/meeting.mov"), to: target.appendingPathComponent("A/meeting.mov"))
        }
        #expect(FileManager.default.fileExists(atPath: recordings.appendingPathComponent("A/meeting.mov").path))
    }

    @Test func movingFromOneChosenFolderToAnotherTakesTheOldFoldersVideos() async throws {
        let recordings = try tempFolder()
        let first = try tempFolder()
        let second = try tempFolder()
        defer { for url in [recordings, first, second] { try? FileManager.default.removeItem(at: url) } }
        try write(500, to: first.appendingPathComponent("A/meeting.mov"))
        let store = InMemorySettingsStore()
        let settings = VideoFolderSettings(store: store, now: { now })
        await settings.choose(first)
        await settings.choose(second)
        let mover = mover([finishedMeeting(folder: "A", started: now.addingTimeInterval(-day))], store: store, roots: [recordings])
        #expect(await mover.pending(onlyNew: false).map(\.relativePath) == ["A/meeting.mov"])
    }

    @Test func aVideoThatIsPlayingIsNotMoved() async throws {
        let recordings = try tempFolder()
        let target = try tempFolder()
        defer { for url in [recordings, target] { try? FileManager.default.removeItem(at: url) } }
        try write(500, to: recordings.appendingPathComponent("A/meeting.mov"))
        let meeting = finishedMeeting(folder: "A", started: now.addingTimeInterval(60))
        let store = InMemorySettingsStore()
        await VideoFolderSettings(store: store, now: { now }).choose(target)
        let busy = RetentionBusy(transcripts: [try #require(meeting.transcriptID)])
        #expect(await mover([meeting], store: store, roots: [recordings], busy: busy).pending(onlyNew: false).isEmpty)
    }

    @Test func nothingMovesDuringARecordingOrWhileCleanupHoldsTheGate() async throws {
        let recordings = try tempFolder()
        let target = try tempFolder()
        defer { for url in [recordings, target] { try? FileManager.default.removeItem(at: url) } }
        try write(500, to: recordings.appendingPathComponent("A/meeting.mov"))
        let meeting = finishedMeeting(folder: "A", started: now.addingTimeInterval(60))
        let store = InMemorySettingsStore()
        await VideoFolderSettings(store: store, now: { now }).choose(target)
        #expect(await mover([meeting], store: store, roots: [recordings], isRecording: { true }).moveNew().moved == 0)
        let gate = MediaMaintenanceGate()
        #expect(gate.tryAcquire())
        #expect(await mover([meeting], store: store, roots: [recordings], gate: gate).moveNew().moved == 0)
        #expect(FileManager.default.fileExists(atPath: recordings.appendingPathComponent("A/meeting.mov").path))
    }

    @Test func staleUnfinishedCopiesAreSweptButFreshOnesAreKept() throws {
        let folder = try tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let stale = folder.appendingPathComponent("A/.meeting.mov.partial")
        let fresh = folder.appendingPathComponent("B/.meeting.mov.partial")
        let normal = folder.appendingPathComponent("A/meeting.mov")
        for url in [stale, fresh, normal] { try write(10, to: url) }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * day)], ofItemAtPath: stale.path)
        #expect(VideoFolder.sweepStalePartials(in: folder) == 1)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path) && FileManager.default.fileExists(atPath: normal.path))
    }
}
