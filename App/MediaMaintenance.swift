import AppCore
import FeatureSettings
import FeatureSupport
import Foundation
import Meetings
import Persistence
import os

/// Where the playing transcript is read from. The shell owns the player, which exists after the services are built, so the
/// cleanup asks through this holder and the shell fills it in.
final class PlayingProbe: Sendable {
    private let reader = OSAllocatedUnfairLock<(@Sendable () async -> Set<TranscriptID>)?>(initialState: nil)
    func set(_ read: @escaping @Sendable () async -> Set<TranscriptID>) { reader.withLock { $0 = read } }
    func transcripts() async -> Set<TranscriptID> {
        guard let read = reader.withLock({ $0 }) else { return [] }
        return await read()
    }
}

/// Background upkeep of meeting recordings (issue #44): moving finished videos into the chosen video folder, and the daily
/// cleanup of old recordings. Both run off the main thread at low priority and never while a meeting is being recorded.
struct MediaMaintenance: Sendable {
    let cleanup: MediaCleanupService
    let scheduler: MediaCleanupScheduler
    let videoMover: MeetingVideoMover
    let videoFolder: VideoFolderSettings
    let queue: any JobQueue

    static func make(
        database: AppDatabase, settings: any SettingsStore, queue: any JobQueue, meetings: MeetingRuntime, playing: PlayingProbe,
        roots: @escaping @Sendable () async -> [URL], thumbnailsChanged: @escaping @Sendable ([TranscriptID]) async -> Void
    ) -> MediaMaintenance {
        let controller = meetings.controller
        let recordings = meetings.recordingsRoot
        let busy: @Sendable () async -> RetentionBusy = {
            let active = await queue.jobs().filter { [.pending, .running, .paused].contains($0.state) }
            var directories = await controller.activeRecordingDirectories
            for job in active {
                guard let input = job.input else { continue }
                // A finalization job's input is the meeting's folder; any other job's input is a file in some folder.
                directories.append(job.kind == .finalizeMeeting ? input : input.deletingLastPathComponent())
            }
            var transcripts = Set(active.compactMap(\.transcriptID))
            transcripts.formUnion(await playing.transcripts())
            let current = await controller.currentMeetingID
            return RetentionBusy(directories: directories, transcripts: transcripts, meetings: current.map { [$0] } ?? [])
        }
        let cleanup = MediaCleanupService(
            settings: settings, transcripts: database.transcripts, meetings: database.meetings, media: database.media, roots: roots,
            busy: busy, isRecording: { await controller.hasUnfinishedWork }, changed: thumbnailsChanged)
        let folder = VideoFolderSettings(store: settings)
        let mover = MeetingVideoMover(
            settings: folder, meetings: database.meetings,
            otherRoots: { [await recordings()] + MediaFiles.defaultRoots }, busy: busy)
        return MediaMaintenance(
            cleanup: cleanup, scheduler: MediaCleanupScheduler(service: cleanup), videoMover: mover, videoFolder: folder, queue: queue)
    }

    /// Starts the daily cleanup, and moves each new recording to the video folder once its meeting has been saved.
    func start() {
        scheduler.start()
        let mover = videoMover
        let events = queue.events()
        Task.detached(priority: .utility) {
            await mover.moveNew()  // anything that finished while the app was closed
            for await event in events {
                guard case .updated(let job) = event, job.kind == .finalizeMeeting, job.state == .completed else { continue }
                await mover.moveNew()
            }
        }
    }
}
