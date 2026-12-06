import AppCore
import AppCoreTesting
import Foundation
import Testing

@testable import FeatureSupport

private let zoom = CapturedApp(bundleID: "us.zoom.xos", name: "Zoom")
private let chrome = CapturedApp(bundleID: "com.google.Chrome", name: "Google Chrome")
private let music = CapturedApp(bundleID: "com.apple.Music", name: "Music")

@Suite("Source words") struct AudioSourceTextTests {
    @Test func summaries() {
        func summary(_ microphone: Bool, _ audio: ComputerAudio?) -> String {
            AudioSourceText.summary(LiveSourceSelection(microphone: microphone, computerAudio: audio))
        }
        #expect(summary(true, .chosen([zoom])) == "Mic + Zoom")
        #expect(summary(true, .chosen([zoom, chrome, music])) == "Mic + 3 apps")
        #expect(summary(true, .allExcept([zoom, music])) == "Mic + all except 2")
        #expect(summary(true, .allApps) == "Mic + all apps")
        #expect(summary(true, nil) == "Microphone")
        #expect(summary(false, .allApps) == "All apps")
    }

    @Test func capturedLabels() {
        func label(_ microphone: Bool, _ audio: ComputerAudio?) -> String {
            AudioSourceText.captured(CapturedAudioInfo(microphone: microphone, computerAudio: audio))
        }
        #expect(label(true, .chosen([zoom, chrome])) == "Microphone · Zoom, Google Chrome")
        #expect(label(false, .allApps) == "All apps")
        #expect(label(true, .allExcept([music])) == "Microphone · All apps except Music")
        // A browser call whose browser was never chosen captured the microphone only.
        #expect(label(true, .chosen([])) == "Microphone")
    }

    @Test func footerSaysWhatWillBeCaptured() {
        let browser = LiveSourceSelection(microphone: true, computerAudio: .chosen([zoom, chrome]))
        #expect(
            AudioSourceText.footer(browser)
                == "Captures your microphone and Zoom and Google Chrome. Chosen apps are mixed into one track. A browser means all its tabs.")
        #expect(AudioSourceText.footer(LiveSourceSelection(microphone: false, computerAudio: .chosen([]))) == "Choose at least one app.")
    }
}

