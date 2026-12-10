import AppCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import ZIPFoundation

@testable import Export

// MARK: - Fixtures

private enum PackFixture {
    static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }
    static let now = Date(timeIntervalSince1970: 1_796_572_800)  // 2026-12-06 UTC

    static func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PackTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func png(_ url: URL, width: Int = 64, height: Int = 48, shade: CGFloat = 0.5) throws {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: shade, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(destination))
    }

    static func pdf(_ url: URL, pages: Int) {
        var box = CGRect(x: 0, y: 0, width: 300, height: 200)
        let context = CGContext(url as CFURL, mediaBox: &box, nil)!
        for _ in 0..<pages {
            context.beginPage(mediaBox: &box)
            context.setFillColor(CGColor(gray: 0.8, alpha: 1))
            context.fill(box)
            context.endPage()
        }
        context.closePDF()
    }

    static func pdfPageCount(_ url: URL) -> Int { CGPDFDocument(url as CFURL)?.numberOfPages ?? -1 }

    /// A picture deck of `count` numbered pictures; pages in `skip` are not written (a missing file).
    static func imageDeck(_ root: URL, origin: PackSlideOrigin, title: String, count: Int, skip: Set<Int> = [], times: Bool = false) throws -> PackDeck {
        let id = AttachmentID()
        let folder = root.appendingPathComponent(id.rawValue.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<count where !skip.contains(index) {
            try png(folder.appendingPathComponent(String(format: "%04d.png", index + 1)), shade: CGFloat(index % 10) / 10)
        }
        var t: [Int: TimeInterval] = [:]
        if times { for index in 0..<count { t[index] = Double(index) * 62 + 4 } }
        return PackDeck(id: id, origin: origin, title: title, kind: .images, location: folder, pageCount: count, times: t)
    }

    static func pdfDeck(_ root: URL, title: String, pages: Int, times: [Int: TimeInterval] = [:]) -> PackDeck {
        let file = root.appendingPathComponent("\(UUID().uuidString).pdf")
        pdf(file, pages: pages)
        return PackDeck(origin: .added, title: title, kind: .pdf, location: file, pageCount: pages, times: times)
    }

    static func chat(_ pairs: [(ChatMessage.Role, String)], transcript: TranscriptID, sources: Bool = true, picture: PackPicture? = nil) -> [PackChatMessage] {
        pairs.enumerated().map { offset, pair in
            let sourcesList = pair.0 == .assistant && sources ? [ChatSource(kind: .transcript, label: "12:52", time: 772)] : []
            let message = ChatMessage(
                transcriptID: transcript, role: pair.0, text: pair.1, sources: sourcesList, createdAt: now.addingTimeInterval(Double(offset) * 60))
            return PackChatMessage(
                message: message, answeredBy: pair.0 == .assistant ? "Claude API, claude-sonnet-4" : nil, picture: offset == 0 ? picture : nil)
        }
    }

    static func meeting(
        title: String = "Release planning", notes: String? = "# Decisions\n\n- **Ship** on Thursday\n- Priya takes the [sign-off](https://example.com)",
        chat: Bool = true, decks: [PackDeck] = [], date: Date = now, media: PackMediaStatus = .none
    ) -> PackMeeting {
        var document = Fixture.document()
        document.transcript.title = title
        document.transcript.id = TranscriptID()
        document.transcript.createdAt = date
        let id = document.transcript.id
        return PackMeeting(
            document: document, date: date, notes: notes, notesUpdatedAt: date, summaryBy: notes == nil ? nil : "Apple Intelligence",
            chat: chat ? self.chat([(.user, "What did we decide?"), (.assistant, "Ship on Thursday.\n\nPriya signs off.")], transcript: id) : [], decks: decks, media: media)
    }

    /// A file of `bytes` bytes that stands for a recording; the engine only copies it.
    static func media(_ root: URL, name: String = "call.mov", bytes: Int, kind: PackMedia.Kind = .video) throws -> PackMedia {
        let url = root.appendingPathComponent(name)
        var data = Data(count: bytes)
        for index in stride(from: 0, to: bytes, by: 997) { data[index] = UInt8(truncatingIfNeeded: index / 997) }
        try data.write(to: url)
        return PackMedia(kind: kind, url: url, bytes: Int64(bytes))
    }

    static var policy: PackPolicy { PackPolicy(calendar: calendar, now: now) }

    static func listing(_ root: URL) -> [String] {
        let subpaths = (try? FileManager.default.subpathsOfDirectory(atPath: root.path)) ?? []
        return subpaths.filter { path in
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path, isDirectory: &isDir)
            return !isDir.boolValue
        }.sorted()
    }
}

/// Lets a test stop a run from inside its progress callback, without sleeping.
private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<PackResult, any Error>?
    func set(_ t: Task<PackResult, any Error>) { lock.lock(); task = t; lock.unlock() }
    func cancel() { lock.lock(); let t = task; lock.unlock(); t?.cancel() }
}

// MARK: - Choices

