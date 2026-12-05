import AppCore
import AppCoreTesting
import FeatureSupport
import Foundation
import Testing

@testable import FeatureEditor

/// 1.2.4: the transcript page while a meeting or live session is writing it, and after it finishes.
@Suite("Editor during a live session") @MainActor
struct LiveEditorTests {
    private func open(_ header: Transcript, segments: [Segment] = []) async -> (TranscriptEditorModel, FakeTranscriptRepository) {
        let repo = FakeTranscriptRepository(transcript: header, segments: segments)
        let model = TranscriptEditorModel(
            transcriptID: header.id, repository: repo, settings: InMemorySettingsStore(), persistDelay: .milliseconds(5),
            engineFactory: { _ in nil })
        await model.load()
        return (model, repo)
    }

    @Test func theLiveClockRunsBeforeTheFirstLineAndThroughSilence() async {
        let header = Transcript(title: "Live", source: .meeting, createdAt: Date(timeIntervalSince1970: 1_000))
        let (model, _) = await open(header)
        #expect(model.liveElapsed(now: Date(timeIntervalSince1970: 1_090)) == 90)
    }

    @Test func aBookmarkDuringASessionIsAtThatMomentNotZero() async {
        let header = Transcript(title: "Live", source: .meeting, createdAt: Date().addingTimeInterval(-120))
        let (model, _) = await open(header)
        model.setLiveSession(true)
        #expect(model.addBookmark().time >= 119)
    }

    @Test func speakersExportAndTranslationWaitForTheSessionToEnd() async {
        let (model, _) = await open(Transcript(title: "Live", source: .meeting))
        model.setLiveSession(true)
        #expect(model.actionsAreLocked)
        #expect(model.actionsLockedHelp == "Available when the session ends")
        model.setLiveSession(false)
        #expect(!model.actionsAreLocked)
        #expect(model.actionsLockedHelp == nil)
    }

    @Test func speakerNamesFoundDuringTheSessionAppear() async throws {
        let header = Transcript(title: "Live", source: .meeting)
        let (model, repo) = await open(header)
        var later = header
        later.title = "Renamed elsewhere"
        later.speakers = [Fixtures.alice]
        try await repo.save(later)
        await model.refreshSegmentsFromStore()
        #expect(model.speakers == [Fixtures.alice])
        #expect(model.transcript?.title == "Renamed elsewhere")
    }

    @Test func aPageOpenedWhileLiveDoesNotOverwriteTheFinishedValues() async throws {
        let header = Transcript(title: "Live", source: .liveCaptions)
        let (model, repo) = await open(header)
        var finished = header
        finished.source = .meeting
        finished.meetingID = MeetingID()
        finished.duration = 300
        finished.speakers = [Fixtures.alice]
        try await repo.save(finished)
        model.updateHeader { $0.pinOrder = 1 }
        await model.flush()
        let stored = try #require(try await repo.transcript(header.id))
        #expect(stored.pinOrder == 1)
        #expect(stored.source == .meeting)
        #expect(stored.meetingID == finished.meetingID)
        #expect(stored.duration == 300)
        #expect(stored.speakers == [Fixtures.alice])
    }

    @Test func highlightsFollowTheLineSaidAtTheSameTime() {
        let draft = [Segment(start: 0, end: 4, text: "ship it friday"), Segment(start: 20, end: 24, text: "gone")]
        let final = [Segment(start: 1, end: 3, text: "Other"), Segment(start: 3, end: 8, text: "Ship it Friday.")]
        let kept = TextHighlight(segmentID: draft[0].id, wordRange: 0...1, note: "deadline", time: 0)
        let lost = TextHighlight(segmentID: draft[1].id, time: 20)
        let moved = HighlightCarry.remap([kept, lost], from: draft, to: final, offset: 3)
        #expect(moved.map(\.segmentID) == [final[1].id])
        #expect(moved.first?.note == "deadline")
        #expect(moved.first?.wordRange == nil)
        #expect(moved.first?.time == 3)
    }
}
