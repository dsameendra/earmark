import AVFoundation
import AppCore
import Darwin
import Foundation

/// A recorder that can also persist bookmarks into the crash-safe manifest (MTG-AC-14).
public protocol BookmarkingRecorder: Recorder {
    func addBookmark(at time: TimeInterval, note: String) async
    /// Saves where the live transcript's clock starts on the recording's.
    func setLiveStartOffset(_ seconds: TimeInterval) async
    /// Turns window video on or off while audio carries on.
    func setVideo(_ on: Bool) async
    /// The app whose window video shows from the next time it starts.
    func setVideoTarget(_ bundleID: String) async
    /// Records `source` from now on, as a new stretch of video.
    func setVideoSource(_ source: VideoSource) async
    /// The loudest sample of each track's latest audio, 0...1.
    func levels() async -> TrackLevels?
    /// The newest picture of the video as PNG; nil unless video is running.
    func latestFrame() async -> Data?
    /// The newest picture of the video as a small grey grid; nil unless video is running.
    func latestFrameGrid() async -> VideoFrameGrid?
    /// The call went away at `time` seconds on the recording's timeline (N5). The microphone keeps recording.
    func noteConnectionLost(at time: TimeInterval, reason: String) async
    /// The call came back at `time`: the computer track is padded with silence up to it, so everything stays aligned.
    func noteConnectionResumed(at time: TimeInterval) async
}

/// How loud the microphone and the computer audio are now.
public struct TrackLevels: Sendable, Equatable {
    public var microphone: Float
    public var computer: Float
    public init(microphone: Float, computer: Float) {
        self.microphone = microphone
        self.computer = computer
    }
}

extension BookmarkingRecorder {
    public func setVideo(_ on: Bool) async {}
    public func setVideoTarget(_ bundleID: String) async {}
    public func setVideoSource(_ source: VideoSource) async {}
    public func levels() async -> TrackLevels? { nil }
    public func latestFrame() async -> Data? { nil }
    public func latestFrameGrid() async -> VideoFrameGrid? { nil }
    public func setLiveStartOffset(_ seconds: TimeInterval) async {}
    public func noteConnectionLost(at time: TimeInterval, reason: String) async {}
    public func noteConnectionResumed(at time: TimeInterval) async {}
}

public struct MeetingRecorderConfig: Sendable {
    /// Media seconds written between flushes (and manifest refreshes). Bounds what a crash can lose.
    public var flushIntervalSeconds: TimeInterval
    /// Refuse to start with less free space than this.
    public var minimumFreeBytesToStart: Int64
    /// Halt (finalize files, keep what was captured) when free space drops below this.
    public var stopBelowFreeBytes: Int64
    /// How long `stop()` waits for source streams to drain before cancelling the consumers.
    public var drainGrace: TimeInterval
    /// Tracks starting at different host times are aligned by padding the later one with silence up to this much.
    public var maxStartAlignmentSeconds: TimeInterval
    /// How long `stop()` waits for video that is still starting (for example behind the permission prompt).
    public var videoStartGrace: TimeInterval = 2
    /// A track that has sent nothing for this long reads as silent: a source that stops sending must not freeze its meter.
    public var levelHoldSeconds: TimeInterval = 1

    public init(
        flushIntervalSeconds: TimeInterval = 2, minimumFreeBytesToStart: Int64 = 1_000_000_000,
        stopBelowFreeBytes: Int64 = 200_000_000, drainGrace: TimeInterval = 0.5, maxStartAlignmentSeconds: TimeInterval = 2
    ) {
        self.flushIntervalSeconds = flushIntervalSeconds
        self.minimumFreeBytesToStart = minimumFreeBytesToStart
        self.stopBelowFreeBytes = stopBelowFreeBytes
        self.drainGrace = drainGrace
        self.maxStartAlignmentSeconds = maxStartAlignmentSeconds
    }
}

