import AVFoundation
import AppCore
import Foundation
import Testing

@testable import Meetings

private func gapRecorder() -> MeetingRecorder {
    MeetingRecorder(
        session: RecordingSession(app: .zoom, startedAt: Date(timeIntervalSince1970: 1_700_000_000)), diskSpace: FakeDisk(),
        config: MeetingRecorderConfig(flushIntervalSeconds: 1, minimumFreeBytesToStart: 1000, stopBelowFreeBytes: 500, drainGrace: 1))
}

private func length(_ url: URL) throws -> Int { Int(try AVAudioFile(forReading: url).length) }

@Suite("Connection gap in the recording (N5)", .timeLimit(.minutes(1)))
struct ConnectionGapRecorderTests {
    @Test("computer track is padded to the time the call returned and both tracks stay the same length")
    func remoteIsPaddedAndAligned() async throws {
        let rec = gapRecorder()
        let dir = tempDirectory("gap")
        let events = Collector(rec.events())
        var mic: AsyncStream<AudioChunk>.Continuation!
        var remote: AsyncStream<AudioChunk>.Continuation!
        let micStream = AsyncStream<AudioChunk> { mic = $0 }
        let remoteStream = AsyncStream<AudioChunk> { remote = $0 }
        try await rec.start(config: RecordingConfig(directory: dir, separateTracks: true), mic: micStream, remote: remoteStream)
        mic.yield(tone(seconds: 1, start: 0))
        remote.yield(tone(seconds: 1, start: 0, source: .system))
        await events.waitFor(count: 3)
        await rec.noteConnectionLost(at: 1, reason: "networkDown")
        // The microphone carries on for three more seconds while the call is away.
        for second in 1...3 { mic.yield(tone(seconds: 1, start: Double(second))) }
        await events.waitFor(count: 6)
        await rec.noteConnectionResumed(at: 4)
        // The rebuilt computer source counts its own time from zero again.
        remote.yield(tone(seconds: 1, start: 0, source: .system))
        mic.yield(tone(seconds: 1, start: 4))
        mic.finish()
        remote.finish()
        _ = try await rec.stop()
        #expect(try length(dir.appendingPathComponent("mic.caf")) == 5 * 16_000)
        #expect(try length(dir.appendingPathComponent("remote.caf")) == 5 * 16_000)
        let manifest = try RecordingManifest.read(from: dir)
        #expect(manifest.connectionGaps == [RecordingManifest.ConnectionGapMark(start: 1, end: 4, reason: "networkDown")])
    }

    @Test("a recording whose files start later than the caller's clock still lines up after a gap")
    func gapUsesTheRecordersOwnTimeline() async throws {
        let rec = gapRecorder()
        let dir = tempDirectory("gap6")
        let events = Collector(rec.events())
        var mic: AsyncStream<AudioChunk>.Continuation!
        var remote: AsyncStream<AudioChunk>.Continuation!
        let micStream = AsyncStream<AudioChunk> { mic = $0 }
        let remoteStream = AsyncStream<AudioChunk> { remote = $0 }
        try await rec.start(config: RecordingConfig(directory: dir, separateTracks: true), mic: micStream, remote: remoteStream)
        for second in 0..<2 {
            mic.yield(tone(seconds: 1, start: Double(second)))
            remote.yield(tone(seconds: 1, start: Double(second), source: .system))
        }
        await events.waitFor(count: 5)
        // The caller's clock runs half a second ahead of the files (start-up latency): the loss is at 2.5 there, 2 in the files.
        await rec.noteConnectionLost(at: 2.5, reason: "sleep")
        for second in 2..<5 { mic.yield(tone(seconds: 1, start: Double(second))) }
        await events.waitFor(count: 8)
        await rec.noteConnectionResumed(at: 5.5)
        remote.yield(tone(seconds: 1, start: 0, source: .system))
        mic.yield(tone(seconds: 1, start: 5))
        mic.finish()
        remote.finish()
        _ = try await rec.stop()
        #expect(try length(dir.appendingPathComponent("mic.caf")) == 6 * 16_000)
        #expect(try length(dir.appendingPathComponent("remote.caf")) == 6 * 16_000)
    }

