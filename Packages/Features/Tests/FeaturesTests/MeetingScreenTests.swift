import AppCore
@testable import FeatureMeetings
import FeatureSettings
import FeatureSupport
import Foundation
import Testing
import os

/// Records what the screen asked of the capture.
private final class ScreenCapture: MeetingCapturing {
    private let bus = Broadcaster<MeetingCaptureState>()
    let titles = OSAllocatedUnfairLock<[String?]>(initialState: [])
    let draft = TranscriptID()
    func start(app: MeetingApp, mode: MeetingCaptureMode) async throws {
        bus.send(.capturing(app, mode: mode, since: Date()))
    }
    func stop() async -> TranscriptID? {
        bus.send(.idle)
        return draft
    }
    let subscribed = OSAllocatedUnfairLock(initialState: false)
    func state() -> AsyncStream<MeetingCaptureState> {
        let stream = bus.stream(initial: .idle)
        subscribed.withLock { $0 = true }
        return stream
    }
    func lines() -> AsyncStream<[CaptionLine]> { AsyncStream { _ in } }
    func ownsLiveSession() async -> Bool { true }
    func setTitle(_ title: String?) async { titles.withLock { $0.append(title) } }
    /// A stop from the menu bar or Live: the model only sees the states.
    func stoppedElsewhere() {
        bus.send(.stopping)
        bus.send(.idle)
    }
}

private final class PauseExtras: LiveSessionExtras {
    let pauses = OSAllocatedUnfairLock<[Bool]>(initialState: [])
    func setPaused(_ paused: Bool) async { pauses.withLock { $0.append(paused) } }
    func isPaused() async -> Bool { pauses.withLock { $0.last ?? false } }
    func levels() -> AsyncStream<Float> { AsyncStream { $0.finish() } }
    func notices() -> AsyncStream<LiveNotice> { AsyncStream { $0.finish() } }
    func setOverlayEnabled(_ enabled: Bool) async {}
    func isOverlayEnabled() async -> Bool { false }
    func presets() async -> [CaptionPreset] { [] }
    func activePreset() async -> CaptionPreset { CaptionPreset(name: "Subtle") }
    func setActivePreset(_ id: PresetID) async {}
    func commit(_ preset: CaptionPreset) async -> CaptionPreset { preset }
}

@MainActor @Suite("Meeting screen", .timeLimit(.minutes(1)))
struct MeetingScreenTests {
    private func model(_ capture: ScreenCapture, settings: InMemorySettingsStore = InMemorySettingsStore()) -> MeetingsModel {
        var services = AppServices.preview()
        services.meetingCapture = capture
        services.settings = settings
        return MeetingsModel(services: services)
    }

