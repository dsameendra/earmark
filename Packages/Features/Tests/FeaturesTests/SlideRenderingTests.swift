import AppCore
import AppKit
import CoreGraphics
import Foundation
import Testing

@testable import FeatureWorkspace

@Suite @MainActor struct SlideRenderingTests {
    private func makePDF(pages: Int) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("slides-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("deck.pdf")
        var box = CGRect(x: 0, y: 0, width: 400, height: 300)
        let context = try #require(CGContext(url as CFURL, mediaBox: &box, nil))
        for _ in 0..<pages {
            context.beginPDFPage(nil)
            context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
            context.fill(CGRect(x: 20, y: 20, width: 200, height: 100))
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }

    private func source(for url: URL, pages: Int) -> SlideSource {
        let attachment = Attachment(
            transcriptID: TranscriptID(), role: .slides, kind: .pdf, title: "Deck", relativePath: "deck.pdf", pageCount: pages)
        return SlideSource(attachment: attachment, location: url)
    }

    @Test func pagesRenderOffTheMainThreadAndAreCached() async throws {
        let url = try makePDF(pages: 3)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let slides = source(for: url, pages: 0)
        await slides.prepare()
        #expect(slides.pageCount == 3)
        let size = CGSize(width: 800, height: 600)
        #expect(slides.cachedImage(at: 0, size: size) == nil, "asking never renders on the main actor")
        let image = await slides.load(at: 0, size: size)
        #expect(image != nil)
        #expect(slides.cachedImage(at: 0, size: size) != nil)
        _ = await slides.load(at: 0, size: size)
        #expect(await slides.renderer.renderCount == 1, "the second read is a cache hit")
        #expect(await slides.renderer.renderedOnMainThread == false)
    }

    @Test func aCancelledPageIsNotRenderedOrCached() async throws {
        let url = try makePDF(pages: 2)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let slides = source(for: url, pages: 2)
        let size = CGSize(width: 800, height: 600)
        let task = Task { await slides.load(at: 1, size: size) }
        task.cancel()
        #expect(await task.value == nil)
        #expect(slides.cachedImage(at: 1, size: size) == nil)
        #expect(await slides.renderer.renderCount == 0)
    }

    @Test func prefetchWarmsTheNeighbours() async throws {
        let url = try makePDF(pages: 4)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let slides = source(for: url, pages: 4)
        let size = CGSize(width: 800, height: 600)
        await slides.prefetch(around: 1, size: size)
        #expect(slides.cachedImage(at: 0, size: size) != nil)
        #expect(slides.cachedImage(at: 2, size: size) != nil)
        #expect(slides.cachedImage(at: 3, size: size) == nil)
    }

    @Test func aChatPictureIsEncodedOffTheMainThread() async throws {
        let url = try makePDF(pages: 1)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let data = await source(for: url, pages: 1).pictureData(at: 0)
        #expect(data?.starts(with: [0x89, 0x50, 0x4E, 0x47]) == true, "PNG bytes")
    }
}
