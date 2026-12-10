import AppCore
import AppCoreTesting
import Foundation
import Synchronization
import Testing
import os

@testable import Meetings

private final class FakeDetector: MeetingDetector {
    let broadcaster = Broadcaster<MeetingEvent>()
    func events() -> AsyncStream<MeetingEvent> { broadcaster.stream() }
}

/// Holds a start open so a test can deliver a detector event in the middle of it.
private actor Latch {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private final class FakeSources: MeetingAudioSourceProviding {
    let remoteFailure: AppError?
    let log: CallLog
    let hold: Latch?
    let remoteHealth = AsyncStream.makeStream(of: AudioSourceHealth.self)
    /// Whether these sources can share a clock, and what they were told.
    let shares = Mutex(false)
    let origins = Mutex<[UInt64?]>([])
    /// Chunks the microphone has ready the moment it starts, and a remote source that is slow to start.
    let micChunks = Mutex(0)
    /// What the next captures are asked to hear, and in which language.
    let asked = Mutex<CapturedAudioInfo?>(nil)
    let language = Mutex<LanguageMode?>(nil)
    /// N7: whether the transcript follows the meeting's choice, and when captures were lent or ended.
    let follows = Mutex(false)
    let sharing = Mutex<[String]>([])
    var transcriptFollowsMeetingChoice: Bool { follows.withLock { $0 } }
    let retargets = Mutex<[ComputerAudio]>([])
    func retarget(_ source: any AudioSource, to audio: ComputerAudio) async throws { retargets.withLock { $0.append(audio) } }
    func withSharedCaptures(_ operation: @Sendable () async throws -> Void) async throws {
        sharing.withLock { $0.append("lend") }
        defer { sharing.withLock { $0.append("stop lending") } }
        try await operation()
    }
    func endSharedCaptures() async { sharing.withLock { $0.append("end") } }
    func capturedAudio(for app: MeetingApp) -> CapturedAudioInfo? { asked.withLock { $0 } }
    func captionLanguage(for app: MeetingApp) -> LanguageMode? { language.withLock { $0 } }
    let remoteDelay = Mutex<Latch?>(nil)
    func shareCaptureOrigin(_ hostTime: UInt64?) async -> Bool {
        guard shares.withLock({ $0 }) else { return false }
        origins.withLock { $0.append(hostTime) }
        return true
    }
    init(remoteFailure: AppError? = nil, log: CallLog, hold: Latch? = nil) {
        self.remoteFailure = remoteFailure
        self.log = log
        self.hold = hold
    }
    func micSource(deviceUID: String?) -> any AudioSource {
        StubSource(tag: .mic(deviceUID: nil), failure: nil, name: "mic", log: log, chunks: micChunks.withLock { $0 })
    }
    /// The Meetings override from Settings > Audio.
    func preferredMicDeviceUID() async -> String? { "usb-meetings" }
    func makeMicSource() async -> any AudioSource {
        await log.add("mic.device=\(await preferredMicDeviceUID() ?? "default")")
        await hold?.wait()
        return micSource(deviceUID: await preferredMicDeviceUID())
    }
    func remoteSource(for app: MeetingApp) -> any AudioSource {
        StubSource(
            tag: .app(bundleID: app.bundleIDs.first ?? "browser"), failure: remoteFailure, name: "remote", log: log, healthFeed: remoteHealth,
            hold: remoteDelay.withLock { $0 })
    }
}

private final class StubSource: AudioSource {
    let tag: AudioSourceTag
    let failure: AppError?
    let name: String
    let log: CallLog
    let healthFeed: (stream: AsyncStream<AudioSourceHealth>, continuation: AsyncStream<AudioSourceHealth>.Continuation)?
    let chunks: Int
    let hold: Latch?
    fileprivate init(
        tag: AudioSourceTag, failure: AppError?, name: String, log: CallLog,
        healthFeed: (stream: AsyncStream<AudioSourceHealth>, continuation: AsyncStream<AudioSourceHealth>.Continuation)? = nil,
        chunks: Int = 0, hold: Latch? = nil
    ) {
        self.chunks = chunks
        self.hold = hold
        self.healthFeed = healthFeed
        self.tag = tag
        self.failure = failure
        self.name = name
        self.log = log
    }
    func start() async throws -> AsyncStream<AudioChunk> {
        if let failure { throw failure }
        await log.add("\(name).start")
        await hold?.wait()
        let count = chunks
        let tag = tag
        // Like a real source, only a few seconds are kept for a consumer that is not reading.
        return AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            guard count > 0 else { return }
            Task {
                for index in 0..<count {
                    continuation.yield(AudioChunk(samples: [0.1], startSeconds: Double(index) / 10, source: tag))
                    try? await Task.sleep(for: .milliseconds(1))
                }
                continuation.finish()
            }
        }
    }
    func stop() async {
        healthFeed?.continuation.yield(.stopped)
        await log.add("\(name).stop")
    }
    var levels: AsyncStream<Float> { AsyncStream { $0.finish() } }
    var health: AsyncStream<AudioSourceHealth> { healthFeed?.stream ?? AsyncStream { $0.finish() } }
}

private final class FakeRecorder: BookmarkingRecorder {
    let log: CallLog
    let state = OSAllocatedUnfairLock(initialState: (started: false, bookmarks: [(TimeInterval, String)]()))
    let failStart: Bool
    init(log: CallLog, failStart: Bool = false) {
        self.log = log
        self.failStart = failStart
    }
    let micStarts = Mutex<[TimeInterval]>([])
    let micDrain = Mutex<Task<Void, Never>?>(nil)
    func start(config: RecordingConfig, mic: AsyncStream<AudioChunk>, remote: AsyncStream<AudioChunk>) async throws {
        let reader = Task { for await chunk in mic { micStarts.withLock { $0.append(chunk.startSeconds) } } }
        micDrain.withLock { $0 = reader }
        if failStart { throw RecorderError.insufficientDiskSpace(availableBytes: 1, requiredBytes: 2) }
        state.withLock { $0.started = true }
        await log.add("recorder.start:\(config.directory.lastPathComponent):video=\(config.includeVideo)")
    }
    let stopHold = Mutex<Latch?>(nil)
    func stop() async throws -> Recording {
        await log.add("recorder.stop")
        await stopHold.withLock { $0 }?.wait()
        return Recording(tracks: [RecordingTrack(role: .mix, relativePath: "mix.m4a")], duration: 42)
    }
    var isRecording: Bool { state.withLock { $0.started } }
    func addBookmark(at time: TimeInterval, note: String) async { state.withLock { $0.bookmarks.append((time, note)) } }
    let liveStart = Mutex<TimeInterval?>(nil)
    func setLiveStartOffset(_ seconds: TimeInterval) async { liveStart.withLock { $0 = seconds } }
    let videoTargets = Mutex<[String]>([])
    func setVideoTarget(_ bundleID: String) async { videoTargets.withLock { $0.append(bundleID) } }
    let videoSwitches = Mutex<[Bool]>([])
    func setVideo(_ on: Bool) async { videoSwitches.withLock { $0.append(on) } }
    let gapCalls = Mutex<[String]>([])
    /// Holds `noteConnectionLost` open; `lostEntered` opens once it has been called.
    let lostHold = Mutex<Latch?>(nil)
    let lostEntered = Latch()
    func noteConnectionLost(at time: TimeInterval, reason: String) async {
        gapCalls.withLock { $0.append("lost:\(time):\(reason)") }
        await lostEntered.open()
        await lostHold.withLock { $0 }?.wait()
    }
    func noteConnectionResumed(at time: TimeInterval) async { gapCalls.withLock { $0.append("resumed:\(time)") } }
    let videoSources = Mutex<[VideoSource]>([])
    func setVideoSource(_ source: VideoSource) async { videoSources.withLock { $0.append(source) } }
}