@Suite struct ExportPackChoicesTests {
    @Test func emptyAndOldValuesDecodeToDefaults() throws {
        let empty = try JSONDecoder().decode(ExportPackChoices.self, from: Data("{}".utf8))
        #expect(empty == ExportPackChoices())
        #expect(empty.included == Set(ExportPackItem.allCases))
        #expect(empty.chatIncludePictures == false)
        let partial = try JSONDecoder().decode(ExportPackChoices.self, from: Data(#"{"container":"zip","notesFormat":"pdf","futureField":1}"#.utf8))
        #expect(partial.container == .zip)
        #expect(partial.notesFormat == .pdf)
        #expect(partial.chatShowSources)
    }

    @Test func roundTrips() throws {
        var choices = ExportPackChoices()
        choices.included = [.transcript, .chat]
        choices.capturedSlidesFormat = .images
        choices.largeDeck = .split
        choices.transcript = ExportOptions(format: .docx, timestamps: .none, includeSpeakers: false)
        let back = try JSONDecoder().decode(ExportPackChoices.self, from: JSONEncoder().encode(choices))
        #expect(back == choices)
    }

    @Test func existingExportOptionsStillDecodeFromStoredPresets() throws {
        let stored = try JSONEncoder().encode(ExportOptions(format: .srt))
        #expect(try JSONDecoder().decode(ExportOptions.self, from: stored).format == .srt)
    }
}

// MARK: - Availability and selection

@Suite struct PackAvailabilityTests {
    @Test func everythingPresent() throws {
        let root = try PackFixture.scratch()
        let deck = PackFixture.pdfDeck(root, title: "Roadmap", pages: 3)
        let captured = try PackFixture.imageDeck(root, origin: .captured, title: "Captured automatically", count: 4)
        let meeting = PackFixture.meeting(decks: [deck, captured])
        for item in ExportPackItem.allCases where item != .video { #expect(ExportPackPlanner.availability(item, in: [meeting]).isAvailable) }
        #expect(ExportPackPlanner.availability(.slidesCaptured, in: [meeting]).text == "4 slides taken during the meeting")
        #expect(ExportPackPlanner.availability(.chat, in: [meeting]).text.contains("2 messages"))
    }

    @Test func missingThingsAreDisabledWithAReason() {
        let meeting = PackFixture.meeting(notes: nil, chat: false)
        let notes = ExportPackPlanner.availability(.notes, in: [meeting])
        #expect(!notes.isAvailable)
        #expect(notes.text.contains("No notes"))
        #expect(!ExportPackPlanner.availability(.chat, in: [meeting]).isAvailable)
        #expect(!ExportPackPlanner.availability(.slidesAdded, in: [meeting]).isAvailable)
        #expect(ExportPackPlanner.availability(.slidesCaptured, in: [meeting]).text.contains("No slides were captured automatically"))
    }

    @Test func severalMeetingsSayHowManyHaveIt() {
        let a = PackFixture.meeting(title: "A")
        let b = PackFixture.meeting(title: "B", notes: nil, chat: false)
        let c = PackFixture.meeting(title: "C", chat: false)
        #expect(ExportPackPlanner.availability(.notes, in: [a, b, c]).text == "In 2 of 3 meetings")
        #expect(ExportPackPlanner.availability(.chat, in: [a, b, c]).text.hasPrefix("In 1 of 3 meetings"))
    }

    @Test func chatSelectionCountsOnlyTheChosenMessages() {
        let meeting = PackFixture.meeting()
        let first = meeting.chat[0].message.id
        #expect(ExportPackPlanner.availability(.chat, in: [meeting], chatSelection: [first]).text.hasPrefix("1 message,"))
        #expect(!ExportPackPlanner.availability(.chat, in: [meeting], chatSelection: []).isAvailable)
    }

    @Test func mergeIsOnlyForTextFormats() {
        #expect(ExportPackPlanner.mergeUnavailableReason(for: .markdown) == nil)
        #expect(ExportPackPlanner.mergeUnavailableReason(for: .txt) == nil)
        #expect(ExportPackPlanner.mergeUnavailableReason(for: .srt) != nil)
        #expect(ExportPackPlanner.mergeUnavailableReason(for: .pdf) != nil)
    }
}

// MARK: - Naming and plan

@Suite struct PackPlanTests {
    @Test func singleMeetingLayout() async throws {
        let root = try PackFixture.scratch()
        let meeting = PackFixture.meeting(decks: [
            try PackFixture.imageDeck(root, origin: .captured, title: "Captured automatically", count: 3),
            PackFixture.pdfDeck(root, title: "Roadmap", pages: 2),
        ])
        let plan = try await ExportPackPlanner.plan(meetings: [meeting], choices: ExportPackChoices(), policy: PackFixture.policy)
        #expect(plan.rootName == "Release planning 2026-12-06")
        #expect(plan.outputName == "Release planning 2026-12-06")
        #expect(
            plan.files.map(\.path).sorted()
                == ["Chat.md", "Notes and summary.md", "Slides/Slides added.pdf", "Slides/Slides captured.pdf", "Transcript.md"])
        #expect(plan.files.allSatisfy { $0.estimatedBytes > 0 })
        #expect(!plan.isSingleFile)
        #expect(plan.estimatedBytes == plan.files.reduce(0) { $0 + $1.estimatedBytes })
    }

    @Test func zipNameAndRootOverride() async throws {
        var choices = ExportPackChoices()
        choices.container = .zip
        let plan = try await ExportPackPlanner.plan(
            meetings: [PackFixture.meeting()], choices: choices, rootName: "My/Pack: one", policy: PackFixture.policy)
        #expect(plan.outputName == "My-Pack- one.zip")
    }

    @Test func aLoneFileIsWrittenWithoutAFolder() async throws {
        var choices = ExportPackChoices()
        choices.included = [.notes]
        let plan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting()], choices: choices, policy: PackFixture.policy)
        #expect(plan.isSingleFile)
        #expect(plan.outputName == "Release planning - Notes and summary.md")
    }

    @Test func severalMeetingsGetOneFolderEachWithCollisionSuffixes() async throws {
        let meetings = [
            PackFixture.meeting(title: "Weekly sync"), PackFixture.meeting(title: "weekly sync"), PackFixture.meeting(title: "Lecture v1.2", notes: nil, chat: false),
        ]
        var choices = ExportPackChoices()
        choices.included = [.transcript, .notes]
        let plan = try await ExportPackPlanner.plan(meetings: meetings, choices: choices, policy: PackFixture.policy)
        #expect(plan.rootName == "3 meetings 2026-12-06")
        let paths = plan.files.map(\.path)
        #expect(paths.contains("Weekly sync/Transcript.md"))
        #expect(paths.contains("weekly sync (2)/Transcript.md"))
        #expect(paths.contains("Lecture v1.2/Transcript.md"))
        #expect(!paths.contains("Lecture v1.2/Notes and summary.md"))
        #expect(Set(paths).count == paths.count)
    }