    private func settle(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test("the source choices are saved per app, and video chosen here is not the automatic setting")
    func sources() async {
        let settings = InMemorySettingsStore()
        let model = model(ScreenCapture(), settings: settings)
        await model.load()
        #expect(model.sourceChoice(for: .zoom).computerAudio == .meetingApp)
        model.chooseComputerAudio(.allApps, for: .zoom)
        model.chooseVideo(true, for: .browser)
        await model.loadSources()
        let stored = await settings.value(for: SettingsKey.meetingSources("zoom"), as: MeetingSourceChoice.self)
        #expect(stored?.computerAudio == .allApps)
        let policy = await settings.value(for: SettingsKey.meetingPolicy("browser"), as: MeetingPolicy.self)
        #expect(policy?.recordVideo != true, "automatic video is changed in Settings only")
        let video = await settings.value(for: SettingsKey.meetingSources("browser"), as: MeetingSourceChoice.self)?.video
        #expect(video == .meetingWindow)
        #expect(model.videoChoice(for: .browser) == .meetingWindow)
        #expect(model.sourceChoice(for: .teams).computerAudio == .meetingApp)
    }

    @Test("a choice made here is not undone by Settings, and the microphone named is the one used")
    func sharedChoices() async {
        let settings = InMemorySettingsStore()
        let meetings = model(ScreenCapture(), settings: settings)
        let pane = MeetingsSettingsModel(store: settings)
        await pane.load()
        let following = Task { await pane.observe() }
        defer { following.cancel() }
        try? await Task.sleep(for: .milliseconds(50))
        await meetings.load()
        meetings.chooseVideo(false, for: .zoom)
        pane.apply(.zoom) { $0.recordVideo = true }
        await pane.setBehavior(.autoTranscribe, for: .zoom)
        #expect(await settings.value(for: SettingsKey.meetingPolicy("zoom"), as: MeetingPolicy.self)?.recordVideo == true)
        #expect(meetings.videoChoice(for: .zoom) == .off, "the choice for this app stands beside the automatic setting")
        await settings.set("gone-headset", for: SettingsKey.inputDeviceUID)
        await meetings.loadSources()
        #expect(meetings.microphoneName == "System Default (chosen device disconnected)")
    }

    @Test("a planned name goes to the capture, the screen opens, and Back keeps the meeting running")
    func nameAndScreen() async {
        let capture = ScreenCapture()
        let model = model(capture)
        model.start()
        defer { model.stopFollowing() }
        await settle { capture.subscribed.withLock { $0 } }
        model.planTitle("  Release planning ", for: .zoom)
        await model.startCapture(.zoom, mode: .transcribeOnly)
        await settle { model.showsMeetingScreen }
        #expect(capture.titles.withLock { $0 } == ["Release planning"])
        #expect(model.meetingTitle == "Release planning")
        #expect(model.showsMeetingScreen)
        model.leaveMeetingScreen()
        #expect(!model.showsMeetingScreen && model.isCapturing)
        model.showMeetingScreen()
        #expect(model.showsMeetingScreen)
        model.rename("Roadmap")
        await model.stopCapture()
        #expect(capture.titles.withLock { $0 }.last == "Roadmap")
        #expect(!model.showsMeetingScreen && model.meetingTitle.isEmpty)
    }

    @Test("a name still being typed is committed on Stop, from the meeting screen or from elsewhere")
    func typedNameSurvivesStop() async {
        for elsewhere in [false, true] {
            let capture = ScreenCapture()
            let model = model(capture)
            model.start()
            await settle { capture.subscribed.withLock { $0 } }
            await model.startCapture(.zoom, mode: .transcribeOnly)
            await settle { model.isCapturing }
            model.titleDraft = "Typed, no Return"
            if elsewhere { capture.stoppedElsewhere() } else { await model.stopCapture() }
            await settle { capture.titles.withLock { $0.last == "Typed, no Return" } && model.captureState == .idle }
            #expect(capture.titles.withLock { $0 }.last == "Typed, no Return")
            #expect(model.titleDraft.isEmpty)
            model.stopFollowing()
        }
    }

    @Test("a planned name survives detection flapping, not the next meeting")
    func plannedNameSurvivesFlapping() async {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var services = AppServices.preview()
        services.settings = InMemorySettingsStore()
        let model = MeetingsModel(services: services, clock: { start.addingTimeInterval(60) })
        await model.handle(.started(.zoom, at: start))
        model.planTitle("Planning", for: .zoom)
        await model.handle(.ended(.zoom, at: start.addingTimeInterval(20)))
        await model.handle(.started(.zoom, at: start.addingTimeInterval(40)))
        #expect(model.plannedTitle(for: .zoom) == "Planning")
        await model.handle(.ended(.zoom, at: start.addingTimeInterval(50)))
        await model.handle(.started(.zoom, at: start.addingTimeInterval(3_600)))
        #expect(model.plannedTitle(for: .zoom).isEmpty)
    }

    @Test("the reminder after an automatic recording says video is recorded too")
    func reminderNamesVideo() async {
        for video in [true, false] {
            let settings = InMemorySettingsStore()
            await settings.set(
                MeetingPolicy(app: .zoom, behavior: .autoTranscribeAndRecord, recordVideo: video),
                for: SettingsKey.meetingPolicy("zoom"))
            let model = model(ScreenCapture(), settings: settings)
            await model.startCapture(.zoom, mode: .transcribeAndRecord, automatic: true)
            #expect(model.consentReminder == .zoom)
            #expect(model.consentReminderDetail == (video ? MeetingSourceText.videoConsentNote(.meetingWindow) : nil))
        }
    }

    @Test("a past meeting says which computer audio it asked for")
    func capturedAudioDescription() {
        let recording = Recording(tracks: [
            RecordingTrack(role: .mic, relativePath: "mic.caf"), RecordingTrack(role: .remote, relativePath: "remote.caf"),
        ])
        var meeting = Meeting(app: .zoom, startedAt: Date(), recording: recording)
        func description() -> String { MeetingRowInfo(meeting: meeting, title: "x").capturesDescription }
        #expect(description() == "Mic + system audio")
        meeting.capturedAudio = CapturedAudioInfo(microphone: true, computerAudio: .chosen([CapturedApp(bundleID: "z", name: "Zoom")]))
        #expect(description() == "Mic + Zoom")
        meeting.capturedAudio = CapturedAudioInfo(microphone: true, computerAudio: .allApps)
        #expect(description() == "Mic + all apps")
        meeting.recording = Recording(tracks: [RecordingTrack(role: .mic, relativePath: "mic.caf")])
        #expect(description() == "Mic only")
    }

    @Test("the words never claim more than the capture does")
    func words() {
        let note = MeetingSourceText.computerAudioNote(.meetingApp, app: .zoom, targetBundleID: nil)
        #expect(note == "The recording captures Zoom. The live transcript hears all computer audio.")
        let follows = MeetingSourceText.computerAudioNote(.meetingApp, app: .zoom, targetBundleID: nil, followsChoice: true)
        #expect(follows == "Only Zoom is recorded and transcribed from the computer.")
        #expect(
            MeetingSourceText.transcribeOnlyNote(MeetingSourceChoice(), onlyApp: "Zoom")
                == "Your microphone and Zoom are transcribed. Nothing is recorded.")
        #expect(MeetingSourceText.meetingAppName(.meet, targetBundleID: "com.apple.Safari") == "Safari")
        #expect(MeetingSourceText.meetingAppName(.meet, targetBundleID: nil) == "Meeting browser")
        #expect(MeetingSourceText.captureState(recording: true, video: true) == "Recording audio and video")
        #expect(MeetingSourceText.captureState(recording: false, video: false) == "Transcribing only")
    }

