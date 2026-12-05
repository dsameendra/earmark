import AVFoundation
import AppCore
@testable import FeatureMeetings
import FeatureSupport
import Foundation
import Testing

/// Real files, generated here: no screen is touched.
@MainActor @Suite("Meeting thumbnails", .timeLimit(.minutes(1)))
struct MeetingThumbnailTests {
    private func writeVideo(_ url: URL, frames: Int) async throws {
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
        for index in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            #expect(adaptor.append(frame, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 10)))
        }
        input.markAsFinished()
        await writer.finishWriting()
    }

    @Test("a card gets a still from the saved video, and none when the file is missing or has no video")
    func stills() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("thumb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("call"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await writeVideo(root.appendingPathComponent("call/meeting.mov"), frames: 20)
        try Data("not a movie".utf8).write(to: root.appendingPathComponent("call/broken.mov"))
        let model = MeetingsModel(services: {
            var services = AppServices.preview()
            services.mediaRoots = { [root] in [root] }
            return services
        }())
        func row(_ path: String) -> MeetingRowInfo {
            var meeting = Meeting(app: .zoom, startedAt: Date())
            meeting.recording = Recording(tracks: [RecordingTrack(role: .video, relativePath: path)], duration: 2)
            return MeetingRowInfo(meeting: meeting, title: "Call")
        }
        let image = await model.thumbnail(for: row("call/meeting.mov"))
        #expect(image?.width == 64)
        #expect(await model.thumbnail(for: row("call/missing.mov")) == nil)
        #expect(await model.thumbnail(for: row("call/broken.mov")) == nil)
    }
}
