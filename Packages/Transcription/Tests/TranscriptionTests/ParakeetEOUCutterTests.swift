import AppCore
import Testing

@testable import Transcription

/// How the realtime model's cumulative text is placed on chunk time (no model needed).
@Suite("Parakeet EOU cutting")
struct ParakeetEOUCutterTests {
    private func chunk(_ start: Double, seconds: Double = 2) -> AudioChunk {
        AudioChunk(samples: [Float](repeating: 0, count: Int(seconds * 16_000)), startSeconds: start, source: .system)
    }

    @Test("times start where the first chunk does")
    func offset() {
        var cutter = ParakeetEOUEngine.Cutter()
        #expect(cutter.feed(chunk(40)) == nil)
        #expect(cutter.partial("hello")?.start == 40)
        let segment = cutter.finalize("hello there", end: 1.5)
        #expect(segment?.start == 40)
        #expect(segment?.end == 41.5)
        #expect(cutter.partial("hello there again")?.start == 41.5)
    }

    @Test("a gap ends the words heard so far and starts the next after it")
    func gap() {
        var cutter = ParakeetEOUEngine.Cutter()
        _ = cutter.feed(chunk(0))
        _ = cutter.partial("before")
        let ended = cutter.feed(chunk(60))
        #expect(ended?.text == "before")
        #expect(ended?.start == 0)
        #expect(ended?.end == 2)
        let next = cutter.finalize("before after", end: 3)
        #expect(next?.text == "after")
        #expect(next?.start == 60)
        #expect(next?.end == 61)
    }
}
