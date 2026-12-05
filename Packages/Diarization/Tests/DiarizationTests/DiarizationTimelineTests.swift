import AppCore
import AudioCapture
import Testing

@testable import Diarization

@Suite struct DiarizationTimelineTests {
    private func chunk(_ start: Double) -> AudioChunk {
        AudioChunk(samples: [Float](repeating: 0, count: 32_000), startSeconds: start, source: .system)
    }

    @Test func engineTimesFollowChunkTimeAcrossAGap() {
        var timeline = ChunkTimeline()
        timeline.feed(chunk(10))
        timeline.feed(chunk(100))
        let before = FluidStreamRunner.place(RawLiveSegment(slot: 0, start: 0.5, end: 1), on: timeline)
        #expect(before == [RawLiveSegment(slot: 0, start: 10.5, end: 11)])
        let across = FluidStreamRunner.place(RawLiveSegment(slot: 1, start: 1.5, end: 2.5), on: timeline)
        #expect(across == [RawLiveSegment(slot: 1, start: 11.5, end: 12), RawLiveSegment(slot: 1, start: 100, end: 100.5)])
    }
}
