import AppCore
@testable import FeatureMeetings
import FeatureSupport
import Foundation
import Testing
import os

private final class VideoCapture: MeetingCapturing {
    private let bus = Broadcaster<MeetingCaptureState>()
    struct Log {
        var planned: [MeetingVideoChoice] = []
        var sources: [MeetingVideoChoice] = []
        var starts = 0
        var stops = 0
        var holding = false
        var announces = true
    }
    let log = OSAllocatedUnfairLock(initialState: Log())
    var entered: Bool { log.withLock { !$0.planned.isEmpty } }
    func setNextVideo(_ choice: MeetingVideoChoice) async { log.withLock { $0.planned.append(choice) } }
    func setVideoSource(_ choice: MeetingVideoChoice) async { log.withLock { $0.sources.append(choice) } }
    func start(app: MeetingApp, mode: MeetingCaptureMode) async throws {
        log.withLock { $0.starts += 1 }
        while log.withLock({ $0.holding }) { await Task.yield() }
        if log.withLock({ $0.announces }) { bus.send(.capturing(app, mode: mode, since: Date())) }
    }
    func stop() async -> TranscriptID? {
        log.withLock { $0.stops += 1 }
        bus.send(.idle)
        return nil
    }
    func state() -> AsyncStream<MeetingCaptureState> { bus.stream(initial: .idle) }
    func lines() -> AsyncStream<[CaptionLine]> { AsyncStream { $0.finish() } }
}

private struct Picker: MeetingVideoPicking {
    var result: MeetingVideoPick? = MeetingVideoPick(label: "Whole screen", isWholeScreen: true)
    func pick() async throws -> MeetingVideoPick? { result }
}

@MainActor @Suite("Meeting video choice", .timeLimit(.minutes(1)))
struct MeetingVideoTests {
    private func model(
        _ capture: VideoCapture, picker: Picker? = Picker(), flag: Bool = true,
        settings: InMemorySettingsStore = InMemorySettingsStore()
    ) async -> MeetingsModel {
        var services = AppServices.preview()
        services.meetingCapture = capture
        services.settings = settings
        services.videoPicker = picker
        var features = CaptureFeatures.off
        features[.systemContentPicker] = flag
        services.captureFeatures = features
        let model = MeetingsModel(services: services)
        await model.consent.load()
        await model.consent.acknowledge()
        return model
    }

    @Test("the picker is offered only with its flag, and closing it changes nothing")
    func offered() async {
        #expect(await model(VideoCapture(), flag: false).canPickVideo == false)
        #expect(await model(VideoCapture(), picker: nil).canPickVideo == false)
        let cancelled = await model(VideoCapture(), picker: Picker(result: nil))
        #expect(cancelled.canPickVideo)
        await cancelled.pickVideo(for: .zoom)
        #expect(cancelled.videoChoice(for: .zoom) == .off)
    }

    @Test("a pick is recorded by the next capture the user starts, once")
    func pickUsedOnce() async {
        let capture = VideoCapture()
        let model = await model(capture)
        await model.pickVideo(for: .zoom)
        let pick = model.videoChoice(for: .zoom)
        #expect(pick.title == "Whole screen")
        #expect(pick.isWholeScreen)
        await model.startCapture(.zoom, mode: .transcribeAndRecord)
        #expect(capture.log.withLock { $0.planned } == [pick])
        #expect(model.videoChoice(for: .zoom) == .off)
    }

    @Test("an automatic capture follows the automatic setting, not the choice made for captures by hand")
    func automaticUsesPolicy() async {
        let settings = InMemorySettingsStore()
        await settings.set(MeetingPolicy(app: .zoom, recordVideo: true), for: SettingsKey.meetingPolicy("zoom"))
        let capture = VideoCapture()
        let model = await model(capture, settings: settings)
        await model.load()
        model.chooseVideo(false, for: .zoom)
        await model.pickVideo(for: .zoom)
        await model.startCapture(.zoom, mode: .transcribeAndRecord, automatic: true)
        #expect(capture.log.withLock { $0.planned } == [.meetingWindow])
    }

    @Test("a transcribe-only capture records no video")
    func transcribeOnly() async {
        let capture = VideoCapture()
        let model = await model(capture)
        model.chooseVideo(true, for: .zoom)
        await model.startCapture(.zoom, mode: .transcribeOnly)
        #expect(capture.log.withLock { $0.planned } == [.off])
    }

    @Test("Stop while starting stops what then starts, and the meeting is not shown as running")
    func stopWhileStarting() async {
        for announces in [true, false] {
            let capture = VideoCapture()
            capture.log.withLock {
                $0.holding = true
                $0.announces = announces
            }
            let model = await model(capture)
            let starting = Task { await model.startCapture(.zoom, mode: .transcribeOnly) }
            while capture.log.withLock({ $0.starts }) == 0 { await Task.yield() }
            #expect(model.captureState == .starting)
            await model.stopCapture()
            capture.log.withLock { $0.holding = false }
            await starting.value
            #expect(model.captureState == .idle)
            #expect(!model.showsMeetingScreen)
            #expect(capture.log.withLock { $0.stops } == 2)
        }
    }

