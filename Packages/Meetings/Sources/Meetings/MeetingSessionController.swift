import AppCore
import Darwin
import Foundation
import Synchronization

/// Creates the audio sources a meeting recording uses (backed by `AudioCapture`'s mic and app/system sources).
public protocol MeetingAudioSourceProviding: Sendable {
    func micSource(deviceUID: String?) -> any AudioSource
    /// Remote (everyone else) audio for the app, e.g. an app tap on its bundle ID.
    func remoteSource(for app: MeetingApp) -> any AudioSource
    /// The microphone the user chose for meetings (Settings > Audio: the Meetings override, else the global device);
    /// `nil` follows the system default.
    func preferredMicDeviceUID() async -> String?
    /// The microphone source for a session, honouring the Meetings device choice and voice processing.
    func makeMicSource() async -> any AudioSource
    /// The browser whose window video should show, for browser calls.
    func videoTargetBundleID(for app: MeetingApp) -> String?
    /// Until the next call, new sources and new live-caption lanes count their time from this host time
    /// (`mach_absolute_time` units); nil ends that. Returns false when they cannot.
    func shareCaptureOrigin(_ hostTime: UInt64?) async -> Bool
    /// What a recording of `app` is asked to hear (SCR-022); nil when these sources cannot say.
    func capturedAudio(for app: MeetingApp) -> CapturedAudioInfo?
    /// The spoken language chosen for this app's meetings; nil follows the user's setting.
    func captionLanguage(for app: MeetingApp) -> LanguageMode?
    /// True when the live transcript hears the meeting's computer-audio choice through the recording's own captures (N7).
    var transcriptFollowsMeetingChoice: Bool { get }
    /// Runs `operation`; live-caption lanes it creates are taken from the recording's captures.
    func withSharedCaptures(_ operation: @Sendable () async throws -> Void) async throws
    /// The meeting is over: its captures are not handed out again.
    func endSharedCaptures() async
    /// Changes what a running computer-audio source of these hears.
    func retarget(_ source: any AudioSource, to audio: ComputerAudio) async throws
    /// Builds that source's capture again now.
    func retry(_ source: any AudioSource) async
}

extension MeetingAudioSourceProviding {
    public func preferredMicDeviceUID() async -> String? { nil }
    public func makeMicSource() async -> any AudioSource { micSource(deviceUID: await preferredMicDeviceUID()) }
    public func videoTargetBundleID(for app: MeetingApp) -> String? { nil }
    public func shareCaptureOrigin(_ hostTime: UInt64?) async -> Bool { false }
    public func capturedAudio(for app: MeetingApp) -> CapturedAudioInfo? { nil }
    public func captionLanguage(for app: MeetingApp) -> LanguageMode? { nil }
    public var transcriptFollowsMeetingChoice: Bool { false }
    public func withSharedCaptures(_ operation: @Sendable () async throws -> Void) async throws { try await operation() }
    public func endSharedCaptures() async {}
    public func retarget(_ source: any AudioSource, to audio: ComputerAudio) async throws {
        guard let source = source as? any RetargetableAudioSource else {
            throw AppError.other("The audio source cannot be changed in this session.")
        }
        try await source.retarget(to: audio)
    }
    public func retry(_ source: any AudioSource) async {}

    /// Which audio parts are on for `app`: both unless what is asked for says otherwise.
    func audioParts(for app: MeetingApp) -> (microphone: Bool, computer: Bool) {
        guard let asked = capturedAudio(for: app) else { return (true, true) }
        return (asked.microphone, asked.computerAudio != nil)
    }
}

public struct MeetingSessionInfo: Sendable, Equatable {
    public var meetingID: MeetingID
    public var app: MeetingApp
    public var startedAt: Date
    public var transcribing: Bool
    public var recording: Bool
    public var recordsVideo: Bool
}

public enum MeetingSessionEvent: Sendable, Equatable {
    /// `askFirst` (or an auto behaviour downgraded by quiet hours / exclusions): show the notification (MTG-AC-04).
    case promptUser(MeetingApp, startedAt: Date, reason: MeetingDecisionReason)
    /// The meeting ended before the user answered the prompt.
    case promptDismissed(MeetingApp)
    case sessionStarted(MeetingSessionInfo)
    /// The one-time consent notice has not been acknowledged yet: show it / the reminder (MTG-AC-05, -11).
    case consentNoticeRequired
    /// Persistent recording indicator on/off (MTG-AC-10).
    case recordingIndicator(Bool)
    /// System/app audio permission denied or capture failed: continuing mic-only with recovery steps (MTG-AC-16).
    case remoteAudioUnavailable(reason: String)
    /// Remote capture delivers only zero buffers (silent permission denial).
    case remoteAudioSilent
    /// The computer-audio capture failed and is being retried.
    case remoteAudioInterrupted
    /// The computer audio is waiting for its app, quiet, reconnecting or perhaps not permitted (SCR-022).
    case remoteAudioState(AudioSourceHealth)
    /// Sound arrived again after ``remoteAudioSilent``, ``remoteAudioState(_:)`` or ``remoteAudioInterrupted``.
    case remoteAudioResumed
    /// The recorder's microphone went away or came back.
    case microphoneChanged
    case recordingFailed(reason: String)
    /// The recording runs without a live transcript (the user's own captions already have the session).
    case liveTranscriptUnavailable(message: String)
    case recorder(RecorderEvent)
    /// The call went away (N5): the meeting is kept and waits. `reason` is a `ConnectionLossReason` raw value.
    case connectionLost(reason: String)
    /// The call came back and the same meeting goes on; `seconds` were not recorded.
    case connectionResumed(seconds: TimeInterval)
    /// A bookmark was added at `time` seconds on the recording / live transcript timeline (MTG-AC-14).
    case bookmarkAdded(time: TimeInterval, note: String)
    case sessionEnded(meetingID: MeetingID, finalizationJob: JobID?)
    case failed(reason: String)
}

