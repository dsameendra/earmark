import AppCore
import CoreGraphics
import FeatureLibrary
import Foundation
import Testing

@testable import FeatureSettings
@testable import FeatureSupport

// MARK: Generators (real files, generated here)

@Suite("Thumbnail generators", .timeLimit(.minutes(2)))
struct ThumbnailGeneratorTests {
    private let generator = SystemThumbnailGenerator()

    @Test func aBlackOrFlatPictureIsBlankAndARealOneIsNot() {
        let black = FrameStats(mean: 0.01, spread: 0.0)
        #expect(black.isBlank)
        let flat = FrameStats(mean: 0.6, spread: 0.01)
        #expect(flat.isBlank)
        #expect(!FrameStats(ThumbnailFixtures.image(gray: 0.8)).isBlank)
    }

    @Test func aVideoThatStartsBlackGivesALaterFrame() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "clip.mov")
        try await ThumbnailFixtures.writeVideo(url, frames: 30, blackFrames: 8)
        let image = try ThumbnailFixtures.need(await generator.videoFrame(at: url, maxPixel: 512))
        #expect(!FrameStats(image).isBlank)
    }

    @Test func aVideoThatIsBlackThroughoutGivesNothingToShow() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "black.mov")
        try await ThumbnailFixtures.writeVideo(url, frames: 20, blackFrames: 20)
        #expect(await generator.videoFrame(at: url, maxPixel: 512) == nil)
        #expect(await generator.videoFrame(at: folder.appending(path: "missing.mov"), maxPixel: 512) == nil)
    }

    @Test func theFirstPageOfAPDFAndTheFirstImageOfADeckBecomePictures() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let pdf = folder.appending(path: "deck.pdf")
        try ThumbnailFixtures.writePDF(pdf)
        let page = try ThumbnailFixtures.need(await generator.slide(from: ThumbnailPlan(kind: .firstSlide, input: .slidePDF(pdf), fingerprint: "p"), maxPixel: 256))
        #expect(max(page.width, page.height) == 256 && !FrameStats(page).isBlank)
        let png = folder.appending(path: "0001.png")
        try ThumbnailFixtures.writePNG(png)
        let still = try ThumbnailFixtures.need(await generator.slide(from: ThumbnailPlan(kind: .capturedSlide, input: .slideImage(png), fingerprint: "i"), maxPixel: 200))
        #expect(max(still.width, still.height) == 200)
        #expect(await generator.slide(from: ThumbnailPlan(kind: .firstSlide, input: .slidePDF(folder.appending(path: "no.pdf")), fingerprint: "n"), maxPixel: 200) == nil)
    }

    @Test func audioBecomesBarsAndSilenceStaysFlat() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tone = folder.appending(path: "tone.m4a")
        try ThumbnailFixtures.writeTone(tone, amplitude: 0.8, quietFirstHalf: true)
        let bars = try ThumbnailFixtures.need(await generator.waveformHeights(at: tone, bars: 32))
        #expect(bars.count == 32)
        #expect((bars.max() ?? 0) > 0.9)
        #expect(bars.prefix(8).allSatisfy { $0 < 0.5 })
        let silence = folder.appending(path: "silence.m4a")
        try ThumbnailFixtures.writeTone(silence, amplitude: 0)
        let flat = try ThumbnailFixtures.need(await generator.waveformHeights(at: silence, bars: 16))
        #expect(flat.allSatisfy { $0 == 0 })
        #expect(await generator.waveformHeights(at: folder.appending(path: "none.m4a"), bars: 16) == nil)
    }
}

// MARK: Pure rules

@Suite("Thumbnail rules")
struct ThumbnailRuleTests {
    @Test func previewLinesSkipIgnoredAndEmptySegmentsAndAreBounded() {
        var segments = (0..<10).map { Segment(start: Double($0), end: Double($0) + 1, text: "line \($0)") }
        segments[1].isIgnored = true
        segments[2].text = "   "
        segments[3].text = String(repeating: "x", count: 300)
        let lines = ThumbnailEngine.previewLines(from: segments)
        #expect(lines.count == ThumbnailEngine.previewLineCount)
        #expect(lines.first == "line 0" && !lines.contains("line 1"))
        #expect(lines.allSatisfy { $0.count <= ThumbnailEngine.previewLineLength + 1 })
    }