    @Test func mergeMakesOneTranscriptFileOnlyWhereAllowed() async throws {
        let meetings = [PackFixture.meeting(title: "A"), PackFixture.meeting(title: "B")]
        var choices = ExportPackChoices()
        choices.included = [.transcript]
        choices.mergeTranscripts = true
        let merged = try await ExportPackPlanner.plan(meetings: meetings, choices: choices, policy: PackFixture.policy)
        #expect(merged.files.map(\.path) == ["Transcripts.md"])
        choices.transcript = ExportOptions(format: .srt)
        let split = try await ExportPackPlanner.plan(meetings: meetings, choices: choices, policy: PackFixture.policy)
        #expect(split.files.map(\.path).sorted() == ["A/Transcript.srt", "B/Transcript.srt"])
    }

    @Test func chatPicturesAreOnlyPlannedWhenIncluded() async throws {
        let root = try PackFixture.scratch()
        let pictureURL = root.appendingPathComponent("m1.jpg")
        try PackFixture.png(pictureURL)
        var meeting = PackFixture.meeting()
        let id = meeting.document.transcript.id
        meeting.chat = PackFixture.chat([(.user, "What is on this slide?"), (.assistant, "A roadmap.")], transcript: id, picture: PackPicture(url: pictureURL, label: "Slide 3"))
        var choices = ExportPackChoices()
        choices.included = [.chat]
        let without = try await ExportPackPlanner.plan(meetings: [meeting], choices: choices, policy: PackFixture.policy)
        #expect(without.files.map(\.path) == ["Release planning - Chat.md"])
        choices.chatIncludePictures = true
        let with = try await ExportPackPlanner.plan(meetings: [meeting], choices: choices, policy: PackFixture.policy)
        #expect(with.files.map(\.path).sorted() == ["Chat pictures/001 Slide 3.jpg", "Chat.md"])
    }

    @Test func combinedDeckOrdersSlidesByTime() async throws {
        let root = try PackFixture.scratch()
        let added = PackFixture.pdfDeck(root, title: "Roadmap", pages: 2, times: [0: 100, 1: 400])
        let captured = try PackFixture.imageDeck(root, origin: .captured, title: "Captured automatically", count: 3, times: true)  // 4, 66, 128
        var choices = ExportPackChoices()
        choices.included = [.slidesAdded, .slidesCaptured]
        choices.combineSlides = true
        let plan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting(decks: [added, captured])], choices: choices, policy: PackFixture.policy)
        #expect(plan.files.map(\.path) == ["Release planning - Slides.pdf"])
        guard case .slidesPDF(let decks, _) = plan.files[0].work else { Issue.record("not a deck"); return }
        let order = decks.flatMap { s in s.pages.map { "\(s.deck.title):\($0)" } }
        #expect(order == ["Captured automatically:0", "Captured automatically:1", "Roadmap:0", "Captured automatically:2", "Roadmap:1"])
    }

    @Test func pictureNamesCarryTheTimeOfCapture() async throws {
        let root = try PackFixture.scratch()
        let captured = try PackFixture.imageDeck(root, origin: .captured, title: "Captured automatically", count: 2, times: true)
        var choices = ExportPackChoices()
        choices.included = [.slidesCaptured]
        choices.capturedSlidesFormat = .images
        let plan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting(decks: [captured])], choices: choices, policy: PackFixture.policy)
        #expect(plan.files.map(\.path) == ["Slides/Slides captured/001 00-00-04.png", "Slides/Slides captured/002 00-01-06.png"])
    }

    @Test func largeDeckIsFlaggedUntilDecidedAndEachChoiceShapesTheFiles() async throws {
        let root = try PackFixture.scratch()
        let deck = try PackFixture.imageDeck(root, origin: .captured, title: "Captured automatically", count: 5)
        let meeting = PackFixture.meeting(decks: [deck])
        var choices = ExportPackChoices()
        choices.included = [.slidesCaptured]
        let policy = PackPolicy(largeDeckBytes: 100, splitPages: 2, calendar: PackFixture.calendar, now: PackFixture.now)
        let asked = try await ExportPackPlanner.plan(meetings: [meeting], choices: choices, policy: policy)
        #expect(asked.largeDeck.count == 1)
        #expect(!asked.missingFiles.isEmpty == false)
        for (choice, expected) in [
            (ExportLargeDeckChoice.reduce, 1), (.keepFull, 1), (.split, 3), (.imagesOnly, 5),
        ] {
            choices.largeDeck = choice
            let plan = try await ExportPackPlanner.plan(meetings: [meeting], choices: choices, largeDeckDecided: true, policy: policy)
            #expect(plan.largeDeck.isEmpty)
            #expect(plan.files.filter { $0.kind == .slidesPDF || $0.kind == .slidePicture }.count == expected)
        }
    }

    @Test func reduceIsOnlyOfferedWhenSomeSlidesArePictures() async throws {
        let root = try PackFixture.scratch()
        var choices = ExportPackChoices()
        choices.included = [.slidesAdded]
        let policy = PackPolicy(largeDeckBytes: 100, splitPages: 2, calendar: PackFixture.calendar, now: PackFixture.now)
        let pdf = PackFixture.pdfDeck(root, title: "Roadmap", pages: 3)
        let pdfPlan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting(decks: [pdf])], choices: choices, policy: policy)
        guard case .largeDeck(_, _, _, let pdfReducible)? = pdfPlan.largeDeck.first else {
            Issue.record("the PDF deck was not flagged as large")
            return
        }
        #expect(!pdfReducible)
        #expect(pdfPlan.files.allSatisfy { if case .slidesPDF(_, let reduce) = $0.work { !reduce } else { true } })
        let pictures = try PackFixture.imageDeck(root, origin: .added, title: "Photos", count: 5)
        let picturePlan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting(decks: [pictures])], choices: choices, policy: policy)
        guard case .largeDeck(_, _, _, let picturesReducible)? = picturePlan.largeDeck.first else {
            Issue.record("the picture deck was not flagged as large")
            return
        }
        #expect(picturesReducible)
    }

    @Test func missingSlideFilesAreReportedAndTheRestPlanned() async throws {
        let root = try PackFixture.scratch()
        let deck = try PackFixture.imageDeck(root, origin: .added, title: "Budget", count: 4, skip: [1, 2])
        var choices = ExportPackChoices()
        choices.included = [.slidesAdded]
        let plan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting(decks: [deck])], choices: choices, policy: PackFixture.policy)
        #expect(plan.missingFiles == [.missingFiles(deck: "Budget", missing: 2, of: 4, names: ["Budget, slide 2", "Budget, slide 3"])])
        #expect(plan.files.count == 1)
    }
}