/// Dual-track crash-safe recorder (MTG-AC-08, -12, -16).
///
/// The mic ("You") and the remote/app audio are written to separate CAF files as they arrive, flushed every
/// `flushIntervalSeconds` of media, and mixed into `mix.m4a` (AAC) when `stop()` runs. A manifest (`meeting.json`)
/// beside them carries the meeting identity so ``RecordingRecovery`` can finish an interrupted recording at the next
/// launch. A remote stream that never produces audio (permission denied or silently blocked) still yields a mic-only
/// recording. Stop the audio sources first so their streams end and the tail drains before `stop()`.
public actor MeetingRecorder: BookmarkingRecorder {
    private enum State { case idle, recording, halted, finished }

    public static let micFile = "mic.caf"
    public static let remoteFile = "remote.caf"
    public static let mixFile = "mix.m4a"
    public static let videoFile = "video.mov"

    private let session: RecordingSession
    private var videoTarget: String?
    private var videoSource: VideoSource
    private let diskSpace: any DiskSpaceProviding
    private let config: MeetingRecorderConfig
    private let video: (any MeetingVideoRecording)?
    private let broadcaster = Broadcaster<RecorderEvent>()
    private let log = AppLog.logger("meetings.recorder")

    private var state: State = .idle
    private var directory: URL?
    private var manifest: RecordingManifest?
    private var writers: [RecordingTrack.Role: CAFTrackWriter] = [:]
    private var firstChunk: [RecordingTrack.Role: (start: TimeInterval, host: UInt64)] = [:]
    private var consumers: [Task<Void, Never>] = []
    private var framesSinceFlush = 0
    /// Tracks whose next chunk starts a new anchor: it goes right after the silence that filled a connection gap.
    private var rebase: Set<RecordingTrack.Role> = []
    /// Where the audio files stood (seconds) when the caller's clock read `clock`, taken when the connection was lost.
    /// The caller's times count from its own start; the files count from the recorder's origin. Only the time elapsed
    /// since the loss crosses between the two, so a track that started late or a start-up latency cannot shift a gap.
    private var gapAnchor: (audio: TimeInterval, clock: TimeInterval)?
    private var result: Recording?
    private var videoRunning = false
    private var videoStarting = false
    /// `stop()` is closing the recording: video that starts now is discarded.
    private var closing = false
    /// The computer-audio track has had something other than silence.
    private var remoteHeard = false
    private var videoFollower: Task<Void, Never>?
    /// Closing the movie after a halt; `stop()` waits for it.
    private var videoClosing: Task<Void, Never>?
    /// The user wants video. A start that finishes after it was turned off again is thrown away.
    private var videoWanted = false
    /// The file of the running or starting stretch of video.
    private var videoName = ""
    private var videoCount = 0
    private var videoReserve: Int64 = 0
    private var latestPeak: [RecordingTrack.Role: Float] = [:]
    private var latestPeakAt: [RecordingTrack.Role: ContinuousClock.Instant] = [:]

    public init(
        session: RecordingSession, diskSpace: any DiskSpaceProviding = SystemDiskSpace(),
        config: MeetingRecorderConfig = MeetingRecorderConfig(), video: (any MeetingVideoRecording)? = nil
    ) {
        self.session = session
        videoTarget = session.videoTargetBundleID
        videoSource = session.videoSource
        self.diskSpace = diskSpace
        self.config = config
        self.video = video
    }

    public nonisolated func events() -> AsyncStream<RecorderEvent> { broadcaster.stream() }

    public var isRecording: Bool { state == .recording }
    public var meetingID: MeetingID { session.meetingID }

    // MARK: Recorder

    public func start(config recording: RecordingConfig, mic: AsyncStream<AudioChunk>, remote: AsyncStream<AudioChunk>) async throws {
        guard state == .idle else { throw RecorderError.alreadyRecording }
        let dir = recording.directory
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
            throw RecorderError.cannotCreateDirectory(error.localizedDescription)
        }
        let available = diskSpace.availableBytes(at: dir)
        guard available >= config.minimumFreeBytesToStart else {
            throw RecorderError.insufficientDiskSpace(availableBytes: available, requiredBytes: config.minimumFreeBytesToStart)
        }
        do {
            writers[.mic] = try CAFTrackWriter(url: dir.appendingPathComponent(Self.micFile))
            writers[.remote] = try CAFTrackWriter(url: dir.appendingPathComponent(Self.remoteFile))
        } catch {
            writers = [:]
            throw RecorderError.cannotWriteTrack(error.localizedDescription)
        }
        directory = dir
        var manifest = RecordingManifest(
            version: 1, meetingID: session.meetingID, app: session.app, startedAt: session.startedAt, state: .recording,
            tracks: [
                RecordingTrack(role: .mic, relativePath: Self.micFile), RecordingTrack(role: .remote, relativePath: Self.remoteFile),
            ], includesVideo: false, wantsMix: recording.mixTrack, keepSeparateTracks: recording.separateTracks, duration: 0,
            bookmarks: [], haltedReason: nil, relativeDirectory: session.relativeDirectory)
        manifest.languageMode = session.languageMode
        self.manifest = manifest
        try manifest.write(to: dir)
        state = .recording
        // Audio consumers first: the sources' streams are bounded (`bufferingNewest`), so anything that arrives while
        // video starts (ScreenCaptureKit lookup, first-use permission prompt) would otherwise be dropped.
        consumers = [
            Task { [weak self] in for await chunk in mic { await self?.ingest(.mic, chunk) } },
            Task { [weak self] in for await chunk in remote { await self?.ingest(.remote, chunk) } },
        ]
        broadcaster.send(.started(directory: dir))
        // Not awaited: the window lookup and the first-use permission prompt must not hold up the meeting.
        if recording.includeVideo { beginVideo() }
    }

    /// Turns window video on or off. Turning it on again starts a new file; the pieces are joined after the meeting.
    public func setVideo(_ on: Bool) async {
        guard state == .recording, !closing, video != nil else { return }
        videoWanted = on
        if on {
            if !videoRunning && !videoStarting { beginVideo() }
            return
        }
        broadcaster.send(.videoStopped)
        await closeVideoSegment(turnedOff: true)
    }

    public func setVideoTarget(_ bundleID: String) async { videoTarget = bundleID }

    /// Changing the source closes the running file and starts another; the pieces are joined after the meeting.
    public func setVideoSource(_ source: VideoSource) async {
        guard state == .recording, !closing, video != nil else { return }
        videoSource = source
        videoWanted = true
        // A start in flight notices the change itself.
        guard !videoStarting else { return }
        await closeVideoSegment(turnedOff: true)
        if videoWanted, state == .recording, !closing, !videoRunning, !videoStarting { beginVideo() }
    }

    public func levels() async -> TrackLevels? {
        guard state == .recording else { return nil }
        return TrackLevels(microphone: level(.mic), computer: level(.remote))
    }

    public func latestFrame() async -> Data? {
        guard state == .recording, videoRunning, let video else { return nil }
        return await video.latestFrame()
    }

    public func latestFrameGrid() async -> VideoFrameGrid? {
        guard state == .recording, videoRunning, let video else { return nil }
        return await video.latestFrameGrid()
    }

    private func level(_ role: RecordingTrack.Role) -> Float {
        guard let at = latestPeakAt[role], at.duration(to: .now) < .seconds(config.levelHoldSeconds) else { return 0 }
        return latestPeak[role] ?? 0
    }

    private func beginVideo() {
        guard let video, let directory else { return }
        videoWanted = true
        videoStarting = true
        broadcaster.send(.videoStarting)
        let target = videoTarget
        Task { await self.startVideo(video, target: target, in: directory) }
    }

    /// Why there is no video when no window of the meeting app was found.
    public static let noWindowReason = "no meeting window was found"

    private func startVideo(_ video: any MeetingVideoRecording, target: String?, in dir: URL) async {
        var restarted = false
        defer { if !restarted { videoStarting = false } }
        await videoClosing?.value
        videoReserve = await video.reserveBytes()
        // The same floor as while running, or a retry would start and be stopped at the next flush.
        if videoReserve > 0, diskSpace.availableBytes(at: dir) < videoFloor(in: dir) {
            videoWanted = false
            broadcaster.send(.videoDiskLow)
            return
        }
        let name = videoCount == 0 ? Self.videoFile : "video-\(videoCount + 1).mov"
        videoCount += 1
        // Subscribed before `start`, so nothing the stream reports while starting is lost.
        let events = video.events()
        let source = videoSource
        let shown: String?
        do {
            shown = try await video.start(
                source: source, app: session.app, targetBundleID: target, to: dir.appendingPathComponent(name))
        } catch {
            // Video (Screen Recording permission, no window) must never stop audio recording.
            log.error("video start failed: \(String(describing: error), privacy: .public)")
            let missing = (error as? VideoRecordingError) == .noMeetingWindow
            if videoWanted { broadcaster.send(.videoFailed(reason: missing ? Self.noWindowReason : String(describing: error))) }
            videoWanted = false
            return
        }
        guard videoWanted, state == .recording, !closing, var manifest else {
            try? await video.stop()  // turned off, stopped or halted while the video was starting
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))  // not in any manifest
            return
        }
        // Another source was chosen while this one was starting: this file is not what was asked for.
        guard source == videoSource else {
            try? await video.stop()
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
            restarted = true
            videoStarting = false
            beginVideo()
            return
        }
        videoRunning = true
        videoName = name
        videoFollower = Task { [weak self] in
            for await event in events { await self?.videoChanged(event) }
        }
        manifest.includesVideo = true
        manifest.tracks.append(RecordingTrack(role: .video, relativePath: name))
        manifest.videoSegments = (manifest.videoSegments ?? []) + [RecordingManifest.VideoSegment(file: name)]
        self.manifest = manifest
        try? manifest.write(to: dir)
        if let shown { broadcaster.send(.videoSource(shown)) }
        broadcaster.send(.videoStarted)
    }

    public func stop() async throws -> Recording {
        if let result { return result }
        guard state == .recording || state == .halted, let directory, manifest != nil else { throw RecorderError.notRecording }
        await drainConsumers()
        await waitForVideoStart()
        closing = true
        closeOpenGap()
        for writer in writers.values { try? writer.close() }
        writers = [:]
        videoWanted = false
        await videoClosing?.value
        await stopVideo()
        // Re-read after the awaits above: `startVideo` may have added the video track while this actor was suspended.
        guard var manifest else { throw RecorderError.notRecording }
        // A track of nothing but zeros was never captured: the meeting must not claim computer audio.
        if !remoteHeard {
            manifest.tracks.removeAll { $0.role == .remote }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(Self.remoteFile))
        }
        manifest.state = .stopped
        try? manifest.write(to: directory)
        let outcome = await Task.detached(priority: .utility) { RecordingFinisher.finish(directory: directory, manifest: manifest) }.value
        if let failure = outcome.mixError { broadcaster.send(.mixFailed(reason: failure)) }
        self.manifest = outcome.manifest
        state = .finished
        result = outcome.recording
        broadcaster.send(.stopped(outcome.recording))
        broadcaster.finish()
        return outcome.recording
    }

    /// A meeting that ends while waiting: the gap runs to the end of what was recorded.
    private func closeOpenGap() {
        guard var manifest, var gaps = manifest.connectionGaps, let last = gaps.indices.last, gaps[last].end == nil else { return }
        let longest = writers.values.map(\.framesWritten).max() ?? 0
        gaps[last].end = max(gaps[last].start, Double(longest) / AudioChunk.sampleRate)
        manifest.connectionGaps = gaps
        self.manifest = manifest
    }

    private func waitForVideoStart() async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(config.videoStartGrace))
        while videoStarting, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// A failed or closed stream keeps what it has and is closed at once, so video can be started again; audio carries on.
    private func videoChanged(_ event: VideoStreamEvent) async {
        guard videoRunning else { return }
        switch event {
        case .paused: broadcaster.send(.videoPaused)
        case .resumed: broadcaster.send(.videoResumed)
        case .windowClosed:
            broadcaster.send(.videoWindowClosed)
            await closeVideoSegment()
        case .failed(let reason):
            log.error("video stopped on its own: \(reason, privacy: .public)")
            broadcaster.send(.videoFailed(reason: reason))
            await closeVideoSegment(reportingErrors: false)
        }
    }

    private func closeVideoSegment(reportingErrors: Bool = true, turnedOff: Bool = false) async {
        guard videoRunning else {
            await videoClosing?.value
            return
        }
        let closing = Task { await self.stopVideo(reportingErrors: reportingErrors, turnedOff: turnedOff) }
        videoClosing = closing
        await closing.value
    }

    /// Saves the movie's start anchor and closes it. Does nothing when no video is running.
    private func stopVideo(reportingErrors: Bool = true, turnedOff: Bool = false) async {
        guard videoRunning, let video else { return }
        videoRunning = false
        videoFollower?.cancel()
        let name = videoName
        let firstFrame = await video.firstFrameHostSeconds()
        if let firstFrame, let audioStart = audioStartHostSeconds() {
            setVideoOffset(firstFrame - audioStart, for: name)
        }
        do { try await video.stop() } catch {
            if turnedOff, firstFrame == nil {
                // Turned off before the window gave a complete frame: there is nothing to keep and nothing failed.
                discardVideoSegment(name)
            } else if reportingErrors {
                broadcaster.send(.videoFailed(reason: String(describing: error)))
            }
        }
        if let manifest, let directory, state != .finished { try? manifest.write(to: directory) }
    }

    private func discardVideoSegment(_ name: String) {
        if let directory { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
        manifest?.tracks.removeAll { $0.role == .video && $0.relativePath == name }
        manifest?.videoSegments?.removeAll { $0.file == name }
        if manifest?.videoSegments?.isEmpty == true { manifest?.includesVideo = false }
    }

    private func setVideoOffset(_ offset: TimeInterval, for name: String) {
        if name == Self.videoFile { manifest?.videoStartOffset = offset }
        if let index = manifest?.videoSegments?.firstIndex(where: { $0.file == name }) {
            manifest?.videoSegments?[index].offset = offset
        }
    }

    public func addBookmark(at time: TimeInterval, note: String) async {
        guard var manifest, let directory, state == .recording || state == .halted else { return }
        manifest.bookmarks.append(RecordingManifest.Bookmark(time: time, note: note))
        self.manifest = manifest
        try? manifest.write(to: directory)
    }

    public func noteConnectionLost(at time: TimeInterval, reason: String) async {
        guard var manifest, let directory, state == .recording || state == .halted else { return }
        var gaps = manifest.connectionGaps ?? []
        // One open gap at a time.
        guard gaps.last?.end != nil || gaps.isEmpty else { return }
        gaps.append(RecordingManifest.ConnectionGapMark(start: max(0, time), reason: reason))
        let written = writers.values.map(\.framesWritten).max() ?? 0
        gapAnchor = written > 0 ? (Double(written) / AudioChunk.sampleRate, max(0, time)) : nil
        manifest.connectionGaps = gaps
        self.manifest = manifest
        try? manifest.write(to: directory)
    }

    public func noteConnectionResumed(at time: TimeInterval) async {
        guard var manifest, let directory, state == .recording || state == .halted else { return }
        var gaps = manifest.connectionGaps ?? []
        guard let last = gaps.indices.last, gaps[last].end == nil else { return }
        let rate = AudioChunk.sampleRate
        gaps[last].end = max(gaps[last].start, time)
        manifest.connectionGaps = gaps
        self.manifest = manifest
        try? manifest.write(to: directory)
        // Every track is brought up to the time the call returned. A source that was rebuilt may count its own time from
        // zero or carry on from where it stopped: the next chunk of a track that was padded or rebuilt goes where the
        // padding ended.
        var audioTime = max(0, time)
        if let anchor = gapAnchor { audioTime = anchor.audio + max(0, time - anchor.clock) }
        gapAnchor = nil
        let target = Int((audioTime * rate).rounded())
        for (role, writer) in writers {
            let position = writer.framesWritten
            let tolerance = Int(0.1 * rate)
            var padded = false
            if position + tolerance < target, firstChunk[role] != nil {
                do {
                    try writer.appendSilence(frames: target - position)
                    padded = true
                } catch {
                    log.error("gap padding failed: \(String(describing: error), privacy: .public)")
                }
            }
            if (padded || role == .remote), firstChunk[role] != nil { rebase.insert(role) }
        }
    }

    public func setLiveStartOffset(_ seconds: TimeInterval) async {
        guard var manifest, let directory, state == .recording || state == .halted else { return }
        manifest.liveStartOffset = seconds
        self.manifest = manifest
        try? manifest.write(to: directory)
    }

    // MARK: Ingest

    private func ingest(_ role: RecordingTrack.Role, _ chunk: AudioChunk) {
        guard state == .recording, let writer = writers[role] else { return }
        latestPeak[role] = chunk.samples.reduce(0) { max($0, abs($1)) }
        latestPeakAt[role] = .now
        do {
            var samples = chunk.samples
            let rate = AudioChunk.sampleRate
            if rebase.remove(role) != nil, firstChunk[role] != nil {
                firstChunk[role] = (chunk.startSeconds - Double(writer.framesWritten) / rate, chunk.hostTime)
            }
            if let first = firstChunk[role] {
                // Keep this track gap-free relative to its own capture timeline: silence for dropped audio, trim overlap.
                let expected = Int(((chunk.startSeconds - first.start) * rate).rounded())
                let tolerance = Int(0.1 * rate)
                let position = writer.framesWritten
                if expected > position + tolerance {
                    try writer.appendSilence(frames: expected - position)
                } else if position - expected > tolerance {
                    samples = Array(samples.dropFirst(min(samples.count, position - expected)))
                }
            } else {
                let pad = originOffsetFrames(host: chunk.hostTime) ?? startOffsetFrames(for: role, host: chunk.hostTime) ?? 0
                // The leading silence is part of the track: later chunks are placed after it, not trimmed to undo it.
                firstChunk[role] = (chunk.startSeconds - Double(pad) / rate, chunk.hostTime)
                try writer.appendSilence(frames: pad)
            }
            try writer.append(samples)
            if role == .remote, !remoteHeard { remoteHeard = samples.contains { $0 != 0 } }
            framesSinceFlush += samples.count
            if Double(framesSinceFlush) >= config.flushIntervalSeconds * rate {
                try flushAll()
                // Saved while recording, so a recovered video still lines up with the audio.
                if videoRunning, !videoIsAnchored { Task { await self.saveVideoAnchor() } }
            }
        } catch {
            log.error("track write failed: \(String(describing: error), privacy: .public)")
            halt(reason: "write failed: \(error.localizedDescription)", availableBytes: nil)
        }
    }

    private var videoIsAnchored: Bool { manifest?.videoSegments?.first { $0.file == videoName }?.offset != nil }

    private func saveVideoAnchor() async {
        let name = videoName
        guard let video, let firstFrame = await video.firstFrameHostSeconds(), let audioStart = audioStartHostSeconds(),
            state == .recording, videoRunning, name == videoName, let directory
        else { return }
        setVideoOffset(firstFrame - audioStart, for: name)
        try? manifest?.write(to: directory)
    }

    /// Time zero of the audio files and of the mix on the host clock: the shared origin, else when the track that began
    /// first started.
    private func audioStartHostSeconds() -> Double? {
        guard let first = firstChunk.values.map(\.host).filter({ $0 != 0 }).min() else { return nil }
        return Self.seconds(session.originHostTime ?? first)
    }

    private static func seconds(_ host: UInt64) -> Double? {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom != 0 else { return nil }
        return Double(host) * Double(info.numer) / Double(info.denom) / 1_000_000_000
    }

    /// Frames between the shared origin and a track's first audio; nil without an origin or a host time.
    private func originOffsetFrames(host: UInt64) -> Int? {
        guard let origin = session.originHostTime, host != 0, let start = Self.seconds(origin), let first = Self.seconds(host)
        else { return nil }
        let offset = first - start
        guard offset > 0, offset < 86_400 else { return 0 }
        return Int((offset * AudioChunk.sampleRate).rounded())
    }

    /// Frames of leading silence for `role` when its first chunk started later (by host time) than the other track's.
    private func startOffsetFrames(for role: RecordingTrack.Role, host: UInt64) -> Int? {
        guard host != 0, let other = firstChunk.first(where: { $0.key != role })?.value, other.host != 0, host > other.host else {
            return nil
        }
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom != 0 else { return nil }
        let seconds = Double(host - other.host) * Double(info.numer) / Double(info.denom) / 1_000_000_000
        guard seconds <= config.maxStartAlignmentSeconds else { return nil }
        return Int((seconds * AudioChunk.sampleRate).rounded())
    }

    private func flushAll() throws {
        for writer in writers.values { try writer.flush() }
        framesSinceFlush = 0
        let seconds = Double(writers.values.map(\.framesWritten).max() ?? 0) / AudioChunk.sampleRate
        if var manifest, let directory {
            manifest.duration = seconds
            self.manifest = manifest
            try? manifest.write(to: directory)
        }
        broadcaster.send(.flushed(seconds: seconds))
        if videoRunning, let directory { broadcaster.send(.videoBytes(videoBytesWritten(in: directory))) }
        if let directory {
            let available = diskSpace.availableBytes(at: directory)
            if available < config.stopBelowFreeBytes {
                halt(reason: "low disk space", availableBytes: available)
            } else if videoRunning, videoReserve > 0, available < videoFloor(in: directory) {
                videoWanted = false
                broadcaster.send(.videoDiskLow)
                Task { await self.closeVideoSegment() }
            }
        }
    }

    /// Below this, video stops: audio keeps its own margin, and joining the video later needs room for a copy of it.
    private func videoFloor(in directory: URL) -> Int64 {
        max(videoReserve, config.stopBelowFreeBytes + videoBytesWritten(in: directory))
    }

    private func videoBytesWritten(in directory: URL) -> Int64 {
        (manifest?.videoSegments ?? []).reduce(Int64(0)) { total, segment in
            let path = directory.appendingPathComponent(segment.file).path
            let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) ?? 0
            return total + Int64(size)
        }
    }

    /// Stops accepting audio but keeps the recording stoppable: files are flushed and closed cleanly.
    private func halt(reason: String, availableBytes: Int64?) {
        guard state == .recording else { return }
        state = .halted
        for writer in writers.values { try? writer.close() }
        writers = [:]
        if var manifest, let directory {
            manifest.haltedReason = reason
            self.manifest = manifest
            try? manifest.write(to: directory)
        }
        if let availableBytes {
            broadcaster.send(.stoppedLowDisk(availableBytes: availableBytes))
        } else {
            broadcaster.send(.writeFailed(reason: reason))
        }
        for task in consumers { task.cancel() }
        // Video fills the disk faster than audio: it stops with the audio, not when the meeting ends.
        if videoRunning { videoClosing = Task { await self.stopVideo() } }
    }

    private func drainConsumers() async {
        let tasks = consumers
        consumers = []
        let grace = config.drainGrace
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for task in tasks { await task.value } }
            group.addTask {
                try? await Task.sleep(for: .seconds(grace))
                for task in tasks { task.cancel() }
            }
            await group.next()
            group.cancelAll()
        }
        for task in tasks {
            task.cancel()
            await task.value
        }
    }
}

