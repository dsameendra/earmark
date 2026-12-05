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
    func release(_ index: Int, _ text: String) {
        let continuation = waiting.withLock { $0[index] }
        continuation.yield(.finished(text: text, sources: [], upTo: 40))
        continuation.finish()
    }
    func availability() async -> IntelligenceAvailability { .available }
    func supports(language: LanguageCode?) async -> Bool { true }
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
}

private struct DraftLive: LiveSessionControlling {
    let draft: TranscriptID
    func start(_ config: LiveSessionConfig) async throws {}
    func stop() async -> TranscriptID? { draft }
    func activeTranscriptID() async -> TranscriptID? { draft }
    func state() -> AsyncStream<LiveSessionState> { AsyncStream { $0.yield(.running) } }
    func lines() -> AsyncStream<[CaptionLine]> { AsyncStream { _ in } }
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
        let chat = ChatModel.shared(for: draft.id, services: services)
        chat.ask("Catch me up")
        await settle { held.asked == 1 }
        held.release(0, "Late answer")
        await settle { !chat.isAnswering }
        #expect(try await services.workspace.chat.messages(for: final.id).map(\.text) == ["Late answer"])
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
