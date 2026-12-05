import AppCore
import Testing

@testable import AudioCapture

@Suite struct ChunkTimelineTests {
    private func chunk(_ start: Double, seconds: Double = 1) -> AudioChunk {
        AudioChunk(samples: [Float](repeating: 0, count: Int(seconds * 16_000)), startSeconds: start, source: .system)
    }

    @Test func contiguousChunksAreOnlyOffsetByTheFirst() {
        var timeline = ChunkTimeline()
        let jumps = [timeline.feed(chunk(10)), timeline.feed(chunk(11)), timeline.feed(chunk(12.05))]
        #expect(jumps == [false, false, false])
        #expect(timeline.start(2) == 12)
        #expect(timeline.end(3) == 13)
        #expect(timeline.ranges(from: 0.5, to: 2.5) == [TimeRange(start: 10.5, end: 12.5)])
    }

    @Test func aJumpMovesOnlyWhatComesAfterIt() {
        var timeline = ChunkTimeline()
        timeline.feed(chunk(0))
        let jumped = timeline.feed(chunk(60))
        #expect(jumped)
        #expect(timeline.start(0.5) == 0.5)
        #expect(timeline.end(1) == 1)
        #expect(timeline.start(1) == 60)
        #expect(timeline.end(1.5) == 60.5)
        #expect(timeline.ranges(from: 0.5, to: 1.5) == [TimeRange(start: 0.5, end: 1), TimeRange(start: 60, end: 60.5)])
    }
}
