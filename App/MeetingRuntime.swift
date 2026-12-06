import AppCore
import EarmarkIntelligence
import AppKit
import AudioCapture
import Diarization
import FeatureEditor
import FeatureMeetings
import FeatureSupport
import Foundation
import Jobs
import LiveCaptions
import Meetings
import ModelStore
import Persistence
import Transcription
import os

/// The meeting runtime of the composition root (T23 + T24 wiring).
///
/// Ownership of decisions stays with `MeetingsModel` (detection banner, prompt policy, notification responses, consent gate):
/// it subscribes to the detector and calls ``MeetingCaptureAdapter`` to start and stop. So `MeetingSessionController` is used
/// as the capture engine only (`startSession`/`stopSession`/`addBookmark`) and its own detector listener is not started,
/// otherwise every detection would act twice.
struct MeetingRuntime: Sendable {
    let detector: ProbeMeetingDetector
    let controller: MeetingSessionController
    let capture: MeetingCaptureAdapter
    let recordingsRoot: @Sendable () async -> URL
    /// The system content picker, when its flag is on.
    let videoPicker: SystemVideoPicker?
    /// What tells a lost connection from the end of a call (N5).
    let signals: SystemConnectionSignals
}

enum MeetingRuntimeFactory {
    /// - Parameter live: the orchestrator the session transcribes through (the same one the Live screen uses).
    static func make(
        database: AppDatabase, settings: any SettingsStore, permissions: any PermissionsServicing, jobs: any JobQueue,
        live: LiveSessionOrchestrator, liveAudio: LiveAudioProvider, prompts: (any MeetingPromptPresenting)?,
        models: any ModelManaging, features: CaptureFeatures
    ) -> MeetingRuntime {
        let policies = MeetingPolicyStore(store: settings)
        let targets = MeetingCaptureTargets()
        // The end grace follows each app's policy (default 15 s), read when a meeting goes quiet.
        let probe = CoreAudioMeetingProbe(context: AccessibilityMeetingContext(), attribution: AudioAppDirectory())
        let detector = ProbeMeetingDetector(
            probe: probe,
            config: MeetingDetectorConfig(endGrace: { app in await policies.policy(for: app).autoStopGraceSeconds }))
        let root: @Sendable () async -> URL = { await recordingsRoot(settings: settings) }
        let controller = MeetingSessionController(
            detector: detector, policies: policies, consent: MeetingConsentStore(store: settings),
            sources: SystemMeetingSources(
                permissions: permissions, settings: settings, targets: targets, liveAudio: liveAudio, features: features),
            // Video is opt-in (policy `recordVideo`): the recorder only starts it when the session asks for it, which is
            // when the policy allows it; Screen Recording permission is requested at that first start, never at launch.
            makeRecorder: { session in
                MeetingRecorder(session: session, video: ScreenCaptureVideoRecorder(encoding: { await videoEncoding(settings: settings) }))
            },
            recordingsRoot: root, meetings: database.meetings, jobs: jobs, live: live, transcripts: database.transcripts,
            captionSettings: {
                let language = await settings.value(for: SettingsKey.languageMode, as: LanguageMode.self) ?? .default
                let translation = await LiveTranslationPreferences.load(settings: settings, legacyPreset: nil)
                return (language, translation.isEnabled ? translation.target : nil)
            })
        let videoPicker = features[.systemContentPicker] ? SystemVideoPicker() : nil
        let capture = MeetingCaptureAdapter(
            videoPicker: videoPicker, controller: controller, policies: policies, meetings: database.meetings, live: live, prompts: prompts, targets: targets,
            permissions: permissions, settings: settings, recordingsRoot: root, models: models,
            transcripts: database.transcripts, media: database.media)
        return MeetingRuntime(
            detector: detector, controller: controller, capture: capture, recordingsRoot: root, videoPicker: videoPicker,
            signals: SystemConnectionSignals(probe: probe))
    }

    /// The quality setting as the recorder encodes it.
    static func videoEncoding(settings: any SettingsStore) async -> VideoEncoding {
        let quality = await settings.value(for: SettingsKey.meetingVideoQuality, as: MeetingVideoQuality.self) ?? .suggested()
        return VideoEncoding(maxLongEdge: quality.maxLongEdge, bitRate: quality.bitRate, framesPerSecond: quality.framesPerSecond)
    }

    /// `meetings.storageLocation`, else `<library location or Application Support/Earmark>/Meetings`.
    static func recordingsRoot(settings: any SettingsStore) async -> URL {
        let fm = FileManager.default
        if let custom = await settings.value(for: SettingsKey.meetingStorageLocation, as: String.self), !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        let library = await settings.value(for: SettingsKey.libraryLocation, as: String.self)
        let base =
            (library?.isEmpty == false ? URL(fileURLWithPath: library!, isDirectory: true) : nil)
            ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("Earmark", isDirectory: true)
            ?? fm.temporaryDirectory.appendingPathComponent("Earmark", isDirectory: true)
        return base.appendingPathComponent("Meetings", isDirectory: true)
    }