private actor FakeJobs: JobQueue {
    var enqueued: [Job] = []
    func enqueue(_ job: Job) async throws -> JobID {
        enqueued.append(job)
        return job.id
    }
    func enqueue(files: [URL], settings: JobSettings, recursive: Bool) async throws -> [JobID] { [] }
    func prioritize(_ id: JobID, to index: Int) async {}
    func pause(_ id: JobID) async {}
    func resume(_ id: JobID) async {}
    func cancel(_ id: JobID) async {}
    func retry(_ id: JobID) async {}
    func setMaxConcurrency(_ n: Int) async {}
    func jobs() async -> [Job] { enqueued }
    nonisolated func events() -> AsyncStream<JobEvent> { AsyncStream { $0.finish() } }
    func resumeInterrupted() async {}
}

private final class FakeLive: LiveSessionControlling {
    let log: CallLog
    let configs = Mutex<[LiveSessionConfig]>([])
    let transcriptID = TranscriptID()
    /// Holds `start` (the engine loading) or the next transcript ID query.
    let startHold = Mutex<Latch?>(nil)
    let idHold = Mutex<Latch?>(nil)
    private let active = Mutex<TranscriptID?>(nil)
    init(log: CallLog) { self.log = log }
    /// What the orchestrator reports as running: the meeting's own session, the user's, or nothing.
    func setActive(_ id: TranscriptID?) { active.withLock { $0 = id } }
    func activeTranscriptID() async -> TranscriptID? {
        await idHold.withLock { $0 }?.wait()
        return active.withLock { $0 }
    }
    func start(_ config: LiveSessionConfig) async throws {
        await log.add("live.start:diarize=\(config.diarize):save=\(config.saveAsTranscript)")
        configs.withLock { $0.append(config) }
        setActive(transcriptID)
        await startHold.withLock { $0 }?.wait()
        if case .micAndSystem(let uid, _) = config.source { await log.add("live.mic=\(uid ?? "default")") }
    }
    func stop() async -> TranscriptID? {
        await log.add("live.stop")
        return transcriptID
    }
    let reportedState = Mutex<LiveSessionState>(.idle)
    func state() -> AsyncStream<LiveSessionState> {
        let current = reportedState.withLock { $0 }
        return AsyncStream {
            $0.yield(current)
            $0.finish()
        }
    }
    func lines() -> AsyncStream<[CaptionLine]> { AsyncStream { $0.finish() } }
}

private struct Rig {
    let detector = FakeDetector()
    let settings = InMemorySettings()
    let meetings = InMemoryMeetings()
    let jobs = FakeJobs()
    let clock = ManualClock()
    let live: FakeLive
    let recorder: FakeRecorder
    let transcripts = InMemoryTranscripts()
    let controller: MeetingSessionController
    let sessionEvents: Collector<MeetingSessionEvent>

    let latch = Latch()

    let sources: FakeSources

    init(remoteFailure: AppError? = nil, recorderFails: Bool = false, holdStart: Bool = false) {
        let log = CallLog()
        self.live = FakeLive(log: log)
        let recorder = FakeRecorder(log: log, failStart: recorderFails)
        self.recorder = recorder
        let policies = MeetingPolicyStore(store: settings)
        let sources = FakeSources(remoteFailure: remoteFailure, log: log, hold: holdStart ? latch : nil)
        self.sources = sources
        controller = MeetingSessionController(
            detector: detector, policies: policies, consent: MeetingConsentStore(store: settings),
            sources: sources, makeRecorder: { _ in recorder },
            recordingsRoot: { URL(fileURLWithPath: "/tmp/earmark-test-root") }, meetings: meetings, jobs: jobs, live: live,
            transcripts: transcripts, clock: clock)
        sessionEvents = Collector(controller.events())
        self.logRef = log
    }
    let logRef: CallLog

    func setBehavior(_ b: MeetingBehavior, quiet: ClosedRange<Int>? = nil, video: Bool = false) async {
        await MeetingPolicyStore(store: settings).save(MeetingPolicy(app: .zoom, behavior: b, recordVideo: video))
    }
    func zoomStarted() async { await controller.handle(.started(.zoom, at: clock.now())) }
}

@Suite("Meeting session controller", .timeLimit(.minutes(1)))
struct ControllerTests {
    @Test("a part that is off gets no source, and the live transcript does not hear it either")
    func audioPartsOff() async throws {
        for microphone in [true, false] {
            let rig = Rig()
            let computer: ComputerAudio? = microphone ? nil : .allApps
            rig.sources.asked.withLock { $0 = CapturedAudioInfo(microphone: microphone, computerAudio: computer) }
            rig.sources.language.withLock { $0 = .single("si") }
            #expect(await rig.controller.startSession(app: .zoom, transcribe: true, record: true))
            await rig.controller.stopSession()
            let log = await rig.logRef.entries
            #expect(log.contains("mic.start") == microphone)
            #expect(log.contains("remote.start") == !microphone)
            let config = try #require(rig.live.configs.withLock { $0.first })
            #expect(config.languageMode == .single("si"))
            #expect(config.diarize == !microphone)
            if microphone {
                guard case .mic = config.source else { Issue.record("expected the microphone alone"); continue }
            } else {
                #expect(config.source == .system)
            }
            let meeting = try #require(try await rig.meetings.meetings().first)
            #expect(meeting.capturedAudio == CapturedAudioInfo(microphone: microphone, computerAudio: computer))
        }
    }

