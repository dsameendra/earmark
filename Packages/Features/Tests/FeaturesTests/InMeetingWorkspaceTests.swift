import AppCore
@testable import FeatureMeetings
import FeatureSupport
import FeatureWorkspace
import Foundation
import Testing
import os

/// Answers only when released, so a page can be left while the answer is still being written.
private final class HeldIntelligence: IntelligenceServicing {
    private let base = ScriptedIntelligence()
    private let waiting = OSAllocatedUnfairLock<[AsyncThrowingStream<ChatEvent, any Error>.Continuation]>(initialState: [])
    var asked: Int { waiting.withLock { $0.count } }
    func release(_ index: Int, _ text: String, sources: [ChatSource] = []) {
        let continuation = waiting.withLock { $0[index] }
        continuation.yield(.finished(text: text, sources: sources, upTo: 40))
        continuation.finish()
    }
    func route(for purpose: IntelligencePurpose) async -> AIRoute { .apple }
    func availability(for purpose: IntelligencePurpose) async -> IntelligenceAvailability { .available }
    func supports(language: LanguageCode?, for purpose: IntelligencePurpose) async -> Bool { true }
    func estimate(_ request: SummaryRequest) async -> AIEstimate? { nil }
    func summarize(_ request: SummaryRequest) -> AsyncThrowingStream<SummaryEvent, any Error> { base.summarize(request) }
    func summarize(attachment: AppCore.Attachment) -> AsyncThrowingStream<SummaryEvent, any Error> { base.summarize(attachment: attachment) }
    func answer(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream<ChatEvent, any Error>.makeStream()
        waiting.withLock { $0.append(continuation) }
        return stream
    }
}

private struct SlideFiles: AppCore.AttachmentFileManaging {
    let repository: any AttachmentRepository
    func appendImage(_ png: Data, to deck: AttachmentID?, title: String, transcript: TranscriptID) async throws -> AppCore.Attachment {
        var saved =
            try await repository.attachments(for: transcript).first { $0.id == deck }
            ?? AppCore.Attachment(
                transcriptID: transcript, role: .slides, kind: .images, title: title, relativePath: "captured", pageCount: 0)
        saved.pageCount += 1
        try await repository.save(saved)
        return saved
    }
    func attach(_ urls: [URL], role: AppCore.Attachment.Role, to transcript: TranscriptID) async throws -> [AppCore.Attachment] {
        let deck = AppCore.Attachment(
            transcriptID: transcript, role: role, kind: .pdf, title: urls[0].deletingPathExtension().lastPathComponent,
            relativePath: urls[0].lastPathComponent, pageCount: 3)
        try await repository.save(deck)
        return [deck]
    }
    func location(of attachment: AppCore.Attachment) async -> URL { URL(fileURLWithPath: "/tmp/\(attachment.relativePath)") }
    func remove(_ attachment: AppCore.Attachment) async throws { try await repository.softDelete(attachment.id) }
}

private final class DraftCapture: MeetingCapturing {
    private let videoBus = Broadcaster<MeetingVideoState>()
    let videoChoices = OSAllocatedUnfairLock<[Bool]>(initialState: [])
    func videoStates() -> AsyncStream<MeetingVideoState> { videoBus.stream(initial: .off) }
    let frame = OSAllocatedUnfairLock<Data?>(initialState: nil)
    func videoFrame() async -> Data? { frame.withLock { $0 } }
    func report(_ state: MeetingVideoState) { videoBus.send(state) }
    func setVideo(_ on: Bool) async {
        videoChoices.withLock { $0.append(on) }
        videoBus.send(on ? .recording : .windowClosed)
    }
    private let bus = Broadcaster<MeetingCaptureState>()
    let subscribed = OSAllocatedUnfairLock(initialState: false)
    func start(app: MeetingApp, mode: MeetingCaptureMode) async throws { bus.send(.capturing(app, mode: mode, since: Date())) }
    func stop() async -> TranscriptID? {
        bus.send(.idle)
        return nil
    }
    func state() -> AsyncStream<MeetingCaptureState> {
        let stream = bus.stream(initial: .idle)
        subscribed.withLock { $0 = true }
        return stream
    }
    func lines() -> AsyncStream<[CaptionLine]> { AsyncStream { _ in } }
    func ownsLiveSession() async -> Bool { true }
    /// A stop from the menu bar or Live: the model only sees the states.
    func stoppedElsewhere() {
        bus.send(.stopping)
        bus.send(.idle)
    }
}