// MARK: - Finish and recovery

/// Turns a stopped or interrupted recording directory into a complete `Recording` (repair, mix, manifest update).
enum RecordingFinisher {
    struct Outcome {
        var recording: Recording
        var manifest: RecordingManifest
        var mixError: String?
        /// A track could not be read, so there is more to do at a later launch.
        var hasUnreadTracks = false
    }

    /// `finalize: false` leaves the manifest `.stopped` even when everything worked; the caller marks it `.finalized`
    /// once the meeting is saved (so a failed save is retried at the next launch).
    static func finish(directory: URL, manifest input: RecordingManifest, finalize: Bool = true) -> Outcome {
        var manifest = input
        let fm = FileManager.default
        // A crash skips `stop()`, which drops a computer track of nothing but zeros: do the same here, before mixing. A manifest
        // still saying "recording" is the only one `stop()` never saw. A track that cannot be read is left alone.
        if input.state == .recording, manifest.tracks.contains(where: { $0.role == .remote }) {
            let url = directory.appendingPathComponent(MeetingRecorder.remoteFile)
            if isSilent(url) {
                manifest.tracks.removeAll { $0.role == .remote }
                try? fm.removeItem(at: url)
            }
        }
        var kept: [RecordingTrack] = []
        var audioURLs: [URL] = []
        var longestFrames = 0
        // Tracks that are there but could not be read just now: kept as they are, for the next launch to try again.
        var unread: [RecordingTrack] = []
        for track in manifest.tracks {
            let url = directory.appendingPathComponent(track.relativePath)
            switch track.role {
            case .mic, .remote:
                guard fm.fileExists(atPath: url.path) else { continue }
                let frames: Int
                do { frames = try CAFTrackRecovery.repair(url) } catch CAFTrackError.notACAFTrack {
                    // Too short to hold any audio. Anything longer is not ours to delete.
                    if let size = try? fm.attributesOfItem(atPath: url.path)[.size] as? Int, size < CAFLayout.audioOffset {
                        try? fm.removeItem(at: url)
                    }
                    continue
                } catch {
                    unread.append(track)
                    continue
                }
                guard frames > 0 else {
                    try? fm.removeItem(at: url)
                    continue
                }
                longestFrames = max(longestFrames, frames)
                kept.append(track)
                audioURLs.append(url)
            case .video:
                let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                if size > 0 { kept.append(track) }
            case .mix: break  // rebuilt below, or kept when a previous (partial) recovery already produced it
            }
        }
        var mixError: String?
        if manifest.wantsMix, !audioURLs.isEmpty {
            let mixURL = directory.appendingPathComponent(MeetingRecorder.mixFile)
            do {
                try TrackMixer.mix(tracks: audioURLs, to: mixURL)
                kept.append(RecordingTrack(role: .mix, relativePath: MeetingRecorder.mixFile))
                // With a track still unread the others are needed again, to mix all of them together.
                if !manifest.keepSeparateTracks, unread.isEmpty {
                    for url in audioURLs { try? fm.removeItem(at: url) }
                    kept.removeAll { $0.role == .mic || $0.role == .remote }
                }
            } catch {
                try? fm.removeItem(at: mixURL)
                mixError = String(describing: error)
            }
        }
        if !kept.contains(where: { $0.role == .mix }) {
            let mixURL = directory.appendingPathComponent(MeetingRecorder.mixFile)
            let size = (try? fm.attributesOfItem(atPath: mixURL.path)[.size] as? Int) ?? 0
            if size > 0, mixError == nil {
                kept.append(RecordingTrack(role: .mix, relativePath: MeetingRecorder.mixFile))
                if longestFrames == 0, let file = try? AVAudioFile(forReading: mixURL) { longestFrames = Int(Double(file.length) / file.processingFormat.sampleRate * AudioChunk.sampleRate) }
            }
        }
        let duration = Double(longestFrames) / AudioChunk.sampleRate
        manifest.tracks = kept + unread
        manifest.duration = duration
        // A crash while waiting leaves the gap open: it ran to the end of what was recorded.
        if var gaps = manifest.connectionGaps {
            for index in gaps.indices where gaps[index].end == nil { gaps[index].end = max(gaps[index].start, duration) }
            manifest.connectionGaps = gaps
        }
        // A failed mix leaves the manifest in `.stopped` so recovery retries it; otherwise the recording is complete.
        manifest.state = mixError == nil && unread.isEmpty && finalize ? .finalized : .stopped
        try? manifest.write(to: directory)
        let prefix = manifest.relativeDirectory.map { $0.hasSuffix("/") ? $0 : $0 + "/" } ?? ""
        let published = kept.map { RecordingTrack(role: $0.role, relativePath: prefix + $0.relativePath) }
        return Outcome(
            recording: Recording(tracks: published, duration: duration), manifest: manifest, mixError: mixError,
            hasUnreadTracks: !unread.isEmpty)
    }

