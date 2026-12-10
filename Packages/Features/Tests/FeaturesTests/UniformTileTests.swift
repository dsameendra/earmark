import AppCore
import AppKit
import FeatureSupport
import Foundation
import SwiftUI
import Testing

@testable import FeatureLibrary
@testable import FeatureMeetings

/// Tiles in one row must have one height whatever they hold. Measured with real hosting views, not snapshots.
@Suite @MainActor struct UniformTileTests {
    private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    private func transcript(
        _ title: String, source: TranscriptSource = .file, languages: Set<LanguageCode> = ["en"], speakers: Int = 0,
        deleted: Bool = false
    ) -> Transcript {
        Transcript(
            title: title, source: source, duration: 90, languages: languages,
            speakers: (0..<speakers).map { Speaker(name: "S\($0)", colorHex: "#000000") },
            createdAt: epoch, modifiedAt: epoch, deletedAt: deleted ? epoch : nil)
    }

    private func height<V: View>(_ view: V, width: CGFloat) -> CGFloat {
        let host = NSHostingView(rootView: view.frame(width: width))
        return host.fittingSize.height
    }

    @Test func tileLayoutRule() {
        #expect(LibraryTileLayout.detailLineSlots(compact: false) == 2)
        #expect(LibraryTileLayout.detailLineSlots(compact: true) == 1)
        #expect(LibraryTileLayout.reservesBadgeRow(compact: false))
        #expect(!LibraryTileLayout.reservesBadgeRow(compact: true))
        #expect(LibraryTileLayout.textLineSlots(compact: false) == 3)
    }

    @Test func libraryCardsHaveOneHeight() async {
        let items = [
            transcript("Short"),
            transcript("A very long title that cannot possibly fit on one single line of a grid card in any density", source: .meeting, speakers: 3),
            transcript("Live captions", source: .liveCaptions, languages: ["en", "si"]),
            transcript("Deleted file", deleted: true),
        ]
        for mode in [LibraryMode.library, .recentlyDeleted] {
            let model = LibraryModel(services: .preview(transcripts: items), mode: mode)
            for width in [168.0, 240, 320] as [CGFloat] {
                let heights = items.map { height(LibraryCard(item: $0, model: model, isSelected: false), width: width) }
                #expect(Set(heights.map { $0.rounded() }).count == 1, "mode \(mode) width \(width): \(heights)")
            }
        }
    }

    @Test func meetingCardsHaveOneHeightWithAndWithoutFooter() {
        let model = MeetingsModel(services: .preview())
        let plain = MeetingRowInfo(meeting: Meeting(app: .zoom, startedAt: epoch), title: "Zoom")
        let busy = MeetingRowInfo(meeting: Meeting(app: .teams, startedAt: epoch), title: "A long meeting title that wraps past one line", speakerCount: 4)
        let a = height(MeetingCard(model: model, row: plain, progress: nil) {}, width: 220)
        let b = height(MeetingCard(model: model, row: busy, progress: 0.4) {}, width: 220)
        #expect(a.rounded() == b.rounded(), "\(a) vs \(b)")
    }
}

/// Writes PNGs for visual review when EARMARK_RENDER_DIR is set (no-op otherwise).
@Suite @MainActor struct UniformTileRenderTests {
    private func png<V: View>(_ view: V, size: CGSize, name: String) {
        guard let dir = ProcessInfo.processInfo.environment["EARMARK_RENDER_DIR"] else { return }
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(Color(nsColor: .windowBackgroundColor)))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }

    @Test func renderScreens() async {
        let epoch = Date(timeIntervalSince1970: 1_800_000_000)
        func t(_ title: String, _ source: TranscriptSource, _ langs: Set<LanguageCode>, _ speakers: Int, deleted: Bool) -> Transcript {
            Transcript(
                title: title, source: source, duration: 192, languages: langs,
                speakers: (0..<speakers).map { Speaker(name: "S\($0)", colorHex: "#000000") }, createdAt: epoch, modifiedAt: epoch,
                deletedAt: deleted ? epoch : nil)
        }
        let items = [
            t("Dua Lipa - Go Easy (From Grand Theft Auto)", .file, ["en"], 1, deleted: true),
            t("Live captions 27 Nov 2026", .liveCaptions, ["en"], 0, deleted: true),
            t("Discord meeting, 26 Nov 2026 at 22:38", .meeting, ["en", "si"], 2, deleted: true),
            t("Zoom", .meeting, ["en"], 1, deleted: true),
        ]
        let folders = [Folder(name: "FYP Supervision", pinOrder: 0), Folder(name: "Masters UoM")]
        var services = AppServices.preview(transcripts: items)
        services.workspace.folders = InMemoryFolders(items: folders)
        let model = LibraryModel(services: services, mode: .recentlyDeleted)
        await model.start()
        let grid = HStack(alignment: .top, spacing: 12) {
            ForEach(items) { LibraryCard(item: $0, model: model, isSelected: false).frame(width: 240) }
        }.padding()
        png(grid, size: CGSize(width: 1100, height: 300), name: "library-grid")
        let library = LibraryModel(services: services, mode: .library)
        await library.start()
        png(FolderCardsRow(model: library, onNewFolder: {}), size: CGSize(width: 900, height: 260), name: "folders-row")
        var zoom = Meeting(app: .zoom, startedAt: epoch)
        zoom.endedAt = epoch.addingTimeInterval(1800)
        var teams = Meeting(app: .teams, startedAt: epoch.addingTimeInterval(-86400))
        teams.endedAt = epoch.addingTimeInterval(-86400 + 600)
        let meetings = MeetingsModel(services: .preview(meetings: [zoom, teams, Meeting(app: .meet, startedAt: epoch.addingTimeInterval(-9e4)), Meeting(app: .discord, startedAt: epoch.addingTimeInterval(-2e5))]))
        await meetings.load()
        for width in [700.0, 960, 1200, 1440] as [CGFloat] {
            png(MeetingsHomeContent(model: meetings, width: width, onOpenTranscript: { _ in }).padding(24), size: CGSize(width: width, height: 800), name: "meetings-\(Int(width))")
        }
    }
}
