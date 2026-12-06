import Foundation
import Testing

@testable import AppCore

@Suite struct CaptureFeaturesTests {
    @Test func offHasNothingOn() {
        #expect(CaptureFeatures.Flag.allCases.allSatisfy { !CaptureFeatures.off[$0] })
    }

    @Test func releaseDefaultsAreEverythingButFaceTime() {
        let on = CaptureFeatures.Flag.allCases.filter { CaptureFeatures.releaseDefaults[$0] }
        #expect(on == CaptureFeatures.Flag.allCases.filter { $0 != .faceTimeEntry })
    }

    @Test func overridesChangeOnlyWhatTheyName() {
        let features = CaptureFeatures.resolved(overrides: ["b10NoAutoStart": false, "faceTimeEntry": true, "nonsense": true, "allExcept": "x"])
        #expect(!features[.b10NoAutoStart])
        #expect(features[.faceTimeEntry])
        #expect(features[.allExcept])
        #expect(CaptureFeatures.resolved(overrides: nil) == .releaseDefaults)
    }

    @Test func readsTheHiddenDefaultsKey() throws {
        let name = "earmark.features.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(["liveRetargeting": false], forKey: CaptureFeatures.defaultsKey)
        #expect(!CaptureFeatures.current(defaults)[.liveRetargeting])
        #expect(CaptureFeatures.current(defaults)[.severalApps])
    }
}