    @Test func eachBarTakesTheColourOfWhoIsTalkingThen() {
        let first = Speaker(name: "A", colorHex: "#000000")
        let second = Speaker(name: "B", colorHex: "#000000")
        var one = Segment(start: 0, end: 5, text: "a")
        one.speakerID = first.id
        var two = Segment(start: 5, end: 10, text: "b")
        two.speakerID = second.id
        let slots = ThumbnailEngine.speakerSlots(bars: 4, duration: 10, segments: [one, two], speakers: [first, second])
        #expect(slots.count == 4 && slots[0] == slots[1] && slots[2] == slots[3] && slots[0] != slots[2])
        #expect(ThumbnailEngine.speakerSlots(bars: 3, duration: 10, segments: [], speakers: []) == [0, 0, 0])
    }

    @Test func theChipSaysHowManySlides() {
        let one = Thumbnail(kind: .firstSlide, content: .glyph, slideCount: 14)
        let two = Thumbnail(kind: .capturedSlide, content: .glyph, slideCount: 3)
        #expect(ThumbnailEngine.glyphKind(for: .liveCaptions) == .liveCaptions && ThumbnailEngine.glyphKind(for: .dictation) == .dictation)
        #expect(one.slideCount == 14 && two.kind == .capturedSlide)
        #expect(ThumbnailKind.firstSlide.accessibilityName == "first slide" && ThumbnailKind.waveform.accessibilityName == "audio waveform")
    }

    @Test func theFingerprintHashIsStableAcrossRuns() {
        #expect(ThumbnailHash.of("Weekly sync") == ThumbnailHash.of("Weekly sync"))
        #expect(ThumbnailHash.of("a") != ThumbnailHash.of("b"))
        #expect(ThumbnailHash.of("a") == "af63dc4c8601ec8c")
    }
}

// MARK: Disk cache

@Suite("Thumbnail disk cache", .timeLimit(.minutes(1)))
struct ThumbnailDiskCacheTests {
    private func record(_ fingerprint: String, bytes: Int = 600) -> ThumbnailRecord {
        var record = ThumbnailRecord(kind: .firstSlide, fingerprint: fingerprint)
        record.jpeg = Data(repeating: 7, count: bytes)
        return record
    }

    @Test func aRecordRoundTripsAndRemovalLeavesNothing() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = ThumbnailDiskCache(directory: folder, byteLimit: 1_000_000)
        let id = TranscriptID()
        await cache.store(record("a"), for: id)
        #expect(await cache.load(id)?.fingerprint == "a")
        #expect(await cache.totalBytes() > 0)
        await cache.remove([id])
        #expect(await cache.load(id) == nil)
        #expect(await cache.totalBytes() == 0)
    }

    @Test func aPictureMadeWhileItsEntryWasRemovedIsNotKept() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = ThumbnailDiskCache(directory: folder, byteLimit: 1_000_000)
        let (gone, other) = (TranscriptID(), TranscriptID())
        let goneStart = await cache.generation(for: gone)
        let otherStart = await cache.generation(for: other)
        await cache.remove([gone])
        await cache.store(record("late"), for: gone, ifGeneration: goneStart)
        await cache.store(record("fine"), for: other, ifGeneration: otherStart)
        #expect(await cache.load(gone) == nil)
        #expect(await cache.load(other)?.fingerprint == "fine")
        let beforeClear = await cache.generation(for: other)
        _ = await cache.removeAll()
        await cache.store(record("later"), for: other, ifGeneration: beforeClear)
        #expect(await cache.load(other) == nil)
    }

    @Test func theCacheStaysWithinItsLimitAndDropsTheOldestFirst() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = ThumbnailDiskCache(directory: folder, byteLimit: 5_000)
        var ids: [TranscriptID] = []
        for index in 0..<30 {
            let id = TranscriptID()
            ids.append(id)
            await cache.store(record("f\(index)"), for: id)
            // Older files get older times, so "oldest used" is the order they were stored in.
            try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(1_000 + index))], ofItemAtPath: folder.appending(path: "\(id).thumb").path)
        }
        #expect(await cache.totalBytes() <= 5_000)
        #expect(await cache.load(ids[29]) != nil)
        #expect(await cache.load(ids[0]) == nil)
    }

    @Test func clearAllRemovesEverythingAndReportsTheBytes() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = ThumbnailDiskCache(directory: folder, byteLimit: 1_000_000)
        await cache.store(record("a"), for: TranscriptID())
        await cache.store(record("b"), for: TranscriptID())
        let freed = await cache.removeAll()
        #expect(freed > 1_000)
        #expect(await cache.totalBytes() == 0)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
}