    @Test("with both parts off nothing starts")
    func bothPartsOff() async throws {
        let rig = Rig()
        rig.sources.asked.withLock { $0 = CapturedAudioInfo(microphone: false, computerAudio: nil) }
        #expect(await !rig.controller.startSession(app: .zoom, transcribe: true, record: true))
        #expect(await rig.logRef.entries.isEmpty)
        #expect(try await rig.meetings.meetings().isEmpty)
    }

    @Test("computer audio that cannot be captured with the microphone off is a failed recording, not a silent one")
    func remoteFailureWithoutMicrophone() async {
        let rig = Rig(remoteFailure: .deviceUnavailable)
        rig.sources.asked.withLock { $0 = CapturedAudioInfo(microphone: false, computerAudio: .allApps) }
        #expect(await !rig.controller.startSession(app: .zoom, transcribe: false, record: true))
        let log = await rig.logRef.entries
        #expect(!log.contains { $0.hasPrefix("recorder.start") })
    }

    @Test("captions already running: the meeting records without them and says so")
    func captionsAlreadyRunningRecord() async throws {
        let rig = Rig()
        rig.live.reportedState.withLock { $0 = .running }  // an unsaved session: no transcript ID
        await rig.controller.startSession(app: .zoom, transcribe: true, record: true)
        #expect(await rig.controller.currentSession?.recording == true)
        #expect(await rig.controller.currentSession?.transcribing == false)
        #expect(await !rig.controller.ownsLiveSession())
        let events = await rig.sessionEvents.settled()
        #expect(events.contains(.liveTranscriptUnavailable(message: MeetingSessionController.captionsBusyRecording)))
        _ = await rig.controller.stopSession()
        let log = await rig.logRef.entries
        #expect(!log.contains { $0.hasPrefix("live.") })
        #expect(try await rig.meetings.meetings().first?.transcriptID == nil)
    }

    @Test("the user can hand the live session to a recording that started without it")
    func attachLiveTranscript() async throws {
        let rig = Rig()
        rig.live.setActive(TranscriptID())
        rig.live.reportedState.withLock { $0 = .running }
        await rig.controller.startSession(app: .zoom, transcribe: true, record: true)
        #expect(await rig.controller.ownsLiveSession() == false)
        rig.live.reportedState.withLock { $0 = .idle }
        #expect(await rig.controller.attachLiveTranscript())
        #expect(await rig.controller.ownsLiveSession())
        #expect(rig.recorder.liveStart.withLock { $0 } != nil)
        #expect(await rig.controller.currentSession?.transcribing == true)
        await rig.controller.stopSession()
        #expect(try await rig.meetings.meetings().first?.transcriptID == rig.live.transcriptID)
    }

    @Test("captions already running: a transcribe-only meeting does not start, and is not turned into a recording")
    func captionsAlreadyRunningTranscribeOnly() async {
        let rig = Rig()
        rig.live.setActive(TranscriptID())
        rig.live.reportedState.withLock { $0 = .running }
        await rig.controller.startSession(app: .zoom, transcribe: true, record: false)
        #expect(await rig.controller.currentSession == nil)
        let events = await rig.sessionEvents.settled()
        #expect(events.contains(.failed(reason: MeetingSessionController.captionsBusyTranscribeOnly)))
        let log = await rig.logRef.entries
        #expect(!log.contains { $0.hasPrefix("live.") || $0.hasPrefix("recorder.") })
    }

    @Test("stopping a record-only meeting leaves the user's captions running")
    func recordOnlyDoesNotStopCaptions() async {
        let rig = Rig()
        rig.live.setActive(TranscriptID())
        await rig.controller.startSession(app: .zoom, transcribe: false, record: true)
        _ = await rig.controller.stopSession()
        #expect(await !rig.logRef.entries.contains("live.stop"))
    }