private struct DraftLive: LiveSessionControlling {
    let draft: TranscriptID
    func start(_ config: LiveSessionConfig) async throws {}
    func stop() async -> TranscriptID? { draft }
    func activeTranscriptID() async -> TranscriptID? { draft }
    func state() -> AsyncStream<LiveSessionState> { AsyncStream { $0.yield(.running) } }
    func lines() -> AsyncStream<[CaptionLine]> { AsyncStream { _ in } }
}

private struct UnmovableNotes: NotesRepository {
    let base = InMemoryNotes()
    func notes(for transcript: TranscriptID) async throws -> TranscriptNotes? { try await base.notes(for: transcript) }
    func save(_ notes: TranscriptNotes) async throws { try await base.save(notes) }
    func versions(for transcript: TranscriptID) async throws -> [NotesVersion] { try await base.versions(for: transcript) }
    func save(_ version: NotesVersion) async throws { try await base.save(version) }
    func moveWorkspace(from: TranscriptID, to: TranscriptID) async throws { throw AppError.other("busy") }
}

/// Moves nothing until two callers are waiting, so both hand-overs have read the draft first.
private actor PairedMoveNotes: NotesRepository {
    private let base = InMemoryNotes()
    private var waiting: CheckedContinuation<Void, Never>?
    func notes(for transcript: TranscriptID) async throws -> TranscriptNotes? { try await base.notes(for: transcript) }
    func save(_ notes: TranscriptNotes) async throws { try await base.save(notes) }
    func versions(for transcript: TranscriptID) async throws -> [NotesVersion] { try await base.versions(for: transcript) }
    func save(_ version: NotesVersion) async throws { try await base.save(version) }
    func moveWorkspace(from: TranscriptID, to: TranscriptID) async throws {
        if let first = waiting {
            waiting = nil
            first.resume()
        } else {
            await withCheckedContinuation { waiting = $0 }
        }
    }
}

