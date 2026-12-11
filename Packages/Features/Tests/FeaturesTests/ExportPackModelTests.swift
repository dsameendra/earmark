import AppCore
import CoreGraphics
import DesignSystem
import Export
import FeatureSupport
import FeatureWorkspace
import Foundation
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers

@testable import FeatureEditor

private enum PackModelFixture {
    static let now = Date(timeIntervalSince1970: 1_796_572_800)
    static var policy: PackPolicy {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return PackPolicy(calendar: calendar, now: now)
    }

    static func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PackModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func png(_ url: URL, shade: CGFloat = 0.5) throws {
        let context = CGContext(
            data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: shade, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
    }

    /// A file standing in for a recording (the model only plans and copies it).
    static func media(_ root: URL, kind: PackMedia.Kind = .video, bytes: Int = 40_000) throws -> PackMedia {
        let url = root.appendingPathComponent(kind == .video ? "call.mov" : "call.m4a")
        try Data(count: bytes).write(to: url)
        return PackMedia(kind: kind, url: url, bytes: Int64(bytes))
    }

    static func deck(_ root: URL, origin: PackSlideOrigin, title: String, count: Int) throws -> PackDeck {
        let id = AttachmentID()
        let folder = root.appendingPathComponent(id.rawValue.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<count { try png(folder.appendingPathComponent(String(format: "%04d.png", index + 1)), shade: CGFloat(index % 9) / 10) }
        return PackDeck(id: id, origin: origin, title: title, kind: .images, location: folder, pageCount: count)
    }

    static func meeting(
        title: String = "Release planning", notes: String? = "# Decisions\n\n- Ship on Thursday", decks: [PackDeck] = [], media: PackMediaStatus = .none
    ) -> PackMeeting {
        let speakers = [Speaker(name: "Priya", colorHex: "#1E88E5"), Speaker(name: "Sam", colorHex: "#E53935")]
        let transcript = Transcript(title: title, source: .meeting, duration: 2820, speakers: speakers, createdAt: now)
        let segments = [
            Segment(start: 0, end: 4, text: "Welcome everyone.", speakerID: speakers[0].id),
            Segment(start: 5, end: 9, text: "Let us start with the release.", speakerID: speakers[1].id),
        ]
        let id = transcript.id
        let chat = [
            PackChatMessage(message: ChatMessage(transcriptID: id, role: .user, text: "What did we decide?", createdAt: now)),
            PackChatMessage(
                message: ChatMessage(transcriptID: id, role: .assistant, text: "Ship on Thursday.", sources: [ChatSource(kind: .transcript, label: "00:04", time: 4)], createdAt: now),
                answeredBy: "Claude API · Sonnet 5.5"),
        ]
        return PackMeeting(
            document: TranscriptDocument(transcript: transcript, segments: segments), date: now, notes: notes, notesUpdatedAt: now,
            summaryBy: notes == nil ? nil : "Apple Intelligence · on this Mac", chat: chat, decks: decks, media: media)
    }

    @MainActor static func model(
        _ meetings: [PackMeeting], settings: (any SettingsStore)? = InMemorySettingsStore(), destination: URL? = nil,
        freeSpace: Int64? = nil, policy: PackPolicy = PackModelFixture.policy, onChoose: @escaping @MainActor () -> Void = {}
    ) -> ExportPackModel {
        ExportPackModel(
            transcriptIDs: meetings.map { $0.document.transcript.id }, settings: settings, policy: policy,
            runner: ExportPackRunner(policy: policy, freeSpace: { _ in freeSpace }),
            load: { meetings },
            chooseFolder: {
                onChoose()
                return destination
            },
            reveal: { _ in })
    }
}

@Suite @MainActor struct ExportPackModelTests {
    @Test func theExportSheetKeepsItsMeetingsRecordingsFromBeingMovedOrCleanedUp() async throws {
        let gate = MediaMaintenanceGate()
        let meeting = PackModelFixture.meeting(notes: nil)
        var model: ExportPackModel? = ExportPackModel(
            transcriptIDs: [meeting.document.transcript.id], settings: nil, mediaGate: gate, load: { [meeting] }, reveal: { _ in })
        await model?.start()
        #expect(gate.exportingTranscripts == [meeting.document.transcript.id])
        model = nil
        #expect(gate.exportingTranscripts.isEmpty, "closing the sheet releases them")
    }

    @Test func unavailableItemsAreDisabledWithAReasonAndLeftOut() async throws {
        let model = PackModelFixture.model([PackModelFixture.meeting(notes: nil)])
        await model.start()
        #expect(model.availability[.notes]?.isAvailable == false)
        #expect(model.availability[.notes]?.text.contains("No notes") == true)
        model.set(.notes, included: true)
        #expect(!model.isIncluded(.notes))
        #expect(model.plan?.files.map(\.path).contains { $0.contains("Notes") } == false)
        #expect(model.plan?.files.isEmpty == false)
    }

    // MARK: Video (SCR-034)

    @Test func videoIsListedButOffByDefaultAndInNoDefaultPlan() async throws {
        let root = try PackModelFixture.scratch()
        let model = PackModelFixture.model([PackModelFixture.meeting(media: .file(try PackModelFixture.media(root)))])
        await model.start()
        #expect(model.availability[.video]?.isAvailable == true)
        #expect(!model.isIncluded(.video))
        #expect(model.plan?.files.contains { $0.kind == .video } == false)
        model.set(.video, included: true)
        await model.refreshPlan()
        #expect(model.plan?.files.contains { $0.kind == .video } == true)
        #expect(model.summaryLine.contains("files"))
    }

    @Test func videoOnlyPresetSelectsOnlyTheVideoAndMeetingPackPutsItBackOff() async throws {
        let root = try PackModelFixture.scratch()
        let model = PackModelFixture.model([PackModelFixture.meeting(media: .file(try PackModelFixture.media(root)))])
        await model.start()
        model.choices.container = .zip
        model.apply(.videoOnly)
        await model.refreshPlan()
        #expect(model.choices.included == [.video])
        #expect(model.choices.container == .folder)
        #expect(model.plan?.files.map(\.kind) == [.video])
        #expect(model.plan?.isSingleFile == true)
        model.apply(.meetingPack)
        #expect(!model.choices.included.contains(.video))
        #expect(model.choices.included.contains(.transcript))
    }

    @Test func videoIsDisabledWithTheRightReasonAndVideoOnlyFollows() async throws {
        let root = try PackModelFixture.scratch()
        let cases: [(PackMediaStatus, String)] = [
            (.none, "No recording"), (.missing, "Media missing"),
            (.file(try PackModelFixture.media(root, kind: .audio)), "Audio only"),
        ]
        for (media, prefix) in cases {
            let model = PackModelFixture.model([PackModelFixture.meeting(media: media)])
            await model.start()
            #expect(model.availability[.video]?.isAvailable == false)
            #expect(model.availability[.video]?.text.hasPrefix(prefix) == true)
            #expect(model.unavailableReason(.videoOnly)?.hasPrefix(prefix) == true)
            model.set(.video, included: true)
            #expect(!model.isIncluded(.video))
            model.apply(.videoOnly)
            #expect(model.choices.included == ExportPackItem.defaults)
            #expect(model.unavailableReason(.meetingPack) == nil)
        }
    }

    @Test func aLargeVideoInAZipWarnsButNotInAFolder() async throws {
        let root = try PackModelFixture.scratch()
        var policy = PackModelFixture.policy
        policy.largeVideoBytes = 1000
        let model = PackModelFixture.model([PackModelFixture.meeting(media: .file(try PackModelFixture.media(root)))], policy: policy)
        await model.start()
        model.apply(.videoOnly)
        await model.refreshPlan()
        #expect(model.videoWarning == nil)
        model.choices.container = .zip
        await model.refreshPlan()
        #expect(model.videoWarning?.contains("40 KB") == true)
    }

    @Test func videoIsNeverRememberedAndExportsTheCopy() async throws {
        let root = try PackModelFixture.scratch()
        let out = try PackModelFixture.scratch()
        let settings = InMemorySettingsStore()
        let video = try PackModelFixture.media(root)
        let model = PackModelFixture.model([PackModelFixture.meeting(media: .file(video))], settings: settings, destination: out)
        await model.start()
        model.apply(.videoOnly)
        await model.refreshPlan()
        model.export()
        await model.waitUntilDone()
        #expect(model.phase == .finished)
        let saved = try FileManager.default.contentsOfDirectory(atPath: out.path)
        #expect(saved == ["Release planning - Recording.mov"])
        let stored = await settings.value(for: SettingsKey.exportPackChoices, as: ExportPackChoices.self)
        #expect(stored?.included.contains(.video) == false)
        let next = PackModelFixture.model([PackModelFixture.meeting(media: .file(video))], settings: settings)
        await next.start()
        #expect(!next.isIncluded(.video))
    }

    @Test func choosingFewerItemsShrinksThePlanAndTheSummary() async throws {
        let model = PackModelFixture.model([PackModelFixture.meeting()])
        await model.start()
        #expect(model.plan?.files.count == 3)
        model.set(.chat, included: false)
        model.set(.notes, included: false)
        await model.refreshPlan()
        #expect(model.plan?.files.count == 1)
        #expect(model.summaryLine.hasPrefix("1 file, about"))
        model.set(.transcript, included: false)
        await model.refreshPlan()
        #expect(!model.canExport)
        #expect(model.summaryLine == "Nothing to export")
    }

    @Test func exportWritesTheFolderAndRemembersTheChoices() async throws {
        let out = try PackModelFixture.scratch()
        let settings = InMemorySettingsStore()
        let model = PackModelFixture.model([PackModelFixture.meeting()], settings: settings, destination: out)
        await model.start()
        model.choices.notesFormat = .txt
        model.choices.included.remove(.chat)
        model.choices.container = .zip
        model.nameOverride = "My private name"
        await model.refreshPlan()
        model.export()
        await model.waitUntilDone()
        #expect(model.phase == .finished)
        #expect(model.result?.location.lastPathComponent == "My private name.zip")
        #expect(FileManager.default.fileExists(atPath: out.appendingPathComponent("My private name.zip").path))
        let saved = await settings.value(for: SettingsKey.exportPackChoices, as: ExportPackChoices.self)
        #expect(saved?.notesFormat == .txt)
        #expect(saved?.container == .zip)
        #expect(saved?.included.contains(.chat) == false)

        // A new sheet opens the way it was left, but the name starts empty again.
        let next = PackModelFixture.model([PackModelFixture.meeting()], settings: settings)
        await next.start()
        #expect(next.choices.notesFormat == .txt)
        #expect(next.choices.container == .zip)
        #expect(next.nameOverride.isEmpty)
        #expect(next.chatSelection == nil)
    }

    @Test func rememberOffStoresNothingAndStartsFromDefaults() async throws {
        let out = try PackModelFixture.scratch()
        let settings = InMemorySettingsStore()
        await settings.set(ExportPackChoices(notesFormat: .pdf), for: SettingsKey.exportPackChoices)
        await settings.set(false, for: SettingsKey.exportPackRemember)
        let model = PackModelFixture.model([PackModelFixture.meeting()], settings: settings, destination: out)
        await model.start()
        #expect(model.choices.notesFormat == .markdown)
        model.choices.notesFormat = .docx
        model.export()
        await model.waitUntilDone()
        let saved = await settings.value(for: SettingsKey.exportPackChoices, as: ExportPackChoices.self)
        #expect(saved?.notesFormat == .pdf)
    }

    @Test func theEditorsViewBecomesTheTranscriptOptions() async throws {
        let model = PackModelFixture.model([PackModelFixture.meeting()])
        var view = ExportOptions(format: .txt, timestamps: .none, includeSpeakers: false)
        view.paragraphGrouping = true
        model.adoptViewOptions(view)
        await model.start()
        #expect(model.choices.transcript.includeSpeakers == false)
        #expect(model.choices.transcript.timestamps == TimestampStyle.none)
        #expect(model.choices.transcript.format == .markdown)
    }

    @Test func aLargeDeckAsksFirstThenWritesWhatWasChosen() async throws {
        let root = try PackModelFixture.scratch()
        let out = try PackModelFixture.scratch()
        let deck = try PackModelFixture.deck(root, origin: .captured, title: "Captured automatically", count: 5)
        var policy = PackModelFixture.policy
        policy.largeDeckBytes = 100
        policy.splitPages = 2
        let model = PackModelFixture.model([PackModelFixture.meeting(decks: [deck])], destination: out, policy: policy)
        await model.start()
        model.choices.included = [.slidesCaptured]
        await model.refreshPlan()
        model.export()
        #expect(model.phase == .largeDeck)
        model.chooseLargeDeck(.split)
        // chooseLargeDeck replans, then exports.
        while model.phase == .largeDeck || model.phase == .choosing { await Task.yield() }
        await model.waitUntilDone()
        #expect(model.phase == .finished)
        #expect(model.result?.files.count == 3)
    }

    @Test func missingFilesAskThenExportTheRest() async throws {
        let root = try PackModelFixture.scratch()
        let out = try PackModelFixture.scratch()
        let deck = try PackModelFixture.deck(root, origin: .added, title: "Budget", count: 3)
        try FileManager.default.removeItem(at: deck.location.appendingPathComponent("0002.png"))
        let model = PackModelFixture.model([PackModelFixture.meeting(decks: [deck])], destination: out)
        await model.start()
        model.choices.included = [.slidesAdded]
        await model.refreshPlan()
        model.export()
        #expect(model.phase == .missingFiles)
        model.acceptMissingFiles()
        await model.waitUntilDone()
        #expect(model.phase == .finished)
        #expect(model.result?.isPartial == true)
    }

    @Test func cancellingLeavesNothingAndSaysSo() async throws {
        let out = try PackModelFixture.scratch()
        var box: ExportPackModel?
        let model = PackModelFixture.model([PackModelFixture.meeting()], destination: out, onChoose: { box?.cancel() })
        box = model
        await model.start()
        model.export()
        await model.waitUntilDone()
        #expect(model.phase == .choosing)
        #expect(model.statusMessage == "Export cancelled. Nothing was saved.")
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
    }

    @Test func notEnoughRoomFailsPlainlyAndTryAgainReturns() async throws {
        let out = try PackModelFixture.scratch()
        let model = PackModelFixture.model([PackModelFixture.meeting()], destination: out, freeSpace: 10)
        await model.start()
        model.export()
        await model.waitUntilDone()
        guard case .failed(let message) = model.phase else { Issue.record("expected a failure"); return }
        #expect(message.contains("Not enough room"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)
        model.backToChoices()
        #expect(model.phase == .choosing)
    }

    @Test func severalMeetingsDisableMergeForSubtitlesWithAReason() async throws {
        let model = PackModelFixture.model([PackModelFixture.meeting(title: "A"), PackModelFixture.meeting(title: "B")])
        await model.start()
        #expect(model.title == "Export 2 meetings")
        #expect(model.mergeUnavailableReason == nil)
        model.choices.mergeTranscripts = true
        await model.refreshPlan()
        #expect(model.plan?.files.contains { $0.path == "Transcripts.md" } == true)
        model.choices.transcript.format = .srt
        await model.refreshPlan()
        #expect(model.mergeUnavailableReason?.contains("Markdown and plain text") == true)
        #expect(model.choices.mergeTranscripts == false)
    }

    @Test func chatSelectionLimitsTheChatFile() async throws {
        let out = try PackModelFixture.scratch()
        let meeting = PackModelFixture.meeting()
        let model = PackModelFixture.model([meeting], destination: out)
        await model.start()
        model.choices.included = [.chat]
        model.chatSelection = [meeting.chat[1].message.id]
        await model.refreshPlan()
        model.export()
        await model.waitUntilDone()
        let text = try String(contentsOf: try #require(model.result?.location), encoding: .utf8)
        #expect(text.contains("Ship on Thursday."))
        #expect(!text.contains("What did we decide?"))
        #expect(text.contains("Claude API · Sonnet 5.5"))
    }
}

// MARK: - Gathering from the repositories

private typealias PackAttachment = AppCore.Attachment

private struct StubFiles: AttachmentFileManaging {
    let root: URL
    func attach(_ urls: [URL], role: PackAttachment.Role, to transcript: TranscriptID) async throws -> [PackAttachment] { [] }
    func location(of attachment: PackAttachment) async -> URL { root.appendingPathComponent(attachment.relativePath) }
    func remove(_ attachment: PackAttachment) async throws {}
}

@Suite @MainActor struct ExportPackSourceTests {
    @Test func decksAreClassifiedAndProvenanceIsRead() async throws {
        let root = try PackModelFixture.scratch()
        let transcript = Transcript(title: "Sync", source: .meeting, duration: 60)
        let services = AppServices.preview(transcripts: [transcript])
        var workspace = WorkspaceServices.inMemory(files: StubFiles(root: root))
        let id = transcript.id
        try await workspace.notes.save(TranscriptNotes(transcriptID: id, markdown: "Notes", summarizedAt: Date()))
        let reply = ChatMessage(transcriptID: id, role: .assistant, text: "Hi")
        try await workspace.chat.save(reply)
        for (title, role) in [("Captured automatically", PackAttachment.Role.slides), ("Roadmap", .slides), ("Handout", .reference)] {
            try await workspace.attachments.save(PackAttachment(transcriptID: id, role: role, kind: .pdf, title: title, relativePath: "\(title).pdf", pageCount: 2))
        }
        try await workspace.attachments.save(
            PackAttachment(transcriptID: id, role: .slides, kind: .pdf, title: "Gone", relativePath: "gone.pdf", pageCount: 1, deletedAt: Date()))
        var withRoutes = services
        workspace.files = StubFiles(root: root)
        withRoutes.workspace = workspace
        let provenance = AIProvenance(store: withRoutes.settings)
        await provenance.summaryWritten(by: AIRoute(provider: .claudeAPI, model: "claude-sonnet-5-5"), replacing: NotesVersionID(), in: id)
        await provenance.answered(reply.id, by: .apple, in: id)

        let meetings = await ExportPackSource.load([id], services: withRoutes)
        let meeting = try #require(meetings.first)
        #expect(meeting.decks.filter { $0.origin == .captured }.map(\.title) == ["Captured automatically"])
        #expect(Set(meeting.decks.filter { $0.origin == .added }.map(\.title)) == ["Roadmap", "Handout"])
        #expect(!meeting.decks.contains { $0.title == "Gone" })
        #expect(meeting.summaryBy == "Claude API · Sonnet 5.5")
        #expect(meeting.chat.first?.answeredBy == "Apple Intelligence")
        #expect(meeting.notes == "Notes")
    }
}

// MARK: - Offscreen render, for review against the mock-ups (written only when EARMARK_RENDER_DIR is set)

@Suite @MainActor struct ExportPackSheetPictureTests {
    private func render<V: View>(_ view: V, size: CGSize, dark: Bool, to name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["EARMARK_RENDER_DIR"] else { return }
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(DSColor.paper))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: directory).appending(path: "\(name)-\(dark ? "dark" : "light").png"))
    }