    @Test("captions the user restarted survive the meeting, which keeps its own transcript")
    func restartedCaptionsSurvive() async throws {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribe)
        await rig.zoomStarted()
        rig.live.setActive(TranscriptID())  // meeting captions stopped, the user's own started
        _ = await rig.controller.stopSession()
        #expect(await !rig.logRef.entries.contains("live.stop"))
        let meeting = try #require(try await rig.meetings.meetings().first)
        #expect(meeting.transcriptID == rig.live.transcriptID)
    }

    @Test("the live transcript belongs to the meeting from the start, so a crash does not strand its notes")
    func adoptsAtStart() async throws {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribe)
        try await rig.transcripts.save(Transcript(id: rig.live.transcriptID, title: "Live captions now", source: .liveCaptions))
        await rig.zoomStarted()
        let meeting = try #require(try await rig.meetings.meetings().first)
        #expect(meeting.transcriptID == rig.live.transcriptID)
        let draft = try #require(try await rig.transcripts.transcript(rig.live.transcriptID))
        #expect(draft.source == .meeting && draft.meetingID == meeting.id)
        #expect(draft.title == MeetingFinalizer.title(for: meeting))
    }

    @Test("a name given during the meeting is kept at stop")
    func keepsUserTitle() async throws {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribe)
        try await rig.transcripts.save(Transcript(id: rig.live.transcriptID, title: "Live captions now", source: .liveCaptions))
        await rig.zoomStarted()
        var draft = try #require(try await rig.transcripts.transcript(rig.live.transcriptID))
        draft.title = "Roadmap review"
        try await rig.transcripts.save(draft)
        _ = await rig.controller.stopSession()
        #expect(try await rig.transcripts.transcript(rig.live.transcriptID)?.title == "Roadmap review")
    }

    // MTG-AC-03 / -04
    @Test("a recorded meeting saves where the live clock started on the recording's")
    func liveStartOffsetSaved() async {
        let rig = Rig()
        await rig.controller.startSession(app: .zoom, transcribe: true, record: true)
        #expect(rig.recorder.liveStart.withLock { $0 } == 0)
        await rig.controller.stopSession()
    }

    @Test("sources and live captions count from the recording's origin")
    func sharedOrigin() async throws {
        let rig = Rig()
        rig.sources.shares.withLock { $0 = true }
        await rig.controller.startSession(app: .zoom, transcribe: true, record: true)
        let origins = rig.sources.origins.withLock { $0 }
        // Set and cleared for the sources, then again for the captions.
        #expect(origins.map { $0 != nil } == [true, false, true, false])
        #expect(origins[0] == origins[2])
        #expect(rig.recorder.liveStart.withLock { $0 } == 0)
        await rig.controller.stopSession()
    }

    @Test("on a shared clock the draft starts when the recording did, so times inserted on its page match")
    func draftStartsWithTheRecording() async throws {
        let rig = Rig()
        rig.sources.shares.withLock { $0 = true }
        let began = rig.clock.now()
        // The draft is created later than the recording: engines take a while to load.
        try await rig.transcripts.save(
            Transcript(id: rig.live.transcriptID, title: "Live captions now", source: .liveCaptions, createdAt: began.addingTimeInterval(8)))
        await rig.controller.startSession(app: .zoom, transcribe: true, record: true)
        #expect(try await rig.transcripts.transcript(rig.live.transcriptID)?.createdAt == began)
        await rig.controller.stopSession()
    }

    @Test("a computer audio source that is slow to start does not cost the start of the microphone")
    func slowRemoteStart() async throws {
        let rig = Rig()
        let latch = Latch()
        rig.sources.micChunks.withLock { $0 = 200 }
        rig.sources.remoteDelay.withLock { $0 = latch }
        let starting = Task { await rig.controller.startSession(app: .zoom, transcribe: false, record: true) }
        try await Task.sleep(for: .seconds(1))  // far more than the source itself keeps
        await latch.open()
        _ = await starting.value
        await rig.recorder.micDrain.withLock { $0 }?.value
        #expect(rig.recorder.micStarts.withLock { $0.count } == 200)
        #expect(rig.recorder.micStarts.withLock { $0.first } == 0)
        await rig.controller.stopSession()
    }

    @Test("computer audio that is being retried is reported, then said to be back")
    func remoteInterrupted() async {
        let rig = Rig()
        await rig.controller.startSession(app: .zoom, transcribe: false, record: true)
        rig.sources.remoteHealth.continuation.yield(.interrupted)
        rig.sources.remoteHealth.continuation.yield(.running)
        let events = await rig.sessionEvents.settled()
        #expect(events.contains(.remoteAudioInterrupted))
        #expect(events.last == .remoteAudioResumed)
        await rig.controller.stopSession()
    }

    @Test("computer audio waiting for its app is reported, then said to be back")
    func remoteWaiting() async {
        let rig = Rig()
        await rig.controller.startSession(app: .zoom, transcribe: false, record: true)
        rig.sources.remoteHealth.continuation.yield(.waitingForApp)
        rig.sources.remoteHealth.continuation.yield(.running)
        let events = await rig.sessionEvents.settled()
        #expect(events.contains(.remoteAudioState(.waitingForApp)))
        #expect(events.last == .remoteAudioResumed)
        await rig.controller.stopSession()
    }

    private static let zoomOnly = CapturedAudioInfo(
        microphone: true, computerAudio: .chosen([CapturedApp(bundleID: "us.zoom.xos", name: "Zoom")]))

    @Test("with the flag off the live transcript still hears all computer audio")
    func transcriptHearsEverythingWhenFlagOff() async {
        let rig = Rig()
        rig.sources.asked.withLock { $0 = Self.zoomOnly }
        await rig.controller.startSession(app: .zoom, transcribe: true, record: true)
        guard case .micAndSystem(_, let lanes) = rig.live.configs.withLock { $0 }.last?.source else {
            Issue.record("expected today's source")
            return
        }
        #expect(lanes)
        await rig.controller.stopSession()
    }

    @Test("the live transcript hears the meeting's choice from the recording's own captures", arguments: [true, false])
    func transcriptFollowsChoice(record: Bool) async {
        let rig = Rig()
        rig.sources.follows.withLock { $0 = true }
        rig.sources.asked.withLock { $0 = Self.zoomOnly }
        await rig.controller.startSession(app: .zoom, transcribe: true, record: record)
        guard case .computer(let audio, let microphone) = rig.live.configs.withLock { $0 }.last?.source else {
            Issue.record("expected the chosen app")
            return
        }
        #expect(audio == Self.zoomOnly.computerAudio)
        #expect(microphone != nil)
        await rig.controller.stopSession()
        let expected: [String] = record ? ["lend", "stop lending", "end"] : ["end"]
        let told = rig.sources.sharing.withLock { $0 }
        #expect(told == expected)
    }

    @Test("live capture states speak for the meeting only when nothing records", arguments: [true, false])
    func liveStatesNeverOverrideTheRecorder(record: Bool) async {
        let rig = Rig()
        #expect(await rig.controller.liveReportsCapture() == false)
        await rig.controller.startSession(app: .zoom, transcribe: true, record: record)
        #expect(await rig.controller.liveReportsCapture() == !record)
        await rig.controller.stopSession()
        #expect(await rig.controller.liveReportsCapture() == false)
    }

    @Test("choosing a browser mid-call gives the recorder its window")
    func chosenBrowserBecomesTheVideoTarget() async throws {
        let rig = Rig()
        rig.sources.asked.withLock { $0 = CapturedAudioInfo(microphone: true, computerAudio: .chosen([])) }
        await rig.controller.startSession(app: .meet, transcribe: false, record: true)
        try await rig.controller.changeComputerAudio(to: .chosen([CapturedApp(bundleID: "us.zoom.xos", name: "Zoom")]))
        #expect(rig.recorder.videoTargets.withLock { $0 }.isEmpty)
        let firefox = CapturedApp(bundleID: "org.mozilla.firefox", name: "Firefox")
        try await rig.controller.changeComputerAudio(to: .chosen([firefox]))
        #expect(rig.recorder.videoTargets.withLock { $0 } == ["org.mozilla.firefox"])
        #expect(await rig.controller.currentCapturedAudio?.computerAudio == .chosen([firefox]))
        await rig.controller.stopSession()
    }

    @Test("video asked for before the browser is known starts once one is chosen")
    func videoWaitsForTheBrowser() async throws {
        let rig = Rig()
        rig.sources.asked.withLock { $0 = CapturedAudioInfo(microphone: true, computerAudio: .chosen([])) }
        await rig.controller.startSession(app: .meet, transcribe: false, record: true, video: true)
        #expect(await rig.logRef.entries.contains { $0.hasPrefix("recorder.start:") && $0.hasSuffix("video=false") })
        #expect(await rig.sessionEvents.settled().contains(.recorder(.videoAwaitingBrowser)))
        let firefox = CapturedApp(bundleID: "org.mozilla.firefox", name: "Firefox")
        try await rig.controller.changeComputerAudio(to: .chosen([firefox]))
        #expect(rig.recorder.videoTargets.withLock { $0 } == ["org.mozilla.firefox"])
        #expect(rig.recorder.videoSwitches.withLock { $0 } == [true])
        await rig.controller.stopSession()
    }

    @Test("turning video off while it waits for the browser stays off, and a picked source needs no browser")
    func videoWaitCancelledOrPicked() async throws {
        let rig = Rig()
        rig.sources.asked.withLock { $0 = CapturedAudioInfo(microphone: true, computerAudio: .chosen([])) }
        await rig.controller.startSession(app: .meet, transcribe: false, record: true, video: true)
        await rig.controller.setVideo(false)
        try await rig.controller.changeComputerAudio(to: .chosen([CapturedApp(bundleID: "org.mozilla.firefox", name: "Firefox")]))
        #expect(rig.recorder.videoSwitches.withLock { $0 } == [false])
        await rig.controller.stopSession()

        let screen = VideoSource.picked(PickedVideoContent(kind: .display, label: "Whole screen"))
        await rig.controller.setNextVideoSource(screen)
        await rig.controller.startSession(app: .meet, transcribe: false, record: true, video: true)
        #expect(await rig.logRef.entries.last { $0.hasPrefix("recorder.start:") }?.hasSuffix("video=true") == true)
        await rig.controller.setVideoSource(.meetingWindow)
        #expect(rig.recorder.videoSources.withLock { $0 } == [.meetingWindow])
        await rig.controller.stopSession()
    }

    @Test("a meeting's browser is looked up once, however often it is asked for")
    func browserIsResolvedOncePerSession() {
        let probes = Mutex(0)
        let apps = SessionMeetingApps { _, _ in
            let probe = probes.withLock { count -> Int in
                count += 1
                return count
            }
            return [CapturedApp(bundleID: "browser.\(probe)", name: "Browser")]
        }
        let first = apps.begin(.meet, chosen: nil)
        #expect(apps.apps(for: .meet, chosen: nil) == first)
        #expect(apps.apps(for: .meet, chosen: nil) == first)
        #expect(probes.withLock { $0 } == 1)
        #expect(apps.begin(.meet, chosen: nil) != first)  // the next session looks again
    }

    @Test("an unknown browser is waited for: the transcript hears nothing else from the computer")
    func unknownBrowserIsNeverWidened() async {
        let rig = Rig()
        rig.sources.follows.withLock { $0 = true }
        rig.sources.asked.withLock { $0 = CapturedAudioInfo(microphone: true, computerAudio: .chosen([])) }
        await rig.controller.startSession(app: .zoom, transcribe: true, record: true)
        guard case .computer(let audio, _) = rig.live.configs.withLock({ $0 }).last?.source else {
            Issue.record("expected the waiting computer lane")
            return
        }
        #expect(audio == .chosen([]))
        await rig.controller.stopSession()
    }

    @Test("changing the source mid-meeting retargets the recording and is remembered on the meeting")
    func changeSourceWhileRecording() async throws {
        let rig = Rig()
        rig.sources.follows.withLock { $0 = true }
        rig.sources.asked.withLock { $0 = Self.zoomOnly }
        await rig.controller.startSession(app: .zoom, transcribe: true, record: true)
        let chrome = ComputerAudio.chosen([CapturedApp(bundleID: "com.google.Chrome", name: "Google Chrome")])
        try await rig.controller.changeComputerAudio(to: chrome)
        #expect(rig.sources.retargets.withLock { $0 } == [chrome])
        await #expect(throws: AppError.self) { try await rig.controller.changeComputerAudio(to: .chosen([])) }
        let id = try #require(await rig.controller.currentMeetingID)
        let saved = try await rig.meetings.meetings().first { $0.id == id }
        #expect(saved?.capturedAudio?.computerAudio == chrome)
        await rig.controller.stopSession()
    }

    @Test("computer audio the recording could not capture is left out of the transcript, never widened")
    func transcriptWithoutFailedComputerAudio() async {
        let rig = Rig(remoteFailure: .deviceUnavailable)
        rig.sources.follows.withLock { $0 = true }
        rig.sources.asked.withLock { $0 = Self.zoomOnly }
        await rig.controller.startSession(app: .zoom, transcribe: true, record: true)
        guard case .mic = rig.live.configs.withLock { $0 }.last?.source else {
            Issue.record("expected the microphone alone")
            return
        }
        await rig.controller.stopSession()
    }

    @Test("default policy prompts instead of starting")
    func askFirstPrompts() async {
        let rig = Rig()
        await rig.zoomStarted()
        let events = await rig.sessionEvents.settled()
        #expect(events == [.promptUser(.zoom, startedAt: rig.clock.now(), reason: .configured)])
        #expect(await rig.controller.currentSession == nil)
        #expect(await rig.logRef.entries.isEmpty)
    }

    @Test("doNothing ignores the meeting")
    func ignore() async {
        let rig = Rig()
        await rig.setBehavior(.doNothing)
        await rig.zoomStarted()
        #expect(await rig.sessionEvents.settled().isEmpty)
    }

    // MTG-AC-05
    @Test("autoTranscribe starts live transcription only")
    func autoTranscribe() async {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribe)
        await rig.zoomStarted()
        #expect(await rig.logRef.entries == ["live.start:diarize=true:save=true", "live.mic=usb-meetings"])
        let session = await rig.controller.currentSession
        #expect(session?.transcribing == true)
        #expect(session?.recording == false)
    }

    @Test("a transcribe-only meeting is saved as a meeting transcript named after the service")
    func transcribeOnlyIsNamed() async throws {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribe)
        await rig.zoomStarted()
        try await rig.transcripts.save(Transcript(id: rig.live.transcriptID, title: "Live captions", source: .liveCaptions))
        _ = await rig.controller.stopSession()
        let saved = try #require(await rig.transcripts.transcript(rig.live.transcriptID))
        #expect(saved.source == .meeting)
        #expect(saved.title.hasPrefix("Zoom meeting, "))
        #expect(saved.meetingID != nil)
    }

    @Test("a name given while the meeting runs survives a later checkpoint copy and the stop")
    func renameSurvivesStop() async throws {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribe)
        await rig.zoomStarted()
        try await rig.transcripts.save(Transcript(id: rig.live.transcriptID, title: "Live captions", source: .liveCaptions))
        await rig.controller.rename("  Release planning ")
        #expect(try await rig.transcripts.transcript(rig.live.transcriptID)?.title == "Release planning")
        _ = await rig.controller.stopSession()
        #expect(try await rig.transcripts.transcript(rig.live.transcriptID)?.title == "Release planning")
        #expect(try await rig.meetings.meetings().first?.title == "Release planning")
        #expect(await rig.controller.meetingTitle == nil, "the next meeting does not inherit it")
    }

    @Test("a name given before the start is the new meeting's name")
    func nameBeforeStart() async throws {
        let rig = Rig()
        await rig.controller.rename("Standup")
        await rig.controller.startSession(app: .zoom, transcribe: true, record: true)
        #expect(try await rig.meetings.meetings().first?.title == "Standup")
        _ = await rig.controller.stopSession()
        #expect(try await rig.meetings.meetings().first?.title == "Standup")
    }

    @Test("autoTranscribeAndRecord records both tracks, shows the indicator and the one-time consent reminder")
    func autoRecord() async {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribeAndRecord, video: true)
        await rig.zoomStarted()
        let events = await rig.sessionEvents.settled()
        #expect(events.contains(.consentNoticeRequired))
        #expect(events.contains(.recordingIndicator(true)))
        let log = await rig.logRef.entries
        #expect(log.contains("mic.start") && log.contains("remote.start"))
        #expect(log.contains("mic.device=usb-meetings"), "the recording uses the Meetings microphone choice")
        #expect(log.contains("live.mic=usb-meetings"), "live transcription of the meeting uses it too")
        #expect(log.contains { $0.hasPrefix("recorder.start:") && $0.hasSuffix("video=true") })
        #expect(await rig.controller.currentSession?.recordsVideo == true)

        // Once the user acknowledged the notice it is not requested again.
        await MeetingConsentStore(store: rig.settings).recordAcknowledged()
        _ = await rig.controller.stopSession()
        await rig.zoomStarted()
        let second = await rig.sessionEvents.settled().filter { $0 == .consentNoticeRequired }
        #expect(second.count == 1)
    }

    @Test("two concurrent starts open exactly one recording")
    func concurrentStartsAreRejected() async {
        let rig = Rig()
        async let first = rig.controller.startSession(app: .zoom, transcribe: true, record: true)
        async let second = rig.controller.startSession(app: .zoom, transcribe: true, record: true)
        _ = await (first, second)
        let log = await rig.logRef.entries
        #expect(log.filter { $0 == "mic.start" }.count == 1)
        #expect(log.filter { $0.hasPrefix("recorder.start:") }.count == 1)
        #expect(await rig.controller.currentSession != nil)
    }

    @Test("a meeting that ends while capture is still starting does not leave a recording running")
    func endedWhileStarting() async throws {
        let rig = Rig(holdStart: true)
        await rig.setBehavior(.autoTranscribeAndRecord)
        let starting = Task { await rig.zoomStarted() }
        while await !rig.logRef.entries.contains(where: { $0.hasPrefix("mic.device=") }) { try await Task.sleep(for: .milliseconds(5)) }
        await rig.controller.handle(.ended(.zoom, at: rig.clock.now()))
        await rig.latch.open()
        await starting.value
        #expect(await rig.controller.currentSession == nil, "the ended meeting must not stay recording")
        let log = await rig.logRef.entries
        #expect(log.contains("recorder.stop") && log.contains("live.stop") && log.contains("mic.stop"))
    }

    private func logged(_ rig: Rig, _ prefix: String) async throws {
        while await !rig.logRef.entries.contains(where: { $0.hasPrefix(prefix) }) { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test("captions still starting already belong to the meeting, and a stop then ends the session")
    func pendingLiveStartIsOwned() async throws {
        let rig = Rig()
        let hold = Latch()
        rig.live.startHold.withLock { $0 = hold }
        let starting = Task { await rig.controller.startSession(app: .zoom, transcribe: true, record: true) }
        try await logged(rig, "live.start")
        #expect(await rig.controller.ownsLiveSession())
        let stopping = Task { await rig.controller.stopSession() }
        try await Task.sleep(for: .milliseconds(60))
        await hold.open()
        _ = await stopping.value
        #expect(await starting.value)
        #expect(await rig.controller.currentSession == nil)
        let log = await rig.logRef.entries
        #expect(log.contains("live.stop") && log.contains("recorder.stop"))
    }

    @Test("quitting while a meeting starts waits for it and then stops it")
    func shutdownDuringStart() async throws {
        let rig = Rig(holdStart: true)
        let starting = Task { await rig.controller.startSession(app: .zoom, transcribe: false, record: true) }
        try await logged(rig, "mic.device=")
        #expect(await rig.controller.hasUnfinishedWork)
        let quitting = Task { await rig.controller.shutdown() }
        try await Task.sleep(for: .milliseconds(60))
        await rig.latch.open()
        await quitting.value
        #expect(await rig.logRef.entries.contains("recorder.stop"))
        #expect(await rig.jobs.enqueued.count == 1)
        _ = await starting.value
    }

    @Test("quitting while a meeting stops waits for the recording and its job")
    func shutdownDuringStop() async throws {
        let rig = Rig()
        let hold = Latch()
        rig.recorder.stopHold.withLock { $0 = hold }
        await rig.controller.startSession(app: .zoom, transcribe: false, record: true)
        let stopping = Task { await rig.controller.stopSession() }
        try await logged(rig, "recorder.stop")
        #expect(await rig.controller.hasUnfinishedWork)
        let quitting = Task {
            await rig.controller.shutdown()
            return await rig.jobs.enqueued.count
        }
        try await Task.sleep(for: .milliseconds(100))
        await hold.open()
        #expect(await quitting.value == 1)
        _ = await stopping.value
        #expect(await !rig.controller.hasUnfinishedWork)
    }

    @Test("a stop while the captions are being attached ends them and keeps the ended meeting")
    func stopDuringAttach() async throws {
        let rig = Rig()
        rig.live.setActive(TranscriptID())
        rig.live.reportedState.withLock { $0 = .running }
        await rig.controller.startSession(app: .zoom, transcribe: true, record: true)
        rig.live.reportedState.withLock { $0 = .idle }
        let hold = Latch()
        rig.live.idHold.withLock { $0 = hold }
        let attaching = Task { await rig.controller.attachLiveTranscript() }
        try await logged(rig, "live.mic=")
        try await Task.sleep(for: .milliseconds(30))
        let stopping = Task { await rig.controller.stopSession() }
        try await Task.sleep(for: .milliseconds(60))
        await hold.open()
        _ = await stopping.value
        #expect(await !attaching.value)
        #expect(await rig.logRef.entries.contains("live.stop"))
        let meeting = try #require(try await rig.meetings.meetings().first)
        #expect(meeting.endedAt != nil && meeting.recording != nil)
    }

    // MTG-AC-06
    @Test("quiet hours and exclusions fall back to asking")
    func quietHoursPrompt() async {
        let rig = Rig()
        let hour = Calendar.current.component(.hour, from: rig.clock.now())
        await MeetingPolicyStore(store: rig.settings).save(
            MeetingPolicy(app: .zoom, behavior: .autoTranscribeAndRecord, quietHours: hour...(hour + 1)))
        await rig.zoomStarted()
        let events = await rig.sessionEvents.settled()
        #expect(events.first == .promptUser(.zoom, startedAt: rig.clock.now(), reason: .quietHours))
        #expect(await rig.controller.currentSession == nil)
    }

    // MTG-AC-07
    @Test("meeting end stops capture, links the live transcript and queues finalization")
    func endQueuesFinalization() async throws {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribeAndRecord)
        await rig.zoomStarted()
        rig.clock.advance(by: 600)
        await rig.controller.handle(.ended(.zoom, at: rig.clock.now()))
        let log = await rig.logRef.entries
        #expect(log.firstIndex(of: "recorder.stop")! > log.firstIndex(of: "mic.stop")!)
        #expect(log.contains("live.stop"))
        let queued = try #require(await rig.jobs.enqueued.first)
        #expect(queued.kind == .finalizeMeeting)
        #expect(queued.transcriptID == rig.live.transcriptID)
        #expect(queued.input?.lastPathComponent.contains("Zoom") == true)
        let saved = try #require(await rig.meetings.saved.first)
        #expect(saved.endedAt == rig.clock.now())
        #expect(saved.recording?.duration == 42)
        #expect(saved.transcriptID == rig.live.transcriptID)
        let events = await rig.sessionEvents.settled()
        #expect(events.contains(.recordingIndicator(false)))
        #expect(events.contains(.sessionEnded(meetingID: saved.id, finalizationJob: queued.id)))
        #expect(await rig.controller.currentSession == nil)
    }

    @Test("transcribe-only meetings queue no finalization job")
    func transcribeOnlyNoJob() async {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribe)
        await rig.zoomStarted()
        await rig.controller.handle(.ended(.zoom, at: rig.clock.now()))
        #expect(await rig.jobs.enqueued.isEmpty)
    }

    @Test("ending before the prompt was answered dismisses it")
    func promptDismissed() async {
        let rig = Rig()
        await rig.zoomStarted()
        await rig.controller.handle(.ended(.zoom, at: rig.clock.now()))
        #expect(await rig.sessionEvents.settled().contains(.promptDismissed(.zoom)))
    }

    @Test("answering the prompt starts the chosen actions")
    func promptAnswer() async {
        let rig = Rig()
        await rig.zoomStarted()
        await rig.controller.startSession(app: .zoom, transcribe: true, record: true)
        #expect(await rig.controller.currentSession?.recording == true)
        await rig.controller.handle(.ended(.zoom, at: rig.clock.now()))
        #expect(await rig.sessionEvents.settled().contains(.promptDismissed(.zoom)) == false)
    }

    @Test("computer audio that gives up mid-meeting is reported; the meeting's own stop is not")
    func remoteDiesMidMeeting() async {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribeAndRecord)
        await rig.zoomStarted()
        rig.sources.remoteHealth.continuation.yield(.stopped)
        let events = await rig.sessionEvents.settled()
        #expect(events.contains { if case .remoteAudioUnavailable = $0 { true } else { false } })

        let clean = Rig()
        await clean.setBehavior(.autoTranscribeAndRecord)
        await clean.zoomStarted()
        _ = await clean.controller.stopSession()
        let after = await clean.sessionEvents.settled()
        #expect(!after.contains { if case .remoteAudioUnavailable = $0 { true } else { false } })
    }

    // MTG-AC-16
    @Test("denied system audio continues mic-only with a recovery event")
    func remoteDenied() async {
        let rig = Rig(remoteFailure: .permissionDenied(.systemAudioRecording))
        await rig.setBehavior(.autoTranscribeAndRecord)
        await rig.zoomStarted()
        let events = await rig.sessionEvents.settled()
        #expect(events.contains { if case .remoteAudioUnavailable = $0 { true } else { false } })
        #expect(await rig.controller.currentSession?.recording == true)
        let log = await rig.logRef.entries
        #expect(log.contains("mic.start"))
        #expect(!log.contains("remote.start"))
    }

    @Test("a recorder that cannot start (low disk) leaves transcription running")
    func recorderFails() async {
        let rig = Rig(recorderFails: true)
        await rig.setBehavior(.autoTranscribeAndRecord)
        await rig.zoomStarted()
        let events = await rig.sessionEvents.settled()
        #expect(events.contains { if case .recordingFailed = $0 { true } else { false } })
        let session = await rig.controller.currentSession
        #expect(session?.recording == false)
        #expect(session?.transcribing == true)
        let log = await rig.logRef.entries
        #expect(log.contains("mic.stop"))  // sources released when the recorder fails
    }

    // MTG-AC-17
    @Test("toggle auto-record flips the stored policy")
    func toggle() async {
        let rig = Rig()
        #expect(await rig.controller.toggleAutoRecord(for: .zoom).behavior == .autoTranscribeAndRecord)
        await rig.zoomStarted()
        #expect(await rig.controller.currentSession?.recording == true)
    }

    @Test("a second app's meeting is not started while one is active")
    func oneSessionAtATime() async {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribe)
        await rig.zoomStarted()
        await MeetingPolicyStore(store: rig.settings).save(MeetingPolicy(app: .teams, behavior: .autoTranscribe))
        await rig.controller.handle(.started(.teams, at: rig.clock.now()))
        #expect(await rig.controller.currentSession?.app == .zoom)
        #expect(await rig.logRef.entries.filter { $0.hasPrefix("live.start") }.count == 1)
    }

    // MTG-AC-14
    @Test("bookmarks are timed from when capture began, not from the detector's earlier meeting start")
    func bookmarkTiming() async {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribeAndRecord)
        let detectedAt = rig.clock.now()
        rig.clock.advance(by: 3)  // debounce elapsed before the event is handled
        await rig.controller.handle(.started(.zoom, at: detectedAt))
        rig.clock.advance(by: 90)
        await rig.controller.addBookmark(note: "decision")
        let marks = rig.recorder.state.withLock { $0.bookmarks }
        #expect(marks.count == 1)
        #expect(marks.first?.0 == 90)
        #expect(marks.first?.1 == "decision")
        #expect(await rig.sessionEvents.settled().contains(.bookmarkAdded(time: 90, note: "decision")))
        #expect(await rig.controller.currentSession?.startedAt == detectedAt)
    }

    @Test("bookmarks in a transcribe-only meeting are saved on the live transcript")
    func bookmarkTranscribeOnly() async {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribe)
        await rig.zoomStarted()
        rig.clock.advance(by: 30)
        await rig.controller.addBookmark(note: "action item")
        _ = await rig.controller.stopSession()
        let saved = await rig.transcripts.bookmarkStore
        #expect(saved.map(\.note) == ["action item"])
        #expect(saved.first?.time == 30)
        #expect(saved.first?.transcriptID == rig.live.transcriptID)
    }

    @Test("bookmark without a session is ignored")
    func bookmarkIdle() async {
        let rig = Rig()
        await rig.controller.addBookmark(note: "nothing")
        #expect(await rig.sessionEvents.settled().isEmpty)
    }

    @Test("detector events drive the controller end to end")
    func viaDetector() async {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribe)
        await rig.controller.start()
        rig.detector.broadcaster.send(.started(.zoom, at: rig.clock.now()))
        for _ in 0..<5000 where await rig.controller.currentSession == nil { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(await rig.controller.currentSession?.app == .zoom)
        rig.detector.broadcaster.send(.ended(.zoom, at: rig.clock.now()))
        for _ in 0..<5000 where await rig.controller.currentSession != nil { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(await rig.controller.currentSession == nil)
        await rig.controller.shutdown()
    }
}