// MARK: - Video (SCR-034)

@Suite struct PackVideoTests {
    private func runner(free: Int64? = nil) -> ExportPackRunner {
        ExportPackRunner(policy: PackFixture.policy, freeSpace: { _ in free })
    }
    private func videoChoices(_ container: ExportContainer = .folder, captions: Bool = false) -> ExportPackChoices {
        ExportPackChoices(included: [.video], container: container, videoCaptions: captions)
    }

    @Test func videoIsOffByDefaultAndOldChoicesStayWithoutIt() throws {
        #expect(!ExportPackChoices().included.contains(.video))
        #expect(!ExportPackItem.defaults.contains(.video))
        let old = try JSONDecoder().decode(ExportPackChoices.self, from: Data(#"{"included":["transcript","notes"]}"#.utf8))
        #expect(!old.included.contains(.video))
        #expect(!old.videoCaptions)
    }

    @Test func availabilityNamesTheReason() throws {
        let root = try PackFixture.scratch()
        let video = try PackFixture.media(root, bytes: 2_000_000)
        let some = PackFixture.meeting(media: .file(video))
        #expect(ExportPackPlanner.availability(.video, in: [some]).isAvailable)
        #expect(ExportPackPlanner.availability(.video, in: [some]).text.contains("2.0 MB"))
        let audio = PackFixture.meeting(media: .file(try PackFixture.media(root, name: "a.m4a", bytes: 100, kind: .audio)))
        #expect(ExportPackPlanner.availability(.video, in: [audio]).text.hasPrefix("Audio only"))
        #expect(ExportPackPlanner.availability(.video, in: [PackFixture.meeting(media: .missing)]).text.hasPrefix("Media missing"))
        #expect(ExportPackPlanner.availability(.video, in: [PackFixture.meeting(media: .none)]).text.hasPrefix("No recording"))
        let several = ExportPackPlanner.availability(.video, in: [some, audio, PackFixture.meeting(media: .missing)])
        #expect(several.isAvailable && several.text.hasPrefix("In 1 of 3"))
        #expect(!ExportPackPlanner.availability(.video, in: [audio, PackFixture.meeting(media: .missing)]).isAvailable)
    }

    @Test func planNamesAndSizesTheVideoAndWarnsAboutALargeZip() async throws {
        let root = try PackFixture.scratch()
        let video = try PackFixture.media(root, name: "weird/../name.MP4".replacingOccurrences(of: "/", with: "_"), bytes: 5000)
        let meeting = PackFixture.meeting(media: .file(video))
        var policy = PackFixture.policy
        policy.largeVideoBytes = 4000
        let folder = try await ExportPackPlanner.plan(meetings: [meeting], choices: videoChoices(), policy: policy)
        #expect(folder.files.map(\.path) == ["Release planning - Recording.mp4"])
        #expect(folder.isSingleFile && folder.videoBytes == 5000 && !folder.warnsLargeVideoZip)
        let zip = try await ExportPackPlanner.plan(meetings: [meeting], choices: videoChoices(.zip), policy: policy)
        #expect(zip.files.map(\.path) == ["Recording.mp4"])
        #expect(zip.warnsLargeVideoZip)
        let off = try await ExportPackPlanner.plan(meetings: [meeting], choices: ExportPackChoices(), policy: policy)
        #expect(off.files.allSatisfy { $0.kind != .video })
        // Audio only and missing media plan no video.
        let audio = PackFixture.meeting(media: .file(try PackFixture.media(root, name: "a.m4a", bytes: 10, kind: .audio)))
        let none = try await ExportPackPlanner.plan(meetings: [audio], choices: videoChoices(), policy: policy)
        #expect(none.isEmpty)
    }

    @Test func severalMeetingsKeepOneVideoEachInTheirFolder() async throws {
        let root = try PackFixture.scratch()
        let a = PackFixture.meeting(title: "Same", media: .file(try PackFixture.media(root, name: "a.mov", bytes: 100)))
        let b = PackFixture.meeting(title: "Same", media: .file(try PackFixture.media(root, name: "b.mp4", bytes: 100)))
        let c = PackFixture.meeting(title: "Third", media: .missing)
        let plan = try await ExportPackPlanner.plan(meetings: [a, b, c], choices: videoChoices(), policy: PackFixture.policy)
        #expect(plan.files.map(\.path) == ["Same/Recording.mov", "Same (2)/Recording.mp4"])
    }

    @Test func folderCopyIsByteForByteAndLeavesNothingHidden() async throws {
        let root = try PackFixture.scratch()
        let out = try PackFixture.scratch()
        let video = try PackFixture.media(root, bytes: 9_500_000)
        let meeting = PackFixture.meeting(media: .file(video))
        var choices = videoChoices(captions: true)
        choices.included.insert(.transcript)
        let plan = try await ExportPackPlanner.plan(meetings: [meeting], choices: choices, policy: PackFixture.policy)
        let result = try await runner().run(plan, into: out)
        let folder = out.appendingPathComponent("Release planning 2026-12-06")
        #expect(PackFixture.listing(folder) == ["Recording.mov", "Recording.srt", "Transcript.md"])
        #expect(try Data(contentsOf: folder.appendingPathComponent("Recording.mov")) == Data(contentsOf: video.url))
        let srt = try String(contentsOf: folder.appendingPathComponent("Recording.srt"), encoding: .utf8)
        #expect(srt.contains("-->"))
        #expect(result.savedByItem[.video] == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).filter { $0.hasPrefix(".") }.isEmpty)
    }

    @Test func aLoneVideoIsWrittenDirectlyAndNeverOverwrites() async throws {
        let root = try PackFixture.scratch()
        let out = try PackFixture.scratch()
        let meeting = PackFixture.meeting(media: .file(try PackFixture.media(root, bytes: 3000)))
        let plan = try await ExportPackPlanner.plan(meetings: [meeting], choices: videoChoices(), policy: PackFixture.policy)
        _ = try await runner().run(plan, into: out)
        let again = try await runner().run(plan, into: out)
        #expect(again.location.lastPathComponent == "Release planning - Recording (2).mov")
        #expect(PackFixture.listing(out) == ["Release planning - Recording (2).mov", "Release planning - Recording.mov"])
    }

    @Test func streamingCopyWorksWithoutCloningAcrossManyChunks() throws {
        let root = try PackFixture.scratch()
        let video = try PackFixture.media(root, bytes: 9_500_000)
        let target = root.appendingPathComponent("copy.mov")
        let seen = Counter()
        try PackVideo.copy(video, to: target, allowClone: false) { done, total in seen.add(Int(done / 1_000_000), fraction: Double(done) / Double(total)) }
        #expect(try Data(contentsOf: target) == Data(contentsOf: video.url))
        #expect(seen.lastFraction == 1)
        #expect(seen.monotonic)
    }

    @Test func zipReadsTheVideoFromTheOriginalAndStoresItIntact() async throws {
        let root = try PackFixture.scratch()
        let out = try PackFixture.scratch()
        let video = try PackFixture.media(root, bytes: 9_500_000)
        let meeting = PackFixture.meeting(media: .file(video))
        let plan = try await ExportPackPlanner.plan(meetings: [meeting], choices: videoChoices(.zip, captions: true), policy: PackFixture.policy)
        let seen = Counter()
        let result = try await runner().run(plan, into: out) { seen.add($0.step, fraction: $0.fraction) }
        #expect(result.location.lastPathComponent == "Release planning 2026-12-06.zip")
        #expect(seen.monotonic && seen.lastFraction < 1)
        let archive = try Archive(url: result.location, accessMode: .read)
        let names = archive.map(\.path).sorted()
        #expect(names == ["Release planning 2026-12-06/Recording.mov", "Release planning 2026-12-06/Recording.srt"])
        let unpacked = try PackFixture.scratch().appendingPathComponent("x.mov")
        let entry = try #require(archive["Release planning 2026-12-06/Recording.mov"])
        _ = try archive.extract(entry, to: unpacked)
        #expect(try Data(contentsOf: unpacked) == Data(contentsOf: video.url))
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).filter { $0.hasPrefix(".") }.isEmpty)
    }