    /// MTG-AC-12: finishes recordings a crash or quit left half-written, then queues one finalization job for each (unless
    /// the queue already holds one for that folder).
    ///
    /// Folders of the active (or starting) session and folders a pending or running finalization job already owns are
    /// skipped, so recovery cannot repair files a live recorder is writing or race `MeetingFinalizer` on `mix.m4a`.
    static func recover(root: URL, meetings: any MeetingRepository, jobs: any JobQueue, controller: MeetingSessionController) async {
        let recovered = await RecordingRecovery.recover(
            in: root, meetings: meetings,
            skipping: { directory in
                let target = directory.standardizedFileURL
                if await controller.activeRecordingDirectories.contains(where: { $0.standardizedFileURL == target }) { return true }
                return await jobs.jobs().contains {
                    $0.kind == .finalizeMeeting && [.pending, .running, .paused].contains($0.state) && $0.input?.standardizedFileURL == target
                }
            })
        guard !recovered.isEmpty else { return }
        let existing = await jobs.jobs().filter { $0.kind == .finalizeMeeting && $0.state != .cancelled }.compactMap(\.input)
        for item in recovered where !existing.contains(item.directory) {
            do {
                _ = try await jobs.enqueue(MeetingFinalizer.makeJob(directory: item.directory, liveTranscriptID: item.meeting.transcriptID))
            } catch {
                AppLog.logger("meetings.recovery").error("Could not queue finalization: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// MTG-AC-11: Settings' "show the notice" switch is flipped by the UI when the user acknowledges it; record when.
    static func followConsent(settings: any SettingsStore) {
        let store = MeetingConsentStore(store: settings)
        Task {
            for await _ in settings.changes(for: SettingsKey.meetingConsentNotice) {
                if await !store.needsNotice(), await store.acknowledgedAt() == nil { await store.recordAcknowledged() }
            }
        }
    }
}

// MARK: - Audio sources

/// Mic ("You") and the meeting app's own audio (a per-app Core Audio tap) for a session; sources are single use.
struct SystemMeetingSources: MeetingAudioSourceProviding {
    let permissions: any PermissionsServicing
    let settings: any SettingsStore
    /// The browser the user chose for a Meet or browser call (set just before the session starts).
    let targets: MeetingCaptureTargets
    /// The live lanes' provider, so a meeting's captions can count from the recording's origin.
    let liveAudio: LiveAudioProvider
    let features: CaptureFeatures
    private let origin = OSAllocatedUnfairLock<UInt64?>(initialState: nil)

    init(
        permissions: any PermissionsServicing, settings: any SettingsStore, targets: MeetingCaptureTargets,
        liveAudio: LiveAudioProvider, features: CaptureFeatures
    ) {
        self.features = features
        self.permissions = permissions
        self.settings = settings
        self.targets = targets
        self.liveAudio = liveAudio
    }

    var transcriptFollowsMeetingChoice: Bool { features[.meetingTranscriptUsesMeetingApp] }
    func withSharedCaptures(_ operation: @Sendable () async throws -> Void) async throws {
        try await liveAudio.captures.lending(operation)
    }
    func endSharedCaptures() async { liveAudio.captures.end() }

    func shareCaptureOrigin(_ hostTime: UInt64?) async -> Bool {
        origin.withLock { $0 = hostTime }
        liveAudio.shareOrigin(hostTime)
        return true
    }

    private var configuration: CaptureConfiguration { CaptureConfiguration(originHostTime: origin.withLock { $0 }) }

    /// The Meetings microphone override, else the global device, kept while it is unplugged: capture then falls back to the
    /// system default on its own and returns to the chosen device when it reappears.
    func preferredMicDeviceUID() async -> String? {
        await MicrophonePreference.deviceUID(for: .meetings, store: settings)
    }

    func micSource(deviceUID: String?) -> any AudioSource {
        MicrophoneSource(deviceUID: deviceUID, configuration: configuration, permissions: permissions)
    }

    func makeMicSource() async -> any AudioSource {
        let source = MicrophoneSource(
            deviceUID: await preferredMicDeviceUID(), voiceProcessing: await MicrophonePreference.voiceProcessing(store: settings),
            configuration: configuration, permissions: permissions)
        return liveAudio.captures.share(source, as: .microphone)
    }

    func captionLanguage(for app: MeetingApp) -> LanguageMode? { targets.choice(for: app).captionLanguage }

    func capturedAudio(for app: MeetingApp) -> CapturedAudioInfo? {
        CapturedAudioInfo(microphone: targets.choice(for: app).microphone, computerAudio: targets.computerAudio(for: app))
    }

    func videoTargetBundleID(for app: MeetingApp) -> String? {
        guard app.isBrowserCall else { return nil }
        return targets.meetingApps(for: app).first?.bundleID
    }

    func remoteSource(for app: MeetingApp) -> any AudioSource {
        // All computer audio only when the user chose it: a missing app is never widened to it. An unknown browser, or a
        // choice that cannot be captured exactly, is a lane that waits.
        let audio = targets.computerAudio(for: app) ?? .chosen([])
        let target = (try? SystemAudioTarget(audio, features: features)) ?? .apps(bundleIDs: [])
        let source = SystemAudioSource(
            target: target, configuration: configuration, permissions: permissions, features: features,
            onAudio: permissions.audioActivityReport())
        return liveAudio.captures.share(source, as: .computer)
    }

    func retarget(_ source: any AudioSource, to audio: ComputerAudio) async throws {
        if let branch = source as? SharedAudioBranch {
            try await branch.retarget(to: audio)
        } else if let source = source as? any RetargetableAudioSource {
            try await source.retarget(to: audio)
        } else {
            throw AppError.other("The audio source cannot be changed in this session.")
        }
    }

    func retry(_ source: any AudioSource) async { await (source as? any RetryableAudioSource)?.retry() }

    /// The meeting app as capture targets: the source the user picked, else every running app of the product (new and
    /// classic Teams, Discord stable, PTB and Canary), else its usual identifier. A browser call is the browser using
    /// the microphone now, or nothing: it is never guessed.
    static func meetingApps(for app: MeetingApp, chosen: String? = nil) -> [CapturedApp] {
        func named(_ id: String) -> CapturedApp {
            CapturedApp(bundleID: id, name: MeetingSourceText.meetingAppName(app, targetBundleID: id))
        }
        if let chosen { return [named(chosen)] }
        if app.isBrowserCall {
            let browser = CoreAudioMeetingProbe.browserUsingMicrophone(attribution: AudioAppDirectory())
            return browser.map { [named($0.captureBundleID)] } ?? []
        }
        let signature = MeetingAppSignature.defaults.first { $0.app == app }
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap(\.bundleIdentifier)
            .filter { signature?.matches($0) == true }
        return running.isEmpty ? app.knownMeetingApps : running.map(named)
    }
}

/// The source a user picked from Detect meetings, remembered until the session has started.
final class MeetingCaptureTargets: Sendable {
    private let values = OSAllocatedUnfairLock<[MeetingApp: String]>(initialState: [:])
    func set(_ bundleID: String?, for app: MeetingApp) { values.withLock { $0[app] = bundleID } }
    func target(for app: MeetingApp) -> String? { values.withLock { $0[app] } }
    private let choices = OSAllocatedUnfairLock<[MeetingApp: MeetingSourceChoice]>(initialState: [:])
    func set(_ choice: MeetingSourceChoice, for app: MeetingApp) { choices.withLock { $0[app] = choice } }
    func choice(for app: MeetingApp) -> MeetingSourceChoice { choices.withLock { $0[app] } ?? MeetingSourceChoice() }

    private let sessionApps = SessionMeetingApps { SystemMeetingSources.meetingApps(for: $0, chosen: $1) }

    /// Looks the meeting's apps up for a session about to start.
    func beginSession(of app: MeetingApp) { sessionApps.begin(app, chosen: target(for: app)) }
    func meetingApps(for app: MeetingApp) -> [CapturedApp] { sessionApps.apps(for: app, chosen: target(for: app)) }

    /// What a meeting of `app` is asked to hear from the computer; nil when it is off.
    func computerAudio(for app: MeetingApp) -> ComputerAudio? {
        choice(for: app).resolved(meetingApps: meetingApps(for: app))
    }
}

// MARK: - Capture adapter for the Meetings UI

/// Adapts `MeetingSessionController` to the UI's `MeetingCapturing` seam: start/stop, capture state, live lines, plus the
/// bookmark hotkey. Failures the controller reports as events (microphone, remote audio, recorder) become the thrown error
/// of `start` or a state the UI shows.
final class MeetingCaptureAdapter: MeetingCapturing, Sendable {
    private let targets: MeetingCaptureTargets
    private let controller: MeetingSessionController
    private let policies: MeetingPolicyStore
    private let meetings: any MeetingRepository
    private let live: LiveSessionOrchestrator
    private let prompts: (any MeetingPromptPresenting)?
    private let states = FeatureSupport.Broadcaster<MeetingCaptureState>()
    private let lastFailure = OSAllocatedUnfairLock<String?>(initialState: nil)
    private let noticeBus = FeatureSupport.Broadcaster<[String]>()
    /// Current problems by kind, in the order they appeared.
    private let noticeState = OSAllocatedUnfairLock<[(kind: String, text: String)]>(initialState: [])
    private let permissions: any PermissionsServicing
    private let settings: any SettingsStore
    private let recordingsRoot: @Sendable () async -> URL
    private let models: any ModelManaging
    private let transcripts: any TranscriptRepository
    private let media: any MediaRepository
    private let microphoneOff = OSAllocatedUnfairLock(initialState: false)
    /// This meeting started without knowing the browser, so no window of it can be picked either.
    private let browserUnknown = OSAllocatedUnfairLock(initialState: false)
    /// What the running meeting's computer audio was asked to hear, for the capture states' words.
    private let remoteAudio = OSAllocatedUnfairLock<ComputerAudio?>(initialState: nil)
    private let status = OSAllocatedUnfairLock(initialState: LiveCaptureStatus())
    private let statusBus = FeatureSupport.Broadcaster<LiveCaptureStatus>()
    private let videoBus = FeatureSupport.Broadcaster<MeetingVideoState>()
    private let video = OSAllocatedUnfairLock(initialState: MeetingVideoState.off)
    private let current = OSAllocatedUnfairLock<MeetingCaptureState>(initialState: .idle)
    private let videoPicker: SystemVideoPicker?
    /// What the next capture's video shows, as said before `start`.
    private let nextVideo = OSAllocatedUnfairLock<MeetingVideoChoice?>(initialState: nil)
    private let detail = OSAllocatedUnfairLock(initialState: MeetingVideoDetail())
    private let detailBus = FeatureSupport.Broadcaster<MeetingVideoDetail>()
    private let log = AppLog.logger("meetings.capture")

    init(
        videoPicker: SystemVideoPicker?, controller: MeetingSessionController, policies: MeetingPolicyStore, meetings: any MeetingRepository,
        live: LiveSessionOrchestrator, prompts: (any MeetingPromptPresenting)?, targets: MeetingCaptureTargets,
        permissions: any PermissionsServicing, settings: any SettingsStore,
        recordingsRoot: @escaping @Sendable () async -> URL, models: any ModelManaging,
        transcripts: any TranscriptRepository, media: any MediaRepository
    ) {
        self.transcripts = transcripts
        self.media = media
        self.videoPicker = videoPicker
        self.models = models
        self.recordingsRoot = recordingsRoot
        self.settings = settings
        self.permissions = permissions
        self.targets = targets
        self.controller = controller
        self.policies = policies
        self.meetings = meetings
        self.live = live
        self.prompts = prompts
        let events = controller.events()
        Task { [weak self] in
            for await event in events { await self?.handle(event) }
        }
        // A transcribe-only meeting has no recorder: its device changes and capture states come from the live session it owns.
        let liveEvents = live.events()
        Task { [weak self] in
            for await event in liveEvents {
                // While a recorder runs, its sources alone say what the meeting hears.
                guard let self, await self.controller.liveReportsCapture() else { continue }
                switch event {
                case .deviceFallback: self.notice("device", MeetingNotice.microphoneChanged)
                // A recording says the same of its own sources, under the same kinds, so nothing is shown twice.
                case .captureState(let health): await self.handle(.remoteAudioState(health))
                case .captureResumed: self.notice("silent", nil)
                default: break
                }
            }
        }
    }

    // MARK: MeetingCapturing

    func start(app: MeetingApp, mode: MeetingCaptureMode) async throws {
        try await start(app: app, mode: mode, targetBundleID: nil)
    }

    func start(app: MeetingApp, mode: MeetingCaptureMode, targetBundleID: String?) async throws {
        targets.set(targetBundleID, for: app)
        var choice =
            await settings.value(for: SettingsKey.meetingSources(app.rawValue), as: MeetingSourceChoice.self)
            ?? MeetingSourceChoice()
        let refused = await unsupportedLanguage(choice.captionLanguage)
        if refused != nil { choice.captionLanguage = nil }
        targets.set(choice, for: app)
        let alone = !choice.microphone
        microphoneOff.withLock { $0 = alone }
        lastFailure.withLock { $0 = nil }
        clearNotices()
        if let refused { notice("language", refused) }
        publish(.starting)
        publishVideo(.off)
        let planned = nextVideo.withLock { value in
            let planned = value
            value = nil
            return planned
        }
        let automatic = await policies.policy(for: app).recordVideo ? MeetingVideoChoice.meetingWindow : .off
        let asked = mode.recordsAudio ? planned ?? automatic : .off
        let source = videoSource(for: asked)
        let video = source != nil
        updateDetail { $0 = MeetingVideoDetail(source: video ? asked : .off) }
        if asked.isOn, !video { notice("video", "Video was not started: what you picked is no longer available.") }
        await controller.setNextVideoSource(source ?? .meetingWindow)
        targets.beginSession(of: app)
        // A browser's window is not picked by guessing: the session waits for the browser to be chosen.
        let unknown = app.isBrowserCall && targets.meetingApps(for: app).isEmpty
        browserUnknown.withLock { $0 = unknown }
        let heard = targets.computerAudio(for: app)
        remoteAudio.withLock { $0 = heard }
        let microphone = choice.microphone
        updateStatus { $0 = LiveCaptureStatus(selection: LiveSourceSelection(microphone: microphone, computerAudio: heard)) }
        let started = await controller.startSession(app: app, transcribe: true, record: mode.recordsAudio, video: video)
        guard started else {
            let reason = lastFailure.withLock { $0 } ?? "The capture could not start. Check the microphone and audio permissions."
            publish(.failed(reason))
            throw AppError.other(reason)
        }
        // As the session resolved it: a transcribe-only meeting without N7 hears everything, whatever was asked.
        if let resolved = await controller.currentCapturedAudio {
            remoteAudio.withLock { $0 = resolved.computerAudio }
            updateStatus { $0.selection?.computerAudio = resolved.computerAudio }
        }
    }

    /// Why this meeting's language cannot be used: a model pinned in Settings does not cover it.
    private func unsupportedLanguage(_ mode: LanguageMode?) async -> String? {
        guard let mode else { return nil }
        let catalog = await models.catalog()
        for useCase in [UseCase.live, .file] {
            guard let pinned = await PreferredModel.explicitID(for: useCase, settings: settings),
                let descriptor = catalog.first(where: { $0.id == pinned }),
                !TranscriptionLanguageChoice.model(descriptor, covers: mode)
            else { continue }
            let name = TranscriptionLanguageChoice(mode: mode).title
            return "\(descriptor.displayName), chosen in Settings, does not cover \(name). The Settings language is used."
        }
        return nil
    }

    func stop() async -> TranscriptID? {
        publish(.stopping)
        let meetingID = await controller.activeOrStartingMeetingID
        await controller.stopSession()
        publish(.idle)
        guard let meetingID else { return nil }
        return try? await meetings.meetings().first { $0.id == meetingID }?.transcriptID
    }

    func state() -> AsyncStream<MeetingCaptureState> { states.stream(initial: current.withLock { $0 }) }
    func lines() -> AsyncStream<[CaptionLine]> { live.lines() }
    func notices() -> AsyncStream<[String]> { noticeBus.stream(initial: noticeState.withLock { $0.map(\.text) }) }

    private func notice(_ kind: String, _ text: String?) {
        let all = noticeState.withLock { list -> [String] in
            list.removeAll { $0.kind == kind }
            if let text { list.append((kind, text)) }
            return list.map(\.text)
        }
        noticeBus.send(all)
    }

    private func clearNotices() {
        noticeState.withLock { $0 = [] }
        noticeBus.send([])
    }
    func ownsLiveSession() async -> Bool { await controller.ownsLiveSession() }
    func activeMeetingID() async -> MeetingID? { await controller.currentMeetingID }

    func attachLiveTranscript() async -> Bool {
        let attached = await controller.attachLiveTranscript()
        if attached { notice("captions", nil) }
        return attached
    }

    func captureStatus() -> AsyncStream<LiveCaptureStatus> { statusBus.stream(initial: status.withLock { $0 }) }

    private func updateStatus(_ change: @Sendable (inout LiveCaptureStatus) -> Void) {
        let next = status.withLock { value -> LiveCaptureStatus in
            change(&value)
            return value
        }
        statusBus.send(next)
    }

    func changeComputerAudio(to audio: ComputerAudio) async throws {
        try await controller.changeComputerAudio(to: audio)
        remoteAudio.withLock { $0 = audio }
        if MeetingSessionController.browserChosen(in: audio) != nil, browserUnknown.withLock({ $0 }) {
            browserUnknown.withLock { $0 = false }
            notice("video", nil)
        }
        notice("silent", nil)
        notice("interrupted", nil)
        updateStatus {
            $0.selection?.computerAudio = audio
            $0.health = nil
        }
    }

    func retryComputerAudio() async {
        if await controller.retryComputerAudio() { return }
        if await controller.ownsLiveSession() { await live.retryComputerAudio() }
    }

    func setTitle(_ title: String?) async { await controller.rename(title) }
    func connectionLost(reason: ConnectionLossReason) async { await controller.connectionLost(reason: reason.rawValue) }
    func connectionResumed() async { await controller.connectionResumed() }
    func videoStates() -> AsyncStream<MeetingVideoState> { videoBus.stream(initial: video.withLock { $0 }) }
    func setVideo(_ on: Bool) async {
        if on, needsBrowser(detail.withLock { $0.source }) { return }
        if !on { updateDetail { $0.awaitsBrowser = false } }
        await controller.setVideo(on)
    }

    func setNextVideo(_ choice: MeetingVideoChoice) async { nextVideo.withLock { $0 = choice } }

    func setVideoSource(_ choice: MeetingVideoChoice) async {
        guard choice.isOn else { return await setVideo(false) }
        guard let source = videoSource(for: choice) else {
            publishVideo(.failed("What you picked is no longer available."))
            return
        }
        guard !needsBrowser(choice) else { return }
        updateDetail { $0 = MeetingVideoDetail(source: choice, bytes: $0.bytes) }
        await controller.setVideoSource(source)
    }

    func attachVideo(to meeting: MeetingID) async throws {
        try await VideoAttachment.attachSaved(
            meetingID: meeting, recordingsRoot: await recordingsRoot(), meetings: meetings, transcripts: transcripts,
            media: media)
    }

    func videoDetails() -> AsyncStream<MeetingVideoDetail> { detailBus.stream(initial: detail.withLock { $0 }) }

    /// Nil for off, and for a pick whose filter is gone.
    private func videoSource(for choice: MeetingVideoChoice) -> VideoSource? {
        switch choice {
        case .off: nil
        case .meetingWindow: .meetingWindow
        case .picked(let pick): videoPicker?.content(for: pick).map { .picked($0) }
        }
    }

    /// The meeting window of a browser call whose browser is unknown cannot be found, and is said so.
    private func needsBrowser(_ choice: MeetingVideoChoice) -> Bool {
        if case .picked = choice { return false }
        guard browserUnknown.withLock({ $0 }) else { return false }
        publishVideo(.failed("Earmark can't tell which browser's window to record."))
        return true
    }

    private func updateDetail(_ change: @Sendable (inout MeetingVideoDetail) -> Void) {
        let next = detail.withLock { value -> MeetingVideoDetail in
            change(&value)
            return value
        }
        detailBus.send(next)
    }
    func videoFrame() async -> Data? { await controller.latestVideoFrame() }

    func videoGrid() async -> FrameGrid? {
        guard let grid = await controller.latestVideoGrid() else { return nil }
        return FrameGrid(cells: grid.cells)
    }

    func levels() async -> MeetingLevels? {
        guard let levels = await controller.levels() else { return nil }
        return MeetingLevels(microphone: Self.meterValue(levels.microphone), computer: Self.meterValue(levels.computer))
    }

    /// A peak on a 50 dB scale, so ordinary speech fills a good part of the meter.
    private static func meterValue(_ peak: Float) -> Double {
        let amplitude: Double = max(Double(peak), 0.000_01)
        let decibels: Double = 20.0 * log10(amplitude)
        let fraction: Double = (decibels + 50.0) / 50.0
        return min(1.0, max(0.0, fraction))
    }

    private func publishVideo(_ state: MeetingVideoState) {
        video.withLock { $0 = state }
        videoBus.send(state)
    }
    func bookmarkMoment() async { await controller.addBookmark() }

    func recordingFreeBytes() async -> Int64? {
        let free = SystemDiskSpace().availableBytes(at: await recordingsRoot())
        return free > 0 ? free : nil
    }

    /// `HotkeyAction.bookmarkMoment` (MTG-AC-14): a bookmark at the current time of the running capture.
    func addBookmark(note: String = "") async { await controller.addBookmark(note: note) }

    // MARK: Controller events

    private func publish(_ state: MeetingCaptureState) {
        current.withLock { $0 = state }
        states.send(state)
    }

    private func handle(_ event: MeetingSessionEvent) async {
        switch event {
        case .sessionStarted(let info):
            let current = video.withLock { $0 }
            if !info.recording {
                publishVideo(.unavailable)
            } else if current == .unavailable || current == .off {
                // The recorder's own events can arrive before this one: they are not overwritten.
                publishVideo(info.recordsVideo ? .starting : .off)
            }
            publish(
                .capturing(info.app, mode: info.recording ? .transcribeAndRecord : .transcribeOnly, since: info.startedAt))
        case .sessionEnded:
            updateDetail { $0 = MeetingVideoDetail() }
            updateStatus { $0 = LiveCaptureStatus() }
            publishVideo(.off)
            clearNotices()
            publish(.idle)
        case .consentNoticeRequired:
            // `MeetingsModel` owns the consent gate (blocking notice for a manual Record, one-time reminder for an automatic
            // one), so the controller's event is only logged here.
            log.info("recording started before the consent notice was acknowledged")
        case .recordingFailed(let reason):
            report("Recording failed: \(reason)")
        case .failed(let reason):
            report(reason)
        case .remoteAudioUnavailable(let reason):
            log.error("remote audio unavailable: \(reason, privacy: .public)")
            let alone = microphoneOff.withLock { $0 }
            let text =
                alone
                ? "The meeting's audio could not be captured, and the microphone is off, so no audio is arriving."
                : "The meeting's audio could not be captured, so only your microphone is being used."
            notice("remote", text)
        case .liveTranscriptUnavailable(let message):
            notice("captions", message)
        case .remoteAudioSilent:
            // Silence alone proves nothing: mention permission only when the system says it is denied.
            if await permissions.status(.systemAudioRecording) == .denied {
                notice("silent", "Earmark does not have permission to record the meeting's audio. Allow it in System Settings.")
            } else {
                notice("silent", "No sound from the meeting yet.")
            }
        case .remoteAudioState(let health):
            notice("interrupted", nil)
            var denied = false
            if health == .permissionSuspected { denied = await permissions.status(.systemAudioRecording) == .denied }
            let isDenied = denied
            updateStatus {
                $0.health = health == .running ? nil : health
                $0.permissionDenied = isDenied
            }
            let heard = remoteAudio.withLock { $0 }
            if heard?.isValid == false, health == .waitingForApp {
                let alone = microphoneOff.withLock { $0 }
                notice("silent", alone ? MeetingNotice.unknownBrowserNoMicrophone : MeetingNotice.unknownBrowser)
            } else if denied {
                notice("silent", "Earmark does not have permission to record the meeting's audio. Allow it in System Settings.")
            } else {
                notice("silent", CaptureStateText.message(for: health, name: CaptureStateText.name(of: heard)))
            }
        case .remoteAudioInterrupted:
            updateStatus { $0.health = .interrupted }
            notice("interrupted", "Computer audio stopped. Earmark is retrying.")
        case .remoteAudioResumed:
            updateStatus { $0.health = nil }
            notice("silent", nil)
            notice("interrupted", nil)
        case .microphoneChanged:
            notice("device", MeetingNotice.microphoneChanged)
        case .recorder(.videoAwaitingBrowser):
            updateDetail { $0.awaitsBrowser = true }
            notice("video", MeetingVideoText.awaitingBrowser)
        case .recorder(.videoSource(let label)): updateDetail { $0.shown = label }
        case .recorder(.videoBytes(let bytes)): updateDetail { $0.bytes = bytes }
        case .recorder(.videoStarting):
            // Started by choosing the browser: it is the meeting window.
            updateDetail {
                $0.awaitsBrowser = false
                if $0.source == .off { $0.source = .meetingWindow }
            }
            publishVideo(.starting)
        case .recorder(.videoStarted), .recorder(.videoResumed): publishVideo(.recording)
        case .recorder(.videoStopped): publishVideo(.off)
        case .recorder(.videoPaused): publishVideo(.paused)
        case .recorder(.videoWindowClosed): publishVideo(.windowClosed)
        case .recorder(.videoDiskLow): publishVideo(.diskLow)
        case .recorder(.videoFailed(let reason)):
            log.error("video failed: \(reason, privacy: .public)")
            let missing = reason == MeetingRecorder.noWindowReason
            publishVideo(.failed(missing ? "No meeting window was found." : "Video could not be recorded."))
        case .recorder(.stoppedLowDisk):
            publishVideo(.unavailable)
            notice("disk", "Recording stopped: the disk is almost full. What was recorded is kept.")
        case .recorder(.writeFailed(let reason)):
            publishVideo(.unavailable)
            report("Recording stopped, the file could not be written: \(reason)")
        case .recorder(.mixFailed(let reason)):
            log.error("mix failed: \(reason, privacy: .public)")
        default: break
        }
    }

    /// A failure while starting becomes the start error; one during capture is shown on the meeting card.
    private func report(_ reason: String) {
        lastFailure.withLock { $0 = reason }
        log.error("meeting capture problem: \(reason, privacy: .public)")
        notice("failure", reason)
    }
}

// MARK: - Voice profile matching

/// `VoiceProfileMatching` over the Diarization package's calibrated matcher (auto-apply at 0.25, suggestion at 0.35).
struct DiarizationVoiceMatcher: VoiceProfileMatching {
    var matcher = VoiceProfileMatcher()

    func match(_ evidence: [SpeakerSlotEvidence], profiles: [VoiceProfile]) -> [VoiceProfileMatch] {
        let clusters = evidence.map { SpeakerCluster(slot: $0.slot, embedding: $0.embedding, speechSeconds: $0.speechSeconds) }
        let names = Dictionary(profiles.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return matcher.matches(clusters: clusters, profiles: profiles).map {
            VoiceProfileMatch(
                slot: $0.slot, profileID: $0.profile, name: names[$0.profile] ?? "", distance: $0.distance, isAuto: $0.confidence == .auto)
        }
    }
}

// MARK: - Finalization job

/// The `.finalizeMeeting` job handler (MTG-AC-15): rebuilds the input from the recording folder and runs
/// `MeetingFinalizer`, choosing the engine for the user's language setting like a file job does.
struct MeetingFinalization: Sendable {
    let database: AppDatabase
    let models: any ModelManaging
    let hardware: any HardwareTierProviding
    let settings: any SettingsStore
    let whisper: WhisperKitEngine
    let engines: [EngineID: any TranscriptionEngine]
    let diarizer: any Diarizer
    let embeddings: any SpeakerEmbeddingProvider
    let router: any EngineRouter
    /// Whether anything is being captured, which an automatic summary waits for.
    let isCapturing: @Sendable () async -> Bool

    var handler: JobHandler {
        { context in
            let chosen = context.job.input.flatMap { try? RecordingManifest.read(from: $0) }?.languageMode
            let (engine, config) = try await prepare(language: chosen)
            let finalizer = MeetingFinalizer(
                dependencies: FinalizerDependencies(
                    engine: engine, diarizer: diarizer, embeddings: embeddings, matcher: DiarizationVoiceMatcher(),
                    transcripts: database.transcripts, meetings: database.meetings, media: database.media,
                    voiceProfiles: database.voiceProfiles, models: models, workspace: database.notes,
                    attachments: database.attachments, chat: database.chat),
                config: config)
            let progress = finalizer.progress()
            let follower = Task {
                for await step in progress { await context.progress(step.fraction) }
            }
            defer { follower.cancel() }
            // Read first: a pass that keeps the live lines moves them off the draft.
            let draftID = context.job.transcriptID
            var draftLines: [Segment] = []
            if let draftID { draftLines = (try? await database.transcripts.segments(for: draftID)) ?? [] }
            // Saved before anything moves, so what a page writes on the draft afterwards can be put on the right clock.
            if let draftID, let directory = context.job.input,
                let offset = (try? RecordingManifest.read(from: directory))?.liveStartOffset
            {
                await settings.set(offset, for: SettingsKey.meetingLiveStartOffset(draftID))
            }
            let result = try await finalizer.run(job: context.job)
            await keepNotice(of: result, draft: draftID)
            if let draftID, draftID != result.transcriptID {
                // Which provider wrote the chat answers and summary on the draft goes to the final transcript with them.
                await AIProvenance(store: settings).move(from: draftID, to: result.transcriptID)
                let pictures = ChatPictureStore(root: {
                    LibraryLocation.attachmentsRoot(
                        base: LibraryLocation.base(custom: await settings.value(for: SettingsKey.libraryLocation, as: String.self)))
                })
                await pictures.move(from: draftID, to: result.transcriptID)
                await carryHighlights(from: draftID, lines: draftLines, to: result.transcriptID, directory: context.job.input)
            }
            let draft = result.meeting.transcriptID
            Task { await autoSummarize(result.transcriptID, draft: draft) }
            return JobHandlerResult(
                transcriptID: result.transcriptID, title: MeetingFinalizer.title(for: result.meeting))
        }
    }

    /// The finished transcript shows what could not be done (a later pass that succeeds clears it).
    private func keepNotice(of result: FinalizationResult, draft: TranscriptID?) async {
        var notice = MeetingFinalizationNotice(missingAudio: MeetingFinalizationNotice.missingAudio(of: result.meeting))
        for warning in result.warnings {
            switch warning {
            case .notesNotMoved: notice.notesLeftOn = draft
            case .videoNotAttached: notice.videoNotAttached = true
            default: break
            }
        }
        let key = SettingsKey.meetingFinalizationNotice(result.transcriptID)
        if await settings.value(for: key, as: MeetingFinalizationNotice.self) != nil || !notice.isEmpty {
            await settings.set(notice, for: key)
        }
    }

    /// Highlights are the editor's own data (kept in settings), so they are moved here.
    private func carryHighlights(from draft: TranscriptID, lines: [Segment], to final: TranscriptID, directory: URL?) async {
        let key = EditorSettingsKey.highlights(draft)
        guard let highlights = await settings.value(for: key, as: [TextHighlight].self), !highlights.isEmpty,
            let finalLines = try? await database.transcripts.segments(for: final)
        else { return }
        var offset: TimeInterval = 0
        if let directory { offset = (try? RecordingManifest.read(from: directory))?.liveStartOffset ?? 0 }
        let moved = HighlightCarry.remap(highlights, from: lines, to: finalLines, offset: offset)
        let finalKey = EditorSettingsKey.highlights(final)
        let existing = await settings.value(for: finalKey, as: [TextHighlight].self) ?? []
        let added = moved.filter { highlight in !existing.contains { $0.id == highlight.id } }
        if !added.isEmpty { await settings.set(existing + added, for: finalKey) }
    }

    /// "Summarise automatically when a meeting finishes" (off by default): writes the summary into the notes, keeping whatever
    /// was on the page as a version, with the provider chosen for summaries. Apple Intelligence that is not available does
    /// nothing, as before. Another provider that cannot run (no automatic consent, no key, offline, no credit) leaves a notice on
    /// the meeting saying why, and nothing else steps in.
    private func autoSummarize(_ id: TranscriptID, draft: TranscriptID?) async {
        guard await settings.value(for: SettingsKey.intelligenceAutoSummarize, as: Bool.self) == true,
            BackgroundGeneration.isAllowed()
        else { return }
        guard (try? await BackgroundGeneration.waitForQuiet(isCapturing: isCapturing)) != nil else { return }
        let service = AIComposition.service(database: database, settings: settings)
        let outcome = await AutoSummary.run(id, intelligence: service, notes: database.notes, settings: settings)
        // The code is provider and kind only: never the error itself, which could echo transcript text.
        let logger = AppLog.logger("meetings.autosummary")
        switch outcome {
        case .saved: break
        case .quiet(let code), .skipped(let code): logger.error("Automatic summary skipped: \(code, privacy: .public)")
        }
    }

    private func prepare(language chosen: LanguageMode?) async throws -> (any TranscriptionEngine, FinalizationConfig) {
        let global = await settings.value(for: SettingsKey.languageMode, as: LanguageMode.self) ?? .default
        let mode = chosen ?? global
        var explicit = await PreferredModel.explicitID(for: .file, settings: settings)
        // A model pinned after the meeting was recorded must not make its transcript fail.
        if chosen != nil, let pinned = explicit, let descriptor = await models.catalog().first(where: { $0.id == pinned }),
            !TranscriptionLanguageChoice.model(descriptor, covers: mode)
        {
            explicit = nil
        }
        let request = RoutingRequest(
            languageMode: mode, useCase: .file, tier: hardware.profile.tier, installedModels: await models.installedModels(),
            explicitModel: explicit)
        let plan = try await router.preparedPlan(for: request)
        let vocabulary = await settings.value(for: SettingsKey.customVocabulary, as: [String].self) ?? []
        guard let first = plan.assignments.first else { throw AppError.other("No engine is available to transcribe the meeting.") }
        var config = FinalizationConfig(languageMode: mode, modelID: first.model, vocabulary: vocabulary)
        if Set(plan.assignments.map(\.engine)).count > 1, case .multilingual(let set) = mode {
            // Per-language engines (for example English on Whisper and Sinhala on Qwen): one multilingual engine routes them.
            let resolver = LanguageEngineResolver.make(
                router: router, basePlan: plan, useCase: .file, tier: hardware.profile.tier, explicitModel: explicit,
                installed: { [models] in await models.installedModels() }, engines: engines)
            config.modelID = nil
            let identifier = WhisperLanguageIdentifier(engine: whisper, model: RoutingTargets.whisperSmall)
            return (MultilingualEngine(languages: set, resolver: resolver, identifier: identifier), config)
        }
        guard let engine = engines[first.engine] else {
            throw AppError.engineFailure(first.engine, reason: "Engine is not available in this build.")
        }
        return (engine, config)
    }
}