// MARK: The bounded line

@Suite("Thumbnail work line", .timeLimit(.minutes(1)))
struct ConcurrencyGateTests {
    @Test func neverMoreThanTheLimitRunsAndCancelledWaitersNeverRun() async {
        let gate = ConcurrencyGate(limit: 2)
        let hold = FakeGenerator.Gate()
        let ran = Counter()
        // Tasks do not start in array order, so each one reports which it is; the ones that did not get a turn are cancelled.
        let tasks = (0..<6).map { index in
            Task { await gate.run { await ran.increment(index); await hold.wait() } }
        }
        // Two run and four wait; yielding is enough, no timing is involved.
        while true {
            let running = await gate.runningCount
            let waiting = await gate.waitingCount
            if running == 2 && waiting == 4 { break }
            await Task.yield()
        }
        let started = await ran.indices
        for (index, task) in tasks.enumerated() where !started.contains(index) { task.cancel() }
        while await gate.waitingCount > 0 { await Task.yield() }
        await hold.release()
        var finished = 0
        for task in tasks where await task.value != nil { finished += 1 }
        #expect(finished == 2)
        #expect(await ran.value == 2)
        #expect(await gate.highWater == 2)
    }

    @Test func manyRequestsStayWithinTheLimit() async {
        let gate = ConcurrencyGate(limit: 3)
        let fake = FakeGenerator()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<100 {
                group.addTask { _ = await gate.run { await fake.waveformHeights(at: URL(fileURLWithPath: "/"), bars: 4) } }
            }
        }
        let peak = await gate.highWater
        #expect(peak <= 3 && fake.callCount == 100 && fake.inFlight == 0)
    }
}

actor Counter {
    private(set) var value = 0
    private(set) var indices: Set<Int> = []
    func increment(_ index: Int? = nil) {
        value += 1
        if let index { indices.insert(index) }
    }
}

// MARK: The service

@MainActor
@Suite("Thumbnail service", .timeLimit(.minutes(1)))
struct ThumbnailServiceTests {
    private func video(_ id: TranscriptID, _ fingerprint: String, missing: Bool = false) -> ThumbnailPlan {
        ThumbnailPlan(kind: .videoFrame, input: .video(URL(fileURLWithPath: "/tmp/v.mov")), fingerprint: fingerprint + "|video:false", mediaMissing: missing)
    }

    private func make(folder: URL, resolver: FakeResolver, generator: FakeGenerator, limit: Int = 3, memory: Int = 100) -> ThumbnailService {
        ThumbnailService(
            resolver: resolver, generator: generator, cache: ThumbnailDiskCache(directory: folder, byteLimit: 1_000_000),
            maxConcurrent: limit, memoryLimit: memory)
    }

