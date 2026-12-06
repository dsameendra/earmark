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
        try await ThumbnailFixtures.writeVideo(url, frames: frames, blackFrames: 0)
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

    @Test("with thumbnails switched off no still is read")
    func hiddenStills() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("thumb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("call"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await writeVideo(root.appendingPathComponent("call/meeting.mov"), frames: 20)
        var services = AppServices.preview()
        services.mediaRoots = { [root] in [root] }
        await services.settings.set(false, for: SettingsKey.libraryShowThumbnails)
        let model = MeetingsModel(services: services)
        var meeting = Meeting(app: .zoom, startedAt: Date())
        meeting.recording = Recording(tracks: [RecordingTrack(role: .video, relativePath: "call/meeting.mov")], duration: 2)
        #expect(await model.thumbnail(for: MeetingRowInfo(meeting: meeting, title: "Call")) == nil)
    }
}