/// Ties detection, policy, capture, recording and finalization together (MTG-AC-04, -05, -07, -14, -16, -17).
/// One meeting session at a time; the live transcript comes from `LiveSessionControlling`, the recording from the
/// recorder, and the post-meeting pass is queued as a `.finalizeMeeting` job.
public actor MeetingSessionController {
    private struct Active {
        var info: MeetingSessionInfo
        var meeting: Meeting
        var recorder: (any BookmarkingRecorder)?
        var directory: URL?
        var mic: (any AudioSource)?
        var remote: (any AudioSource)?
        var helpers: [Task<Void, Never>]
        /// Follows the computer-audio source's health. Cancelled before the sources are stopped, so our own stop is not
        /// reported as a failure.
        var remoteWatcher: Task<Void, Never>?
        /// Quiet is news only for chosen apps; the watcher asks, because the choice can change.
        var quietIsNews = QuietIsNews()
        /// The same for the microphone.
        var micWatcher: Task<Void, Never>?
        /// When capture actually began; bookmark times and the recording timeline are measured from here, not from the
        /// detector's (earlier) meeting start.
        var timelineStart: Date
        /// When the recording's own time zero was, if there is one.
        var recordingStartedAt: Date?
        /// The host time the recording counts from, when the sources share it.
        var captureOrigin: UInt64?
        /// The live transcript counts on the recording's clock.
        var liveSharesClock = false
        var startedLive = false
        /// N7 for this meeting: decided once, when it starts.
        var followsChoice = false
        var videoSource = VideoSource.meetingWindow
        var videoAwaitsBrowser = false
        var liveTranscriptID: TranscriptID?
        var bookmarks: [RecordingManifest.Bookmark] = []
        /// The call is away (N5): when it went, on the recording's timeline, and whether video has to come back.
        var gap: OpenGap?
    }

    private struct OpenGap {
        var start: TimeInterval
        var reason: String
        var videoWasOn: Bool
    }

    public typealias RecorderFactory = @Sendable (RecordingSession) -> any BookmarkingRecorder
    /// The user's spoken language and translation target for a meeting's live transcript, read when it starts.
    public typealias CaptionSettings = @Sendable () async -> (language: LanguageMode, translateTo: LanguageCode?)

    private let detector: any MeetingDetector
    private let policies: MeetingPolicyStore
    private let consent: MeetingConsentStore
    private let sources: any MeetingAudioSourceProviding
    private let makeRecorder: RecorderFactory
    private let recordingsRoot: @Sendable () async -> URL
    private let meetings: any MeetingRepository
    private let jobs: (any JobQueue)?
    private let live: (any LiveSessionControlling)?
    private let transcripts: (any TranscriptRepository)?
    private let captionSettings: CaptionSettings
    private let clock: any MeetingClock
    private let calendar: Calendar
    private let broadcaster = Broadcaster<MeetingSessionEvent>()
    private var active: Active?
    /// Set synchronously when `startSession` begins, because it suspends many times before `active` exists.
    private var starting = false
    private var attaching = false
    /// Stops in flight. `active` is already nil while the recorder is being closed.
    private var stops = 0
    /// The meeting being stopped, so a name committed during the stop still reaches it.
    private var stopping: Meeting?
    /// The meeting's live session is starting and not yet recorded on `active`; it already belongs to the meeting.
    private var liveStartPending = false
    /// Whether the meeting whose live session is starting also records.
    private var pendingStartRecords = false
    private var startingMeetingID: MeetingID?
    /// The app whose session is being started, and whether the detector reported its meeting over meanwhile. Without
    /// this an `.ended` that lands while the (slow, suspending) start is in flight is dropped and the recording runs on.
    private var startingApp: MeetingApp?
    private var endedWhileStarting = false
    /// The folder a session that is still starting is about to write, so crash recovery never mistakes it for a leftover.
    private var startingDirectory: URL?
    /// The name the user gave the meeting before or while it started (SCR-023).
    private var requestedTitle: String?
    private var nextVideoSource = VideoSource.meetingWindow
    private var pendingPrompts: [MeetingApp: Date] = [:]
    private var listener: Task<Void, Never>?
    private let log = AppLog.logger("meetings.session")

    public init(
        detector: any MeetingDetector, policies: MeetingPolicyStore, consent: MeetingConsentStore,
        sources: any MeetingAudioSourceProviding, makeRecorder: @escaping RecorderFactory,
        recordingsRoot: @escaping @Sendable () async -> URL,
        meetings: any MeetingRepository, jobs: (any JobQueue)? = nil, live: (any LiveSessionControlling)? = nil,
        transcripts: (any TranscriptRepository)? = nil,
        captionSettings: @escaping CaptionSettings = { (.default, nil) },
        clock: any MeetingClock = SystemMeetingClock(), calendar: Calendar = .current
    ) {
        self.detector = detector
        self.policies = policies
        self.consent = consent
        self.sources = sources
        self.makeRecorder = makeRecorder
        self.recordingsRoot = recordingsRoot
        self.meetings = meetings
        self.jobs = jobs
        self.live = live
        self.transcripts = transcripts
        self.captionSettings = captionSettings
        self.clock = clock
        self.calendar = calendar
    }

    public nonisolated func events() -> AsyncStream<MeetingSessionEvent> { broadcaster.stream() }
    public var currentSession: MeetingSessionInfo? { active?.info }
    /// True while the running live caption session is the one this meeting started.
    public var currentMeetingID: MeetingID? { active?.info.meetingID }

    /// A session is starting, stopping or taking over the captions.
    public var isBusy: Bool { starting || stops > 0 || attaching }
    /// Something quitting now would cut short.
    /// The running or starting meeting, so a stop that arrives during a start knows which one it stopped.
    public var activeOrStartingMeetingID: MeetingID? { active?.info.meetingID ?? startingMeetingID }
    /// The name given to the running or about-to-start meeting.
    public var meetingTitle: String? { active.map { $0.meeting.title } ?? requestedTitle }

    /// Names the running meeting, or the next one to start. Empty or nil gives the naming back to Earmark. Goes through
    /// the controller because it saves its own copy of the meeting again at stop.
    public func rename(_ title: String?) async {
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let given = (name?.isEmpty ?? true) ? nil : name
        // A name that arrives during a stop belongs to the meeting being stopped, never to the next one.
        if active == nil, !starting, var meeting = stopping {
            meeting.title = given
            stopping = meeting
            try? await meetings.save(meeting)
            await retitle(meeting.transcriptID) { self.stopping }
            return
        }
        requestedTitle = given
        guard var state = active else { return }
        state.meeting.title = given
        active = state
        try? await meetings.save(state.meeting)
        await retitle(state.liveTranscriptID ?? state.meeting.transcriptID) {
            active?.meeting.id == state.meeting.id ? active?.meeting : nil
        }
    }

    /// `latest` is read after the header: a later rename may have landed meanwhile, and the latest one wins.
    private func retitle(_ id: TranscriptID?, latest: () -> Meeting?) async {
        guard let id, let transcripts, var header = try? await transcripts.transcript(id), let meeting = latest() else { return }
        header.title = MeetingFinalizer.title(for: meeting)
        try? await transcripts.save(header)
    }
    public var hasUnfinishedWork: Bool { active != nil || isBusy }

    /// Waits for a start or stop in flight, never longer than `timeout`. Returns false when it ran out.
    @discardableResult
    public func waitUntilIdle(timeout: Duration = .seconds(12)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while isBusy {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    public func ownsLiveSession() async -> Bool {
        // Counted from before the engine loads, so a captions control cannot cancel it as the user's own.
        if liveStartPending { return true }
        guard let state = active, state.startedLive, let live else { return false }
        let running = await live.activeTranscriptID()
        return running != nil && running == state.liveTranscriptID
    }
    /// Whether the live session's capture states and device changes are the meeting's: it is the meeting's own and no
    /// recorder runs, whose sources would otherwise speak for the meeting.
    public func liveReportsCapture() async -> Bool {
        if liveStartPending { return !pendingStartRecords }
        guard await ownsLiveSession() else { return false }
        return active?.recorder == nil
    }

    /// What the running meeting is asked to hear.
    public var currentCapturedAudio: CapturedAudioInfo? { active?.meeting.capturedAudio }

    /// The browser a choice of computer audio names, when it names exactly one.
    public static func browserChosen(in audio: ComputerAudio) -> String? {
        guard audio.mode == .chosenApps, audio.apps.count == 1, let id = audio.apps.first?.bundleID,
            BrowserSignature.defaults.contains(where: { $0.captureBundleID == id })
        else { return nil }
        return id
    }

    /// Recording folders owned by this controller right now (running, or about to be created); crash recovery skips them.
    public var activeRecordingDirectories: [URL] { [active?.directory, startingDirectory].compactMap { $0 } }

    /// Starts reacting to detector events. Idempotent.
    public func start() {
        guard listener == nil else { return }
        let stream = detector.events()
        listener = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                await self.handle(event)
            }
        }
    }

    public func shutdown() async {
        listener?.cancel()
        listener = nil
        _ = await stopSession()
        await waitUntilIdle()
    }

    // MARK: Detector events

    public func handle(_ event: MeetingEvent) async {
        switch event {
        case .started(let app, let at):
            guard active == nil, !starting else { return }
            let decision = await policies.decide(for: app, now: clock.now())
            switch decision.action {
            case .ignore: break
            case .promptUser:
                pendingPrompts[app] = at
                broadcaster.send(.promptUser(app, startedAt: at, reason: decision.reason))
            case .transcribe:
                await startSession(app: app, startedAt: at, transcribe: true, record: false, video: false)
            case .transcribeAndRecord:
                await startSession(app: app, startedAt: at, transcribe: true, record: true, video: decision.recordVideo)
            }
        case .ended(let app, _):
            if starting, startingApp == app { endedWhileStarting = true }
            if pendingPrompts.removeValue(forKey: app) != nil { broadcaster.send(.promptDismissed(app)) }
            if active?.info.app == app { _ = await stopSession() }
        }
    }

    /// The user answered the prompt (or chose to start manually from the menu bar).
    /// Returns false when no session could be started. One that was stopped again while starting still counts.
    @discardableResult
    public func startSession(
        app: MeetingApp, startedAt: Date? = nil, transcribe: Bool, record: Bool, video: Bool = false
    ) async -> Bool {
        guard active == nil, !starting, transcribe || record else { return active != nil }
        let parts = sources.audioParts(for: app)
        guard parts.microphone || parts.computer else {
            requestedTitle = nil
            broadcaster.send(.failed(reason: "Choose a microphone or computer audio."))
            return false
        }
        starting = true
        startingApp = app
        endedWhileStarting = false
        defer {
            starting = false
            startingApp = nil
            endedWhileStarting = false
            startingDirectory = nil
            startingMeetingID = nil
            liveStartPending = false
            // A start that failed does not hand its name to the next meeting.
            if active == nil { requestedTitle = nil }
        }
        pendingPrompts[app] = nil
        // Spent by this start: the next one says again what it wants.
        let videoSource = nextVideoSource
        nextVideoSource = .meetingWindow
        // A browser's window is not picked by guessing: video waits until the browser is known.
        let awaitsBrowser =
            record && video && videoSource == .meetingWindow && (app == .meet || app == .browser)
            && sources.videoTargetBundleID(for: app) == nil
        let video = video && !awaitsBrowser
        let started = startedAt ?? clock.now()
        // A transcribe-only meeting has the live transcript alone, whose computer audio is everything.
        let everything: ComputerAudio? = parts.computer ? .allApps : nil
        // With N7 the transcript hears the choice too, so it is what a transcribe-only meeting is asked for.
        let follows = sources.transcriptFollowsMeetingChoice
        let heard =
            record || follows
            ? sources.capturedAudio(for: app) : CapturedAudioInfo(microphone: parts.microphone, computerAudio: everything)
        var meeting = Meeting(app: app, startedAt: started, capturedAudio: heard, title: requestedTitle)
        startingMeetingID = meeting.id
        try? await meetings.save(meeting)
        var info = MeetingSessionInfo(
            meetingID: meeting.id, app: app, startedAt: started, transcribing: transcribe, recording: false, recordsVideo: false)
        var state = Active(info: info, meeting: meeting, helpers: [], timelineStart: clock.now())
        state.followsChoice = follows
        state.videoSource = videoSource
        state.videoAwaitsBrowser = awaitsBrowser

        if record {
            if await consent.needsNotice() { broadcaster.send(.consentNoticeRequired) }
            await beginRecording(&state, video: video)
            info.recording = state.recorder != nil
            info.recordsVideo = state.recorder != nil && video
            state.info = info
        }
        if transcribe, let live, await Self.isBusy(live) {
            // The user's captions keep their session: never adopted, never stopped. Nothing is recorded that was not
            // asked for, so a transcribe-only meeting cannot start at all.
            info.transcribing = false
            state.info = info
            if info.recording {
                broadcaster.send(.liveTranscriptUnavailable(message: Self.captionsBusyRecording))
            } else {
                broadcaster.send(.failed(reason: Self.captionsBusyTranscribeOnly))
            }
        } else if transcribe, let live {
            do {
                liveStartPending = true
                pendingStartRecords = state.recorder != nil
                let sharesClock = try await startLive(live, state)
                // Remember which live session is this meeting's, so stopping the meeting never touches another one.
                state.startedLive = true
                await noteLiveStart(&state, sharesClock: sharesClock)
                state.liveTranscriptID = await live.activeTranscriptID()
                await adoptLiveTranscript(&state)
            } catch {
                liveStartPending = false
                broadcaster.send(.failed(reason: "Live transcription failed to start: \(error)"))
                info.transcribing = false
                state.info = info
            }
        }
        guard info.recording || info.transcribing else {
            state.remoteWatcher?.cancel()
            await sources.endSharedCaptures()
            meeting.deletedAt = clock.now()
            try? await meetings.save(meeting)
            return false
        }
        // Bookmarks count on the recording's clock; without a recording, on the live transcript's.
        state.timelineStart = state.recordingStartedAt ?? clock.now()
        active = state
        liveStartPending = false
        broadcaster.send(.sessionStarted(info))
        if info.recording { broadcaster.send(.recordingIndicator(true)) }
        if awaitsBrowser, info.recording { broadcaster.send(.recorder(.videoAwaitingBrowser)) }
        // Renamed while capture was starting.
        if requestedTitle != state.meeting.title { await rename(requestedTitle) }
        // The meeting ended while capture was still starting: finish it now instead of recording an empty room forever.
        if endedWhileStarting { _ = await stopSession() }
        return true
    }

    /// Starts live captions on the recording's clock when there is one. Returns whether they share it.
    private func startLive(_ live: any LiveSessionControlling, _ state: Active) async throws -> Bool {
        let config = await liveConfig(for: state)
        var shares = false
        if let origin = state.captureOrigin { shares = await sources.shareCaptureOrigin(origin) }
        do {
            // Only a running recording has captures to lend.
            if state.recorder != nil, state.followsChoice {
                try await sources.withSharedCaptures { try await live.start(config) }
            } else {
                try await live.start(config)
            }
        } catch {
            if shares { _ = await sources.shareCaptureOrigin(nil) }
            throw error
        }
        if shares { _ = await sources.shareCaptureOrigin(nil) }
        return shares
    }

    /// The live transcript's time zero on the recording's clock: nothing when they share it, else the live session
    /// started that long after the recorder did.
    private func noteLiveStart(_ state: inout Active, sharesClock: Bool) async {
        guard let began = state.recordingStartedAt else { return }
        state.liveSharesClock = sharesClock
        await state.recorder?.setLiveStartOffset(sharesClock ? 0 : max(0, clock.now().timeIntervalSince(began)))
    }

    private func liveConfig(for state: Active) async -> LiveSessionConfig {
        let app = state.info.app
        let captions = await captionSettings()
        let parts = sources.audioParts(for: app)
        let follows = state.followsChoice
        var computer: ComputerAudio? = parts.computer ? .allApps : nil
        if follows, let asked = state.meeting.capturedAudio {
            computer = asked.computerAudio
            // The recording could not capture it and carries on with the microphone; so does the transcript.
            if parts.microphone, state.recorder != nil, state.remote == nil { computer = nil }
        }
        let source: CaptureSource
        if let computer {
            let uid = parts.microphone ? await sources.preferredMicDeviceUID() : nil
            if computer.mode == .allApps {
                source = parts.microphone ? .micAndSystem(deviceUID: uid, lanes: true) : .system
            } else {
                // Exactly the chosen apps: never widened to all computer audio.
                source = .computer(computer, microphone: parts.microphone ? MicrophoneChoice(deviceUID: uid) : nil)
            }
        } else {
            source = .mic(deviceUID: await sources.preferredMicDeviceUID())
        }
        return LiveSessionConfig(
            source: source, languageMode: sources.captionLanguage(for: app) ?? captions.language, diarize: computer != nil,
            translateTo: captions.translateTo, saveAsTranscript: true)
    }

    /// Changes what this meeting hears from the computer: the recording and a following transcript switch together,
    /// and the stored description of the meeting follows. Turning computer audio on or off is not possible.
    public func changeComputerAudio(to audio: ComputerAudio) async throws {
        let refused = AppError.other("The audio source cannot be changed in this session.")
        guard let state = active, audio.isValid else { throw refused }
        let meetingID = state.info.meetingID
        if let remote = state.remote {
            try await sources.retarget(remote, to: audio)
        } else if state.recorder == nil, state.followsChoice, state.startedLive, let live {
            try await live.changeComputerAudio(to: audio)
        } else {
            throw refused
        }
        // A browser call that did not know its browser can record the window of the one now chosen.
        if state.info.app == .meet || state.info.app == .browser, let browser = Self.browserChosen(in: audio) {
            await state.recorder?.setVideoTarget(browser)
            // Video was asked for and only waited for the browser.
            if active?.info.meetingID == meetingID, active?.videoAwaitsBrowser == true { await setVideo(true) }
            active?.videoAwaitsBrowser = false
        }
        state.quietIsNews.set(audio.mode == .chosenApps)
        guard var current = active, current.info.meetingID == meetingID else { return }
        var asked = current.meeting.capturedAudio ?? CapturedAudioInfo(microphone: true, computerAudio: nil)
        asked.computerAudio = audio
        current.meeting.capturedAudio = asked
        active = current
        try? await meetings.save(current.meeting)
    }

    /// The Retry of the capture states. False when this meeting has no computer source of its own.
    public func retryComputerAudio() async -> Bool {
        guard let remote = active?.remote else { return false }
        await sources.retry(remote)
        return true
    }

    /// "Stop captions and transcribe this meeting": the recording that started without a live transcript gets one. The
    /// captions holding the session are stopped because the user asked for exactly that.
    public func attachLiveTranscript() async -> Bool {
        guard !attaching, var state = active, state.recorder != nil, !state.startedLive, let live else { return false }
        attaching = true
        defer {
            attaching = false
            liveStartPending = false
        }
        let meetingID = state.info.meetingID
        if await Self.isBusy(live) { _ = await live.stop() }
        guard active?.info.meetingID == meetingID else { return false }
        liveStartPending = true
        pendingStartRecords = true
        let sharesClock: Bool
        do { sharesClock = try await startLive(live, state) } catch {
            broadcaster.send(.liveTranscriptUnavailable(message: "Live transcription failed to start: \(error)"))
            return false
        }
        // The meeting may have been stopped while the engine was loading.
        guard active?.info.meetingID == meetingID else {
            _ = await live.stop()
            return false
        }
        // Recorded before anything else suspends: from here a stop of the meeting ends this live session too.
        active?.startedLive = true
        await noteLiveStart(&state, sharesClock: sharesClock)
        let liveID = await live.activeTranscriptID()
        guard var current = active, current.info.meetingID == meetingID else { return false }
        current.liveSharesClock = state.liveSharesClock
        current.liveTranscriptID = liveID
        current.meeting.transcriptID = liveID
        current.info.transcribing = true
        active = current
        // `current` was read with no suspension since, so the meeting it saves first is not stale.
        await adoptLiveTranscript(&current)
        guard let info = active?.info, info.meetingID == meetingID else { return false }
        broadcaster.send(.sessionStarted(info))
        return true
    }

    static let captionsBusyRecording =
        "Live captions are already running, so this meeting has no live transcript. It is transcribed after you stop the recording."
    static let captionsBusyTranscribeOnly = "Live captions are already running. Stop them, then transcribe this meeting."

    /// Whether any live session holds the orchestrator, saved or not (an unsaved one has no transcript ID).
    private static func isBusy(_ live: any LiveSessionControlling) async -> Bool {
        var states = live.state().makeAsyncIterator()
        switch await states.next() {
        case .starting, .running, .stopping: return true
        case .idle, .failed, nil: return false
        }
    }

    /// "2026-11-26 19.13.06 Discord 8845C6FD": when, which service, and a short id that keeps two calls apart.
    static func recordingFolderName(app: MeetingApp, startedAt: Date, meetingID: MeetingID) -> String {
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "\(stamp.string(from: startedAt)) \(ProbeMeetingDetector.name(of: app)) \(meetingID.rawValue.uuidString.prefix(8))"
    }

    private func beginRecording(_ state: inout Active, video: Bool) async {
        let app = state.info.app
        let root = await recordingsRoot()
        let folder = Self.recordingFolderName(app: app, startedAt: state.info.startedAt, meetingID: state.info.meetingID)
        let directory = root.appendingPathComponent(folder, isDirectory: true)
        startingDirectory = directory
        // One origin for every track (and later the live lanes): a source that starts late keeps its place in time.
        let origin = mach_absolute_time()
        let originDate = clock.now()
        let shared = await sources.shareCaptureOrigin(origin)
        let recorder = makeRecorder(
            RecordingSession(
                meetingID: state.info.meetingID, app: app, startedAt: state.info.startedAt, relativeDirectory: folder,
                videoTargetBundleID: sources.videoTargetBundleID(for: app), originHostTime: shared ? origin : nil,
                languageMode: sources.captionLanguage(for: app), videoSource: state.videoSource))

        // A part that is off gets no source at all, so nothing is opened or prompted for it.
        let parts = sources.audioParts(for: app)
        var mic: (any AudioSource)?
        if parts.microphone { mic = await sources.makeMicSource() }
        var remote: (any AudioSource)?
        if parts.computer { remote = sources.remoteSource(for: app) }
        if shared { _ = await sources.shareCaptureOrigin(nil) }
        var micStream = AsyncStream<AudioChunk> { $0.finish() }
        var startedAt: Date?
        if let mic {
            // Held from the start: the computer audio can be slow to start, and a source keeps only a few seconds itself.
            do { micStream = Self.holding(try await mic.start()) } catch {
                broadcaster.send(.recordingFailed(reason: "Microphone unavailable: \(error)"))
                return
            }
            startedAt = clock.now()
        }
        var remoteStream = AsyncStream<AudioChunk> { $0.finish() }
        if let remote {
          do {
            remoteStream = try await remote.start()
            if startedAt == nil { startedAt = clock.now() }
            state.remote = remote
            let health = remote.health
            let quiet = state.quietIsNews
            quiet.set(remote.tag != .system)
            let notify = broadcaster
            state.remoteWatcher = Task {
                let states: [AudioSourceHealth] = [.waitingForApp, .quiet, .reconnecting, .permissionSuspected]
                var silent = false
                for await h in health {
                    if Task.isCancelled { break }
                    if h == .silent {
                        silent = true
                        notify.send(.remoteAudioSilent)
                    } else if h == .quiet, !quiet.value, !silent {
                        continue  // nothing playing anywhere is not news
                    } else if states.contains(h) {
                        silent = true
                        notify.send(.remoteAudioState(h))
                    } else if h == .interrupted {
                        silent = true
                        notify.send(.remoteAudioInterrupted)
                    } else if h == .running, silent {
                        silent = false
                        notify.send(.remoteAudioResumed)
                    } else if h == .stopped {
                        notify.send(.remoteAudioUnavailable(reason: "The computer audio capture stopped."))
                    }
                }
            }
          } catch {
            guard mic != nil else {
                broadcaster.send(
                    .recordingFailed(reason: "The meeting's audio could not be captured and the microphone is off: \(error)"))
                return
            }
            broadcaster.send(.remoteAudioUnavailable(reason: String(describing: error)))
          }
        }
        // Subscribed before `start`: a video that fails while starting would otherwise go unreported.
        if let rec = recorder as? MeetingRecorder {
            let events = rec.events()
            let notify = broadcaster
            state.helpers.append(Task { for await e in events { notify.send(.recorder(e)) } })
        }
        do {
            try await recorder.start(
                config: RecordingConfig(directory: directory, separateTracks: true, mixTrack: true, includeVideo: video), mic: micStream,
                remote: remoteStream)
        } catch {
            state.remoteWatcher?.cancel()
            await mic?.stop()
            await state.remote?.stop()
            state.remote = nil
            broadcaster.send(.recordingFailed(reason: String(describing: error)))
            return
        }
        state.mic = mic
        if let micHealth = mic?.health {
            let micNotify = broadcaster
            state.micWatcher = Task {
                for await health in micHealth {
                    if Task.isCancelled { break }
                    if case .deviceChanged = health {
                        micNotify.send(.microphoneChanged)
                    } else if health == .stopped {
                        micNotify.send(.recordingFailed(reason: "The microphone stopped and could not be restarted."))
                    }
                }
            }
        }
        state.recorder = recorder
        state.recordingStartedAt = shared ? originDate : startedAt
        state.captureOrigin = shared ? origin : nil
        state.directory = directory
    }

    /// Reads `source` at once and keeps up to five minutes of it for a consumer that starts later.
    private static func holding(_ source: AsyncStream<AudioChunk>) -> AsyncStream<AudioChunk> {
        let (stream, continuation) = AsyncStream.makeStream(of: AudioChunk.self, bufferingPolicy: .bufferingNewest(3_000))
        let reader = Task {
            for await chunk in source { continuation.yield(chunk) }
            continuation.finish()
        }
        continuation.onTermination = { _ in reader.cancel() }
        return stream
    }

    /// Stops capture, finalizes the recording and queues the post-meeting pass. Returns the queued job, if any.
    @discardableResult
    public func stopSession() async -> JobID? {
        guard var state = active else {
            // A start or stop in flight finishes first; a start is stopped as soon as there is something to stop.
            if starting { endedWhileStarting = true }
            await waitUntilIdle()
            return nil
        }
        active = nil
        requestedTitle = nil
        stopping = state.meeting
        stops += 1
        defer {
            stops -= 1
            if stops == 0 { stopping = nil }
        }
        // Stopped while waiting: the gap runs to now, and the transcript says so like any other.
        if let gap = state.gap {
            let end = max(gap.start, clock.now().timeIntervalSince(state.timelineStart))
            state.bookmarks.append(RecordingManifest.Bookmark(time: gap.start, note: RecordingManifest.gapNote(seconds: end - gap.start)))
            state.gap = nil
        }
        state.micWatcher?.cancel()
        state.remoteWatcher?.cancel()
        await state.mic?.stop()
        await state.remote?.stop()
        var recording: Recording?
        if let recorder = state.recorder {
            do { recording = try await recorder.stop() } catch {
                broadcaster.send(.recordingFailed(reason: String(describing: error)))
            }
        }
        let liveID = await stopOwnLiveSession(state)
        await sources.endSharedCaptures()
        // Renamed while the capture was closing.
        if let renamed = stopping, renamed.id == state.meeting.id, renamed.title != state.meeting.title {
            state.meeting.title = renamed.title
            if recording != nil { await retitle(liveID) { self.stopping } }
        }
        if recording == nil, let liveID, let transcripts {
            // A transcribe-only meeting has no finalization pass, so its live transcript is the meeting: name it as one.
            if var header = try? await transcripts.transcript(liveID) {
                header.title = MeetingFinalizer.title(for: state.meeting, keeping: header.title)
                header.source = .meeting
                header.meetingID = state.meeting.id
                try? await transcripts.save(header)
            }
        }
        if recording == nil, let liveID, let transcripts {
            // No recorder manifest carries the bookmarks, so attach them to the live transcript.
            for bookmark in state.bookmarks {
                try? await transcripts.save(TranscriptBookmark(transcriptID: liveID, time: bookmark.time, note: bookmark.note))
            }
        }
        for helper in state.helpers { helper.cancel() }
        state.meeting.endedAt = clock.now()
        state.meeting.recording = recording
        state.meeting.transcriptID = liveID
        // No suspension between reading the latest name and saving; a later rename starts from this finished meeting.
        if let renamed = stopping, renamed.id == state.meeting.id { state.meeting.title = renamed.title }
        stopping = state.meeting
        try? await meetings.save(state.meeting)
        if state.info.recording { broadcaster.send(.recordingIndicator(false)) }
        var jobID: JobID?
        if recording != nil, let directory = state.directory, let jobs {
            do {
                jobID = try await jobs.enqueue(MeetingFinalizer.makeJob(directory: directory, liveTranscriptID: liveID))
            } catch {
                broadcaster.send(.failed(reason: "Could not queue meeting finalization: \(error)"))
            }
        }
        broadcaster.send(.sessionEnded(meetingID: state.meeting.id, finalizationJob: jobID))
        return jobID
    }

    /// Links the live transcript to the meeting as soon as it exists, so a crash or quit mid-meeting still leaves the
    /// notes, files and chat reachable, and recovery can carry them to the final transcript.
    private func adoptLiveTranscript(_ state: inout Active) async {
        guard let id = state.liveTranscriptID else { return }
        state.meeting.transcriptID = id
        try? await meetings.save(state.meeting)
        guard let transcripts, var header = try? await transcripts.transcript(id) else { return }
        header.title = MeetingFinalizer.title(for: state.meeting)
        header.source = .meeting
        header.meetingID = state.meeting.id
        // The live page reads "now" as the time since the transcript was created (Insert time, slide marks, bookmarks),
        // so on a shared clock the draft starts when the recording did.
        if state.liveSharesClock, let began = state.recordingStartedAt { header.createdAt = began }
        try? await transcripts.save(header)
    }

    /// Stops the live session this meeting started, and only that one. Captions the user started (before the meeting, or
    /// after stopping the meeting's own) keep running; the meeting still keeps the transcript it wrote.
    private func stopOwnLiveSession(_ state: Active) async -> TranscriptID? {
        guard state.startedLive, let live else { return nil }
        let running = await live.activeTranscriptID()
        if let own = state.liveTranscriptID, running != own { return own }
        return await live.stop() ?? state.liveTranscriptID
    }

    /// Bookmark at the current capture time (MTG-AC-14). Recorded sessions keep it in the crash-safe manifest (and the
    /// finalizer saves it on the final transcript); transcribe-only sessions attach it to the live transcript at stop
    /// when a `TranscriptRepository` was provided.
    /// Turns window video on or off for the running recording only; the app's policy is not changed.
    public func setVideo(_ on: Bool) async {
        if !on { active?.videoAwaitsBrowser = false }
        guard let recorder = active?.recorder else { return }
        active?.info.recordsVideo = on
        // The user's word during a gap replaces what video was doing before the call went away.
        active?.gap?.videoWasOn = false
        await recorder.setVideo(on)
    }

    /// What the next recording's video shows, when it has video.
    public func setNextVideoSource(_ source: VideoSource) { nextVideoSource = source }

    /// Changes what the running recording's video shows, turning it on when it was off. Only ever on the user's word.
    public func setVideoSource(_ source: VideoSource) async {
        guard let recorder = active?.recorder else { return }
        active?.videoAwaitsBrowser = false
        active?.info.recordsVideo = true
        active?.gap?.videoWasOn = false
        await recorder.setVideoSource(source)
    }

    /// The call went away but the meeting did not end (N5). Everything stays open; the microphone keeps recording, video
    /// pauses and the gap is noted so the computer track stays aligned. Does nothing when already waiting.
    public func connectionLost(reason: String) async {
        guard var state = active, state.gap == nil else { return }
        let time = max(0, clock.now().timeIntervalSince(state.timelineStart))
        let videoWasOn = state.info.recordsVideo
        state.gap = OpenGap(start: time, reason: reason, videoWasOn: videoWasOn)
        active = state
        await state.recorder?.noteConnectionLost(at: time, reason: reason)
        // The window has nothing to show: video pauses and joins again when the call returns.
        // The call may have returned while noteConnectionLost was awaited: video was joined again then, so leave it on.
        if videoWasOn, active?.gap?.start == time { await state.recorder?.setVideo(false) }
        broadcaster.send(.connectionLost(reason: reason))
    }

    /// The call returned within the wait: the same meeting goes on, with video joined again.
    public func connectionResumed() async {
        guard var state = active, let gap = state.gap else { return }
        let time = max(gap.start, clock.now().timeIntervalSince(state.timelineStart))
        state.gap = nil
        let note = RecordingManifest.gapNote(seconds: time - gap.start)
        state.bookmarks.append(RecordingManifest.Bookmark(time: gap.start, note: note))
        active = state
        await state.recorder?.noteConnectionResumed(at: time)
        await state.recorder?.addBookmark(at: gap.start, note: note)
        if gap.videoWasOn, active?.info.meetingID == state.info.meetingID { await state.recorder?.setVideo(true) }
        broadcaster.send(.bookmarkAdded(time: gap.start, note: note))
        broadcaster.send(.connectionResumed(seconds: time - gap.start))
    }

    /// Whether the running meeting is waiting for its call.
    public var isWaitingForConnection: Bool { active?.gap != nil }

    public func levels() async -> TrackLevels? { await active?.recorder?.levels() }

    public func latestVideoFrame() async -> Data? { await active?.recorder?.latestFrame() }

    /// A small grey grid of the video's newest picture, for automatic slide capture.
    public func latestVideoGrid() async -> VideoFrameGrid? { await active?.recorder?.latestFrameGrid() }

    public func addBookmark(note: String = "") async {
        guard let state = active else { return }
        let time = max(0, clock.now().timeIntervalSince(state.timelineStart))
        active?.bookmarks.append(RecordingManifest.Bookmark(time: time, note: note))
        await state.recorder?.addBookmark(at: time, note: note)
        broadcaster.send(.bookmarkAdded(time: time, note: note))
    }

    /// Menu bar "Toggle auto-record" for the detected app (MTG-AC-17).
    @discardableResult
    public func toggleAutoRecord(for app: MeetingApp) async -> MeetingPolicy { await policies.toggleAutoRecord(for: app) }
}

/// Whether a quiet computer source is worth saying: only for chosen apps.
private final class QuietIsNews: Sendable {
    private let flag = Mutex(false)
    var value: Bool { flag.withLock { $0 } }
    func set(_ on: Bool) { flag.withLock { $0 = on } }
}
