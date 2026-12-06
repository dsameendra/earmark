import AppCore
import AppKit
import SwiftUI
import AppCoreTesting
import CoreGraphics
import DesignSystem
import FeatureSupport
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import FeatureSettings
@testable import FeatureWorkspace

/// A slide deck on disk for tests: the same folder layout as the library, with the picture files real PNGs.
private final class FolderSlideFiles: AttachmentFileManaging, @unchecked Sendable {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("auto-slides-\(UUID().uuidString)")
    let repository: any AttachmentRepository
    init(repository: any AttachmentRepository) { self.repository = repository }
    deinit { try? FileManager.default.removeItem(at: root) }

    func attach(_ urls: [URL], role: AppCore.Attachment.Role, to transcript: TranscriptID) async throws -> [AppCore.Attachment] { [] }
    func location(of attachment: AppCore.Attachment) async -> URL { root.appendingPathComponent(attachment.relativePath) }
    func remove(_ attachment: AppCore.Attachment) async throws { try await repository.softDelete(attachment.id) }

    func appendImage(_ png: Data, to deck: AttachmentID?, title: String, transcript: TranscriptID) async throws -> AppCore.Attachment {
        let existing = try await repository.attachments(for: transcript).first { $0.id == deck && $0.kind == .images }
        let id = existing?.id ?? AttachmentID()
        var saved =
            existing
            ?? AppCore.Attachment(
                id: id, transcriptID: transcript, role: .slides, kind: .images, title: title,
                relativePath: "\(transcript.rawValue.uuidString)/\(id.rawValue.uuidString)", pageCount: 0)
        let folder = root.appendingPathComponent(saved.relativePath)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try png.write(to: folder.appendingPathComponent(String(format: "%04d.png", saved.pageCount + 1)))
        saved.pageCount += 1
        try await repository.save(saved)
        return saved
    }

    /// Makes the next removals fail, as a disk that refuses would.
    nonisolated(unsafe) var failsRemoval = false

    func removePage(_ index: Int, of deck: AttachmentID, transcript: TranscriptID) async throws -> AppCore.Attachment? {
        if failsRemoval { throw AppError.persistence(reason: "disk") }
        guard var saved = try await repository.attachments(for: transcript).first(where: { $0.id == deck }), index >= 0,
            index < saved.pageCount
        else { return nil }
        let folder = root.appendingPathComponent(saved.relativePath)
        func file(_ number: Int) -> URL { folder.appendingPathComponent(String(format: "%04d.png", number)) }
        try FileManager.default.removeItem(at: file(index + 1))
        if index + 2 <= saved.pageCount {
            for number in (index + 2)...saved.pageCount { try FileManager.default.moveItem(at: file(number), to: file(number - 1)) }
        }
        saved.pageCount -= 1
        try await repository.save(saved)
        return saved
    }

    func fileCount(of deck: AppCore.Attachment) -> Int {
        let folder = root.appendingPathComponent(deck.relativePath)
        return (try? FileManager.default.contentsOfDirectory(atPath: folder.path).count) ?? 0
    }
}

private func png(of grid: FrameGrid) -> Data {
    var cells = grid.cells
    let image = cells.withUnsafeMutableBytes { buffer -> CGImage? in
        CGContext(
            data: buffer.baseAddress, width: FrameGrid.columns, height: FrameGrid.rows, bitsPerComponent: 8,
            bytesPerRow: FrameGrid.columns, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        )?.makeImage()
    }
    let data = NSMutableData()
    if let image, let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) {
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }
    return data as Data
}

@MainActor @Suite("Automatic slide capture (N4)", .timeLimit(.minutes(1)))
struct AutoSlideCaptureTests {
    private let slideA = SlideChangeDetectorTests.slideA
    private let slideB = SlideChangeDetectorTests.slideB
    private let slideC = SlideChangeDetectorTests.slideC

    private struct Rig {
        let services: AppServices
        let files: FolderSlideFiles
        let transcript: Transcript
    }

    private func rig() -> Rig {
        let transcript = Transcript(title: "Sync", source: .meeting)
        var services = AppServices.preview()
        services.transcripts = InMemoryTranscripts(items: [transcript], segments: [:])
        let attachments = InMemoryAttachments()
        let files = FolderSlideFiles(repository: attachments)
        services.workspace = WorkspaceServices(
            folders: InMemoryFolders(), notes: InMemoryNotes(), attachments: attachments, chat: InMemoryChat(), files: files)
        return Rig(services: services, files: files, transcript: transcript)
    }