    @Test func aThumbnailIsMadeOnceThenKeptInMemoryAndOnDisk() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = Transcript(title: "Weekly sync", source: .meeting)
        let resolver = FakeResolver()
        resolver.set(video(item.id, "m1"), for: item.id)
        let generator = FakeGenerator()
        let service = make(folder: folder, resolver: resolver, generator: generator)
        #expect(service.cached(item.id, preferVideoFrame: false) == nil)
        let first = await service.load(item, preferVideoFrame: false)
        #expect(first?.kind == .videoFrame && generator.callCount == 1)
        #expect(service.cached(item.id, preferVideoFrame: false) != nil)
        // A new session (nothing in memory) reads the disk: no generator call.
        let second = make(folder: folder, resolver: resolver, generator: generator)
        let again = await second.load(item, preferVideoFrame: false)
        #expect(again?.kind == .videoFrame && generator.callCount == 1)
    }

    @Test func changedMediaRebuildsAndMissingMediaKeepsTheOldPictureDimmed() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = Transcript(title: "Interview", source: .file)
        let resolver = FakeResolver()
        let generator = FakeGenerator()
        resolver.set(video(item.id, "v1"), for: item.id)
        _ = await make(folder: folder, resolver: resolver, generator: generator).load(item, preferVideoFrame: false)
        #expect(generator.callCount == 1)
        // The file changed: a different fingerprint is made again.
        resolver.set(video(item.id, "v2"), for: item.id)
        _ = await make(folder: folder, resolver: resolver, generator: generator).load(item, preferVideoFrame: false)
        #expect(generator.callCount == 2)
        // The file is gone: the last picture is shown, stale, and nothing is generated.
        resolver.set(video(item.id, "v3", missing: true), for: item.id)
        let stale = await make(folder: folder, resolver: resolver, generator: generator).load(item, preferVideoFrame: false)
        #expect(stale?.isStale == true && stale?.kind == .videoFrame && generator.callCount == 2)
    }

    @Test func thePictureChoiceInSettingsIsPartOfWhatIsRemembered() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = Transcript(title: "Talk", source: .file)
        let service = make(folder: folder, resolver: FakeResolver(), generator: FakeGenerator())
        _ = await service.load(item, preferVideoFrame: false)
        #expect(service.cached(item.id, preferVideoFrame: false) != nil && service.cached(item.id, preferVideoFrame: true) == nil)
    }

    @Test func memoryIsBounded() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let service = make(folder: folder, resolver: FakeResolver(), generator: FakeGenerator(), memory: 5)
        for index in 0..<12 { _ = await service.load(Transcript(title: "T\(index)", source: .file), preferVideoFrame: false) }
        #expect(service.memoryCount == 5)
    }

    @Test func twoCardsAskingForTheSameThumbnailShareOneJob() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = Transcript(title: "Shared", source: .meeting)
        let resolver = FakeResolver()
        resolver.set(video(item.id, "s"), for: item.id)
        let generator = FakeGenerator()
        let hold = FakeGenerator.Gate()
        generator.hold(hold)
        let service = make(folder: folder, resolver: resolver, generator: generator)
        async let one = service.load(item, preferVideoFrame: false)
        async let two = service.load(item, preferVideoFrame: false)
        while generator.callCount == 0 { await Task.yield() }
        #expect(service.pendingWork == 1)
        await hold.release()
        let (a, b) = await (one, two)
        #expect(a != nil && b != nil && generator.callCount == 1 && service.pendingWork == 0)
    }

    @Test func aJobThatClearAllDroppedDoesNotPutItsPictureBackInMemory() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = Transcript(title: "Dropped", source: .meeting)
        let resolver = FakeResolver()
        resolver.set(video(item.id, "d"), for: item.id)
        let generator = FakeGenerator()
        let hold = FakeGenerator.Gate()
        generator.hold(hold)
        let service = make(folder: folder, resolver: resolver, generator: generator)
        let loading = Task { await service.load(item, preferVideoFrame: false) }
        while generator.callCount == 0 { await Task.yield() }
        await service.clearAll()
        await hold.release()
        _ = await loading.value
        while generator.inFlight > 0 { await Task.yield() }
        for _ in 0..<200 { await Task.yield() }
        #expect(service.memoryCount == 0)
        #expect(service.cached(item.id, preferVideoFrame: false) == nil)
    }

    @Test func aCardThatScrollsAwayCancelsItsWaitingJob() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let resolver = FakeResolver()
        let generator = FakeGenerator()
        let hold = FakeGenerator.Gate()
        generator.hold(hold)
        let service = make(folder: folder, resolver: resolver, generator: generator, limit: 1)
        let items = (0..<4).map { Transcript(title: "T\($0)", source: .meeting) }
        for item in items { resolver.set(video(item.id, "x"), for: item.id) }
        let first = Task { await service.load(items[0], preferVideoFrame: false) }
        while generator.callCount == 0 { await Task.yield() }
        let waiting = items.dropFirst().map { item in Task { await service.load(item, preferVideoFrame: false) } }
        while service.pendingWork < items.count { await Task.yield() }
        // One is running; three wait. They scroll away.
        for task in waiting { task.cancel() }
        while service.pendingWork > 1 { await Task.yield() }
        await hold.release()
        _ = await first.value
        for task in waiting { _ = await task.value }
        #expect(generator.callCount == 1 && generator.highWater == 1)
    }

    @Test func removingATranscriptRemovesItsThumbnailEverywhere() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = Transcript(title: "Gone", source: .meeting)
        let resolver = FakeResolver()
        resolver.set(video(item.id, "g"), for: item.id)
        let service = make(folder: folder, resolver: resolver, generator: FakeGenerator())
        _ = await service.load(item, preferVideoFrame: false)
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "\(item.id).thumb").path))
        await service.remove([item.id])
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "\(item.id).thumb").path))
        #expect(service.cached(item.id, preferVideoFrame: false) == nil)
    }

    @Test func aPermanentDeleteTakesTheThumbnailWithIt() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = Transcript(title: "Old", source: .meeting, deletedAt: Date(timeIntervalSince1970: 10))
        let resolver = FakeResolver()
        resolver.set(video(item.id, "d"), for: item.id)
        let service = make(folder: folder, resolver: resolver, generator: FakeGenerator())
        _ = await service.load(item, preferVideoFrame: false)
        let repo = InMemoryTranscripts(items: [item])
        let purger = MediaPurger(
            transcripts: repo, media: nil, meetings: nil, roots: { [] }, thumbnails: { ids in await service.remove(ids) })
        try await purger.purge([item.id])
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "\(item.id).thumb").path))
        #expect(service.cached(item.id, preferVideoFrame: false) == nil)
    }

    @Test func textAndGlyphThumbnailsNeedNoFileAndLiveCaptionsGetTheirGlyph() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let resolver = FakeResolver()
        let notes = Transcript(title: "Notes on pricing", source: .file)
        resolver.set(segments: [Segment(start: 0, end: 2, text: "Pricing stays flat."), Segment(start: 2, end: 4, text: "Solo moves up.")], for: notes.id)
        let captions = Transcript(title: "Live captions, 14:02", source: .liveCaptions)
        let service = make(folder: folder, resolver: resolver, generator: FakeGenerator())
        let text = await service.load(notes, preferVideoFrame: false)
        #expect(text?.kind == .textPreview)
        let glyph = await service.load(captions, preferVideoFrame: false)
        #expect(glyph?.kind == .liveCaptions && glyph?.glyph == .captions)
    }
}