    /// True only when the whole track was read and every sample is zero.
    private static func isSilent(_ url: URL) -> Bool {
        guard (try? CAFTrackRecovery.repair(url)) != nil, let reader = try? CAFTrackReader(url: url) else { return false }
        defer { reader.close() }
        while reader.framesRemaining > 0 {
            guard let samples = try? reader.read(maxFrames: 16_384), !samples.isEmpty, samples.allSatisfy({ $0 == 0 }) else { return false }
        }
        return true
    }
}

public struct RecoveredRecording: Sendable, Equatable {
    public var directory: URL
    public var meeting: Meeting
    public var manifest: RecordingManifest
}

/// Finishes recordings interrupted by a crash or `kill -9` (MTG-AC-12): repairs the track headers, mixes, and makes sure
/// a `Meeting` with the recording exists. Call at launch, then enqueue a finalization job per result.
public enum RecordingRecovery {
    /// Directories (direct children of `root`, or `root` itself) holding a manifest not yet `.finalized`.
    public static func interruptedDirectories(in root: URL) -> [URL] {
        let fm = FileManager.default
        var candidates = [root]
        candidates += (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))?.filter { $0.hasDirectoryPath } ?? []
        return candidates.filter { dir in
            guard let manifest = try? RecordingManifest.read(from: dir) else { return false }
            return manifest.state != .finalized
        }
    }

    /// `skipping` is asked (right before each directory is touched) whether the directory belongs to a recording or
    /// finalization that is still running in this process, e.g. the active session; such directories are left alone.
    /// The manifest is marked `.finalized` only after the meeting row is saved: a failed save leaves it unfinished so the
    /// next launch retries instead of losing the recording.
    @discardableResult
    public static func recover(
        in root: URL, meetings: (any MeetingRepository)? = nil, skipping: @Sendable (URL) async -> Bool = { _ in false }
    ) async -> [RecoveredRecording] {
        var out: [RecoveredRecording] = []
        for dir in interruptedDirectories(in: root) {
            if await skipping(dir) { continue }
            guard let manifest = try? RecordingManifest.read(from: dir) else { continue }
            let outcome = await Task.detached(priority: .utility) {
                RecordingFinisher.finish(directory: dir, manifest: manifest, finalize: false)
            }.value
            let existing = try? await meetings?.meetings().first { $0.id == manifest.meetingID }
            var meeting = existing ?? Meeting(id: manifest.meetingID, app: manifest.app, startedAt: manifest.startedAt)
            // The video stays listed even when it cannot be played: recordings are never deleted automatically, and a
            // permanent delete of the meeting only removes what is listed. Finalization warns and uses the audio.
            let recording = outcome.recording
            meeting.endedAt = meeting.endedAt ?? manifest.startedAt.addingTimeInterval(recording.duration)
            meeting.recording = recording
            do { try await meetings?.save(meeting) } catch {
                log.error("recovery could not save the meeting; will retry at next launch: \(String(describing: error), privacy: .public)")
                continue
            }
            var finished = outcome.manifest
            if outcome.mixError == nil, !outcome.hasUnreadTracks {
                finished.state = .finalized
                try? finished.write(to: dir)
            }
            out.append(RecoveredRecording(directory: dir, meeting: meeting, manifest: finished))
        }
        return out
    }

    private static let log = AppLog.logger("meetings.recovery")
}