@MainActor
@Suite("Source picker", .timeLimit(.minutes(1))) struct SourcePickerModelTests {
    private func picker(
        _ selection: LiveSourceSelection, features: CaptureFeatures = .releaseDefaults, running: Bool = false,
        settings: any SettingsStore = InMemorySettingsStore(), listing: MockAudioAppListing? = nil
    ) -> SourcePickerModel {
        SourcePickerModel(selection: selection, listing: listing, settings: settings, features: features, isRunning: running)
    }

    @Test func chosenAppsWithNothingChosenCannotBeDone() {
        let model = picker(.microphoneOnly)
        model.mode = .chosenApps
        #expect(!model.canFinish)
        model.setSelected(true, app: zoom)
        #expect(model.canFinish && model.computerAudio == .chosen([zoom]))
    }

    @Test func severalAppsOffMeansOneAtATimeAndAllExceptIsCut() {
        var features = CaptureFeatures.releaseDefaults
        features[.severalApps] = false
        features[.allExcept] = false
        let model = picker(LiveSourceSelection(microphone: true, computerAudio: .chosen([zoom])), features: features)
        model.setSelected(true, app: chrome)
        #expect(model.selected == [chrome])
        #expect(!model.modes.contains(.allExcept))
    }

    @Test func aChosenListNeverBecomesAnExcludedList() {
        let model = picker(LiveSourceSelection(microphone: true, computerAudio: .chosen([zoom])))
        model.mode = .allExcept
        #expect(model.selected.isEmpty)
    }

    @Test func aRunningSessionCannotGainOrLoseItsComputerTrack() {
        let with = picker(LiveSourceSelection(microphone: true, computerAudio: .allApps), running: true)
        #expect(!with.modes.contains(.off) && with.modes.contains(.chosenApps))
        let without = picker(.microphoneOnly, running: true)
        #expect(without.modes == [.off])
    }

    @Test func groupsArePlayingThenOpenThenRecentAndSearchFilters() async {
        let settings = InMemorySettingsStore()
        await RecentCaptureApps.record(.chosen([music, zoom]), in: settings)
        let listing = MockAudioAppListing(apps: [
            AudioApp(bundleID: zoom.bundleID, name: "Zoom", isRunning: true, isPlaying: true),
            AudioApp(bundleID: chrome.bundleID, name: "Google Chrome", isRunning: true, isPlaying: false),
        ])
        let model = picker(.microphoneOnly, settings: settings, listing: listing)
        let watcher = Task { await model.watch() }
        defer { watcher.cancel() }
        while model.apps.isEmpty { await Task.yield() }
        #expect(model.groups.map(\.title) == ["Playing audio", "Open", "Recently used"])
        #expect(model.groups.last?.rows.map(\.app) == [music])
        #expect(model.groups[1].rows.first?.isBrowser == true)
        model.search = "chro"
        #expect(model.groups.map(\.title) == ["Open"])
    }

    @Test func recentAppsAreUniqueNewestFirstAndCapped() {
        let many = (1...12).map { CapturedApp(bundleID: "app.\($0)", name: "App \($0)") }
        let merged = RecentCaptureApps.merged([many[11]], into: many)
        #expect(merged.count == 8 && merged.first == many[11] && Set(merged.map(\.bundleID)).count == 8)
    }

    @Test func captureStatesOfferThePlansActions() {
        #expect(CaptureStateAction.actions(for: .waitingForApp) == [.stop, .switchSource])
        #expect(CaptureStateAction.actions(for: .quiet) == [.switchSource])
        #expect(CaptureStateAction.actions(for: .permissionSuspected) == [.openSettings, .retry])
        #expect(CaptureStateAction.actions(for: .interrupted) == [.retry, .stop, .switchSource])
        #expect(CaptureStateAction.actions(for: .reconnecting).isEmpty)
    }

    @Test func aStartThatCannotCaptureTheChosenAppNamesIt() {
        let only = LiveSourceSelection(microphone: false, computerAudio: .chosen([zoom]))
        #expect(CaptureErrorText.startMessage(for: AppError.deviceUnavailable, selection: only) == "Earmark could not capture the audio of Zoom.")
    }
}

@Suite("Meeting source choice") struct MeetingSourceChoiceCustomTests {
    @Test func theMeetingAppStaysSimpleAndOtherAppsAreKeptBesideIt() throws {
        var choice = MeetingSourceChoice()
        choice.choose(.chosen(MeetingApp.zoom.knownMeetingApps), meetingApps: MeetingApp.zoom.knownMeetingApps)
        #expect(choice.computerAudio == .meetingApp && choice.custom == nil)
        choice.choose(.chosen([zoom, chrome]), meetingApps: MeetingApp.zoom.knownMeetingApps)
        #expect(choice.computerAudio == .meetingApp && choice.resolved(meetingApps: []) == .chosen([zoom, chrome]))
        let stored = try JSONDecoder().decode(MeetingSourceChoice.self, from: JSONEncoder().encode(choice))
        #expect(stored == choice)
        choice.choose(nil, meetingApps: [])
        #expect(choice.computerAudio == .off && choice.custom == nil)
    }

    @Test func anUnknownBrowserIsAskedForAndNeverGuessed() {
        let choice = MeetingSourceChoice()
        #expect(MeetingApp.meet.knownMeetingApps.isEmpty)
        #expect(choice.needsBrowser(app: .browser, targetBundleID: nil))
        #expect(choice.resolved(meetingApps: []) == .chosen([]))
        #expect(!choice.needsBrowser(app: .meet, targetBundleID: "com.google.Chrome"))
    }
}
