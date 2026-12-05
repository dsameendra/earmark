import AppCore
import AppCoreTesting
import Foundation
import Testing

/// SCR-022: per-app audio source types.
struct CaptureSourcesTests {
    private let zoom = CapturedApp(bundleID: "us.zoom.xos", name: "Zoom")
    private let chrome = CapturedApp(bundleID: "com.google.Chrome", name: "Google Chrome")

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    @Test func computerAudioKeepsTheChosenOrderWithoutDuplicates() {
        #expect(ComputerAudio.chosen([chrome, zoom, chrome]).apps == [chrome, zoom])
        #expect(ComputerAudio(mode: .allApps, apps: [zoom]).apps.isEmpty)
        #expect(!ComputerAudio.chosen([]).isValid)
        #expect(ComputerAudio.allExcept([]).isValid)
        #expect(ComputerAudio.allApps.isValid)
    }

    @Test func storedComputerAudioKeepsItsShape() throws {
        let json = #"{"mode":"chosenApps","apps":[{"bundleID":"us.zoom.xos","name":"Zoom"}]}"#
        #expect(try decode(ComputerAudio.self, json) == .chosen([zoom]))
        let encoded = try JSONEncoder().encode(ComputerAudio.chosen([zoom, chrome]))
        #expect(try JSONDecoder().decode(ComputerAudio.self, from: encoded) == .chosen([zoom, chrome]))
    }

    @Test func decodingAppliesTheSameRulesAsTheInitialiser() throws {
        let app = #"{"bundleID":"us.zoom.xos","name":"Zoom"}"#
        #expect(try decode(ComputerAudio.self, #"{"mode":"allExcept","apps":[\#(app),\#(app)]}"#).apps == [zoom])
        #expect(try decode(ComputerAudio.self, #"{"mode":"allApps","apps":[\#(app)]}"#) == .allApps)
        #expect(try decode(ComputerAudio.self, #"{"mode":"allApps"}"#) == .allApps)
        #expect(throws: (any Error).self) { try decode(ComputerAudio.self, #"{"mode":"newMode","apps":[]}"#) }
    }

    @Test func everyCaptureSourceDescribesItsTwoParts() {
        let usb = MicrophoneChoice(deviceUID: "usb")
        let cases: [(CaptureSource, MicrophoneChoice?, ComputerAudio?)] = [
            (.mic(deviceUID: "usb"), usb, nil),
            (.system, nil, .allApps),
            (.app(bundleID: "us.zoom.xos"), nil, .chosen([CapturedApp(bundleID: "us.zoom.xos", name: "us.zoom.xos")])),
            (.micAndSystem(deviceUID: "usb", lanes: true), usb, .allApps),
            (.computer(.chosen([zoom]), microphone: usb), usb, .chosen([zoom])),
            (.computer(.allExcept([zoom]), microphone: nil), nil, .allExcept([zoom])),
        ]
        for (source, microphone, computer) in cases {
            #expect(source.microphone == microphone)
            #expect(source.computerAudio == computer)
        }
    }

    @Test func meetingsStoredWithoutTheNewFieldStillDecode() throws {
        let meeting = Meeting(app: .zoom, startedAt: Date(timeIntervalSinceReferenceDate: 0))
        let old = try JSONEncoder().encode(meeting)
        #expect(String(decoding: old, as: UTF8.self).contains("capturedAudio") == false)
        #expect(try JSONDecoder().decode(Meeting.self, from: old).capturedAudio == nil)
    }

    @Test func capturedAudioRoundTripsWithAMeeting() throws {
        var meeting = Meeting(app: .zoom, startedAt: Date(timeIntervalSinceReferenceDate: 0))
        meeting.capturedAudio = CapturedAudioInfo(microphone: true, computerAudio: .chosen([zoom]))
        let data = try JSONEncoder().encode(meeting)
        #expect(try JSONDecoder().decode(Meeting.self, from: data) == meeting)
        let json = #"{"microphone":false,"computerAudio":{"mode":"allApps","apps":[]}}"#
        #expect(try decode(CapturedAudioInfo.self, json) == CapturedAudioInfo(microphone: false, computerAudio: .allApps))
    }

    @Test func mockListingReportsTheCurrentListThenChanges() async {
        let listing = MockAudioAppListing(apps: [])
        var updates = listing.updates().makeAsyncIterator()
        #expect(await updates.next() == [])
        let app = AudioApp(bundleID: zoom.bundleID, name: zoom.name, isRunning: true, isPlaying: false)
        listing.set([app])
        #expect(await updates.next() == [app])
        #expect(await listing.apps() == [app])
    }
}

/// SCR-023.
@Suite("Meeting title")
struct MeetingTitleCodingTests {
    @Test func meetingsStoredWithoutATitleStillDecode() throws {
        let meeting = Meeting(app: .zoom, startedAt: Date(timeIntervalSinceReferenceDate: 0))
        let old = try JSONEncoder().encode(meeting)
        #expect(String(decoding: old, as: UTF8.self).contains("title") == false)
        #expect(try JSONDecoder().decode(Meeting.self, from: old).title == nil)
    }

    @Test func titleRoundTrips() throws {
        let meeting = Meeting(app: .zoom, startedAt: Date(timeIntervalSinceReferenceDate: 0), title: "Release planning")
        let data = try JSONEncoder().encode(meeting)
        #expect(try JSONDecoder().decode(Meeting.self, from: data).title == "Release planning")
    }
}
