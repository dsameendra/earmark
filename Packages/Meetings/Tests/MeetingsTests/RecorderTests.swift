import AVFoundation
import AppCore
import Darwin
import Foundation
import Testing

@testable import Meetings

private func recorder(
    disk: FakeDisk = FakeDisk(), video: (any MeetingVideoRecording)? = nil, flush: TimeInterval = 1, session: RecordingSession? = nil
) -> MeetingRecorder {
    MeetingRecorder(
        session: session ?? RecordingSession(app: .zoom, startedAt: Date(timeIntervalSince1970: 1_700_000_000)), diskSpace: disk,
        config: MeetingRecorderConfig(flushIntervalSeconds: flush, minimumFreeBytesToStart: 1000, stopBelowFreeBytes: 500, drainGrace: 1),
        video: video)
}

private func frames(_ url: URL) throws -> Int { Int(try AVAudioFile(forReading: url).length) }

@Suite("CAF track", .timeLimit(.minutes(1)))
struct CAFTrackTests {
    @Test("a track that was never closed (kill -9) is readable and recoverable")
    func openFileIsReadable() throws {
        let dir = tempDirectory()
        let url = dir.appendingPathComponent("t.caf")
        let writer = try CAFTrackWriter(url: url)
        try writer.append(tone(seconds: 1).samples)
        try writer.flush()
        // No close(): the data chunk size is still -1 ("until EOF").
        #expect(try frames(url) == 16_000)
        #expect(try CAFTrackRecovery.frameCount(url) == 16_000)
        try writer.append(tone(seconds: 0.5).samples)
        try writer.flush()
        #expect(try frames(url) == 24_000)
        try writer.close()
        #expect(try frames(url) == 24_000)
    }

    @Test("recovery drops a torn trailing sample and patches the size")
    func repairTornTail() throws {
        let dir = tempDirectory()
        let url = dir.appendingPathComponent("t.caf")
        let writer = try CAFTrackWriter(url: url)
        try writer.append(tone(seconds: 0.25).samples)
        try writer.flush()
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0x7F]))  // half a sample
        try handle.close()
        #expect(try CAFTrackRecovery.repair(url) == 4_000)
        #expect(try frames(url) == 4_000)
    }

    @Test("samples round-trip through int16 within quantisation error")
    func roundTrip() throws {
        let dir = tempDirectory()
        let url = dir.appendingPathComponent("t.caf")
        let input = tone(seconds: 0.1, amplitude: 0.5).samples
        let writer = try CAFTrackWriter(url: url)
        try writer.append(input)
        try writer.close()
        let reader = try CAFTrackReader(url: url)
        let out = try reader.read(maxFrames: 10_000)
        #expect(out.count == input.count)
        #expect(zip(out, input).allSatisfy { abs($0 - $1) < 0.001 })
    }

    @Test("non CAF files are rejected")
    func rejectsGarbage() throws {
        let url = tempDirectory().appendingPathComponent("x.caf")
        try Data(repeating: 0, count: 200).write(to: url)
        #expect(throws: CAFTrackError.self) { try CAFTrackRecovery.repair(url) }
    }
}