@Suite("Stopping and what was captured", .timeLimit(.minutes(1)))
struct StopAndCaptureTests {
    @Test("a name committed while the meeting is being stopped still reaches it, and not the next one")
    func renameDuringStop() async throws {
        let rig = Rig()
        let latch = Latch()
        #expect(await rig.controller.startSession(app: .zoom, transcribe: false, record: true))
        rig.recorder.stopHold.withLock { $0 = latch }
        let stopping = Task { await rig.controller.stopSession() }
        for _ in 0..<2000 where await !rig.logRef.entries.contains("recorder.stop") { try await Task.sleep(for: .milliseconds(5)) }
        await rig.controller.rename("Roadmap")
        await latch.open()
        _ = await stopping.value
        #expect(try await rig.meetings.meetings().map(\.title) == ["Roadmap"])
        #expect(try await rig.meetings.meetings().first?.recording != nil)
        #expect(await rig.controller.meetingTitle == nil)
    }

    @Test("a meeting records which audio was asked for")
    func capturedAudio() async throws {
        let rig = Rig()
        #expect(await rig.controller.startSession(app: .zoom, transcribe: true, record: false))
        #expect(
            try await rig.meetings.meetings().first?.capturedAudio
                == CapturedAudioInfo(microphone: true, computerAudio: .allApps))
        _ = await rig.controller.stopSession()
        #expect(try await rig.meetings.meetings().first?.capturedAudio != nil)
    }
}