    @Test("pausing transcription pauses the meeting's session, and the flag does not outlive the meeting")
    func pauseTranscription() async {
        let capture = ScreenCapture()
        let extras = PauseExtras()
        var services = AppServices.preview()
        services.meetingCapture = capture
        services.liveExtras = extras
        services.settings = InMemorySettingsStore()
        let model = MeetingsModel(services: services)
        // Nothing to pause before a meeting: the user's own captions are never touched from here.
        await model.setTranscriptionPaused(true)
        #expect(extras.pauses.withLock { $0 }.isEmpty)
        model.start()
        defer { model.stopFollowing() }
        await settle { capture.subscribed.withLock { $0 } }
        await model.startCapture(.zoom, mode: .transcribeOnly)
        await settle { model.canPauseTranscription }
        await model.setTranscriptionPaused(true)
        #expect(model.transcriptionPaused)
        await model.stopCapture()
        #expect(!model.transcriptionPaused && !model.canPauseTranscription)
        #expect(extras.pauses.withLock { $0 } == [true])
    }

    @Test("free space is worded against the quality's own size")
    func roomForVideo() {
        #expect(MeetingVideoQuality.standard.roomNote(freeBytes: 500_000_000).contains("not enough to record"))
        #expect(MeetingVideoQuality.standard.roomNote(freeBytes: 1_500_000_000).contains("less than an hour"))
        #expect(MeetingVideoQuality.standard.roomNote(freeBytes: 8_300_000_000).contains("about 5 hours"))
        #expect(MeetingSourceText.pausedNote(recording: true).contains("Recording carries on"))
        #expect(MeetingSourceText.pausedNote(recording: false) == "What is said now is not transcribed.")
    }

    @Test("a stored choice from before a field existed keeps what it said")
    func oldChoiceDecodes() throws {
        let old = try JSONDecoder().decode(MeetingSourceChoice.self, from: Data(#"{"computerAudio":"allApps"}"#.utf8))
        #expect(old == MeetingSourceChoice(computerAudio: .allApps))
        let full = MeetingSourceChoice(computerAudio: .off, microphone: false, captionLanguage: .single("si"))
        #expect(try JSONDecoder().decode(MeetingSourceChoice.self, from: JSONEncoder().encode(full)) == full)
        #expect(!full.isValid)
    }

    @Test("a part turned off is saved per app and said in words; both off refuses to start")
    func partsOff() async {
        let capture = ScreenCapture()
        let settings = InMemorySettingsStore()
        let model = model(capture, settings: settings)
        await model.load()
        model.chooseMicrophoneOn(false, for: .zoom)
        model.chooseCaptionLanguage(.single("si"), for: .zoom)
        #expect(MeetingSourceText.records(model.sourceChoice(for: .zoom), app: .zoom, targetBundleID: nil) == "Records: Zoom, microphone off")
        model.chooseComputerAudio(.off, for: .zoom)
        await model.startCapture(.zoom, mode: .transcribeOnly)
        #expect(model.actionError == "Zoom: Choose a microphone or computer audio.")
        #expect(model.captureState == .idle && capture.titles.withLock { $0 }.isEmpty)
        let stored = await settings.value(for: SettingsKey.meetingSources("zoom"), as: MeetingSourceChoice.self)
        #expect(stored == MeetingSourceChoice(computerAudio: .off, microphone: false, captionLanguage: .single("si")))
        #expect(await settings.value(for: SettingsKey.languageMode, as: LanguageMode.self) == nil)
        #expect(model.sourceChoice(for: .teams) == MeetingSourceChoice())
    }
}

@Suite struct RunningSourceTextTests {
    private let chrome = CapturedApp(bundleID: "com.google.Chrome", name: "Chrome")

    // The running screen says what the session resolved, never what the choice would resolve to now.
    @Test func theSessionsResolvedComputerAudioIsShown() {
        func shown(_ selection: LiveSourceSelection?) -> String {
            MeetingSourceText.runningComputerAudio(selection, choice: MeetingSourceChoice(), app: .meet, targetBundleID: nil)
        }
        #expect(shown(LiveSourceSelection(microphone: true, computerAudio: .allApps)) == "All apps")
        #expect(shown(LiveSourceSelection(microphone: true, computerAudio: nil)) == "Off")
        #expect(shown(LiveSourceSelection(microphone: true, computerAudio: .chosen([chrome]))) != "Meeting browser")
        #expect(shown(nil) == "Meeting browser")
        #expect(MeetingSourceText.onlyHeard(.allApps) == nil)
        #expect(MeetingSourceText.onlyHeard(.chosen([])) == "the browser you choose")
        #expect(MeetingSourceText.onlyHeard(.chosen([chrome])) != nil)
    }
}
