import AppCore
import Testing

@testable import FeatureSupport

@Suite struct CaptureStateTextTests {
    private let zoom = CapturedApp(bundleID: "us.zoom.xos", name: "Zoom")
    private let safari = CapturedApp(bundleID: "com.apple.Safari", name: "Safari")

    @Test func theNameFollowsHowManyAppsAreChosen() {
        #expect(CaptureStateText.name(of: .chosen([zoom])) == "Zoom")
        #expect(CaptureStateText.name(of: .chosen([zoom, safari])) == "Zoom or Safari")
        #expect(CaptureStateText.name(of: .chosen([zoom, safari, CapturedApp(bundleID: "a", name: "A")])) == "the chosen apps")
        #expect(CaptureStateText.name(of: .allApps) == "Computer audio")
        #expect(CaptureStateText.name(of: .chosen([CapturedApp(bundleID: "x.y", name: "x.y")])) == "the chosen app")
        #expect(CaptureStateText.name(of: nil) == "Computer audio")
    }

    @Test func quietAndWaitingAreNotShownAsFaults() {
        for name in ["Zoom", "the chosen apps"] {
            for health in [AudioSourceHealth.quiet, .waitingForApp] {
                let message = CaptureStateText.message(for: health, name: name) ?? ""
                #expect(MeetingNotice.isNeutral(message))
            }
            let reconnecting = CaptureStateText.message(for: .reconnecting, name: name) ?? ""
            #expect(!MeetingNotice.isNeutral(reconnecting))
        }
    }

    @Test func eachStateUsesThePlansWords() {
        #expect(CaptureStateText.message(for: .waitingForApp, name: "Zoom") == "Waiting for Zoom to open")
        #expect(CaptureStateText.message(for: .quiet, name: "the chosen apps") == "The chosen apps are quiet")
        #expect(CaptureStateText.message(for: .reconnecting, name: "Zoom") == "Reconnecting to Zoom")
        #expect(
            CaptureStateText.message(for: .permissionSuspected, name: "Zoom") == "Earmark may not have permission to record audio")
        #expect(CaptureStateText.message(for: .running, name: "Zoom") == nil)
    }
}