@Suite("Meeting session controller: connection loss (N5)", .timeLimit(.minutes(1)))
struct ConnectionLossControllerTests {
    @Test("a lost connection keeps the meeting, notes the gap, pauses video; resuming joins it again and marks the gap")
    func lostAndResumed() async {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribeAndRecord, video: true)
        await rig.zoomStarted()
        rig.clock.advance(by: 120)
        await rig.controller.connectionLost(reason: "networkDown")
        #expect(await rig.controller.currentSession != nil)
        #expect(await rig.controller.isWaitingForConnection)
        #expect(rig.recorder.gapCalls.withLock { $0 } == ["lost:120.0:networkDown"])
        #expect(rig.recorder.videoSwitches.withLock { $0 } == [false])
        // A second loss while waiting changes nothing.
        await rig.controller.connectionLost(reason: "sleep")
        #expect(rig.recorder.gapCalls.withLock { $0 }.count == 1)
        rig.clock.advance(by: 184)
        await rig.controller.connectionResumed()
        #expect(!(await rig.controller.isWaitingForConnection))
        #expect(rig.recorder.gapCalls.withLock { $0 }.last == "resumed:304.0")
        #expect(rig.recorder.videoSwitches.withLock { $0 } == [false, true])
        let marks = rig.recorder.state.withLock { $0.bookmarks }
        #expect(marks.count == 1)
        #expect(marks.first?.0 == 120)
        #expect(marks.first?.1 == "Connection lost, 3:04 not recorded")
        let events = await rig.sessionEvents.settled()
        #expect(events.contains(.connectionLost(reason: "networkDown")))
        #expect(events.contains(.connectionResumed(seconds: 184)))
        // It is still the same meeting: no second session was started.
        #expect(await rig.logRef.entries.filter { $0.hasPrefix("recorder.start") }.count == 1)
        #expect(await rig.controller.currentSession?.recordsVideo == true)
    }

    @Test("a call that returns while the loss is being noted leaves video on")
    func resumeDuringTheLossKeepsVideoOn() async {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribeAndRecord, video: true)
        await rig.zoomStarted()
        let hold = Latch()
        rig.recorder.lostHold.withLock { $0 = hold }
        let lost = Task { await rig.controller.connectionLost(reason: "networkDown") }
        await rig.recorder.lostEntered.wait()
        await rig.controller.connectionResumed()
        await hold.open()
        await lost.value
        #expect(!(await rig.controller.isWaitingForConnection))
        #expect(rig.recorder.videoSwitches.withLock { $0 } == [true])
    }

    @Test("video that was off stays off after the call returns")
    func videoStaysOff() async {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribeAndRecord)
        await rig.zoomStarted()
        await rig.controller.connectionLost(reason: "sleep")
        await rig.controller.connectionResumed()
        #expect(rig.recorder.videoSwitches.withLock { $0 }.isEmpty)
    }

    @Test("video the user turned off during the gap is not switched on again when the call returns")
    func videoTurnedOffDuringTheGapStaysOff() async {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribeAndRecord, video: true)
        await rig.zoomStarted()
        await rig.controller.connectionLost(reason: "networkDown")
        await rig.controller.setVideo(false)
        await rig.controller.connectionResumed()
        #expect(rig.recorder.videoSwitches.withLock { $0 } == [false, false])
        #expect(await rig.controller.currentSession?.recordsVideo == false)
    }

    @Test("stopping while waiting saves the meeting and queues finalization")
    func stopWhileWaiting() async {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribeAndRecord)
        await rig.zoomStarted()
        await rig.controller.connectionLost(reason: "networkDown")
        rig.clock.advance(by: 30)
        let job = await rig.controller.stopSession()
        #expect(job != nil)
        #expect(await rig.controller.currentSession == nil)
        #expect(await rig.sessionEvents.settled().contains { if case .sessionEnded = $0 { true } else { false } })
    }

    @Test("a transcribe-only meeting stopped while waiting keeps the gap on its transcript")
    func transcribeOnlyStopWhileWaiting() async {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribe)
        await rig.zoomStarted()
        rig.clock.advance(by: 60)
        await rig.controller.connectionLost(reason: "appReconnecting")
        rig.clock.advance(by: 45)
        _ = await rig.controller.stopSession()
        let saved = await rig.transcripts.bookmarkStore
        #expect(saved.map(\.note) == ["Connection lost, 0:45 not recorded"])
        #expect(saved.first?.time == 60)
    }

    @Test("resuming when nothing is waiting does nothing")
    func resumeWithoutLoss() async {
        let rig = Rig()
        await rig.setBehavior(.autoTranscribeAndRecord)
        await rig.zoomStarted()
        await rig.controller.connectionResumed()
        #expect(rig.recorder.gapCalls.withLock { $0 }.isEmpty)
        #expect(rig.recorder.state.withLock { $0.bookmarks }.isEmpty)
    }
}
