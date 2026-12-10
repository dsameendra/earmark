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
}
