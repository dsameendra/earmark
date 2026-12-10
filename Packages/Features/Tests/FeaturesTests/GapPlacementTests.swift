import AppCore
import Foundation
import Testing

@testable import FeatureEditor

@Suite struct GapPlacementTests {
    @MainActor @Test func aTranscriptWithoutGapsNeverCollectsItsRowStarts() async {
        let (model, _) = await Fixtures.model()
        var calls = 0
        let placed = model.gapPlacement(of: model.visibleSegments) { segment in
            calls += 1
            return segment.start
        }
        #expect(placed.isEmpty)
        #expect(calls == 0, "no gaps means the per-row work is skipped")
    }

    @MainActor @Test func indexedRowsAreBuiltWithTheSegmentsNotPerRender() async {
        let (model, _) = await Fixtures.model()
        let rows = model.indexedSegmentRows
        #expect(rows.map(\.id) == model.visibleSegments.map(\.id))
        #expect(rows.map(\.index) == Array(model.visibleSegments.indices))
        #expect(model.indexedParagraphRows.isEmpty == model.paragraphs.isEmpty)
    }

    /// Prints the cost the list's body used to pay per pass for 10,000 rows (not asserted: timing varies by machine).
    @MainActor @Test func enumeratedCopyCostAtTenThousandRows() async {
        let many = (0..<10_000).map { index in
            Segment(start: TimeInterval(index), end: TimeInterval(index) + 0.9, text: "Row \(index)")
        }
        let (model, _) = await Fixtures.model(segments: many)
        #expect(model.indexedSegmentRows.count == 10_000)
        let clock = ContinuousClock()
        let before = clock.measure { for _ in 0..<20 { _ = Array(model.visibleSegments.enumerated()) } }
        let after = clock.measure { for _ in 0..<20 { _ = model.indexedSegmentRows.count } }
        print("PERF list rows per body pass (10,000 rows): old enumerated copy \(before / 20), now \(after / 20)")
    }

    @Test func paragraphsGroupBySpeakerAndGapAndStayLinearForAMonologue() {
        let ann = SpeakerID(), bob = SpeakerID()
        func seg(_ start: TimeInterval, _ speaker: SpeakerID?, ignored: Bool = false) -> Segment {
            var s = Segment(start: start, end: start + 1, text: "x", speakerID: speaker)
            s.isIgnored = ignored
            return s
        }
        let rows = [seg(0, ann), seg(1.5, ann), seg(2.5, bob), seg(9, bob), seg(10, bob, ignored: true), seg(11, bob, ignored: true)]
        let groups = ParagraphBuilder.make(from: rows).map { $0.segments.map(\.start) }
        #expect(groups == [[0, 1.5], [2.5], [9, 10, 11]], "speaker change, a gap over 2 s and ignored runs split or join as before")
        let monologue = (0..<20_000).map { seg(TimeInterval($0), ann) }
        let paragraphs = ParagraphBuilder.make(from: monologue)
        #expect(paragraphs.count == 1 && paragraphs[0].segments.count == 20_000)
    }
}