@MainActor
private func settle(_ condition: @MainActor () async -> Bool) async {
    for _ in 0..<300 {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor @Suite("In-meeting workspace", .timeLimit(.minutes(1)))
struct InMeetingWorkspaceTests {
    private func services(_ intelligence: any IntelligenceServicing, _ transcripts: [Transcript]) -> AppServices {
        var services = AppServices.preview()
        services.transcripts = InMemoryTranscripts(items: transcripts, segments: [:])
        services.workspace = .inMemory(intelligence: intelligence, files: nil)
        return services
    }

    @Test("an answer is finished and kept after its page is left (B-82)")
    func answerSurvivesLeaving() async throws {
        let held = HeldIntelligence()
        let header = Transcript(title: "Sync", source: .meeting)
        let services = services(held, [header])
        let first = WorkspaceModel(transcriptID: header.id, services: services)
        await first.start()
        first.chat.ask("What was decided?")
        await settle { held.asked == 1 }
        await first.stop()
        // The same conversation on the next page, still being answered.
        let second = WorkspaceModel(transcriptID: header.id, services: services)
        #expect(second.chat === first.chat)
        await second.chat.load()
        #expect(second.chat.isAnswering && second.chat.messages.count == 1)
        held.release(0, "Ship on Thursday.")
        await settle { !second.chat.isAnswering }
        #expect(second.chat.messages.last?.text == "Ship on Thursday.")
        #expect(try await services.workspace.chat.messages(for: header.id).count == 2)
    }

    @Test("without kept history the conversation ends when its last page closes and nothing is being answered")
    func historyOffDropsTheSession() async {
        let held = HeldIntelligence()
        let header = Transcript(title: "Sync", source: .meeting)
        var services = services(held, [header])
        let settings = InMemorySettingsStore()
        await settings.set(false, for: SettingsKey.intelligenceKeepChat)
        services.settings = settings
        let first = WorkspaceModel(transcriptID: header.id, services: services)
        let other = WorkspaceModel(transcriptID: header.id, services: services)
        await first.start()
        await other.start()
        first.chat.ask("What was decided?")
        await settle { held.asked == 1 }
        await first.stop()
        await other.stop()
        // Still answering: kept.
        #expect(ChatModel.shared(for: header.id, services: services) === first.chat)
        held.release(0, "Ship on Thursday.")
        await settle { !first.chat.isAnswering && first.chat.messages.isEmpty }
        let next = WorkspaceModel(transcriptID: header.id, services: services)
        #expect(next.chat !== first.chat && next.chat.messages.isEmpty)

        await next.start()
        let beside = WorkspaceModel(transcriptID: header.id, services: services)
        await beside.start()
        next.chat.ask("And then?")
        await settle { held.asked == 2 }
        held.release(1, "Review.")
        await settle { !next.chat.isAnswering }
        await next.stop()
        #expect(beside.chat.messages.count == 2, "another page still shows it")
        await beside.stop()
        #expect(beside.chat.messages.isEmpty)
        #expect(ChatModel.shared(for: header.id, services: services) !== beside.chat)
    }

    @Test("one answer is written at a time")
    func oneAtATime() async {
        let held = HeldIntelligence()
        let a = Transcript(title: "A", source: .meeting)
        let b = Transcript(title: "B", source: .meeting)
        let services = services(held, [a, b])
        let first = ChatModel.shared(for: a.id, services: services)
        let second = ChatModel.shared(for: b.id, services: services)
        first.ask("one")
        second.ask("two")
        await settle { held.asked == 1 }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(held.asked == 1)
        held.release(0, "first")
        await settle { held.asked == 2 }
        held.release(1, "second")
        await settle { !second.isAnswering }
        #expect(second.messages.last?.text == "second")
    }

    @Test("an answer that arrives after the meeting was finalized goes with the final transcript")
    func answerFollowsTheFinalTranscript() async throws {
        let held = HeldIntelligence()
        let meetingID = MeetingID()
        let draft = Transcript(title: "Draft", source: .meeting, meetingID: meetingID)
        let final = Transcript(title: "Final", source: .meeting, meetingID: meetingID, revisionOf: draft.id)
        var services = services(held, [draft, final])
        services.meetings = InMemoryMeetings(items: [Meeting(id: meetingID, app: .zoom, startedAt: Date(), transcriptID: final.id)])
        await services.settings.set(3.0, for: SettingsKey.meetingLiveStartOffset(draft.id))
        let chat = ChatModel.shared(for: draft.id, services: services)
        chat.ask("Catch me up")
        await settle { held.asked == 1 }
        held.release(0, "Late answer", sources: [ChatSource(kind: .transcript, label: "00:20", time: 20)])
        await settle { !chat.isAnswering }
        let stored = try await services.workspace.chat.messages(for: final.id)
        #expect(stored.map(\.text) == ["Late answer"])
        #expect(stored.first?.sources.map(\.label) == ["00:23"])
    }

    @Test("notes typed on the draft after it was moved arrive on the recording's clock (B-77)")
    func lateNotesAreShifted() async throws {
        let meetingID = MeetingID()
        let draft = Transcript(title: "Draft", source: .meeting, meetingID: meetingID)
        let final = Transcript(title: "Final", source: .meeting, meetingID: meetingID, revisionOf: draft.id)
        var services = services(ScriptedIntelligence(), [draft, final])
        services.meetings = InMemoryMeetings(items: [Meeting(id: meetingID, app: .zoom, startedAt: Date(), transcriptID: final.id)])
        await services.settings.set(3.0, for: SettingsKey.meetingLiveStartOffset(draft.id))
        try await services.workspace.notes.save(TranscriptNotes(transcriptID: draft.id, markdown: "Decided [00:58]"))
        let page = WorkspaceModel(transcriptID: draft.id, services: services)
        let opened = OSAllocatedUnfairLock<TranscriptID?>(initialState: nil)
        page.onSuperseded = { id in opened.withLock { $0 = id } }
        await page.start()
        #expect(opened.withLock { $0 } == final.id)
        #expect(try await services.workspace.notes.notes(for: final.id)?.markdown == "Decided [01:01]")
        await page.stop()
    }

    @Test("a bookmark added on the draft after it was moved arrives once, on the recording's clock (B-77)")
    func lateBookmarksAreCarried() async throws {
        let meetingID = MeetingID()
        let draft = Transcript(title: "Draft", source: .meeting, meetingID: meetingID)
        let final = Transcript(title: "Final", source: .meeting, meetingID: meetingID, revisionOf: draft.id)
        var services = services(ScriptedIntelligence(), [draft, final])
        let repository = FakeTranscriptRepository(transcript: draft, segments: [])
        try await repository.save(final)
        try await repository.save(TranscriptBookmark(transcriptID: draft.id, time: 10, note: "late"))
        services.transcripts = repository
        services.meetings = InMemoryMeetings(items: [Meeting(id: meetingID, app: .zoom, startedAt: Date(), transcriptID: final.id)])
        await services.settings.set(3.0, for: SettingsKey.meetingLiveStartOffset(draft.id))
        let page = WorkspaceModel(transcriptID: draft.id, services: services)
        await page.start()
        await page.stop()
        let moved = try await repository.bookmarks(for: final.id)
        #expect(moved.map(\.time) == [13])
        #expect(moved.map(\.note) == ["late"])
        #expect(try await repository.bookmarks(for: draft.id).allSatisfy { $0.deletedAt != nil })
    }

    @Test("slide times still on the draft move to the recording's clock")
    func lateSlideLinksAreShifted() async throws {
        let meetingID = MeetingID()
        let draft = Transcript(title: "Draft", source: .meeting, meetingID: meetingID)
        let final = Transcript(title: "Final", source: .meeting, meetingID: meetingID, revisionOf: draft.id)
        var services = services(ScriptedIntelligence(), [draft, final])
        services.meetings = InMemoryMeetings(items: [Meeting(id: meetingID, app: .zoom, startedAt: Date(), transcriptID: final.id)])
        await services.settings.set(3.0, for: SettingsKey.meetingLiveStartOffset(draft.id))
        let deck = AppCore.Attachment(
            transcriptID: draft.id, role: .slides, kind: .images, title: "Captured slides", relativePath: "captured", pageCount: 1)
        let attachments = services.workspace.attachments
        try await attachments.save(deck)
        try await attachments.replaceLinks([SlideLink(attachmentID: deck.id, page: 0, time: 20)], for: deck.id)
        let page = WorkspaceModel(transcriptID: draft.id, services: services)
        await page.start()
        // The in-memory notes repository moves nothing for attachments, so only the times are checked.
        #expect(try await attachments.links(for: deck.id).map(\.time) == [23])
        await page.stop()
    }

    @Test("two hand-overs at once shift slide times once")
    func concurrentHandOvers() async throws {
        let meetingID = MeetingID()
        let draft = Transcript(title: "Draft", source: .meeting, meetingID: meetingID)
        let final = Transcript(title: "Final", source: .meeting, meetingID: meetingID, revisionOf: draft.id)
        var services = services(ScriptedIntelligence(), [draft, final])
        services.meetings = InMemoryMeetings(items: [Meeting(id: meetingID, app: .zoom, startedAt: Date(), transcriptID: final.id)])
        services.workspace = WorkspaceServices(
            folders: InMemoryFolders(), notes: PairedMoveNotes(), attachments: InMemoryAttachments(), chat: InMemoryChat())
        await services.settings.set(3.0, for: SettingsKey.meetingLiveStartOffset(draft.id))
        let deck = AppCore.Attachment(
            transcriptID: draft.id, role: .slides, kind: .images, title: "Captured slides", relativePath: "captured", pageCount: 1)
        let attachments = services.workspace.attachments
        try await attachments.save(deck)
        try await attachments.replaceLinks([SlideLink(attachmentID: deck.id, page: 0, time: 20)], for: deck.id)
        let first = WorkspaceModel(transcriptID: draft.id, services: services)
        let second = WorkspaceModel(transcriptID: draft.id, services: services)
        async let one: Void = first.start()
        async let two: Void = second.start()
        _ = await (one, two)
        #expect(try await attachments.links(for: deck.id).map(\.time) == [23])
        await first.stop()
        await second.stop()
    }

    @Test("a live draft whose notes cannot be moved can still be opened")
    func unmovableDraftStays() async throws {
        let meetingID = MeetingID()
        let draft = Transcript(title: "Draft", source: .meeting, meetingID: meetingID)
        let final = Transcript(title: "Final", source: .meeting, meetingID: meetingID, revisionOf: draft.id)
        var services = services(ScriptedIntelligence(), [draft, final])
        services.meetings = InMemoryMeetings(items: [Meeting(id: meetingID, app: .zoom, startedAt: Date(), transcriptID: final.id)])
        services.workspace = WorkspaceServices(
            folders: InMemoryFolders(), notes: UnmovableNotes(), attachments: InMemoryAttachments(), chat: InMemoryChat())
        var opened: [TranscriptID] = []
        // The first redirect says where the notes are; opening the draft from there must not bounce back.
        for _ in 0..<2 {
            let page = WorkspaceModel(transcriptID: draft.id, services: services)
            page.onSuperseded = { opened.append($0) }
            await page.start()
            await page.stop()
        }
        #expect(opened == [final.id])
    }

    @Test("the finished transcript says its notes stayed on the draft, until they are moved or dismissed (B-69)")
    func notesLeftOnDraftNotice() async throws {
        let draft = TranscriptID()
        let final = Transcript(title: "Final", source: .meeting)
        let services = services(ScriptedIntelligence(), [final])
        try await services.workspace.notes.save(TranscriptNotes(transcriptID: draft, markdown: "kept"))
        let key = SettingsKey.meetingFinalizationNotice(final.id)
        await services.settings.set(MeetingFinalizationNotice(notesLeftOn: draft), for: key)
        let page = WorkspaceModel(transcriptID: final.id, services: services)
        var opened: TranscriptID?
        page.onSuperseded = { opened = $0 }
        await page.refreshFinalizationNotice()
        #expect(page.notice?.notesLeftOn == draft)
        page.openDraft()
        #expect(opened == draft)
        // Nothing left on the draft: nothing to say.
        try await services.workspace.notes.save(TranscriptNotes(transcriptID: draft, markdown: ""))
        await page.refreshFinalizationNotice()
        #expect(page.notice == nil)
        await services.settings.set(MeetingFinalizationNotice(videoNotAttached: true), for: key)
        await page.refreshFinalizationNotice()
        #expect(page.notice?.videoNotAttached == true)
        await page.dismissNotice()
        await page.refreshFinalizationNotice()
        #expect(page.notice == nil)
    }

    @Test("an answer waits while transcription is behind, can be stopped, and starts once it has caught up")
    func chatWaitsForTranscription() async throws {
        let held = HeldIntelligence()
        let load = Broadcaster<Bool>()
        let transcript = Transcript(title: "Live", source: .meeting)
        var services = services(held, [transcript])
        services.workspace.transcriptionBehind = { load.stream(initial: true) }
        let chat = ChatModel.shared(for: transcript.id, services: services)
        chat.ask("Catch me up")
        await settle { chat.isWaitingForTranscription }
        #expect(chat.isWaitingForTranscription && held.asked == 0)
        chat.stop()
        #expect(!chat.isWaitingForTranscription && !chat.isAnswering)

        chat.ask("Decisions so far")
        await settle { chat.isWaitingForTranscription }
        #expect(held.asked == 0)
        load.send(false)
        await settle { held.asked == 1 }
        #expect(held.asked == 1 && !chat.isWaitingForTranscription)
        held.release(0, "Done")
        await settle { !chat.isAnswering }
        #expect(chat.messages.last?.text == "Done")
    }

    @Test("live sessions offer the three quick actions")
    func quickActions() {
        let live = ChatModel.suggestions(for: .meeting, hasFiles: false, isLive: true)
        #expect(live == ["Catch me up", "Decisions so far", "Action items so far"])
        #expect(ChatModel.suggestions(for: .meeting, hasFiles: false).first == "What were the action items?")
    }

    @Test("the companion shows only when chosen, capturing, behind another app and not closed")
    func companionVisibility() {
        #expect(MeetingCompanionController.shows(enabled: true, capturing: true, appActive: false, closed: false))
        #expect(!MeetingCompanionController.shows(enabled: false, capturing: true, appActive: false, closed: false))
        #expect(!MeetingCompanionController.shows(enabled: true, capturing: false, appActive: false, closed: false))
        #expect(!MeetingCompanionController.shows(enabled: true, capturing: true, appActive: true, closed: false))
        #expect(!MeetingCompanionController.shows(enabled: true, capturing: true, appActive: false, closed: true))
    }

    @Test("the meeting keeps one workspace while it runs, takes slides, and lets it go on stop")
    func meetingWorkspace() async throws {
        let header = Transcript(title: "Zoom meeting", source: .meeting, createdAt: Date(timeIntervalSinceNow: -100))
        var services = services(ScriptedIntelligence(), [header])
        services.workspace.files = SlideFiles(repository: services.workspace.attachments)
        let capture = DraftCapture()
        services.meetingCapture = capture
        services.live = DraftLive(draft: header.id)
        let model = MeetingsModel(services: services)
        let following = Task { await model.run() }
        defer { following.cancel() }
        await settle { capture.subscribed.withLock { $0 } }
        await model.consent.acknowledge()
        await model.startCapture(.zoom, mode: .transcribeAndRecord)
        await settle { model.workspace?.notes.isLoaded == true }
        let workspace = try #require(model.workspace)
        #expect(workspace.transcriptID == header.id)
        model.inspectorTab = .chat
        model.leaveMeetingScreen()
        model.showMeetingScreen()
        #expect(model.workspace === workspace && model.inspectorTab == .chat)

        #expect(!model.addSlides([URL(fileURLWithPath: "/x/talk.mp4")]))
        #expect(!model.addSlides([URL(fileURLWithPath: "/x/deck.key")]))
        #expect(model.addSlides([URL(fileURLWithPath: "/x/Release.pdf")]))
        await settle { workspace.deck != nil }
        #expect(model.inspectorTab == .slides && workspace.showsSlides)
        // The link carries the meeting's clock.
        workspace.goTo(page: 1)
        await workspace.linkCurrentSlide()
        let link = try #require(workspace.links.first)
        let drift: TimeInterval = abs(link.time - 100)
        #expect(link.page == 1)
        #expect(drift < 10)

        workspace.open(ChatSource(kind: .transcript, label: "00:20", time: 20))
        #expect(model.inspectorTab == .transcript)

        // "Capture slide" is offered only while video is recording, and links the picture to this moment.
        #expect(!model.canCaptureSlide)
        #expect(await model.captureSlide() == nil)
        capture.report(.recording)
        await settle { model.canCaptureSlide }
        #expect(await model.captureSlide() == nil)
        #expect(model.captureSlideMessage != nil)
        capture.frame.withLock { $0 = Data("frame".utf8) }
        #expect(await model.captureSlide() == 1)
        #expect(await model.captureSlide() == 2)
        #expect(model.captureSlideMessage == nil)
        #expect(workspace.deck?.title == "Captured slides" && workspace.deck?.pageCount == 2 && workspace.page == 1)
        #expect(workspace.links.last?.page == 1)
        let moment: TimeInterval = abs((workspace.links.last?.time ?? 0) - 100)
        #expect(moment < 10)
        capture.report(.paused)
        await settle { !model.canCaptureSlide }
        #expect(!model.canCaptureSlide)

        model.quickNoteDraft = "ask Priya"
        await model.saveQuickNote()
        #expect(model.quickNoteDraft.isEmpty)
        let noted = try await services.workspace.notes.notes(for: header.id)?.markdown
        #expect(noted?.hasSuffix("] ask Priya") == true)

        model.setCompanion(true)
        model.closeCompanion()
        #expect(model.companionEnabled && model.isCompanionClosed)

        workspace.notes.markdown = "typed just before Stop"
        await model.stopCapture()
        #expect(model.workspace == nil)
        #expect(!model.isCompanionClosed)
        #expect(try await services.workspace.notes.notes(for: header.id)?.markdown == "typed just before Stop")
    }
}

@MainActor @Suite("Unsent quick note", .timeLimit(.minutes(1)))
struct UnsentQuickNoteTests {
    @Test("a quick note not sent yet is saved on Stop, once, from the panel or from elsewhere", arguments: [false, true])
    func savedOnStop(elsewhere: Bool) async throws {
        let header = Transcript(title: "Zoom meeting", source: .meeting, createdAt: Date(timeIntervalSinceNow: -100))
        var services = AppServices.preview()
        services.transcripts = InMemoryTranscripts(items: [header], segments: [:])
        services.workspace = .inMemory(intelligence: ScriptedIntelligence(), files: nil)
        let capture = DraftCapture()
        services.meetingCapture = capture
        services.live = DraftLive(draft: header.id)
        let model = MeetingsModel(services: services)
        let following = Task { await model.run() }
        defer { following.cancel() }
        await settle { capture.subscribed.withLock { $0 } }
        await model.startCapture(.zoom, mode: .transcribeOnly)
        await settle { model.workspace?.notes.isLoaded == true }
        model.quickNoteDraft = "ask Priya"
        if elsewhere { capture.stoppedElsewhere() } else { await model.stopCapture() }
        await settle { model.workspace == nil }
        let noted = try await services.workspace.notes.notes(for: header.id)?.markdown ?? ""
        #expect(noted.components(separatedBy: "ask Priya").count == 2)
        #expect(model.quickNoteDraft.isEmpty)
    }
}

@MainActor @Suite("Meeting video controls", .timeLimit(.minutes(1)))
struct MeetingVideoControlTests {
    @Test("video changes apply to this meeting only, and the quality is remembered")
    func video() async {
        var services = AppServices.preview()
        let capture = DraftCapture()
        let settings = InMemorySettingsStore()
        services.meetingCapture = capture
        services.settings = settings
        let model = MeetingsModel(services: services)
        let following = Task { await model.run() }
        defer { following.cancel() }
        await settle { capture.subscribed.withLock { $0 } }
        await model.consent.acknowledge()
        await model.setVideo(true)
        #expect(capture.videoChoices.withLock { $0 }.isEmpty, "nothing is recording")
        await model.startCapture(.zoom, mode: .transcribeAndRecord)
        await settle { model.isRecording }
        await model.setVideo(true)
        await settle { model.videoState == .recording }
        #expect(model.isRecordingVideo)
        await model.setVideo(false)
        await settle { model.videoState == .windowClosed }
        #expect(!model.isRecordingVideo && model.videoState.canRetry)
        #expect(await settings.value(for: SettingsKey.meetingPolicy("zoom"), as: MeetingPolicy.self)?.recordVideo != true)

        model.chooseVideoQuality(.sharp)
        await model.loadSources()
        #expect(model.videoQuality == .sharp)
        #expect(await settings.value(for: SettingsKey.meetingVideoQuality, as: MeetingVideoQuality.self) == .sharp)
    }

    @Test("every video state has its own words, and every estimate says it is one")
    func words() {
        let states: [MeetingVideoState] = [.off, .starting, .recording, .paused, .windowClosed, .failed("x"), .diskLow]
        #expect(Set(states.map(\.title)).count == states.count)
        for state in states where state.canRetry { #expect(state.problem != nil) }
        for quality in MeetingVideoQuality.allCases { #expect(quality.estimate.hasPrefix("Estimate")) }
        #expect(MeetingVideoQuality.suggested(physicalMemory: 8 * 1_073_741_824) == .small)
        #expect(MeetingVideoQuality.suggested(physicalMemory: 16 * 1_073_741_824) == .standard)
    }
}