    @Test func spaceIsCheckedBeforeAnythingIsWritten() async throws {
        let root = try PackFixture.scratch()
        let out = try PackFixture.scratch()
        let meeting = PackFixture.meeting(media: .file(try PackFixture.media(root, bytes: 50_000)))
        for container in [ExportContainer.folder, .zip] {
            let plan = try await ExportPackPlanner.plan(meetings: [meeting], choices: videoChoices(container), policy: PackFixture.policy)
            do {
                _ = try await runner(free: 10_000).run(plan, into: out)
                // A same-volume clone needs no room; only a zip must refuse.
                #expect(container == .folder)
            } catch let error as PackError {
                guard case .notEnoughRoom = error else { Issue.record("wrong error \(error)"); return }
                #expect(error.localizedDescription.contains("Nothing was written"))
            }
        }
        #expect(PackFixture.listing(out).filter { $0.hasPrefix(".") }.isEmpty)
    }

    @Test func cancellingWhileTheVideoIsCopiedLeavesNothingBehind() async throws {
        let root = try PackFixture.scratch()
        let out = try PackFixture.scratch()
        let meeting = PackFixture.meeting(media: .file(try PackFixture.media(root, bytes: 20_000)))
        var choices = videoChoices(.folder)
        choices.included.insert(.transcript)
        let plan = try await ExportPackPlanner.plan(meetings: [meeting], choices: choices, policy: PackFixture.policy)
        let box = TaskBox()
        let runner = runner()
        let task = Task { () -> PackResult in
            try await runner.run(plan, into: out) { if $0.item == .video { box.cancel() } }
        }
        box.set(task)
        do {
            _ = try await task.value
            Issue.record("expected cancellation")
        } catch { #expect(error is CancellationError) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
    }

    @Test func aVideoThatVanishedIsReportedNotSilentlyDropped() async throws {
        let root = try PackFixture.scratch()
        let out = try PackFixture.scratch()
        let video = try PackFixture.media(root, bytes: 2000)
        let meeting = PackFixture.meeting(media: .file(video))
        var choices = videoChoices(.zip)
        choices.included.insert(.transcript)
        let plan = try await ExportPackPlanner.plan(meetings: [meeting], choices: choices, policy: PackFixture.policy)
        try FileManager.default.removeItem(at: video.url)
        let result = try await runner().run(plan, into: out)
        #expect(result.isPartial)
        #expect(result.skipped.contains { $0.path == "Recording.mov" })
        let folderPlan = try await ExportPackPlanner.plan(meetings: [meeting], choices: videoChoices(.folder), policy: PackFixture.policy)
        do {
            _ = try await runner().run(folderPlan, into: out)
            Issue.record("expected nothingReadable")
        } catch { #expect(error as? PackError == .nothingReadable) }
    }
}

// MARK: - Writing

@Suite struct PackRunnerTests {
    private func runner(free: Int64? = nil) -> ExportPackRunner {
        ExportPackRunner(policy: PackFixture.policy, freeSpace: { _ in free })
    }

    @Test func folderPackHasTheCleanLayoutAndValidFiles() async throws {
        let root = try PackFixture.scratch()
        let out = try PackFixture.scratch()
        let meeting = PackFixture.meeting(decks: [
            try PackFixture.imageDeck(root, origin: .captured, title: "Captured automatically", count: 3),
            PackFixture.pdfDeck(root, title: "Roadmap", pages: 2),
        ])
        let plan = try await ExportPackPlanner.plan(meetings: [meeting], choices: ExportPackChoices(), policy: PackFixture.policy)
        let result = try await runner().run(plan, into: out)
        let folder = out.appendingPathComponent("Release planning 2026-12-06")
        #expect(result.location == folder)
        #expect(!result.isPartial)
        #expect(
            PackFixture.listing(folder)
                == ["Chat.md", "Notes and summary.md", "Slides/Slides added.pdf", "Slides/Slides captured.pdf", "Transcript.md"])
        #expect(PackFixture.pdfPageCount(folder.appendingPathComponent("Slides/Slides added.pdf")) == 2)
        #expect(PackFixture.pdfPageCount(folder.appendingPathComponent("Slides/Slides captured.pdf")) == 3)
        let chat = try String(contentsOf: folder.appendingPathComponent("Chat.md"), encoding: .utf8)
        #expect(chat.contains("## You"))
        #expect(chat.contains("## Claude API, claude-sonnet-4"))
        #expect(chat.contains("Sources: 12:52"))
        let notes = try String(contentsOf: folder.appendingPathComponent("Notes and summary.md"), encoding: .utf8)
        #expect(notes.contains("Summary written by Apple Intelligence"))
        #expect(result.savedByItem[.slidesCaptured] == 1)
        // Nothing hidden is left behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).filter { $0.hasPrefix(".") }.isEmpty)
        // A second export never overwrites.
        let again = try await runner().run(plan, into: out)
        #expect(again.location.lastPathComponent == "Release planning 2026-12-06 (2)")
    }

    @Test func chatOptionsHideSourcesAndTheAIName() async throws {
        let out = try PackFixture.scratch()
        var choices = ExportPackChoices()
        choices.included = [.chat]
        choices.chatShowSources = false
        choices.chatNameAI = false
        let plan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting()], choices: choices, policy: PackFixture.policy)
        let result = try await runner().run(plan, into: out)
        let text = try String(contentsOf: result.location, encoding: .utf8)
        #expect(text.contains("## Assistant"))
        #expect(!text.contains("Claude API"))
        #expect(!text.contains("Sources:"))
        #expect(result.location.lastPathComponent == "Release planning - Chat.md")
    }

    @Test func notesAndChatAsPDFDocxTextAndJSON() async throws {
        let out = try PackFixture.scratch()
        var choices = ExportPackChoices()
        choices.included = [.notes, .chat]
        choices.notesFormat = .pdf
        choices.chatFormat = .docx
        let result = try await runner().run(try await ExportPackPlanner.plan(meetings: [PackFixture.meeting()], choices: choices, policy: PackFixture.policy), into: out)
        let notes = result.location.appendingPathComponent("Notes and summary.pdf")
        #expect(PackFixture.pdfPageCount(notes) >= 1)
        let docx = result.location.appendingPathComponent("Chat.docx")
        let archive = try Archive(url: docx, accessMode: .read)
        let paths = archive.map(\.path)
        #expect(paths.contains("word/document.xml"))
        var xml = Data()
        _ = try archive.extract(try #require(archive["word/document.xml"])) { xml.append($0) }
        let text = String(decoding: xml, as: UTF8.self)
        #expect(text.contains("Ship on Thursday."))
        #expect(text.contains("Claude API"))

        choices.notesFormat = .txt
        choices.chatFormat = .json
        let out2 = try PackFixture.scratch()
        let r2 = try await runner().run(try await ExportPackPlanner.plan(meetings: [PackFixture.meeting()], choices: choices, policy: PackFixture.policy), into: out2)
        let plain = try String(contentsOf: r2.location.appendingPathComponent("Notes and summary.txt"), encoding: .utf8)
        #expect(plain.contains("- Ship on Thursday"))
        #expect(!plain.contains("**"))
        #expect(plain.contains("sign-off (https://example.com)"))
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: r2.location.appendingPathComponent("Chat.json"))) as? [String: Any]
        let messages = try #require(json?["messages"] as? [[String: Any]])
        #expect(messages.count == 2)
        #expect(messages[1]["answeredBy"] as? String == "Claude API, claude-sonnet-4")
    }

    @Test func zipHoldsTheFolderAndEveryFile() async throws {
        let root = try PackFixture.scratch()
        let out = try PackFixture.scratch()
        let deck = try PackFixture.imageDeck(root, origin: .captured, title: "Captured automatically", count: 2, times: true)
        var choices = ExportPackChoices()
        choices.container = .zip
        choices.capturedSlidesFormat = .images
        choices.included = [.transcript, .slidesCaptured]
        let plan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting(decks: [deck])], choices: choices, policy: PackFixture.policy)
        let result = try await runner().run(plan, into: out)
        #expect(result.location.lastPathComponent == "Release planning 2026-12-06.zip")
        let archive = try Archive(url: result.location, accessMode: .read)
        #expect(
            archive.map(\.path).sorted() == [
                "Release planning 2026-12-06/Slides/Slides captured/001 00-00-04.png",
                "Release planning 2026-12-06/Slides/Slides captured/002 00-01-06.png", "Release planning 2026-12-06/Transcript.md",
            ])
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path) == ["Release planning 2026-12-06.zip"])
    }

    @Test func severalMeetingsAndAMergedTranscript() async throws {
        let out = try PackFixture.scratch()
        let early = PackFixture.meeting(title: "Kickoff", date: PackFixture.now.addingTimeInterval(-86_400))
        let late = PackFixture.meeting(title: "Review")
        var choices = ExportPackChoices()
        choices.included = [.transcript, .notes]
        choices.mergeTranscripts = true
        let result = try await runner().run(
            try await ExportPackPlanner.plan(meetings: [late, early], choices: choices, policy: PackFixture.policy), into: out)
        #expect(PackFixture.listing(result.location) == ["Kickoff/Notes and summary.md", "Review/Notes and summary.md", "Transcripts.md"].sorted())
        let merged = try String(contentsOf: result.location.appendingPathComponent("Transcripts.md"), encoding: .utf8)
        #expect(merged.contains("---"))
    }

    @Test func slidePicturesFromAPDFDeckAreRendered() async throws {
        let root = try PackFixture.scratch()
        let out = try PackFixture.scratch()
        var choices = ExportPackChoices()
        choices.included = [.slidesAdded]
        choices.addedSlidesFormat = .images
        let deck = PackFixture.pdfDeck(root, title: "Roadmap", pages: 2)
        let plan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting(decks: [deck])], choices: choices, policy: PackFixture.policy)
        let result = try await runner().run(plan, into: out)
        let files = PackFixture.listing(result.location)
        #expect(files == ["Slides/Slides added/001 Roadmap p1.png", "Slides/Slides added/002 Roadmap p2.png"])
        let source = CGImageSourceCreateWithURL(result.location.appendingPathComponent(files[0]) as CFURL, nil)
        #expect(source != nil && CGImageSourceGetCount(source!) == 1)
    }

    @Test func largeDeckSplitAndReduceProduceValidPDFs() async throws {
        let root = try PackFixture.scratch()
        let deck = try PackFixture.imageDeck(root, origin: .captured, title: "Captured automatically", count: 5)
        var choices = ExportPackChoices()
        choices.included = [.slidesCaptured]
        choices.largeDeck = .split
        let policy = PackPolicy(largeDeckBytes: 100, splitPages: 2, calendar: PackFixture.calendar, now: PackFixture.now)
        let out = try PackFixture.scratch()
        let plan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting(decks: [deck])], choices: choices, largeDeckDecided: true, policy: policy)
        let result = try await ExportPackRunner(policy: policy, freeSpace: { _ in nil }).run(plan, into: out)
        let counts = PackFixture.listing(result.location).map { PackFixture.pdfPageCount(result.location.appendingPathComponent($0)) }
        #expect(counts == [2, 2, 1])

        choices.largeDeck = .reduce
        let out2 = try PackFixture.scratch()
        let reduced = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting(decks: [deck])], choices: choices, largeDeckDecided: true, policy: policy)
        let r2 = try await ExportPackRunner(policy: policy, freeSpace: { _ in nil }).run(reduced, into: out2)
        #expect(PackFixture.pdfPageCount(r2.location.appendingPathComponent("Slides captured.pdf")) == 5 || PackFixture.pdfPageCount(r2.location) == 5)
    }

    @Test func missingFilesGiveAPartialResultNotAnError() async throws {
        let root = try PackFixture.scratch()
        let out = try PackFixture.scratch()
        let deck = try PackFixture.imageDeck(root, origin: .added, title: "Budget", count: 4, skip: [1])
        var choices = ExportPackChoices()
        choices.included = [.transcript, .slidesAdded]
        let plan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting(decks: [deck])], choices: choices, policy: PackFixture.policy)
        // A page that vanishes between the plan and the write is skipped too.
        try FileManager.default.removeItem(at: deck.pictureURL(3))
        let result = try await runner().run(plan, into: out)
        #expect(result.isPartial)
        #expect(result.files.count == 2)
        #expect(PackFixture.pdfPageCount(result.location.appendingPathComponent("Slides/Slides added.pdf")) == 2)
        #expect(result.skipped.contains { $0.path == "Budget" })
    }

    @Test func aPDFPageKeepsItsCropBox() async throws {
        let root = try PackFixture.scratch()
        let out = try PackFixture.scratch()
        let file = root.appendingPathComponent("cropped.pdf")
        var media = CGRect(x: 0, y: 0, width: 300, height: 200)
        let context = try #require(CGContext(file as CFURL, mediaBox: &media, nil))
        var crop = CGRect(x: 50, y: 40, width: 100, height: 80)
        let info = [kCGPDFContextCropBox: Data(bytes: &crop, count: MemoryLayout<CGRect>.size)] as CFDictionary
        context.beginPDFPage(info)
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(media)
        context.endPDFPage()
        context.closePDF()
        let deck = PackDeck(origin: .added, title: "Cropped", kind: .pdf, location: file, pageCount: 1, times: [:])
        var choices = ExportPackChoices()
        choices.included = [.slidesAdded]
        let plan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting(decks: [deck])], choices: choices, policy: PackFixture.policy)
        let result = try await runner().run(plan, into: out)
        let pdf = try #require(CGPDFDocument(result.location as CFURL))
        let page = try #require(pdf.page(at: 1))
        let size = page.getBoxRect(.mediaBox).size
        #expect(size == CGSize(width: 100, height: 80))
    }

    @Test func everyPageUnreadableMakesNoEmptyFileOrFolder() async throws {
        let root = try PackFixture.scratch()
        let out = try PackFixture.scratch()
        let deck = try PackFixture.imageDeck(root, origin: .added, title: "Budget", count: 2)
        var choices = ExportPackChoices()
        choices.included = [.slidesAdded]
        let plan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting(decks: [deck])], choices: choices, policy: PackFixture.policy)
        for page in 0..<2 { try FileManager.default.removeItem(at: deck.pictureURL(page)) }
        do {
            _ = try await runner().run(plan, into: out)
            Issue.record("expected a failure")
        } catch { #expect(error as? PackError == .nothingReadable) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
    }

    @Test func staleStagingFromACrashedRunIsSweptButARecentOneIsKept() async throws {
        let out = try PackFixture.scratch()
        let fm = FileManager.default
        let stale = out.appendingPathComponent(".Earmark export OLD", isDirectory: true)
        let staleZip = out.appendingPathComponent(".Earmark export OLD.zip")
        let recent = out.appendingPathComponent(".Earmark export NEW", isDirectory: true)
        let mine = out.appendingPathComponent("Keep me", isDirectory: true)
        for url in [stale, recent, mine] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
        try Data([1]).write(to: staleZip)
        let old = PackFixture.now.addingTimeInterval(-2 * 24 * 3600)
        for url in [stale, staleZip] { try fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path) }
        try fm.setAttributes([.modificationDate: PackFixture.now], ofItemAtPath: recent.path)
        let plan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting()], choices: ExportPackChoices(), policy: PackFixture.policy)
        _ = try await runner().run(plan, into: out)
        #expect(!fm.fileExists(atPath: stale.path) && !fm.fileExists(atPath: staleZip.path))
        #expect(fm.fileExists(atPath: recent.path) && fm.fileExists(atPath: mine.path))
    }

    @Test func aMissingChatPictureIsNotNamedInTheChat() async throws {
        let root = try PackFixture.scratch()
        let out = try PackFixture.scratch()
        let pictureURL = root.appendingPathComponent("gone.jpg")
        try PackFixture.png(pictureURL)
        var meeting = PackFixture.meeting()
        let id = meeting.document.transcript.id
        meeting.chat = PackFixture.chat([(.user, "What is on this slide?"), (.assistant, "A roadmap.")], transcript: id, picture: PackPicture(url: pictureURL, label: "Slide 3"))
        var choices = ExportPackChoices()
        choices.included = [.chat]
        choices.chatIncludePictures = true
        let plan = try await ExportPackPlanner.plan(meetings: [meeting], choices: choices, policy: PackFixture.policy)
        try FileManager.default.removeItem(at: pictureURL)
        let result = try await runner().run(plan, into: out)
        let chat = try String(contentsOf: result.location.appendingPathComponent("Chat.md"), encoding: .utf8)
        #expect(!chat.contains("Slide 3"))
        #expect(!result.files.contains { $0.hasPrefix("Chat pictures") })
    }

    @Test func notEnoughRoomWritesNothing() async throws {
        let out = try PackFixture.scratch()
        let plan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting()], choices: ExportPackChoices(), policy: PackFixture.policy)
        do {
            _ = try await runner(free: 10).run(plan, into: out)
            Issue.record("expected a failure")
        } catch let error as PackError {
            guard case .notEnoughRoom(_, let available, _) = error else { Issue.record("wrong error \(error)"); return }
            #expect(available == 10)
            #expect(error.localizedDescription.contains("Nothing was written"))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
    }

    @Test func nothingChosenIsAnError() async throws {
        var choices = ExportPackChoices()
        choices.included = []
        let plan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting()], choices: choices, policy: PackFixture.policy)
        #expect(plan.isEmpty)
        do {
            _ = try await runner().run(plan, into: try PackFixture.scratch())
            Issue.record("expected a failure")
        } catch { #expect(error as? PackError == .nothingToExport) }
    }

    @Test func cancellingLeavesNothingBehind() async throws {
        let root = try PackFixture.scratch()
        let out = try PackFixture.scratch()
        let deck = try PackFixture.imageDeck(root, origin: .captured, title: "Captured automatically", count: 6)
        let plan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting(decks: [deck])], choices: ExportPackChoices(), policy: PackFixture.policy)
        let box = TaskBox()
        let runner = runner()
        let steps = Counter()
        let task = Task { () -> PackResult in
            try await runner.run(plan, into: out) { progress in
                steps.add(progress.step)
                if progress.step == 3 { box.cancel() }
            }
        }
        box.set(task)
        do {
            _ = try await task.value
            Issue.record("expected cancellation")
        } catch { #expect(error is CancellationError) }
        #expect(steps.maxStep <= 4)
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
    }

    @Test func progressReportsEveryStepAndEndsBelowOne() async throws {
        let out = try PackFixture.scratch()
        let plan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting()], choices: ExportPackChoices(), policy: PackFixture.policy)
        let seen = Counter()
        _ = try await runner().run(plan, into: out) { seen.add($0.step, fraction: $0.fraction) }
        #expect(seen.maxStep == plan.files.count)
        #expect(seen.lastFraction < 1)
        #expect(seen.monotonic)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [Int] = []
    private var fractions: [Double] = []
    func add(_ step: Int, fraction: Double = 0) { lock.lock(); steps.append(step); fractions.append(fraction); lock.unlock() }
    var maxStep: Int { lock.lock(); defer { lock.unlock() }; return steps.max() ?? 0 }
    var lastFraction: Double { lock.lock(); defer { lock.unlock() }; return fractions.last ?? 0 }
    var monotonic: Bool { lock.lock(); defer { lock.unlock() }; return zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 } }
}