    @Test("the export sheet renders in each state")
    func rendersTheStates() async throws {
        let root = try PackModelFixture.scratch()
        let added = try PackModelFixture.deck(root, origin: .added, title: "Roadmap", count: 8)
        let captured = try PackModelFixture.deck(root, origin: .captured, title: "Captured automatically", count: 42)
        for dark in [false, true] {
            let model = PackModelFixture.model([PackModelFixture.meeting(decks: [added, captured])])
            await model.start()
            try render(ExportPackSheet(model: model) {}, size: CGSize(width: 640, height: 900), dark: dark, to: "export-choose")

            let bare = PackModelFixture.model([PackModelFixture.meeting(title: "Sinhala lecture 4", notes: nil)])
            await bare.start()
            try render(ExportPackSheet(model: bare) {}, size: CGSize(width: 640, height: 900), dark: dark, to: "export-unavailable")

            let several = PackModelFixture.model([
                PackModelFixture.meeting(title: "Release planning", decks: [captured]), PackModelFixture.meeting(title: "Customer call, Acme"),
                PackModelFixture.meeting(title: "Sinhala lecture 4", notes: nil),
            ])
            await several.start()
            several.choices.container = .zip
            await several.refreshPlan()
            try render(ExportPackSheet(model: several) {}, size: CGSize(width: 640, height: 900), dark: dark, to: "export-several")

            let big = PackMedia(kind: .video, url: root.appendingPathComponent("lecture.mov"), bytes: 3_400_000_000)
            let withVideo = PackModelFixture.model([PackModelFixture.meeting(decks: [added], media: .file(big))])
            await withVideo.start()
            withVideo.set(.video, included: true)
            withVideo.choices.videoCaptions = true
            withVideo.choices.container = .zip
            await withVideo.refreshPlan()
            try render(ExportPackSheet(model: withVideo) {}, size: CGSize(width: 640, height: 900), dark: dark, to: "export-video-zip")

            let audio = PackModelFixture.model([
                PackModelFixture.meeting(media: .file(PackMedia(kind: .audio, url: root.appendingPathComponent("a.m4a"), bytes: 900_000)))
            ])
            await audio.start()
            try render(ExportPackSheet(model: audio) {}, size: CGSize(width: 640, height: 900), dark: dark, to: "export-video-audio-only")
        }
        #expect(true)
    }
}