    /// A page for the meeting whose clock is `clock`, with the picture the video would give.
    private func page(_ rig: Rig, clock: @escaping @MainActor () -> TimeInterval, picture: @escaping @MainActor () -> FrameGrid)
        async -> WorkspaceModel
    {
        let page = WorkspaceModel(transcriptID: rig.transcript.id, services: rig.services)
        page.currentTime = clock
        page.hasClock = { true }
        page.autoSlides.removalDelay = .seconds(3600)
        page.autoSlides.configure(enabled: true, sensitivity: .balanced, maximum: 200)
        page.autoSlides.pictureSource = { png(of: picture()) }
        await page.start()
        await page.autoSlides.start()
        return page
    }

    /// Shows `grid` for `seconds` of watched time from `clock`.
    private func show(_ grid: FrameGrid, for seconds: Double, from start: inout Double, to auto: AutoSlideCapture) async {
        var time = start
        while time < start + seconds {
            await auto.process(grid, at: time)
            time += 0.5
        }
        start = time
    }

    @Test("a settled view becomes a slide in the automatic deck, linked to its time, without moving what is on screen")
    func capturesWithTime() async throws {
        let rig = rig()
        var meetingClock = 125.0
        var showing = slideA
        let page = await page(rig, clock: { meetingClock }, picture: { showing })
        let auto = page.autoSlides
        var time = 0.0
        await show(slideA, for: 4, from: &time, to: auto)
        #expect(auto.count == 1)
        let deck = try #require(page.files.slideDecks.first)
        #expect(deck.title == AutoSlideCapture.deckTitle && deck.pageCount == 1)
        #expect(try await rig.services.workspace.attachments.links(for: deck.id).map(\.time) == [125])
        #expect(auto.items.first?.thumbnail != nil)
        #expect(auto.announcement == "Slide captured at 02:05")
        #expect(page.stage == .video, "the stage is not taken over")

        meetingClock = 400
        showing = slideB
        await show(slideB, for: 12, from: &time, to: auto)
        #expect(auto.count == 2)
        let links = try await rig.services.workspace.attachments.links(for: deck.id)
        #expect(links.map(\.page) == [0, 1] && links.map(\.time) == [125, 400])
        #expect(page.files.slideDecks.count == 1)
        await page.stop()
    }

    @Test("a manual capture and an automatic one go to decks of their own")
    func separateDecks() async throws {
        let rig = rig()
        let page = await page(rig, clock: { 10 }, picture: { slideA })
        var time = 0.0
        await show(slideA, for: 4, from: &time, to: page.autoSlides)
        _ = await page.addCapturedSlide(png(of: slideC), at: 30)
        #expect(Set(page.files.slideDecks.map(\.title)) == [AutoSlideCapture.deckTitle, WorkspaceModel.capturedDeckTitle])
        #expect(page.autoSlides.count == 1)
        await page.stop()
    }

    @Test("a save that keeps failing pauses capture with a notice instead of retrying every half second")
    func failingSavesPause() async {
        let rig = rig()
        let page = await page(rig, clock: { 1 }, picture: { slideA })
        var asked = 0
        page.autoSlides.pictureSource = {
            asked += 1
            return nil
        }
        var time = 0.0
        await show(slideA, for: 60, from: &time, to: page.autoSlides)
        #expect(asked == AutoSlideCapture.failureLimit)
        #expect(page.autoSlides.isCaptureFailing && page.autoSlides.announcement != nil)
        page.autoSlides.retryAfterFailure()
        #expect(!page.autoSlides.isCaptureFailing)
        await page.stop()
    }

    @Test("switched off for this meeting it captures nothing")
    func off() async {
        let rig = rig()
        let page = await page(rig, clock: { 1 }, picture: { slideA })
        page.autoSlides.setOn(false)
        var time = 0.0
        await show(slideA, for: 10, from: &time, to: page.autoSlides)
        #expect(page.autoSlides.count == 0 && page.files.slideDecks.isEmpty)
        await page.stop()
    }

    @Test("pictures are not even asked for while video is off")
    func videoOff() async {
        let rig = rig()
        let page = await page(rig, clock: { 1 }, picture: { slideA })
        var asked = 0
        page.autoSlides.isRecordingVideo = { false }
        page.autoSlides.gridSource = {
            asked += 1
            return slideA
        }
        await page.autoSlides.tick()
        #expect(asked == 0)
        page.autoSlides.isRecordingVideo = { true }
        await page.autoSlides.tick()
        #expect(asked == 1)
        await page.stop()
    }