@Suite struct PackSizeTests {
    @Test func sizesReadNaturally() {
        #expect(PackSize.text(900) == "900 bytes")
        #expect(PackSize.text(86_000) == "86 KB")
        #expect(PackSize.text(6_400) == "6.4 KB")
        #expect(PackSize.text(38_000_000) == "38 MB")
        #expect(PackSize.text(1_800_000_000) == "1.8 GB")
    }
}

@Suite struct PackTreeTests {
    @Test func treeShowsRootFoldersAndFoldsLongRuns() async throws {
        let root = try PackFixture.scratch()
        let deck = try PackFixture.imageDeck(root, origin: .captured, title: "Captured automatically", count: 12, times: true)
        var choices = ExportPackChoices()
        choices.included = [.transcript, .slidesCaptured]
        choices.capturedSlidesFormat = .images
        let plan = try await ExportPackPlanner.plan(meetings: [PackFixture.meeting(decks: [deck])], choices: choices, policy: PackFixture.policy)
        let rows = plan.treeRows()
        #expect(rows.first?.name == "Release planning 2026-12-06")
        #expect(rows.first?.isRoot == true)
        #expect(rows.map(\.name).prefix(4) == ["Release planning 2026-12-06", "Transcript.md", "Slides", "Slides captured"])
        #expect(rows.last?.isSummary == true)
        #expect(rows.last?.name == "10 more files")
        #expect(rows.first?.bytes == plan.estimatedBytes)
    }
}
