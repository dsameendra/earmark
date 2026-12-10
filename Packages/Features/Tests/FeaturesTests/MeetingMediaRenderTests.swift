import AppCore
import AppKit
import FeatureSupport
import Foundation
import SwiftUI
import Testing

@testable import FeatureSettings

/// Offscreen renders of the new Meetings settings sections, light and dark, for visual review. Writes PNGs only when
/// `EARMARK_RENDER_DIR` names a folder; otherwise it does nothing.
@Suite @MainActor struct MeetingMediaRenderTests {
    private static var outputDirectory: URL? {
        ProcessInfo.processInfo.environment["EARMARK_RENDER_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private func png<V: View>(_ view: V, size: CGSize, dark: Bool, to url: URL) async throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(400))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    @Test func rendersTheNewSections() async throws {
        guard let folder = Self.outputDirectory else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let now = Date()
        var meetings: [Meeting] = []
        var transcripts: [Transcript] = []
        var assets: [MediaAsset] = []
        var sizes: [String: Int64] = [:]
        for (index, title) in ["Quarterly planning", "Design review with a long meeting title that needs truncating", "Standup", "Customer call", "1:1", "Retro", "Offsite"].enumerated() {
            let age = Double(40 + index * 23) * 86_400
            let id = MeetingID()
            let transcriptID = TranscriptID()
            let asset = MediaAsset(kind: .video, libraryRelativePath: "m\(index)/meeting.mov", isOwnedByLibrary: true)
            meetings.append(
                Meeting(
                    id: id, app: .zoom, startedAt: now.addingTimeInterval(-age - 3600), endedAt: now.addingTimeInterval(-age),
                    transcriptID: transcriptID,
                    recording: Recording(tracks: [
                        RecordingTrack(role: .video, relativePath: "m\(index)/meeting.mov"),
                        RecordingTrack(role: .mix, relativePath: "m\(index)/mix.m4a"),
                    ])))
            transcripts.append(Transcript(id: transcriptID, title: title, source: .meeting, mediaAssetID: asset.id, meetingID: id, pinOrder: index == 2 ? 0 : nil))
            assets.append(asset)
            sizes["m\(index)/meeting.mov"] = Int64(180_000_000 + index * 95_000_000)
            sizes["m\(index)/mix.m4a"] = 9_000_000
        }
        let fileSizes = sizes
        let store = InMemorySettingsStore()
        await store.set(
            CleanupReport(date: now.addingTimeInterval(-3 * 3600), scope: .videoOnly, meetings: 3, videos: 3, bytes: 1_240_000_000, trashedFiles: 3),
            for: SettingsKey.meetingCleanupReport)
        let service = MediaCleanupService(
            settings: store, transcripts: InMemoryTranscripts(items: transcripts), meetings: InMemoryMeetings(items: meetings),
            media: InMemoryMedia(items: assets), roots: { [] }, fileSystem: { _ in FakeRetentionFiles(fileSizes) }, now: { now })
        let cleanup = MeetingCleanupModel(store: store, service: service)
        let video = MeetingVideoLocationModel(
            store: store, mover: nil, recordingsRoot: { URL(fileURLWithPath: "/Users/someone/Library/Application Support/Earmark/Meetings") })
        await video.load()
        await cleanup.load()
        for dark in [false, true] {
            let tag = dark ? "dark" : "light"
            let form = Form {
                MeetingVideoLocationSection(model: video)
                MeetingCleanupSection(model: cleanup)
            }
            .formStyle(.grouped)
            try await png(form, size: CGSize(width: 640, height: 880), dark: dark, to: folder.appendingPathComponent("settings-off-\(tag).png"))
        }
        // Enabled, with a saved folder, a warning and a dry run.
        await store.set(CleanupPolicy(isEnabled: true, days: 60, scope: .videoOnly), for: SettingsKey.meetingCleanupPolicy)
        await video.choose(FileManager.default.temporaryDirectory)
        await cleanup.load()
        for dark in [false, true] {
            let tag = dark ? "dark" : "light"
            let form = Form {
                MeetingVideoLocationSection(model: video)
                MeetingCleanupSection(model: cleanup)
            }
            .formStyle(.grouped)
            try await png(form, size: CGSize(width: 640, height: 880), dark: dark, to: folder.appendingPathComponent("settings-on-\(tag).png"))
        }
        cleanup.setScope(.allMedia)
        for _ in 0..<100 where cleanup.proposalPlan == nil { try await Task.sleep(for: .milliseconds(20)) }
        for dark in [false, true] {
            let tag = dark ? "dark" : "light"
            try await png(
                CleanupConfirmationView(model: cleanup).background(Color(nsColor: .windowBackgroundColor)), size: CGSize(width: 520, height: 640),
                dark: dark, to: folder.appendingPathComponent("sheet-\(tag).png"))
        }
        cleanup.cancelProposal()
        #expect(true)
    }
}