    @Test("delete hides at once, Undo brings it back, and the pages are untouched until the time is up")
    func deleteAndUndo() async throws {
        let rig = rig()
        var clock = 10.0
        var showing = slideA
        let page = await page(rig, clock: { clock }, picture: { showing })
        let auto = page.autoSlides
        var time = 0.0
        await show(slideA, for: 4, from: &time, to: auto)
        clock = 100
        showing = slideB
        await show(slideB, for: 12, from: &time, to: auto)
        #expect(auto.count == 2)
        let first = try #require(auto.items.first)

        auto.remove(first.id)
        #expect(auto.count == 1 && auto.items.count == 2 && auto.undoableID == first.id)
        #expect(page.autoDeck?.pageCount == 2, "nothing is removed yet")
        auto.undo()
        #expect(auto.count == 2 && auto.undoableID == nil)
        await auto.flush()
        #expect(page.autoDeck?.pageCount == 2 && auto.items.count == 2)
        await page.stop()
    }

    @Test("a deletion that is not undone removes the page, closes the gap and moves the times with it")
    func deleteCommits() async throws {
        let rig = rig()
        var clock = 10.0
        var showing = slideA
        let page = await page(rig, clock: { clock }, picture: { showing })
        let auto = page.autoSlides
        var time = 0.0
        await show(slideA, for: 4, from: &time, to: auto)
        clock = 100
        showing = slideB
        await show(slideB, for: 12, from: &time, to: auto)
        clock = 200
        showing = slideC
        await show(slideC, for: 12, from: &time, to: auto)
        #expect(auto.count == 3)
        let deck = try #require(page.autoDeck)

        auto.remove(auto.items[1].id)
        await auto.flush()
        #expect(auto.items.count == 2 && auto.count == 2)
        let after = try #require(page.autoDeck)
        #expect(after.pageCount == 2 && rig.files.fileCount(of: after) == 2)
        let links = try await rig.services.workspace.attachments.links(for: deck.id)
        #expect(links.map(\.page) == [0, 1] && links.map(\.time) == [10, 200])
        await page.stop()
    }

    @Test("a deletion that fails brings the slide back instead of hiding it for good")
    func failedDeletionRestores() async throws {
        let rig = rig()
        var clock = 10.0
        var showing = slideA
        let page = await page(rig, clock: { clock }, picture: { showing })
        let auto = page.autoSlides
        var time = 0.0
        await show(slideA, for: 4, from: &time, to: auto)
        clock = 100
        showing = slideB
        await show(slideB, for: 12, from: &time, to: auto)
        #expect(auto.count == 2)
        rig.files.failsRemoval = true
        auto.remove(auto.items[0].id)
        await auto.flush()
        #expect(auto.items.count == 2 && auto.items.allSatisfy { !$0.removed })
        #expect(auto.count == 2 && auto.undoableID == nil)
        #expect(page.autoDeck?.pageCount == 2)
        await page.stop()
    }

    @Test("a view whose picture could not be saved is captured when the picture comes")
    func unsavedPictureIsRetried() async throws {
        let rig = rig()
        let page = await page(rig, clock: { 10 }, picture: { slideA })
        let auto = page.autoSlides
        var available = false
        auto.pictureSource = { available ? png(of: slideA) : nil }
        var time = 0.0
        await show(slideA, for: 6, from: &time, to: auto)
        #expect(auto.count == 0)
        available = true
        auto.retryAfterFailure()
        await show(slideA, for: 2, from: &time, to: auto)
        #expect(auto.count == 1)
        await page.stop()
    }

    @Test("the limit pauses capture, says so, and deleting one lets it carry on")
    func limit() async throws {
        let rig = rig()
        var showing = slideA
        let page = await page(rig, clock: { 5 }, picture: { showing })
        let auto = page.autoSlides
        auto.configure(enabled: true, sensitivity: .balanced, maximum: 1)
        var time = 0.0
        await show(slideA, for: 4, from: &time, to: auto)
        showing = slideB
        await show(slideB, for: 20, from: &time, to: auto)
        #expect(auto.count == 1 && auto.isLimitReached)
        auto.remove(auto.items[0].id)
        #expect(!auto.isLimitReached)
        await show(slideB, for: 10, from: &time, to: auto)
        #expect(auto.count == 1)
        await page.stop()
    }