// MARK: The setting and the Library model

@MainActor
@Suite("Library thumbnails and the setting", .timeLimit(.minutes(1)))
struct LibraryThumbnailSettingTests {
    private func model(store: InMemorySettingsStore, service: ThumbnailService?, items: [Transcript]) -> LibraryModel {
        var services = AppServices.preview(transcripts: items)
        services.settings = store
        services.thumbnails = service
        return LibraryModel(services: services, mode: .library)
    }

    @Test func offMeansNothingIsReadMadeOrShownAndTheChoiceIsRemembered() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = Transcript(title: "Talk", source: .meeting)
        let resolver = FakeResolver()
        let generator = FakeGenerator()
        let service = ThumbnailService(resolver: resolver, generator: generator, cache: ThumbnailDiskCache(directory: folder))
        let store = InMemorySettingsStore()
        let library = model(store: store, service: service, items: [item])
        _ = await library.loadThumbnail(for: item)
        #expect(resolver.planRequests == 1)
        await library.setShowsThumbnails(false)
        #expect(library.cachedThumbnail(for: item) == nil)
        #expect(await library.loadThumbnail(for: item) == nil)
        #expect(resolver.planRequests == 1)
        #expect(await store.value(for: SettingsKey.libraryShowThumbnails, as: Bool.self) == false)
        await library.setShowsThumbnails(true)
        // Hiding removed the saved pictures; the card makes it again.
        #expect(library.cachedThumbnail(for: item) == nil)
        #expect(await library.loadThumbnail(for: item) != nil)
        // A new Library reads the saved choice.
        await store.set(false, for: SettingsKey.libraryShowThumbnails)
        let reopened = model(store: store, service: service, items: [item])
        await reopened.start()
        #expect(!reopened.showsThumbnails)
    }

    @Test func hidingThumbnailsInTheLibraryRemovesTheSavedPictures() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let item = Transcript(title: "Talk", source: .meeting)
        let resolver = FakeResolver()
        resolver.set(
            ThumbnailPlan(kind: .videoFrame, input: .video(URL(fileURLWithPath: "/tmp/v.mov")), fingerprint: "k"), for: item.id)
        let service = ThumbnailService(resolver: resolver, generator: FakeGenerator(), cache: ThumbnailDiskCache(directory: folder))
        let library = model(store: InMemorySettingsStore(), service: service, items: [item])
        _ = await service.load(item, preferVideoFrame: false)
        #expect(await service.cacheBytes() > 0)
        await library.setShowsThumbnails(false)
        #expect(await service.cacheBytes() == 0)
        #expect(service.memoryCount == 0)
    }

    @Test func densityAndPictureChoiceAreSavedAndSwitchingRefreshesTheCards() async throws {
        let store = InMemorySettingsStore()
        let library = model(store: store, service: nil, items: [])
        let item = Transcript(title: "A", source: .file)
        let before = library.thumbnailTaskID(for: item)
        await library.setDensity(.compact)
        await library.setPrefersVideoFrame(true)
        #expect(library.density == .compact && library.prefersVideoFrame)
        #expect(await store.value(for: SettingsKey.libraryGridDensity, as: String.self) == "compact")
        #expect(library.thumbnailTaskID(for: item) != before)
        await library.invalidateThumbnails([item.id])
        #expect(library.thumbnailTaskID(for: item) != before)
    }

    @Test func withoutAServiceACardGetsATypeGlyphAndTheLabelNamesTheKind() async throws {
        let item = Transcript(title: "Notes", source: .dictation)
        let library = model(store: InMemorySettingsStore(), service: nil, items: [item])
        let made = await library.loadThumbnail(for: item)
        #expect(made?.glyph == .dictation)
        #expect(library.cardAccessibilityLabel(for: item, duration: "1:00", source: "Dictation").contains("no preview thumbnail"))
        await library.setShowsThumbnails(false)
        #expect(library.cardAccessibilityLabel(for: item, duration: "1:00", source: "Dictation").contains("no thumbnail"))
    }

    @Test func clearThumbnailsEmptiesTheCacheAndAMoveClearsThemToo() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        let base = try ThumbnailFixtures.tempFolder()
        let target = try ThumbnailFixtures.tempFolder()
        defer { for url in [folder, base, target] { try? FileManager.default.removeItem(at: url) } }
        try FileManager.default.createDirectory(at: base.appending(path: "Library"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: base.appending(path: "Library/a.m4a"))
        let item = Transcript(title: "Talk", source: .meeting)
        let resolver = FakeResolver()
        resolver.set(
            ThumbnailPlan(kind: .videoFrame, input: .video(URL(fileURLWithPath: "/tmp/v.mov")), fingerprint: "k"), for: item.id)
        let service = ThumbnailService(resolver: resolver, generator: FakeGenerator(), cache: ThumbnailDiskCache(directory: folder))
        let storage = StorageSettingsModel(
            store: InMemorySettingsStore(), models: StaticModels(), transcripts: nil, clearCaches: { 0 }, thumbnails: service,
            defaultBase: base, cachesDirectory: nil, databaseFiles: [], activate: { _ in })
        _ = await service.load(item, preferVideoFrame: false)
        await storage.refreshThumbnailBytes()
        #expect((storage.thumbnailBytes ?? 0) > 0)
        await storage.clearThumbnails()
        #expect(storage.thumbnailBytes == 0 && service.cached(item.id, preferVideoFrame: false) == nil)
        _ = await service.load(item, preferVideoFrame: false)
        #expect(service.cached(item.id, preferVideoFrame: false) != nil)
        await storage.load()
        await storage.proposeLocation(target)
        await storage.confirmMove()
        #expect(service.cached(item.id, preferVideoFrame: false) == nil)
        #expect(await service.cacheBytes() == 0)
    }

    @Test func turningShowThumbnailsOffRemovesTheSavedPictures() async throws {
        let folder = try ThumbnailFixtures.tempFolder()
        let base = try ThumbnailFixtures.tempFolder()
        defer { for url in [folder, base] { try? FileManager.default.removeItem(at: url) } }
        let item = Transcript(title: "Talk", source: .meeting)
        let resolver = FakeResolver()
        resolver.set(
            ThumbnailPlan(kind: .videoFrame, input: .video(URL(fileURLWithPath: "/tmp/v.mov")), fingerprint: "k"), for: item.id)
        let service = ThumbnailService(resolver: resolver, generator: FakeGenerator(), cache: ThumbnailDiskCache(directory: folder))
        let storage = StorageSettingsModel(
            store: InMemorySettingsStore(), models: StaticModels(), transcripts: nil, clearCaches: { 0 }, thumbnails: service,
            defaultBase: base, cachesDirectory: nil, databaseFiles: [], activate: { _ in })
        _ = await service.load(item, preferVideoFrame: false)
        #expect(await service.cacheBytes() > 0)
        await storage.setShowThumbnails(true)
        #expect(await service.cacheBytes() > 0)
        await storage.setShowThumbnails(false)
        #expect(storage.showThumbnails.value == false)
        #expect(await service.cacheBytes() == 0)
        #expect(service.memoryCount == 0)
        #expect(service.cached(item.id, preferVideoFrame: false) == nil)
    }
}
