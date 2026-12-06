import AVFoundation
import AppCore
import CoreMedia
import Foundation
import Testing

@testable import Meetings

/// Real files, generated here: no screen or microphone is touched.
@Suite("Video muxer", .timeLimit(.minutes(1)))
struct VideoMuxerTests {
    func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mux-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func writeVideo(_ url: URL, seconds: Int) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        writer.add(input)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer)
        let frame = try #require(buffer)
        for index in 0..<(seconds * 10) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            #expect(adaptor.append(frame, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 10)))
        }
        input.markAsFinished()
        await writer.finishWriting()
    }

    func writeAudio(_ url: URL, seconds: Int) throws {
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(seconds * 16_000)))
        buffer.frameLength = buffer.frameCapacity
        try file.write(from: buffer)
    }

    private func trackStart(_ url: URL, _ type: AVMediaType) async throws -> Double {
        let track = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: type).first)
        let segments = try await track.load(.segments)
        let first = try #require(segments.first { !$0.isEmpty })
        return first.timeMapping.target.start.seconds
    }

    @Test("the movie has both tracks and the video starts where it really started")
    func combines() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = dir.appendingPathComponent("video.mov")
        let audio = dir.appendingPathComponent("mix.m4a")
        let output = dir.appendingPathComponent(VideoMuxer.outputName)
        try await writeVideo(video, seconds: 2)
        try writeAudio(audio, seconds: 4)
        try await VideoMuxer.combine(video: video, audio: audio, videoStartOffset: 1.5, to: output)
        #expect(abs(try await trackStart(output, .video) - 1.5) < 0.2)
        let duration = try await AVURLAsset(url: output).load(.duration).seconds
        #expect(abs(duration - 4) < 0.3)
    }

    @Test("pieces of video sit where they happened, and an unreadable one is left out")
    func pieces() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = dir.appendingPathComponent("video.mov")
        let second = dir.appendingPathComponent("video-2.mov")
        let broken = dir.appendingPathComponent("video-3.mov")
        let audio = dir.appendingPathComponent("mix.m4a")
        let output = dir.appendingPathComponent(VideoMuxer.outputName)
        try await writeVideo(first, seconds: 1)
        try await writeVideo(second, seconds: 1)
        try Data("not a movie".utf8).write(to: broken)
        try writeAudio(audio, seconds: 6)
        let joined = try await VideoMuxer.combine(
            pieces: [.init(video: second, offset: 4), .init(video: first, offset: 0.5), .init(video: broken, offset: 5)],
            audio: audio, to: output)
        #expect(joined == [first, second])
        let track = try #require(try await AVURLAsset(url: output).loadTracks(withMediaType: .video).first)
        let filled = try await track.load(.segments).filter { !$0.isEmpty }.map(\.timeMapping.target)
        let begins: Double = filled.first?.start.seconds ?? -1
        let ends: Double = filled.last?.end.seconds ?? -1
        let gapEnd: Double = filled.first { $0.start.seconds > 2 }?.start.seconds ?? -1
        let beginError: Double = abs(begins - 0.5)
        let endError: Double = abs(ends - 5.0)
        let gapError: Double = abs(gapEnd - 4.0)
        #expect(beginError < 0.2)
        #expect(endError < 0.3)
        #expect(gapError < 0.2)
    }

    @Test("an unreadable video leaves no half-written movie behind")
    func badInput() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = dir.appendingPathComponent("video.mov")
        let audio = dir.appendingPathComponent("mix.m4a")
        try Data("not a movie".utf8).write(to: video)
        try writeAudio(audio, seconds: 1)
        let output = dir.appendingPathComponent(VideoMuxer.outputName)
        await #expect(throws: (any Error).self) {
            try await VideoMuxer.combine(video: video, audio: audio, videoStartOffset: 0, to: output)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == ["mix.m4a", "video.mov"])
    }

    @Test("an old silent video is joined at the start of the audio and becomes what the transcript plays")
    func attachSaved() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("old", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try await writeVideo(dir.appendingPathComponent("video.mov"), seconds: 1)
        try writeAudio(dir.appendingPathComponent("mix.m4a"), seconds: 3)
        let transcript = Transcript(title: "Old", source: .meeting, duration: 3)
        let transcripts = InMemoryTranscripts()
        try await transcripts.save(transcript)
        var meeting = Meeting(app: .zoom, startedAt: Date(), transcriptID: transcript.id)
        meeting.recording = Recording(
            tracks: [
                RecordingTrack(role: .mix, relativePath: "old/mix.m4a"),
                RecordingTrack(role: .video, relativePath: "old/video.mov"),
            ], duration: 3)
        let meetings = InMemoryMeetings()
        try await meetings.save(meeting)
        let media = InMemoryMedia()
        try await VideoAttachment.attachSaved(
            meetingID: meeting.id, recordingsRoot: root, meetings: meetings, transcripts: transcripts, media: media)
        let asset = try #require(await media.assets.first)
        #expect(asset.kind == .video)
        #expect(asset.libraryRelativePath == "old/meeting.mov")
        #expect(try await transcripts.transcript(transcript.id)?.mediaAssetID == asset.id)
        let saved = try await meetings.meetings().first
        #expect(saved?.recording?.tracks.filter { $0.role == .video }.map(\.relativePath) == ["old/meeting.mov"])
        #expect(try await trackStart(dir.appendingPathComponent("meeting.mov"), .video) < 0.2)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("video.mov").path))
        await #expect(throws: VideoAttachmentError.nothingToAttach) {
            try await VideoAttachment.attachSaved(
                meetingID: MeetingID(), recordingsRoot: root, meetings: meetings, transcripts: transcripts, media: media)
        }
    }
}