    @Test("window states say what happened and offer to choose again")
    func words() {
        #expect(MeetingVideoState.windowClosed.title == "Window closed: choose again")
        #expect(MeetingVideoState.windowClosed.canRetry)
        let pick = MeetingVideoChoice.picked(MeetingVideoPick(label: "Whole screen", isWholeScreen: true))
        #expect(MeetingSourceText.videoOnNote(pick, quality: .standard).hasSuffix(MeetingVideoText.wholeScreen))
        #expect(MeetingSourceText.videoOnNote(.meetingWindow, quality: .small).contains("Screen Recording"))
        #expect(MeetingSourceText.videoConsentNote(pick) == "Video of your whole screen is recorded too.")
    }
}

@MainActor @Suite("Menu bar meeting controls", .timeLimit(.minutes(1)))
struct MenuMeetingTests {
    private func model(_ capture: VideoCapture, consented: Bool) async -> MeetingsModel {
        var services = AppServices.preview()
        services.meetingCapture = capture
        services.settings = InMemorySettingsStore()
        let model = MeetingsModel(services: services)
        await model.consent.load()
        if consented { await model.consent.acknowledge() }
        await model.handle(.started(.zoom, at: Date()))
        return model
    }

    @Test("a detected call is offered with its choices, and they are the ready card's")
    func setup() async {
        let model = await model(VideoCapture(), consented: true)
        #expect(model.menuSetup?.title == "Zoom meeting detected")
        #expect(model.menuSetup?.computerAudio == "Zoom")
        model.menuSetMicrophone(false)
        await model.menuSetVideo(true)
        #expect(model.menuSetup?.microphone == false)
        let video: MeetingVideoChoice? = model.menuSetup?.video
        #expect(video == .meetingWindow)
        #expect(model.videoChoice(for: .zoom) == .meetingWindow)
        #expect(model.menuRunning == nil)
    }

    @Test("Record from the menu bar waits for the consent notice")
    func consent() async {
        let capture = VideoCapture()
        let model = await model(capture, consented: false)
        #expect(await model.menuStart(record: true))
        #expect(capture.log.withLock { $0.starts } == 0)
        #expect(model.pendingRecording?.app == .zoom)
    }

    @Test("Transcribe from the menu bar starts the capture")
    func transcribe() async {
        let capture = VideoCapture()
        let model = await model(capture, consented: false)
        #expect(await model.menuStart(record: false) == false)
        #expect(capture.log.withLock { $0.starts } == 1)
        #expect(model.menuSetup == nil)
    }
}

@Suite("Meeting leftovers")
struct MeetingLeftoverTests {
    @Test("computer audio that was asked for and never kept is said")
    func missingAudio() {
        var meeting = Meeting(app: .zoom, startedAt: Date())
        meeting.capturedAudio = CapturedAudioInfo(
            microphone: true, computerAudio: .chosen([CapturedApp(bundleID: "us.zoom.xos", name: "Zoom")]))
        meeting.recording = Recording(tracks: [RecordingTrack(role: .mic, relativePath: "mic.caf")])
        #expect(MeetingFinalizationNotice.missingAudio(of: meeting) == "No audio from Zoom was captured.")
        meeting.capturedAudio?.computerAudio = .allApps
        #expect(MeetingFinalizationNotice.missingAudio(of: meeting) == "No computer audio was captured.")
        meeting.recording?.tracks.append(RecordingTrack(role: .remote, relativePath: "remote.caf"))
        #expect(MeetingFinalizationNotice.missingAudio(of: meeting) == nil)
    }

    @Test("a video not yet joined to the audio can be attached")
    @MainActor func silentVideo() {
        var meeting = Meeting(app: .zoom, startedAt: Date(), transcriptID: TranscriptID())
        meeting.recording = Recording(tracks: [RecordingTrack(role: .video, relativePath: "a/video.mov")])
        #expect(MeetingRowInfo(meeting: meeting, title: "x").hasSilentVideo)
        meeting.recording = Recording(tracks: [RecordingTrack(role: .video, relativePath: "a/meeting.mov")])
        #expect(!MeetingRowInfo(meeting: meeting, title: "x").hasSilentVideo)
    }

    @Test("no background generation on 8 GB, and none while capturing")
    func background() async throws {
        #expect(!BackgroundGeneration.isAllowed(physicalMemory: 8 * 1_073_741_824))
        #expect(BackgroundGeneration.isAllowed(physicalMemory: 16 * 1_073_741_824))
        let looks = OSAllocatedUnfairLock(initialState: 0)
        let pauses = OSAllocatedUnfairLock(initialState: 0)
        try await BackgroundGeneration.waitForQuiet(
            isCapturing: {
                looks.withLock {
                    $0 += 1
                    return $0 < 3
                }
            },
            pause: { pauses.withLock { $0 += 1 } })
        #expect(pauses.withLock { $0 } == 2)
    }
}
