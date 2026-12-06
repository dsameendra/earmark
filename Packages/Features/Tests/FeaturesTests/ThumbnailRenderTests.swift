import AppCore
import AppKit
import FeatureLibrary
import FeatureSupport
import Foundation
import SwiftUI
import Testing

/// Renders the Library with thumbnails offscreen for review against the mock-ups. Writes PNGs only when `EARMARK_RENDER_DIR` is set.
@MainActor
@Suite("Library thumbnails: offscreen render", .timeLimit(.minutes(2)))
struct ThumbnailRenderTests {
    private func render<V: View>(_ view: V, size: CGSize, dark: Bool, to name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["EARMARK_RENDER_DIR"] else { return }
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: directory).appending(path: "\(name)-\(dark ? "dark" : "light").png"))
    }

    private func library(density: LibraryDensity, layout: LibraryLayout, hidden: Bool = false) async throws -> LibraryModel {
        let folder = try ThumbnailFixtures.tempFolder()
        let resolver = FakeResolver()
        let now = Date()
        func make(_ title: String, _ source: TranscriptSource, _ duration: TimeInterval, _ ago: TimeInterval, _ kind: ThumbnailKind?) -> Transcript {
            let item = Transcript(
                title: title, source: source, duration: duration, languages: ["en"],
                speakers: (0..<3).map { Speaker(name: "S\($0)", colorHex: "#C44B16") }, createdAt: now.addingTimeInterval(-ago), modifiedAt: now)
            switch kind {
            case .videoFrame:
                resolver.set(ThumbnailPlan(kind: .videoFrame, input: .video(URL(fileURLWithPath: "/tmp/a.mov")), fingerprint: title), for: item.id)
            case .firstSlide:
                resolver.set(ThumbnailPlan(kind: .firstSlide, input: .slidePDF(URL(fileURLWithPath: "/tmp/a.pdf")), fingerprint: title, slideCount: 14), for: item.id)
            case .capturedSlide:
                resolver.set(ThumbnailPlan(kind: .capturedSlide, input: .slideImage(URL(fileURLWithPath: "/tmp/a.png")), fingerprint: title, slideCount: 3), for: item.id)
            case .waveform:
                resolver.set(ThumbnailPlan(kind: .waveform, input: .audio(URL(fileURLWithPath: "/tmp/a.m4a")), fingerprint: title), for: item.id)
            default:
                resolver.set(segments: (0..<5).map { Segment(start: Double($0), end: Double($0) + 1, text: String(repeating: "word ", count: 6 + $0 * 3)) }, for: item.id)
            }
            return item
        }
        var items = [
            make("Weekly sync", .meeting, 2530, 3600, .videoFrame), make("Q3 planning review", .meeting, 3080, 7200, .firstSlide),
            make("Design review", .meeting, 1684, 9000, .waveform), make("Hiring debrief", .meeting, 1100, 90_000, .capturedSlide),
            make("Notes on pricing", .liveCaptions, 1100, 100_000, nil),
        ]
        items.append(Transcript(title: "Live captions, 14:02", source: .liveCaptions, duration: 768, createdAt: now.addingTimeInterval(-95_000), modifiedAt: now))
        items.append(Transcript(title: "Voice memo, ideas", source: .dictation, duration: 164, createdAt: now.addingTimeInterval(-200_000), modifiedAt: now))
        var services = AppServices.preview(transcripts: items)
        let store = InMemorySettingsStore()
        await store.set(density.rawValue, for: SettingsKey.libraryGridDensity)
        await store.set(layout.rawValue, for: "library.layout")
        await store.set(!hidden, for: SettingsKey.libraryShowThumbnails)
        services.settings = store
        let service = ThumbnailService(resolver: resolver, generator: FakeGenerator(), cache: ThumbnailDiskCache(directory: folder))
        services.thumbnails = service
        let model = LibraryModel(services: services, mode: .library)
        await model.start()
        for item in items { _ = await service.load(item, preferVideoFrame: false) }
        return model
    }

    @Test func gridInBothDensitiesAndTheListRender() async throws {
        for dark in [false, true] {
            for density in LibraryDensity.allCases {
                let model = try await library(density: density, layout: .grid)
                try render(LibraryView(model: model), size: CGSize(width: 1200, height: 800), dark: dark, to: "grid-\(density.rawValue)")
            }
            let list = try await library(density: .comfortable, layout: .list)
            try render(LibraryView(model: list), size: CGSize(width: 1200, height: 700), dark: dark, to: "list")
        }
        let hidden = try await library(density: .comfortable, layout: .grid, hidden: true)
        try render(LibraryView(model: hidden), size: CGSize(width: 900, height: 700), dark: false, to: "grid-hidden")
    }
}
