import AppCore
import Foundation
import Testing

@testable import FeatureEditor

/// Synthetic 2-hour transcript (about 10,000 segments with word timings). Prints how long the editor takes to open it, to
/// apply one edit and to take a live update. Nothing is asserted about time (machines differ); run with EARMARK_BENCHMARKS=1.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["EARMARK_BENCHMARKS"] != nil)) @MainActor struct LongTranscriptBenchmarkTests {
    static func synthetic(_ count: Int) -> [Segment] {
        (0..<count).map { index in
            let start = TimeInterval(index) * 0.72
            let words = (0..<14).map { w in Word(text: "word\(w)", start: start + Double(w) * 0.05, end: start + Double(w) * 0.05 + 0.04) }
            return Segment(start: start, end: start + 0.7, text: words.map(\.text).joined(separator: " "), words: words)
        }
    }

    @Test func openEditAndLiveUpdateAtTwoHours() async {
        let rows = Self.synthetic(10_000)
        let clock = ContinuousClock()
        let started = clock.now
        let (model, _) = await Fixtures.model(segments: rows)
        let opened = clock.now - started
        let edit = clock.measure { model.editText(rows[5000].id, to: "changed text") }
        var more = rows
        more.append(Self.synthetic(1)[0])
        let live = clock.measure { model.replaceSegmentsFromQueue(more) }
        print("BENCH editor 10,000 segments: open \(opened), one edit \(edit), one live update \(live)")
    }

    @Test func partsOfARebuild() {
        let rows = Self.synthetic(10_000)
        let clock = ContinuousClock()
        let timeline = clock.measure { _ = WordTimeline(segments: rows) }
        let regions = clock.measure { _ = SpeakerRegions.make(from: rows) }
        let index = clock.measure { _ = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($1.id, $0) }) }
        let paragraphs = clock.measure { _ = ParagraphBuilder.make(from: rows) }
        let filter = clock.measure { _ = rows.filter { !$0.isIgnored } }
        print("BENCH rebuild parts: timeline \(timeline), regions \(regions), index \(index), paragraphs \(paragraphs), filter \(filter)")
    }
}
