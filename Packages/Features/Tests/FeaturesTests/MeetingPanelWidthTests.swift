import FeatureSupport
import Foundation
import Testing

@Suite struct MeetingPanelWidthTests {
    private let gap: CGFloat = 12

    @Test func theDefaultAppliesToMissingOrBrokenStoredValues() {
        for stored in [0, -5, Double.nan, Double.infinity] {
            #expect(MeetingPanelWidth.resolve(stored: stored, container: 1000, gap: gap) == 370)
        }
    }

    @Test func widthIsClampedToTheMinimumAndToWhatLeavesTheNotes() {
        #expect(MeetingPanelWidth.resolve(stored: 100, container: 1000, gap: gap) == 300)
        // 1000 - 420 - 12
        #expect(MeetingPanelWidth.resolve(stored: 900, container: 1000, gap: gap) == 568)
        #expect(MeetingPanelWidth.maximum(container: 1000, gap: gap) == 568)
    }

    @Test func aNarrowWindowNeverGoesUnderTheMinimum() {
        #expect(MeetingPanelWidth.maximum(container: 600, gap: gap) == 300)
        #expect(MeetingPanelWidth.resolve(stored: 370, container: 600, gap: gap) == 300)
        // A stored width is kept, not rewritten: a wide window gets it back.
        #expect(MeetingPanelWidth.resolve(stored: 370, container: 1400, gap: gap) == 370)
    }

    @Test func draggingRightNarrowsAndLeftWidens() {
        let right = MeetingPanelWidth.drag(startWidth: 400, translation: 50, container: 1200, gap: gap)
        #expect(right.width == 350)
        let left = MeetingPanelWidth.drag(startWidth: 400, translation: -50, container: 1200, gap: gap)
        #expect(left.width == 450)
    }

    @Test func nearTheDefaultTheWidthLocksAndReportsRest() {
        let near = MeetingPanelWidth.drag(startWidth: 400, translation: 22, container: 1200, gap: gap)
        #expect(near.width == 370 && near.atDefault && near.atRest)
        let outside = MeetingPanelWidth.drag(startWidth: 400, translation: 10, container: 1200, gap: gap)
        #expect(outside.width == 390 && !outside.atDefault && !outside.atRest)
    }

    @Test func theLimitsReportRestButAreNotTheDefault() {
        let smallest = MeetingPanelWidth.drag(startWidth: 400, translation: 900, container: 1200, gap: gap)
        #expect(smallest.width == 300 && smallest.atRest && !smallest.atDefault)
        let largest = MeetingPanelWidth.drag(startWidth: 400, translation: -900, container: 1200, gap: gap)
        #expect(largest.width == 768 && largest.atRest)
    }

    @Test func aDefaultAboveTheLimitDoesNotSnap() {
        // 700 - 432 = 268 under 300, so the limit is 300 and the default (370) is out of reach.
        let drag = MeetingPanelWidth.drag(startWidth: 300, translation: -80, container: 700, gap: gap)
        #expect(drag.width == 300 && !drag.atDefault)
    }

    @Test func keyboardStepsAreSixteenAndSixtyFourAndStopOnTheDefault() {
        #expect(MeetingPanelWidth.step(400, direction: .wider, container: 1200, gap: gap) == 416)
        #expect(MeetingPanelWidth.step(400, direction: .narrower, large: true, container: 1200, gap: gap) == 370)
        // 400 - 64 would be 336: it stops on 370 first.
        #expect(MeetingPanelWidth.step(380, direction: .narrower, large: true, container: 1200, gap: gap) == 370)
        #expect(MeetingPanelWidth.step(310, direction: .narrower, container: 1200, gap: gap) == 300)
        #expect(MeetingPanelWidth.step(760, direction: .wider, large: true, container: 1200, gap: gap) == 768)
    }

    @Test func valueTextNamesPoints() {
        #expect(MeetingPanelWidth.valueText(370) == "370 points")
    }

    @Test func theWidthIsRememberedUnderOneKey() {
        let suite = "MeetingPanelWidthTests"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(412.0, forKey: MeetingPanelWidth.storageKey)
        #expect(MeetingPanelWidth.storageKey == "meetings.panelWidth")
        let stored = defaults.double(forKey: MeetingPanelWidth.storageKey)
        #expect(MeetingPanelWidth.resolve(stored: stored, container: 1200, gap: gap) == 412)
    }

    @Test func aResetInANarrowWindowStoresTheDefaultNotTheClampedWidth() {
        let narrow = MeetingPanelWidth.resolve(stored: MeetingPanelWidth.resetStored, container: 700, gap: 12)
        #expect(narrow == MeetingPanelWidth.minimum)
        #expect(MeetingPanelWidth.resetStored == Double(MeetingPanelWidth.defaultWidth))
        #expect(MeetingPanelWidth.resolve(stored: MeetingPanelWidth.resetStored, container: 1400, gap: 12) == 370)
    }
}