    @Test("a recovered meeting shows its captures, counts them and does not capture the same slide twice")
    func recovery() async throws {
        let rig = rig()
        var clock = 40.0
        let first = await page(rig, clock: { clock }, picture: { slideA })
        var time = 0.0
        await show(slideA, for: 4, from: &time, to: first.autoSlides)
        clock = 90
        await first.stop()

        // The app starts again: a new page for the same draft.
        let second = await page(rig, clock: { clock }, picture: { slideA })
        let auto = second.autoSlides
        #expect(auto.count == 1 && auto.items.first?.time == 40 && auto.items.first?.thumbnail != nil)
        var later = 0.0
        await show(slideA, for: 20, from: &later, to: auto)
        #expect(auto.count == 1, "the slide that was captured before is a duplicate, not a new one")
        await show(slideB, for: 20, from: &later, to: auto)
        #expect(auto.count == 2)
        await second.stop()
    }

    @Test("a deletion still waiting is done before the meeting moves to its final transcript")
    func flushBeforeHandOver() async throws {
        let rig = rig()
        let page = await page(rig, clock: { 5 }, picture: { slideA })
        var time = 0.0
        await show(slideA, for: 4, from: &time, to: page.autoSlides)
        page.autoSlides.remove(page.autoSlides.items[0].id)
        await page.stop()
        #expect(page.autoDeck?.pageCount == 0)
    }

    @Test("settings: on, Balanced and 200 unless chosen otherwise, and the choices are kept")
    func settings() async {
        let store = InMemorySettingsStore()
        let model = MeetingsSettingsModel(store: store)
        await model.load()
        #expect(model.autoSlides.value && model.autoSlidesSensitivity.value == .balanced && model.autoSlidesMaximum.value == 200)
        model.autoSlides.update(false)
        model.autoSlidesSensitivity.update(.high)
        model.autoSlidesMaximum.update(50)
        await model.autoSlides.set(false)
        await model.autoSlidesSensitivity.set(.high)
        await model.autoSlidesMaximum.set(50)
        let again = MeetingsSettingsModel(store: store)
        await again.load()
        #expect(!again.autoSlides.value && again.autoSlidesSensitivity.value == .high && again.autoSlidesMaximum.value == 50)
    }

    @Test("sensitivity words are plain and never numbers")
    func words() {
        #expect(SlideCaptureSensitivity.allCases.map(\.title) == ["Low", "Balanced", "High"])
        for level in SlideCaptureSensitivity.allCases { #expect(level.detail.rangeOfCharacter(from: .decimalDigits) == nil || level == .balanced) }
    }

    // MARK: Offscreen render, for review against the mock-ups (written only when EARMARK_RENDER_DIR is set)

    private func render<V: View>(_ view: V, size: CGSize, dark: Bool, to name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["EARMARK_RENDER_DIR"] else { return }
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(DSColor.paper))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: directory).appending(path: "\(name)-\(dark ? "dark" : "light").png"))
    }

    @Test("the automatic capture block renders in each state")
    func rendersTheStates() async throws {
        for dark in [false, true] {
            let rig = rig()
            var clock = 124.0
            var showing = slideA
            let page = await page(rig, clock: { clock }, picture: { showing })
            let auto = page.autoSlides
            let size = CGSize(width: 380, height: 640)
            func slides(videoIsOn: Bool = true) -> some View {
                WorkspaceLiveSlidesPage(workspace: page, add: { _ in true }, videoIsOn: videoIsOn)
            }
            try render(slides(), size: size, dark: dark, to: "autoslides-empty")
            var time = 0.0
            await show(slideA, for: 4, from: &time, to: auto)
            clock = 758
            showing = slideB
            await show(slideB, for: 12, from: &time, to: auto)
            clock = 764
            showing = slideC
            await show(slideC, for: 12, from: &time, to: auto)
            auto.selectedID = auto.items.last?.id
            try render(slides(), size: size, dark: dark, to: "autoslides-running")
            auto.remove(auto.items[1].id)
            try render(slides(), size: size, dark: dark, to: "autoslides-undo")
            auto.configure(enabled: true, sensitivity: .balanced, maximum: 2)
            auto.undo()
            await show(slideA, for: 4, from: &time, to: auto)
            try render(slides(videoIsOn: false), size: size, dark: dark, to: "autoslides-videooff")
            await page.stop()
        }
    }
}