@Suite("Meeting recorder", .timeLimit(.minutes(1)))
struct RecorderTests {
    @Test("with the microphone off the recording holds the computer audio alone, and keeps the chosen language")
    func computerOnly() async throws {
        let dir = tempDirectory()
        let session = RecordingSession(app: .zoom, languageMode: .single("si"))
        let rec = recorder(session: session)
        try await rec.start(
            config: RecordingConfig(directory: dir), mic: stream([]),
            remote: stream([tone(seconds: 1, hz: 220, source: .system)]))
        #expect(try RecordingManifest.read(from: dir).languageMode == .single("si"))
        let recording = try await rec.stop()
        #expect(Set(recording.tracks.map(\.role)) == [.remote, .mix])
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("mic.caf").path))
        #expect(try RecordingManifest.read(from: dir).languageMode == .single("si"))
    }

    // MTG-AC-08
    @Test("records mic and remote separately and mixes to m4a")
    func dualTrackAndMix() async throws {
        let dir = tempDirectory()
        let rec = recorder(session: RecordingSession(app: .zoom, relativeDirectory: "Meetings/Test"))
        try await rec.start(
            config: RecordingConfig(directory: dir), mic: stream([tone(seconds: 2)]),
            remote: stream([tone(seconds: 3, hz: 220, source: .app(bundleID: "us.zoom.xos"))]))
        let recording = try await rec.stop()
        #expect(Set(recording.tracks.map(\.role)) == [.mic, .remote, .mix])
        #expect(recording.tracks.first { $0.role == .mix }?.relativePath == "Meetings/Test/mix.m4a")
        #expect(abs(recording.duration - 3) < 0.01)
        #expect(try frames(dir.appendingPathComponent("mic.caf")) == 32_000)
        #expect(try frames(dir.appendingPathComponent("remote.caf")) == 48_000)
        let mix = try AVAudioFile(forReading: dir.appendingPathComponent("mix.m4a"))
        #expect(abs(Double(mix.length) / mix.fileFormat.sampleRate - 3) < 0.2)
        #expect(await rec.isRecording == false)
        let manifest = try RecordingManifest.read(from: dir)
        #expect(manifest.state == .finalized)
        #expect(manifest.app == .zoom)
    }

    @Test("separateTracks off keeps only the mix")
    func mixOnly() async throws {
        let dir = tempDirectory()
        let rec = recorder()
        try await rec.start(
            config: RecordingConfig(directory: dir, separateTracks: false), mic: stream([tone(seconds: 1)]),
            remote: stream([tone(seconds: 1)]))
        let recording = try await rec.stop()
        #expect(recording.tracks.map(\.role) == [.mix])
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("mic.caf").path))
    }

    // MTG-AC-16
    @Test("a silent or missing remote stream still gives a mic-only recording")
    func micOnly() async throws {
        let dir = tempDirectory()
        let rec = recorder()
        try await rec.start(config: RecordingConfig(directory: dir), mic: stream([tone(seconds: 1)]), remote: stream([]))
        let recording = try await rec.stop()
        #expect(Set(recording.tracks.map(\.role)) == [.mic, .mix])
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("remote.caf").path))
        #expect(abs(recording.duration - 1) < 0.01)
    }

    @Test("dropped audio becomes silence so the track stays on the timeline; overlap is trimmed")
    func gapsAndOverlap() async throws {
        let dir = tempDirectory()
        let rec = recorder()
        let chunks = [
            tone(seconds: 0.5, start: 0),
            tone(seconds: 0.5, start: 1.5),  // 1 s gap
            tone(seconds: 1.0, start: 2.0),  // starts at 2.0 == current end: contiguous
            tone(seconds: 1.0, start: 2.5),  // overlaps by 0.5 s
        ]
        try await rec.start(config: RecordingConfig(directory: dir, mixTrack: false), mic: stream(chunks), remote: stream([]))
        _ = try await rec.stop()
        #expect(try frames(dir.appendingPathComponent("mic.caf")) == 56_000)  // 3.5 s
        let reader = try CAFTrackReader(url: dir.appendingPathComponent("mic.caf"))
        _ = try reader.read(maxFrames: 8_000)
        let gap = try reader.read(maxFrames: 16_000)
        #expect(gap.allSatisfy { $0 == 0 })
    }

    // MTG-AC-12
    @Test("flushes regularly so a crash (no stop) leaves playable audio, then recovery finishes it")
    func crashAndRecover() async throws {
        let root = tempDirectory("root")
        let dir = root.appendingPathComponent("2026-11-22 Zoom", isDirectory: true)
        let id = MeetingID()
        let session = RecordingSession(
            meetingID: id, app: .zoom, startedAt: Date(timeIntervalSince1970: 1_700_000_000), relativeDirectory: "2026-11-22 Zoom")
        let rec = recorder(flush: 1, session: session)
        let events = Collector(rec.events())
        var mic: AsyncStream<AudioChunk>.Continuation!
        var remote: AsyncStream<AudioChunk>.Continuation!
        let micStream = AsyncStream<AudioChunk> { mic = $0 }
        let remoteStream = AsyncStream<AudioChunk> { remote = $0 }
        try await rec.start(config: RecordingConfig(directory: dir), mic: micStream, remote: remoteStream)
        mic.yield(tone(seconds: 2))
        remote.yield(tone(seconds: 2, hz: 300))
        await events.waitFor(count: 3)  // started + flushed (x2 tracks)
        // -- process "dies" here: no stop(), files left open, manifest says recording --
        #expect(try frames(dir.appendingPathComponent("mic.caf")) == 32_000)
        let crashed = try RecordingManifest.read(from: dir)
        #expect(crashed.state == .recording)
        #expect(crashed.duration >= 1)
        #expect(
            RecordingRecovery.interruptedDirectories(in: root).map { $0.resolvingSymlinksInPath().path } == [
                dir.resolvingSymlinksInPath().path
            ])

        let repo = InMemoryMeetings()
        let recovered = await RecordingRecovery.recover(in: root, meetings: repo)
        mic.finish()
        remote.finish()
        #expect(recovered.count == 1)
        let item = try #require(recovered.first)
        #expect(item.meeting.id == id)
        #expect(item.meeting.recording?.tracks.map(\.role).contains(.mix) == true)
        #expect(item.meeting.recording?.tracks.first?.relativePath.hasPrefix("2026-11-22 Zoom/") == true)
        #expect(abs((item.meeting.recording?.duration ?? 0) - 2) < 0.01)
        #expect(await repo.saved.count == 1)
        #expect(try frames(dir.appendingPathComponent("mix.m4a")) > 30_000)
        // Second launch: nothing left to recover.
        #expect(RecordingRecovery.interruptedDirectories(in: root).isEmpty)
    }

    @Test("recovery drops a computer track of nothing but zeros, as a normal stop does (B-83)", arguments: [false, true])
    func recoverySilentTrack(heard: Bool) async throws {
        let root = tempDirectory("root")
        let dir = root.appendingPathComponent("m1")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Left open, as a crash leaves them. The silent microphone is never dropped.
        let mic = try CAFTrackWriter(url: dir.appendingPathComponent("mic.caf"))
        try mic.append([Float](repeating: 0, count: 16_000))
        let remote = try CAFTrackWriter(url: dir.appendingPathComponent("remote.caf"))
        var samples = [Float](repeating: 0, count: 16_000)
        if heard { samples[15_999] = 2.0 / 32767 }  // the quietest sound there is, at the very end
        try remote.append(samples)
        try mic.flush()
        try remote.flush()
        try RecordingManifest(
            version: 1, meetingID: MeetingID(), app: .zoom, startedAt: Date(), state: .recording,
            tracks: [RecordingTrack(role: .mic, relativePath: "mic.caf"), RecordingTrack(role: .remote, relativePath: "remote.caf")],
            includesVideo: false, wantsMix: true, keepSeparateTracks: true, duration: 0, bookmarks: [], haltedReason: nil,
            relativeDirectory: nil
        ).write(to: dir)
        let recovered = try #require(await RecordingRecovery.recover(in: root, meetings: InMemoryMeetings()).first)
        let roles = Set(recovered.meeting.recording?.tracks.map(\.role) ?? [])
        #expect(roles == (heard ? [.mic, .remote, .mix] : [.mic, .mix]))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("remote.caf").path) == heard)
    }

    @Test("recovery never deletes a track it cannot read, and finishes it once it can")
    func recoveryUnreadableTrack() async throws {
        let root = tempDirectory("root")
        let dir = root.appendingPathComponent("m1")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in ["mic.caf", "remote.caf"] {
            let writer = try CAFTrackWriter(url: dir.appendingPathComponent(name))
            try writer.append(tone(seconds: 1).samples)
            try writer.flush()
        }
        try RecordingManifest(
            version: 1, meetingID: MeetingID(), app: .zoom, startedAt: Date(), state: .recording,
            tracks: [RecordingTrack(role: .mic, relativePath: "mic.caf"), RecordingTrack(role: .remote, relativePath: "remote.caf")],
            includesVideo: false, wantsMix: true, keepSeparateTracks: false, duration: 0, bookmarks: [], haltedReason: nil,
            relativeDirectory: nil
        ).write(to: dir)
        let mic = dir.appendingPathComponent("mic.caf")
        let remote = dir.appendingPathComponent("remote.caf")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: remote.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: remote.path) }
        let repo = InMemoryMeetings()

        _ = await RecordingRecovery.recover(in: root, meetings: repo)

        #expect(FileManager.default.fileExists(atPath: remote.path))
        #expect(FileManager.default.fileExists(atPath: mic.path))
        #expect(try RecordingManifest.read(from: dir).state == .stopped)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: remote.path)
        _ = await RecordingRecovery.recover(in: root, meetings: repo)
        #expect(try RecordingManifest.read(from: dir).state == .finalized)
        #expect(try RecordingManifest.read(from: dir).tracks.map(\.role) == [.mix])
    }

    @Test("recovery keeps an existing meeting record and ignores finalized recordings")
    func recoveryExistingMeeting() async throws {
        let root = tempDirectory("root")
        let dir = root.appendingPathComponent("m1")
        let id = MeetingID()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let writer = try {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return try CAFTrackWriter(url: dir.appendingPathComponent("mic.caf"))
        }()
        try writer.append(tone(seconds: 1).samples)
        try writer.flush()
        try RecordingManifest(
            version: 1, meetingID: id, app: .teams, startedAt: start, state: .recording,
            tracks: [RecordingTrack(role: .mic, relativePath: "mic.caf"), RecordingTrack(role: .remote, relativePath: "remote.caf")],
            includesVideo: false, wantsMix: true, keepSeparateTracks: true, duration: 0, bookmarks: [], haltedReason: nil,
            relativeDirectory: nil
        ).write(to: dir)
        let repo = InMemoryMeetings()
        try await repo.save(Meeting(id: id, app: .teams, startedAt: start, transcriptID: TranscriptID(), title: "Release planning"))
        let recovered = await RecordingRecovery.recover(in: root, meetings: repo)
        #expect(recovered.first?.meeting.transcriptID != nil)  // existing record preserved
        #expect(recovered.first?.meeting.title == "Release planning")
        #expect(recovered.first?.meeting.endedAt == start.addingTimeInterval(1))
        #expect(await RecordingRecovery.recover(in: root, meetings: repo).isEmpty)
    }

    @Test("recovery keeps and lists a video it cannot play, so nothing recorded is lost")
    func recoveryKeepsUnplayableVideo() async throws {
        let root = tempDirectory("root")
        let dir = root.appendingPathComponent("m1")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let writer = try CAFTrackWriter(url: dir.appendingPathComponent("mic.caf"))
        try writer.append(tone(seconds: 1).samples)
        try writer.flush()
        let video = dir.appendingPathComponent("video.mov")
        try Data("cut off before its index".utf8).write(to: video)
        try RecordingManifest(
            version: 1, meetingID: MeetingID(), app: .teams, startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            state: .recording,
            tracks: [RecordingTrack(role: .mic, relativePath: "mic.caf"), RecordingTrack(role: .video, relativePath: "video.mov")],
            includesVideo: true, wantsMix: true, keepSeparateTracks: true, duration: 0, bookmarks: [], haltedReason: nil,
            relativeDirectory: "m1"
        ).write(to: dir)

        let recovered = await RecordingRecovery.recover(in: root, meetings: InMemoryMeetings())

        let tracks = try #require(recovered.first?.meeting.recording?.tracks)
        #expect(tracks.first { $0.role == .video }?.relativePath == "m1/video.mov")
        #expect(try Data(contentsOf: video) == Data("cut off before its index".utf8))
        #expect(try RecordingManifest.read(from: dir).tracks.contains { $0.role == .video })
    }

    private func hostTicks(_ seconds: Double) -> UInt64 {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return UInt64(seconds * 1e9 * Double(info.denom) / Double(info.numer))
    }

    private func timed(_ seconds: Double, start: Double, host: Double) -> AudioChunk {
        var chunk = tone(seconds: seconds, start: start)
        chunk.hostTime = hostTicks(host)
        return chunk
    }

    @Test("with a shared origin each track keeps its place, however late it starts")
    func sharedOrigin() async throws {
        let dir = tempDirectory()
        let rec = recorder(session: RecordingSession(app: .zoom, originHostTime: hostTicks(100)))
        try await rec.start(
            config: RecordingConfig(directory: dir, mixTrack: false),
            mic: stream([timed(1, start: 0.5, host: 100.5), timed(1, start: 1.5, host: 101.5)]),
            remote: stream([timed(1, start: 8, host: 108), timed(1, start: 9, host: 109)]))
        _ = try await rec.stop()
        #expect(abs(try frames(dir.appendingPathComponent("mic.caf")) - 40_000) <= 1)  // 0.5 s of silence, then 2 s
        #expect(abs(try frames(dir.appendingPathComponent("remote.caf")) - 160_000) <= 1)  // 8 s, then 2 s
    }

    @Test("the silence that lines up a later track does not eat its next audio")
    func latePaddedTrackKeepsAllAudio() async throws {
        let dir = tempDirectory()
        let rec = recorder()
        var mic: AsyncStream<AudioChunk>.Continuation!
        var remote: AsyncStream<AudioChunk>.Continuation!
        let micStream = AsyncStream<AudioChunk> { mic = $0 }
        let remoteStream = AsyncStream<AudioChunk> { remote = $0 }
        let events = Collector(rec.events())
        try await rec.start(config: RecordingConfig(directory: dir, mixTrack: false), mic: micStream, remote: remoteStream)
        mic.yield(timed(1, start: 0, host: 100))
        await events.waitFor(count: 2)  // started, flushed: the mic is the earlier track
        remote.yield(timed(1, start: 0, host: 101))
        remote.yield(timed(1, start: 1, host: 102))
        mic.finish()
        remote.finish()
        _ = try await rec.stop()
        #expect(abs(try frames(dir.appendingPathComponent("remote.caf")) - 48_000) <= 1)  // 1 s of silence, then 2 s
    }

    @Test("flush cadence follows media time, not wall time")
    func flushCadence() async throws {
        let dir = tempDirectory()
        let rec = recorder(flush: 1)
        let events = Collector(rec.events())
        try await rec.start(
            config: RecordingConfig(directory: dir, mixTrack: false),
            mic: stream([tone(seconds: 0.5, start: 0), tone(seconds: 0.5, start: 0.5), tone(seconds: 0.5, start: 1)]),
            remote: stream([]))
        _ = try await rec.stop()
        let flushes = await events.settled().filter { if case .flushed = $0 { true } else { false } }
        #expect(flushes.count == 1)
    }

    @Test("bookmarks are stored in the manifest")
    func bookmarks() async throws {
        let dir = tempDirectory()
        let rec = recorder()
        try await rec.start(config: RecordingConfig(directory: dir), mic: stream([tone(seconds: 1)]), remote: stream([]))
        await rec.addBookmark(at: 12.5, note: "pricing")
        let manifest = try RecordingManifest.read(from: dir)
        #expect(manifest.bookmarks == [RecordingManifest.Bookmark(time: 12.5, note: "pricing")])
        _ = try await rec.stop()
    }

    @Test("refuses to start with too little disk space and writes no tracks")
    func lowDiskAtStart() async throws {
        let dir = tempDirectory()
        let rec = recorder(disk: FakeDisk(100))
        await #expect(throws: RecorderError.insufficientDiskSpace(availableBytes: 100, requiredBytes: 1000)) {
            try await rec.start(config: RecordingConfig(directory: dir), mic: stream([]), remote: stream([]))
        }
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("mic.caf").path))
        #expect(await rec.isRecording == false)
    }

    @Test("falling below the stop threshold halts capture but keeps what was recorded")
    func lowDiskStop() async throws {
        let dir = tempDirectory()
        let disk = FakeDisk(10_000)
        let rec = recorder(disk: disk, flush: 1)
        let events = Collector(rec.events())
        var mic: AsyncStream<AudioChunk>.Continuation!
        let micStream = AsyncStream<AudioChunk> { mic = $0 }
        try await rec.start(config: RecordingConfig(directory: dir), mic: micStream, remote: stream([]))
        mic.yield(tone(seconds: 1, start: 0))
        await events.waitFor(count: 2)  // started, flushed
        disk.set(100)
        mic.yield(tone(seconds: 1, start: 1))
        await events.waitFor(count: 4)  // flushed, stoppedLowDisk
        #expect(await events.settled().contains(.stoppedLowDisk(availableBytes: 100)))
        #expect(await rec.isRecording == false)
        mic.yield(tone(seconds: 1, start: 2))  // ignored
        mic.finish()
        let recording = try await rec.stop()
        #expect(abs(recording.duration - 2) < 0.01)
        #expect(recording.tracks.contains { $0.role == .mix })
        #expect(try RecordingManifest.read(from: dir).haltedReason == "low disk space")
    }

    @Test("computer audio that was only ever silence is not claimed")
    func silentRemoteIsDropped() async throws {
        let rec = recorder()
        let dir = tempDirectory("silent")
        let silence = AudioChunk(samples: [Float](repeating: 0, count: 16_000), hostTime: 0, startSeconds: 0, source: .system)
        try await rec.start(config: RecordingConfig(directory: dir), mic: stream([tone(seconds: 1)]), remote: stream([silence]))
        let recording = try await rec.stop()
        #expect(!recording.tracks.contains { $0.role == .remote })
        #expect(recording.tracks.contains { $0.role == .mic })
    }

    @Test("a low-disk halt stops the video at once, not when the meeting ends")
    func lowDiskStopsVideo() async throws {
        let dir = tempDirectory()
        let disk = FakeDisk(10_000)
        let log = CallLog()
        let rec = recorder(disk: disk, video: FakeVideo(log: log), flush: 1)
        var mic: AsyncStream<AudioChunk>.Continuation!
        let micStream = AsyncStream<AudioChunk> { mic = $0 }
        try await rec.start(config: RecordingConfig(directory: dir, includeVideo: true), mic: micStream, remote: stream([]))
        // Video starts beside the audio: fill the disk only once it is being recorded.
        for _ in 0..<500 {
            if (try? RecordingManifest.read(from: dir))?.includesVideo == true { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        disk.set(100)
        mic.yield(tone(seconds: 1, start: 0))
        for _ in 0..<500 {
            if await log.entries.contains("video.stop") { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await log.entries == ["video.start", "video.stop"], "stopped by the halt, before stop() was called")
        mic.finish()
        let recording = try await rec.stop()
        #expect(await log.entries == ["video.start", "video.stop"], "not stopped twice")
        #expect(recording.tracks.contains { $0.role == .video }, "what was recorded is kept")
    }

    @Test("a video stream that stops on its own is reported while audio continues")
    func videoInterrupted() async throws {
        let dir = tempDirectory()
        let video = FakeVideo(log: CallLog())
        let rec = recorder(video: video)
        let events = Collector(rec.events())
        var mic: AsyncStream<AudioChunk>.Continuation!
        let micStream = AsyncStream<AudioChunk> { mic = $0 }
        try await rec.start(config: RecordingConfig(directory: dir, includeVideo: true), mic: micStream, remote: stream([]))
        await events.waitFor(count: 3)  // started, videoStarting, videoStarted
        video.interrupt("window closed")
        await events.waitFor(count: 4)  // started, videoStarting, videoStarted, videoFailed
        #expect(await events.settled().contains(.videoFailed(reason: "window closed")))
        #expect(await rec.isRecording)
        mic.yield(tone(seconds: 1))
        mic.finish()
        let recording = try await rec.stop()
        #expect(recording.tracks.contains { $0.role == .mic })
        #expect(recording.tracks.contains { $0.role == .video })
    }

    // MTG-AC-09 (seam)
    @Test("a failing video recorder never stops audio")
    func videoFailureIsNonFatal() async throws {
        let dir = tempDirectory()
        let log = CallLog()
        let rec = recorder(video: FakeVideo(fail: true, log: log))
        let events = Collector(rec.events())
        try await rec.start(
            config: RecordingConfig(directory: dir, includeVideo: true), mic: stream([tone(seconds: 1)]), remote: stream([]))
        let recording = try await rec.stop()
        #expect(recording.tracks.contains { $0.role == .mic })
        #expect(!recording.tracks.contains { $0.role == .video })
        let all = await events.settled()
        #expect(all.contains { if case .videoFailed = $0 { true } else { false } })
        #expect(await log.entries == ["video.start"])
    }

    @Test("audio arriving while video is still starting is not lost")
    func audioDuringVideoStartup() async throws {
        let dir = tempDirectory()
        let video = GatedVideo()
        let rec = recorder(video: video)
        var mic: AsyncStream<AudioChunk>.Continuation!
        // Like the real sources: bounded, newest wins, so nothing survives unless a consumer is already reading.
        let micStream = AsyncStream<AudioChunk>(bufferingPolicy: .bufferingNewest(1)) { mic = $0 }
        let starting = Task {
            try await rec.start(config: RecordingConfig(directory: dir, includeVideo: true), mic: micStream, remote: stream([]))
        }
        for i in 0..<3 {
            mic.yield(tone(seconds: 1, start: Double(i)))
            try await Task.sleep(for: .milliseconds(80))
        }
        await video.release()
        try await starting.value
        mic.finish()
        let recording = try await rec.stop()
        #expect(abs(recording.duration - 3) < 0.01)
        #expect(try frames(dir.appendingPathComponent("mic.caf")) == 48_000)
        #expect(recording.tracks.contains { $0.role == .video })
    }

    @Test("stop while video is still starting keeps the video track in the manifest")
    func stopDuringVideoStartup() async throws {
        let dir = tempDirectory()
        let video = GatedVideo()
        let rec = recorder(video: video)
        let micStream = AsyncStream<AudioChunk>(bufferingPolicy: .bufferingNewest(1)) { _ in }  // never finishes: stop waits for the grace
        let starting = Task {
            try await rec.start(config: RecordingConfig(directory: dir, includeVideo: true), mic: micStream, remote: stream([]))
        }
        try await Task.sleep(for: .milliseconds(100))
        let stopping = Task { try await rec.stop() }
        try await Task.sleep(for: .milliseconds(200))  // stop is now draining; the video start resumes during that await
        await video.release()
        try await starting.value
        let recording = try await stopping.value
        #expect(recording.tracks.contains { $0.role == .video })
        #expect(try RecordingManifest.read(from: dir).includesVideo)
        #expect(try RecordingManifest.read(from: dir).tracks.contains { $0.role == .video })
    }

    @Test("recovery leaves the manifest unfinished when the meeting cannot be saved, then retries")
    func recoveryWaitsForSave() async throws {
        let root = tempDirectory("root")
        let dir = root.appendingPathComponent("m1")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let writer = try CAFTrackWriter(url: dir.appendingPathComponent("mic.caf"))
        try writer.append(tone(seconds: 1).samples)
        try writer.flush()
        try RecordingManifest(
            version: 1, meetingID: MeetingID(), app: .zoom, startedAt: Date(timeIntervalSince1970: 1_700_000_000), state: .recording,
            tracks: [RecordingTrack(role: .mic, relativePath: "mic.caf")], includesVideo: false, wantsMix: true,
            keepSeparateTracks: false, duration: 0, bookmarks: [], haltedReason: nil, relativeDirectory: nil
        ).write(to: dir)
        let failing = FailingMeetings()
        #expect(await RecordingRecovery.recover(in: root, meetings: failing).isEmpty)
        #expect(try RecordingManifest.read(from: dir).state != .finalized)
        #expect(RecordingRecovery.interruptedDirectories(in: root).count == 1)
        // The retry (mix already built, separate tracks already removed) still publishes the mix.
        let repo = InMemoryMeetings()
        let recovered = try #require(await RecordingRecovery.recover(in: root, meetings: repo).first)
        #expect(recovered.meeting.recording?.tracks.map(\.role) == [.mix])
        #expect(recovered.manifest.state == .finalized)
        #expect(try RecordingManifest.read(from: dir).state == .finalized)
    }

    @Test("recovery skips directories that belong to a live session")
    func recoverySkipsLiveSession() async throws {
        let root = tempDirectory("root")
        let dir = root.appendingPathComponent("live")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try RecordingManifest(
            version: 1, meetingID: MeetingID(), app: .zoom, startedAt: Date(), state: .recording,
            tracks: [RecordingTrack(role: .mic, relativePath: "mic.caf")], includesVideo: false, wantsMix: true,
            keepSeparateTracks: true, duration: 0, bookmarks: [], haltedReason: nil, relativeDirectory: nil
        ).write(to: dir)
        let live = dir.standardizedFileURL
        let skipped = await RecordingRecovery.recover(in: root, meetings: nil, skipping: { $0.standardizedFileURL == live })
        #expect(skipped.isEmpty)
        #expect(try RecordingManifest.read(from: dir).state == .recording)
    }

    @Test("video is recorded only when requested, started before audio and stopped on stop")
    func videoRecorded() async throws {
        let dir = tempDirectory()
        let log = CallLog()
        let rec = recorder(video: FakeVideo(log: log))
        try await rec.start(
            config: RecordingConfig(directory: dir, includeVideo: true), mic: stream([tone(seconds: 1)]), remote: stream([]))
        let recording = try await rec.stop()
        #expect(recording.tracks.contains { $0.role == .video && $0.relativePath == "video.mov" })
        #expect(await log.entries == ["video.start", "video.stop"])

        let plain = recorder(video: FakeVideo(log: log))
        try await plain.start(config: RecordingConfig(directory: tempDirectory()), mic: stream([tone(seconds: 1)]), remote: stream([]))
        #expect(try await plain.stop().tracks.contains { $0.role == .video } == false)
    }

    @Test("start twice and stop before start are errors; stop is idempotent")
    func lifecycle() async throws {
        let rec = recorder()
        await #expect(throws: RecorderError.notRecording) { try await rec.stop() }
        try await rec.start(config: RecordingConfig(directory: tempDirectory()), mic: stream([tone(seconds: 1)]), remote: stream([]))
        await #expect(throws: RecorderError.alreadyRecording) {
            try await rec.start(config: RecordingConfig(directory: tempDirectory()), mic: stream([]), remote: stream([]))
        }
        let first = try await rec.stop()
        #expect(try await rec.stop() == first)
    }

    @Test("stop does not hang when the sources never end")
    func stopWithoutStreamEnd() async throws {
        let rec = recorder()
        var mic: AsyncStream<AudioChunk>.Continuation!
        let micStream = AsyncStream<AudioChunk> { mic = $0 }
        try await rec.start(config: RecordingConfig(directory: tempDirectory()), mic: micStream, remote: stream([]))
        mic.yield(tone(seconds: 1))
        try await Task.sleep(for: .milliseconds(100))
        let recording = try await rec.stop()
        #expect(recording.duration > 0.9)
        mic.finish()
    }
}

@Suite("Meeting video window choice and start", .timeLimit(.minutes(1)))
struct VideoWindowTests {
    private func window(_ bundleID: String, _ title: String, _ width: Double) -> ScreenCaptureVideoRecorder.WindowCandidate {
        ScreenCaptureVideoRecorder.WindowCandidate(bundleID: bundleID, title: title, width: width, height: 600)
    }

    private func choose(_ windows: [ScreenCaptureVideoRecorder.WindowCandidate], _ app: MeetingApp, _ target: String?) -> Int? {
        ScreenCaptureVideoRecorder.chooseWindow(windows, app: app, targetBundleID: target, signatures: MeetingAppSignature.defaults)
    }

    @Test("a browser call records only the chosen browser")
    func chosenBrowser() {
        let windows = [window("com.google.Chrome", "News", 1600), window("com.apple.Safari", "Call", 900)]
        #expect(choose(windows, .browser, "com.apple.Safari") == 1)
        #expect(choose(windows, .browser, "com.google.Chrome") == 0)
        #expect(choose(windows, .browser, "org.mozilla.firefox") == nil)
        #expect(choose(windows, .browser, nil) == 0)
    }

    @Test("a meeting app's largest window wins, and nothing matching is nothing")
    func largest() {
        let windows = [window("us.zoom.xos", "Home", 400), window("us.zoom.xos", "Meeting", 1200), window("other.app", "", 2000)]
        #expect(choose(windows, .zoom, nil) == 1)
        #expect(choose([windows[2]], .zoom, nil) == nil)
    }
}


@Suite("Video during a meeting", .timeLimit(.minutes(1)))
struct VideoControlTests {
    private func eventually(_ condition: () async -> Bool) async {
        for _ in 0..<500 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func running(
        _ video: FakeVideo, disk: FakeDisk = FakeDisk(), includeVideo: Bool = false
    ) async throws -> (MeetingRecorder, URL, AsyncStream<AudioChunk>.Continuation, Collector<RecorderEvent>) {
        let dir = tempDirectory()
        let rec = recorder(disk: disk, video: video, flush: 1)
        let events = Collector(rec.events())
        let (mic, continuation) = AsyncStream<AudioChunk>.makeStream()
        try await rec.start(config: RecordingConfig(directory: dir, includeVideo: includeVideo), mic: mic, remote: stream([]))
        return (rec, dir, continuation, events)
    }

    private func saw(_ events: Collector<RecorderEvent>, _ wanted: RecorderEvent) async -> Bool {
        await eventually { await events.settled().contains(wanted) }
        return await events.settled().contains(wanted)
    }

    @Test("turning video on, off and on again writes one file per stretch")
    func segments() async throws {
        let log = CallLog()
        let (rec, dir, mic, events) = try await running(FakeVideo(log: log))
        await rec.setVideo(true)
        #expect(await saw(events, .videoStarted))
        await rec.setVideo(false)
        #expect(await saw(events, .videoStopped))
        await rec.setVideo(true)
        await eventually { await log.entries.filter { $0 == "video.start" }.count == 2 }
        await eventually { (try? RecordingManifest.read(from: dir))?.videoSegments?.count == 2 }
        mic.yield(tone(seconds: 1))
        mic.finish()
        let recording = try await rec.stop()
        #expect(recording.tracks.filter { $0.role == .video }.map(\.relativePath) == ["video.mov", "video-2.mov"])
        #expect(try RecordingManifest.read(from: dir).videoSegments?.map(\.file) == ["video.mov", "video-2.mov"])
        #expect(await log.entries == ["video.start", "video.stop", "video.start", "video.stop"])
    }

    @Test("a picture is offered only while video is being recorded (SCR-024)")
    func latestFrame() async throws {
        let log = CallLog()
        let (rec, _, mic, events) = try await running(FakeVideo(log: log))
        #expect(await rec.latestFrame() == nil)
        await rec.setVideo(true)
        #expect(await saw(events, .videoStarted))
        #expect(await rec.latestFrame() == Data("frame".utf8))
        #expect(await rec.latestFrameGrid()?.cells.count == 64 * 36)
        await rec.setVideo(false)
        #expect(await saw(events, .videoStopped))
        #expect(await rec.latestFrame() == nil)
        // The small grey grid for automatic slides follows the same rule.
        #expect(await rec.latestFrameGrid() == nil)
        mic.finish()
        _ = try await rec.stop()
    }

    @Test("a closed window is said, its file kept, and video can be started again")
    func windowClosed() async throws {
        let log = CallLog()
        let video = FakeVideo(log: log)
        let (rec, _, mic, events) = try await running(video, includeVideo: true)
        #expect(await saw(events, .videoStarted))
        video.send(.paused)
        #expect(await saw(events, .videoPaused))
        video.send(.resumed)
        #expect(await saw(events, .videoResumed))
        video.send(.windowClosed)
        #expect(await saw(events, .videoWindowClosed))
        await eventually { await log.entries.contains("video.stop") }
        #expect(await rec.isRecording)
        await rec.setVideo(true)
        await eventually { await log.entries.filter { $0 == "video.start" }.count == 2 }
        mic.yield(tone(seconds: 1))
        mic.finish()
        let recording = try await rec.stop()
        #expect(recording.tracks.filter { $0.role == .video }.count == 2)
    }

    @Test("video does not start without room for it, and stops before audio does")
    func diskLow() async throws {
        let log = CallLog()
        let disk = FakeDisk(2_000)
        let (rec, _, mic, events) = try await running(FakeVideo(reserve: 5_000, log: log), disk: disk, includeVideo: true)
        #expect(await saw(events, .videoDiskLow))
        #expect(await log.entries.isEmpty)
        disk.set(10_000)
        await rec.setVideo(true)
        await eventually { await log.entries == ["video.start"] }
        await eventually { await events.settled().contains(.videoStarted) }
        disk.set(3_000)  // above what audio needs, below what video keeps free
        mic.yield(tone(seconds: 1))
        await eventually { await log.entries.contains("video.stop") }
        #expect(await log.entries == ["video.start", "video.stop"])
        #expect(await rec.isRecording)
        mic.finish()
        _ = try await rec.stop()
    }

    @Test("turning off video that never got a frame is not a failure, and leaves no empty file listed")
    func emptySegmentTurnedOff() async throws {
        let (rec, dir, mic, events) = try await running(FakeVideo(log: CallLog(), failStop: true), includeVideo: true)
        #expect(await saw(events, .videoStarted))
        await rec.setVideo(false)
        let seen = await events.settled()
        #expect(!seen.contains { if case .videoFailed = $0 { true } else { false } })
        let manifest = try RecordingManifest.read(from: dir)
        #expect(!manifest.includesVideo)
        #expect(manifest.videoSegments?.isEmpty != false)
        #expect(!manifest.tracks.contains { $0.role == .video })
        mic.yield(tone(seconds: 1))
        mic.finish()
        _ = try await rec.stop()
    }

    @Test("a video with frames that cannot be closed is still reported")
    func brokenSegmentTurnedOff() async throws {
        let video = FakeVideo(log: CallLog(), failStop: true, firstFrame: 12)
        let (rec, dir, mic, events) = try await running(video, includeVideo: true)
        #expect(await saw(events, .videoStarted))
        await rec.setVideo(false)
        #expect(await events.settled().contains { if case .videoFailed = $0 { true } else { false } })
        #expect(try RecordingManifest.read(from: dir).videoSegments?.count == 1)
        mic.finish()
        _ = try await rec.stop()
    }

    @Test("a retry keeps the same free space as running video does, so it does not start only to stop")
    func retryKeepsTheRunningFloor() async throws {
        let log = CallLog()
        let disk = FakeDisk(10_000)
        let (rec, _, mic, events) = try await running(
            FakeVideo(reserve: 1_000, log: log, bytes: 2_000), disk: disk, includeVideo: true)
        #expect(await saw(events, .videoStarted))
        await rec.setVideo(false)
        disk.set(2_000)  // above the reserve, below what the written video needs for joining (500 + 2000)
        await rec.setVideo(true)
        #expect(await saw(events, .videoDiskLow))
        #expect(await log.entries == ["video.start", "video.stop"])
        mic.finish()
        _ = try await rec.stop()
    }

    @Test("the latest level of each track is reported")
    func levels() async throws {
        let (rec, _, mic, _) = try await running(FakeVideo(log: CallLog()))
        mic.yield(tone(seconds: 0.5))
        await eventually { (await rec.levels()?.microphone ?? 0) > 0 }
        #expect(await rec.levels()?.computer == 0)
        mic.finish()
        _ = try await rec.stop()
    }

    @Test("a track that stopped sending reads as silent instead of keeping its last level")
    func staleLevels() async throws {
        let rec = MeetingRecorder(
            session: RecordingSession(app: .zoom, startedAt: Date()), diskSpace: FakeDisk(),
            config: {
                var config = MeetingRecorderConfig(flushIntervalSeconds: 0.1, minimumFreeBytesToStart: 1000, stopBelowFreeBytes: 500)
                config.levelHoldSeconds = 0
                return config
            }())
        let events = Collector(rec.events())
        let (mic, continuation) = AsyncStream<AudioChunk>.makeStream()
        try await rec.start(config: RecordingConfig(directory: tempDirectory()), mic: mic, remote: stream([]))
        continuation.yield(tone(seconds: 0.5))
        await eventually { await events.settled().contains { if case .flushed = $0 { true } else { false } } }
        #expect(await events.settled().contains { if case .flushed = $0 { true } else { false } }, "the audio arrived")
        #expect(await rec.levels()?.microphone == 0)
        continuation.finish()
        _ = try await rec.stop()
    }
}

@Suite("Meeting recorder: changing what video shows", .timeLimit(.minutes(1)))
struct RecorderVideoSourceTests {
    @Test("a new source ends the running file, starts another and says what it shows")
    func changeSource() async throws {
        let dir = tempDirectory()
        let log = CallLog()
        let rec = recorder(video: FakeVideo(log: log))
        let events = Collector(rec.events())
        var mic: AsyncStream<AudioChunk>.Continuation!
        let micStream = AsyncStream<AudioChunk> { mic = $0 }
        try await rec.start(config: RecordingConfig(directory: dir, includeVideo: true), mic: micStream, remote: stream([]))
        await events.waitFor(count: 3)  // started, videoStarting, videoStarted
        let picked = PickedVideoContent(kind: .display, label: "Whole screen")
        await rec.setVideoSource(.picked(picked))
        await events.waitFor(count: 6)  // videoStarting, videoSource, videoStarted
        #expect(await events.settled().contains(.videoSource("Whole screen")))
        #expect(await !events.settled().contains(.videoStopped), "changing the source is not turning video off")
        mic.yield(tone(seconds: 1))
        mic.finish()
        let recording = try await rec.stop()
        #expect(recording.tracks.filter { $0.role == .video }.map(\.relativePath) == ["video.mov", "video-2.mov"])
        #expect(await log.entries == ["video.start", "video.stop", "video.start", "video.stop"])
    }

    @Test("the size of the video is reported as it grows")
    func bytes() async throws {
        let dir = tempDirectory()
        let rec = recorder(video: FakeVideo(log: CallLog(), bytes: 1234), flush: 1)
        let events = Collector(rec.events())
        var mic: AsyncStream<AudioChunk>.Continuation!
        let micStream = AsyncStream<AudioChunk> { mic = $0 }
        try await rec.start(config: RecordingConfig(directory: dir, includeVideo: true), mic: micStream, remote: stream([]))
        await events.waitFor(count: 3)
        mic.yield(tone(seconds: 2, start: 0))
        await events.waitFor(count: 5)  // flushed, videoBytes
        #expect(await events.settled().contains(.videoBytes(1234)))
        mic.finish()
        _ = try await rec.stop()
    }
}