    @Test("a source that carries on from where it stopped is not cut after the gap")
    func continuousSourceKeepsItsAudio() async throws {
        let rec = gapRecorder()
        let dir = tempDirectory("gap2")
        let events = Collector(rec.events())
        var mic: AsyncStream<AudioChunk>.Continuation!
        var remote: AsyncStream<AudioChunk>.Continuation!
        let micStream = AsyncStream<AudioChunk> { mic = $0 }
        let remoteStream = AsyncStream<AudioChunk> { remote = $0 }
        try await rec.start(config: RecordingConfig(directory: dir, separateTracks: true), mic: micStream, remote: remoteStream)
        mic.yield(tone(seconds: 1, start: 0))
        remote.yield(tone(seconds: 1, start: 0, source: .system))
        await events.waitFor(count: 3)
        await rec.noteConnectionLost(at: 1, reason: "appReconnecting")
        for second in 1...2 { mic.yield(tone(seconds: 1, start: Double(second))) }
        await events.waitFor(count: 5)
        await rec.noteConnectionResumed(at: 3)
        // This source's clock never reset: its next chunk is stamped 3, the audio must still be kept.
        remote.yield(tone(seconds: 1, start: 3, source: .system))
        mic.yield(tone(seconds: 1, start: 3))
        mic.finish()
        remote.finish()
        _ = try await rec.stop()
        #expect(try length(dir.appendingPathComponent("remote.caf")) == 4 * 16_000)
        #expect(try length(dir.appendingPathComponent("mic.caf")) == 4 * 16_000)
    }

    @Test("quitting while waiting closes the gap at the end of what was recorded")
    func stopWhileWaiting() async throws {
        let rec = gapRecorder()
        let dir = tempDirectory("gap3")
        let events = Collector(rec.events())
        var mic: AsyncStream<AudioChunk>.Continuation!
        let micStream = AsyncStream<AudioChunk> { mic = $0 }
        try await rec.start(config: RecordingConfig(directory: dir, separateTracks: true), mic: micStream, remote: stream([]))
        mic.yield(tone(seconds: 1, start: 0))
        await events.waitFor(count: 2)
        await rec.noteConnectionLost(at: 1, reason: "sleep")
        mic.yield(tone(seconds: 1, start: 1))
        mic.yield(tone(seconds: 1, start: 2))
        await events.waitFor(count: 4)
        mic.finish()
        let recording = try await rec.stop()
        let gap = try #require(try RecordingManifest.read(from: dir).connectionGaps?.first)
        #expect(gap.start == 1)
        #expect(gap.end == 3)
        #expect(abs(recording.duration - 3) < 0.01)
    }

    @Test("crash recovery closes a gap that was still open")
    func recoveryClosesTheGap() async throws {
        let rec = gapRecorder()
        let dir = tempDirectory("gap4")
        let events = Collector(rec.events())
        var mic: AsyncStream<AudioChunk>.Continuation!
        let micStream = AsyncStream<AudioChunk> { mic = $0 }
        try await rec.start(config: RecordingConfig(directory: dir, separateTracks: true), mic: micStream, remote: stream([]))
        mic.yield(tone(seconds: 1, start: 0))
        await events.waitFor(count: 2)
        await rec.noteConnectionLost(at: 1, reason: "networkDown")
        mic.yield(tone(seconds: 1, start: 1))
        await events.waitFor(count: 3)
        // The app dies here: the manifest on disk says "recording" with an open gap.
        let manifest = try RecordingManifest.read(from: dir)
        #expect(manifest.connectionGaps?.first?.end == nil)
        let outcome = RecordingFinisher.finish(directory: dir, manifest: manifest)
        let gap = try #require(outcome.manifest.connectionGaps?.first)
        #expect(gap.end == 2)
        mic.finish()
    }

    @Test("older manifests without gaps still decode")
    func oldManifestDecodes() throws {
        let dir = tempDirectory("gap5")
        var manifest = RecordingManifest(
            version: 1, meetingID: MeetingID(), app: .zoom, startedAt: Date(timeIntervalSince1970: 0), state: .stopped, tracks: [],
            includesVideo: false, wantsMix: true, keepSeparateTracks: true, duration: 0, bookmarks: [], haltedReason: nil)
        try manifest.write(to: dir)
        #expect(try RecordingManifest.read(from: dir).connectionGaps == nil)
        manifest.connectionGaps = [RecordingManifest.ConnectionGapMark(start: 1, end: 2, reason: "sleep")]
        try manifest.write(to: dir)
        #expect(try RecordingManifest.read(from: dir).connectionGaps?.count == 1)
    }
}
