import AppCore
import CoreGraphics
import FeatureSupport
import FeatureWorkspace
import Foundation
import Observation
import UniformTypeIdentifiers

/// A meeting the detector reported and that has not ended yet.
public struct DetectedMeeting: Equatable, Identifiable, Sendable {
    public var app: MeetingApp
    public var startedAt: Date
    public var decision: MeetingDecision
    /// The user dismissed the banner ("Dismiss" or "Ignore this meeting"); it stays dismissed until the meeting ends.
    public var isDismissed = false
    public var id: MeetingApp { app }
}

/// One row in the meetings list, built from data that exists: the meeting, its transcript header and its recording.
public struct MeetingRowInfo: Identifiable, Equatable, Sendable {
    public var meeting: Meeting
    public var title: String
    public var speakerCount: Int?
    /// This meeting is being captured now.
    public var isInProgress = false
    public var id: MeetingID { meeting.id }

    public var duration: TimeInterval? {
        if let recording = meeting.recording, recording.duration > 0 { return recording.duration }
        return meeting.endedAt.map { $0.timeIntervalSince(meeting.startedAt) }
    }

    /// "Mic + system audio, video", "Mic only" or "Transcript only".
    public var capturesDescription: String {
        if isInProgress { return "In progress" }
        guard let recording = meeting.recording else { return "Transcript only" }
        let roles = Set(recording.tracks.map(\.role))
        var parts: [String] = []
        if roles.contains(.mic) && roles.contains(.remote) {
            parts.append("Mic + \(computerAudioName ?? "system audio")")
        } else if roles.contains(.mic) {
            parts.append("Mic only")
        } else if roles.contains(.remote) {
            parts.append(computerAudioName.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "System audio")
        } else if roles.contains(.mix) {
            parts.append("Mixed audio")
        }
        if roles.contains(.video) { parts.append("video") }
        return parts.isEmpty ? "Recording" : parts.joined(separator: ", ")
    }

    /// What the computer-audio track was asked to hear (SCR-022); nil for older meetings.
    private var computerAudioName: String? {
        guard let audio = meeting.capturedAudio?.computerAudio else { return nil }
        let names = audio.apps.map(AudioSourceText.name(of:)).joined(separator: ", ")
        switch audio.mode {
        case .allApps: return "all apps"
        case .chosenApps: return audio.apps.isEmpty ? nil : names
        case .allExcept: return audio.apps.isEmpty ? "all apps" : "all apps except \(names)"
        }
    }

    public var isRecorded: Bool { meeting.recording != nil }
    /// A saved video that was never joined to the audio, as recordings made before 1.2.4 have.
    public var hasSilentVideo: Bool {
        guard !isInProgress, meeting.transcriptID != nil, let path = videoPath else { return false }
        return (path as NSString).lastPathComponent != "meeting.mov"
    }
    /// The saved video's path, relative to the recordings folder.
    var videoPath: String? { meeting.recording?.tracks.first { $0.role == .video }?.relativePath }
}

/// What the current-meeting card shows.
public struct CurrentMeeting: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case detected
        case starting
        case capturing(MeetingCaptureMode, since: Date)
        case stopping
        case failed(String)
    }
    public var app: MeetingApp
    public var phase: Phase
    public var startedAt: Date?
}

/// A Record request waiting for the consent notice to be acknowledged.
public struct PendingRecording: Equatable, Sendable {
    public var app: MeetingApp
    public var mode: MeetingCaptureMode
    /// The browser chosen for this capture, kept while the consent notice is shown.
    public var targetBundleID: String?
    public init(app: MeetingApp, mode: MeetingCaptureMode, targetBundleID: String? = nil) {
        self.app = app
        self.mode = mode
        self.targetBundleID = targetBundleID
    }
}

/// The tabs of the running meeting's inspector.
public enum MeetingInspectorTab: String, CaseIterable, Identifiable, Sendable {
    case transcript, chat, slides
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .transcript: "Transcript"
        case .chat: "Chat"
        case .slides: "Slides"
        }
    }
}

/// Drives the Meetings screen and the app-lifetime meeting automation: detection, prompt policy, notification
/// responses, the consent gate and capture control. `start()` runs the follow loops once at launch, independent of
/// which screen is visible; the view only calls `load()`.
@MainActor @Observable
public final class MeetingsModel {
    public private(set) var rows: [MeetingRowInfo] = []
    public private(set) var isLoading = true
    public private(set) var errorMessage: String?
    /// Active detections by app (one entry per running meeting).
    public private(set) var detections: [MeetingApp: DetectedMeeting] = [:]
    public private(set) var captureState: MeetingCaptureState = .idle
    public private(set) var lines: [CaptionLine] = []
    /// False when the running capture has no live transcript of its own (the user's captions were already running), so
    /// their lines and transcript are never shown as the meeting's.
    public private(set) var showsLiveTranscript = true
    /// A live caption session is running, whoever started it.
    public private(set) var captionsRunning = false
    /// The meeting's live transcription is paused. Recording is not.
    public private(set) var transcriptionPaused = false
    /// The one-time headphone suggestion, shown on the card of the capture it first applied to.
    public private(set) var headphoneHint: String?
    /// Problems with the running capture, shown on its card until it ends.
    public private(set) var captureNotices: [String] = []
    public private(set) var policies: [MeetingApp: MeetingPolicy] = [:]
    /// Set when Record was chosen before the consent notice was acknowledged.
    public private(set) var pendingRecording: PendingRecording?
    /// Set when an automatic recording started before the notice was acknowledged (shown once, non-blocking).
    public private(set) var consentReminder: MeetingApp?
    /// What else that reminder has to say (video).
    public private(set) var consentReminderDetail: String?
    public private(set) var finishedTranscriptID: TranscriptID?
    public private(set) var actionError: String?
    /// Calls running right now that can be transcribed (the "Available now" list), kept live by the scanner.
    public private(set) var available: [LiveMeetingCandidate] = []
    /// What the last scan saw, shown when it found nothing.
    public private(set) var scanNotes: [String] = []
    public private(set) var needsAccessibilityForMeet = false
    public private(set) var isDetecting = false
    /// Set once the user pressed Detect meetings and nothing was found (cleared by the next scan that finds something).
    public private(set) var detectFoundNothing = false
    public let consent: MeetingConsentModel
    // MARK: Sources, names and the running meeting screen

    public private(set) var sources: [MeetingApp: MeetingSourceChoice] = [:]
    public private(set) var microphones: [AudioDevice] = []
    /// Languages a meeting's captions can be set to.
    public private(set) var languageChoices: [TranscriptionLanguageChoice] = [.auto, .english]
    /// What the running capture was started with.
    public private(set) var captureChoice = MeetingSourceChoice()
    @ObservationIgnored private let models: any ModelManaging
    /// The Meetings microphone override; empty follows Settings > Audio.
    public private(set) var microphoneUID = ""
    /// The device Settings > Audio chose for everything; used while there is no Meetings override.
    public private(set) var globalMicrophoneUID = ""
    /// Names typed before a meeting starts, by app.
    public private(set) var plannedTitles: [MeetingApp: String] = [:]
    /// The running meeting's name, as the user gave it. Empty means Earmark names it.
    public private(set) var meetingTitle = ""
    /// What the running meeting's name field holds. Kept here so a stop from anywhere can still commit it.
    public var titleDraft = ""
    /// The transcript the running meeting is writing, if it has one.
    public private(set) var liveDraftID: TranscriptID?
    public private(set) var videoState = MeetingVideoState.off
    public var isRecordingVideo: Bool { videoState == .recording }
    public private(set) var videoQuality = MeetingVideoQuality.suggested()
    /// What the system picker returned for the next capture of an app. It is used once and not saved.
    public private(set) var videoPicks: [MeetingApp: MeetingVideoPick] = [:]
    public private(set) var attachingVideo: MeetingID?
    /// What the running video shows.
    public private(set) var videoDetail = MeetingVideoDetail()
    /// Free space where recordings go, read with the source choices; `nil` when unknown.
    public private(set) var recordingFreeBytes: Int64?
    /// Notes, chat and slides of the running meeting's transcript. Held here, not by the page, so they carry on when the
    /// page is left.
    public private(set) var workspace: WorkspaceModel?
    public var inspectorTab = MeetingInspectorTab.transcript
    /// The in-app transcript on the meeting screen.
    public private(set) var showsTranscriptPanel = true
    /// The floating meeting controls shown while Earmark is not in front. Off until chosen.
    public private(set) var companionEnabled = false
    /// Closed on the panel itself: it stays away until the next meeting.
    public private(set) var isCompanionClosed = false
    /// What is being typed in the panel's note field; kept when the panel hides.
    public var quickNoteDraft = ""
    /// The floating caption overlay; `nil` where it is unavailable.
    public private(set) var overlayEnabled: Bool?
    /// Meetings being processed after they ended, by the transcript their job runs on (0...1).
    public private(set) var processing: [TranscriptID: Double] = [:]
    private var isMeetingScreenDismissed = false

    /// The running meeting screen stands in for the Meetings home until the user goes back.
    public var showsMeetingScreen: Bool {
        guard !isMeetingScreenDismissed else { return false }
        return isCapturing || (captureState == .stopping && liveDraftID != nil)
    }

    /// What the running meeting hears and what is happening with it.
    public private(set) var captureStatus = LiveCaptureStatus()

    /// The browser chosen for the running capture, for the source labels.
    public private(set) var captureTargetBundleID: String?

    /// What the running meeting screen needs to open its notes page.
    @ObservationIgnored let services: AppServices
    /// The live transcript hears the same computer audio as the recording (N7).
    var transcriptFollowsChoice: Bool { services.captureFeatures[.meetingTranscriptUsesMeetingApp] }
    @ObservationIgnored private let extras: (any LiveSessionExtras)?
    @ObservationIgnored private let jobs: any JobQueue
    @ObservationIgnored private var pendingSave: Task<Void, Never>?
    @ObservationIgnored private var pendingRename: Task<Void, Never>?
    @ObservationIgnored private var pendingNote: Task<Void, Never>?
    /// When a meeting with a planned name was last reported over.
    @ObservationIgnored private var plannedEnded: [MeetingApp: Date] = [:]

    /// Asks the shell to bring the Meetings section forward (set by the shell).
    @ObservationIgnored public var navigate: (@MainActor () -> Void)?

    @ObservationIgnored private let repository: any MeetingRepository
    @ObservationIgnored private let transcripts: any TranscriptRepository
    @ObservationIgnored private let detector: any MeetingDetector
    @ObservationIgnored private let capture: (any MeetingCapturing)?
    @ObservationIgnored private let scanner: (any MeetingScanning)?
    @ObservationIgnored private let prompter: (any MeetingPromptPresenting)?
    @ObservationIgnored private let live: any LiveSessionControlling
    @ObservationIgnored private let audioDevices: any AudioDeviceProviding
    @ObservationIgnored private let settings: any SettingsStore
    /// Microphone and System Audio Recording, the two permissions a meeting capture needs (Screen Recording only adds video).
    @ObservationIgnored public let permissionGate: PermissionGateModel
    @ObservationIgnored private let clock: @Sendable () -> Date
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private var liveState: LiveSessionState = .idle
    @ObservationIgnored private var usesLiveFallback = false
    @ObservationIgnored private var runTask: Task<Void, Never>?
    /// Apps whose current detection the user dismissed or ignored, and until when a re-detection of the same app stays
    /// quiet after that meeting "ended". Output-only (listen-only) calls can fall silent past the end grace and be
    /// detected again a moment later; without this the user would be asked again about the call they just ignored.
    @ObservationIgnored private var dismissedByUser: Set<MeetingApp> = []
    @ObservationIgnored private var quietUntil: [MeetingApp: Date] = [:]
    static let reDetectionQuietPeriod: TimeInterval = 5 * 60

    /// A detected meeting has ended and capture stops at `deadline` unless the user keeps recording.
    public struct EndingCountdown: Equatable, Sendable {
        public var app: MeetingApp
        public var deadline: Date
    }
    /// Time to press Keep recording, on top of the app's end grace: a listen-only call can look ended.
    public static let autoStopCountdown: TimeInterval = 30
    public private(set) var ending: EndingCountdown?
    @ObservationIgnored private var endingTask: Task<Void, Never>?
    /// Set by Keep recording: auto-stop stays off until this capture ends.
    @ObservationIgnored private var keepRecording = false
    @ObservationIgnored private var endedWhileStarting: MeetingApp?
    /// The app being started. Detections of other apps meanwhile do not change it.
    @ObservationIgnored private var startingApp: MeetingApp?
    /// Stop was pressed while the capture was still starting.
    @ObservationIgnored private var stopRequested = false
    /// A start is between its first suspension and the capture state saying so.
    @ObservationIgnored private var isEnteringCapture = false
    @ObservationIgnored private let sleep: @Sendable (TimeInterval) async throws -> Void

    // MARK: Connection loss (N5)

    /// The call went away and the meeting waits for it to come back; nil when the connection is fine.
    public private(set) var connection: ConnectionWaiting?
    /// The wait ran out: the usual stop countdown runs and "Wait more" is offered.
    public private(set) var waitExpired = false
    /// "Back in the call": the same meeting resumed; seconds not recorded. Dismissed by the user or the next loss.
    public struct ResumeNotice: Equatable, Sendable {
        public var seconds: TimeInterval
        let id = UUID()
        public init(seconds: TimeInterval) { self.seconds = seconds }
    }
    /// The resumed notice goes by itself after this many seconds; the user can dismiss it sooner.
    static let resumeNoticeSeconds: TimeInterval = 8
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    /// Which banner is up, for the view and for what VoiceOver hears.
    public var bannerState: ConnectionBannerState {
        if let waiting = connection {
            if waiting.justWoke, !waiting.asleep { return .woke }
            return .waiting(waiting.reason, asleep: waiting.asleep)
        }
        if waitExpired, ending != nil { return .expired }
        if resumeNotice != nil { return .resumed }
        return .hidden
    }
    public private(set) var resumeNotice: ResumeNotice?
    @ObservationIgnored private var resumeMachine = ConnectionResumeMachine()
    @ObservationIgnored private let connectionSignals: (any ConnectionSignaling)?
    @ObservationIgnored private var signalTask: Task<Void, Never>?
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    /// The capture whose signals are being followed, so a second `.capturing` does not start another watcher.
    @ObservationIgnored private var watchedApp: MeetingApp?

    public init(
        services: AppServices, clock: @escaping @Sendable () -> Date = { Date() }, calendar: Calendar = .current,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.sleep = sleep
        connectionSignals = services.connectionSignals
        repository = services.meetings
        transcripts = services.transcripts
        detector = services.meetingDetector
        capture = services.meetingCapture
        scanner = services.meetingScanner
        prompter = services.meetingPrompts
        live = services.live
        audioDevices = services.audioDevices
        settings = services.settings
        self.services = services
        extras = services.liveExtras
        jobs = services.jobQueue
        models = services.models
        consent = MeetingConsentModel(store: services.settings)
        permissionGate = PermissionGateModel(kinds: [.microphone, .systemAudioRecording], service: services.permissions)
        self.clock = clock
        self.calendar = calendar
    }

    // MARK: Derived state

    /// Banners to show: prompt-decision detections the user has not dismissed, while nothing is being captured.
    public var bannerDetections: [DetectedMeeting] {
        guard !captureState.isActive else { return [] }
        return detections.values.filter { $0.decision == .prompt && !$0.isDismissed }.sorted { $0.startedAt < $1.startedAt }
    }

    /// The scan results that are not already on screen as a banner or the current-meeting card, so one call is listed once.
    public var availableNow: [LiveMeetingCandidate] {
        var shown = Set(bannerDetections.map(\.app))
        if let current = currentMeeting { shown.insert(current.app) }
        return available.filter { !shown.contains($0.app) }
    }

    public var currentMeeting: CurrentMeeting? {
        switch captureState {
        case .capturing(let app, let mode, let since): return CurrentMeeting(app: app, phase: .capturing(mode, since: since), startedAt: since)
        case .starting:
            let app = detections.values.min { $0.startedAt < $1.startedAt }?.app ?? pendingApp
            return app.map { CurrentMeeting(app: $0, phase: .starting, startedAt: detections[$0]?.startedAt) }
        case .stopping:
            let app = detections.values.min { $0.startedAt < $1.startedAt }?.app ?? pendingApp
            return app.map { CurrentMeeting(app: $0, phase: .stopping, startedAt: detections[$0]?.startedAt) }
        case .failed(let message):
            let app = detections.values.min { $0.startedAt < $1.startedAt }?.app ?? pendingApp
            return app.map { CurrentMeeting(app: $0, phase: .failed(message), startedAt: detections[$0]?.startedAt) }
        case .idle:
            // A call that already has its "meeting detected" banner is not announced a second time as a card.
            let bannered = Set(bannerDetections.map(\.app))
            guard
                let detected = detections.values.filter({ !$0.isDismissed && !bannered.contains($0.app) })
                    .min(by: { $0.startedAt < $1.startedAt })
            else { return nil }
            return CurrentMeeting(app: detected.app, phase: .detected, startedAt: detected.startedAt)
        }
    }

    @ObservationIgnored private var lastApp: MeetingApp?
    private var pendingApp: MeetingApp? { lastApp }

    /// Capturing in either mode.
    public var isCapturing: Bool {
        if case .capturing = captureState { return true }
        return false
    }

    public var isRecording: Bool {
        if case .capturing(_, let mode, _) = captureState { return mode.recordsAudio }
        return false
    }

    /// Whether this build can capture at all: the meeting runtime, or live captions for transcribe-only.
    public var canRecord: Bool { capture != nil }

    public func policy(for app: MeetingApp) -> MeetingPolicy { policies[app] ?? MeetingPolicy(app: app) }

    // MARK: Lifecycle

    /// Starts the follow loops (detector, notification responses, capture state and lines). Idempotent.
    public func start() {
        guard runTask == nil else { return }
        runTask = Task { [weak self] in await self?.run() }
    }

    public func stopFollowing() {
        runTask?.cancel()
        runTask = nil
    }

    /// Follows every source until cancelled.
    public func run() async {
        await consent.load()
        await loadPolicies()
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.watchDetector() }
            group.addTask { await self.watchResponses() }
            group.addTask { await self.watchCapture() }
            group.addTask { await self.watchNotices() }
            group.addTask { await self.watchCaptureStatus() }
            group.addTask { await self.watchLines() }
            group.addTask { await self.watchLive() }
            group.addTask { await self.watchScans() }
            group.addTask { await self.watchJobs() }
            group.addTask { await self.watchTranscriptPanel() }
            group.addTask { await self.watchOverlay() }
            group.addTask { await self.watchChoices() }
            group.addTask { await self.watchVideo() }
            group.addTask { await self.watchVideoDetail() }
            group.addTask { await self.watchPause() }
        }
    }

    public func load() async {
        do {
            let meetings = try await repository.meetings().sorted { $0.startedAt > $1.startedAt }
            let activeID = await capture?.activeMeetingID()
            var built: [MeetingRowInfo] = []
            for meeting in meetings {
                var transcript: Transcript?
                if let id = meeting.transcriptID { transcript = try? await transcripts.transcript(id) }
                var row = MeetingRowInfo(
                    meeting: meeting, title: transcript?.title ?? meeting.title ?? meeting.app.occurrenceName,
                    speakerCount: transcript.map { $0.speakers.count })
                row.isInProgress = meeting.id == activeID
                built.append(row)
            }
            rows = built
            errorMessage = nil
        } catch {
            errorMessage = String(describing: error)
        }
        isLoading = false
        await loadPolicies()
        await loadSources()
        if !consent.isLoaded { await consent.load() }
    }

    public func loadPolicies() async {
        for app in MeetingApp.allCases {
            policies[app] = await settings.value(for: SettingsKey.meetingPolicy(app.rawValue), as: MeetingPolicy.self) ?? MeetingPolicy(app: app)
        }
    }

    // MARK: Sources

    public func sourceChoice(for app: MeetingApp) -> MeetingSourceChoice { sources[app] ?? MeetingSourceChoice() }

    public func loadSources() async {
        await pendingSave?.value
        for app in MeetingApp.allCases + [.browser] {
            sources[app] = await settings.value(for: SettingsKey.meetingSources(app.rawValue), as: MeetingSourceChoice.self)
        }
        policies[.browser] = await loadPolicy(.browser)
        microphones = await audioDevices.devices().filter(\.isInput)
        microphoneUID = await settings.value(for: SettingsKey.meetingsInputDeviceUID, as: String.self) ?? ""
        globalMicrophoneUID = await settings.value(for: SettingsKey.inputDeviceUID, as: String.self) ?? ""
        showsTranscriptPanel = await settings.value(for: SettingsKey.meetingShowsTranscript, as: Bool.self) ?? true
        companionEnabled = await settings.value(for: SettingsKey.meetingCompanion, as: Bool.self) ?? false
        videoQuality =
            await settings.value(for: SettingsKey.meetingVideoQuality, as: MeetingVideoQuality.self) ?? .suggested()
        if let extras { overlayEnabled = await extras.isOverlayEnabled() }
        let catalog = await models.catalog()
        let current = sources.values.compactMap(\.captionLanguage)
        var offered = TranscriptionLanguageChoice.options(catalog: catalog, including: .default)
        // A stored choice stays listed when its model is gone.
        for mode in current where !offered.contains(where: { $0.mode == mode }) {
            offered.append(TranscriptionLanguageChoice(mode: mode))
        }
        languageChoices = offered
        recordingFreeBytes = await capture?.recordingFreeBytes()
    }

    /// The microphone capture will use: the Meetings override, else the one in Settings > Audio, else the system default.
    public var microphoneName: String {
        deviceName(MicrophonePreference.resolve(override: microphoneUID, global: globalMicrophoneUID))
    }

    /// The choice that follows Settings > Audio, saying what that is now.
    public var globalMicrophoneTitle: String {
        "Use global setting (\(deviceName(MicrophonePreference.resolve(override: nil, global: globalMicrophoneUID))))"
    }

    private func deviceName(_ uid: String?) -> String {
        guard let uid else { return "System Default" }
        return microphones.first { $0.id == uid }?.name ?? "System Default (chosen device disconnected)"
    }

    /// Settings, the menu bar and a plugged-in device change the same values this screen shows.
    private func watchChoices() async {
        var keys = [SettingsKey.meetingsInputDeviceUID, SettingsKey.inputDeviceUID, SettingsKey.meetingVideoQuality, SettingsKey.meetingCompanion]
        for app in MeetingApp.allCases + [.browser] {
            keys.append(SettingsKey.meetingPolicy(app.rawValue))
            keys.append(SettingsKey.meetingSources(app.rawValue))
        }
        let streams = keys.map { settings.changes(for: $0) }
        let devices = audioDevices.changes()
        await withTaskGroup(of: Void.self) { group in
            for stream in streams {
                group.addTask { for await _ in stream { await self.reloadChoices() } }
            }
            group.addTask { for await _ in devices { await self.reloadChoices() } }
        }
    }

    private func reloadChoices() async {
        await pendingSave?.value
        await loadPolicies()
        await loadSources()
    }

    public func chooseMicrophone(_ uid: String) {
        microphoneUID = uid
        save { settings in await settings.set(uid, for: SettingsKey.meetingsInputDeviceUID) }
    }

    public func chooseComputerAudio(_ audio: MeetingSourceChoice.ComputerAudio, for app: MeetingApp) {
        change(app) {
            $0.computerAudio = audio
            $0.custom = nil
        }
    }

    /// The meeting app as a choice: the detected or listed browser, else the app itself; empty for an unknown browser.
    private func meetingApps(_ app: MeetingApp, targetBundleID: String?) -> [CapturedApp] {
        guard let targetBundleID else { return app.knownMeetingApps }
        return [CapturedApp(bundleID: targetBundleID, name: MeetingSourceText.meetingAppName(app, targetBundleID: targetBundleID))]
    }

    /// The picker for the next capture of `app`, with the meeting app preselected, or for the running meeting.
    func makeSourcePicker(_ app: MeetingApp, targetBundleID: String?, running: Bool) -> SourcePickerModel {
        let audio =
            running
            ? runningAudio
            : sourceChoice(for: app).resolved(meetingApps: meetingApps(app, targetBundleID: targetBundleID))
        return SourcePickerModel(
            selection: LiveSourceSelection(microphone: false, computerAudio: audio), listing: services.audioApps, settings: settings,
            features: services.captureFeatures, showsMicrophone: false, isRunning: running)
    }

    /// Done in the picker. While a meeting runs the change applies to that meeting only.
    func finishSourcePicker(_ picker: SourcePickerModel, app: MeetingApp, targetBundleID: String?, running: Bool) async {
        guard picker.canFinish else { return }
        await picker.remember()
        let audio = picker.computerAudio
        guard running else {
            let apps = meetingApps(app, targetBundleID: targetBundleID)
            change(app) { $0.choose(audio, meetingApps: apps) }
            return
        }
        guard let audio, audio != runningAudio else { return }
        do {
            try await capture?.changeComputerAudio(to: audio)
        } catch {
            actionError = "The source could not be changed. The meeting carries on with what it had."
        }
    }

    /// What the running meeting hears from the computer.
    var runningAudio: AppCore.ComputerAudio? { captureStatus.selection?.computerAudio }

    func retryComputerAudio() async { await capture?.retryComputerAudio() }

    var systemAudioSettingsURL: URL { services.permissions.settingsURL(for: .systemAudioRecording) }

    private func watchCaptureStatus() async {
        guard let capture else { return }
        for await next in capture.captureStatus() { captureStatus = next }
    }

    public func chooseMicrophoneOn(_ on: Bool, for app: MeetingApp) {
        change(app) { $0.microphone = on }
    }

    /// `nil` follows Settings. The Settings language itself is never written from here.
    public func chooseCaptionLanguage(_ mode: LanguageMode?, for app: MeetingApp) {
        change(app) { $0.captionLanguage = mode }
    }

    private func change(_ app: MeetingApp, _ edit: (inout MeetingSourceChoice) -> Void) {
        var choice = sourceChoice(for: app)
        edit(&choice)
        sources[app] = choice
        let saved = choice
        save { settings in await settings.set(saved, for: SettingsKey.meetingSources(app.rawValue)) }
    }

    /// What a capture the user starts would show: the pick, else the remembered choice, else the automatic setting.
    public func videoChoice(for app: MeetingApp) -> MeetingVideoChoice {
        if let pick = videoPicks[app] { return .picked(pick) }
        switch sourceChoice(for: app).video {
        case .off: return .off
        case .meetingWindow: return .meetingWindow
        case nil: return policy(for: app).recordVideo ? .meetingWindow : .off
        }
    }

    /// For captures the user starts. The automatic setting is changed only in Settings.
    public func chooseVideo(_ records: Bool, for app: MeetingApp) {
        videoPicks[app] = nil
        change(app) { $0.video = records ? .meetingWindow : .off }
    }

    /// The system picker is offered: it is wired and its flag is on.
    public var canPickVideo: Bool { services.videoPicker != nil && services.captureFeatures[.systemContentPicker] }

    /// The meeting whose video is being attached.
    public func attachVideo(_ row: MeetingRowInfo) async {
        guard row.hasSilentVideo, attachingVideo == nil, let capture else { return }
        attachingVideo = row.id
        defer { attachingVideo = nil }
        do {
            try await capture.attachVideo(to: row.id)
        } catch {
            actionError = "The video could not be added. Its file is kept with the recording."
        }
        await load()
    }

    private func pickVideoContent() async -> MeetingVideoPick? {
        guard canPickVideo, let picker = services.videoPicker else { return nil }
        do {
            return try await picker.pick()
        } catch {
            actionError = "The window picker could not be opened. The video choice is unchanged."
            return nil
        }
    }

    /// "Choose window or screen…" before a capture. Closing the picker changes nothing.
    public func pickVideo(for app: MeetingApp) async {
        guard let pick = await pickVideoContent() else { return }
        videoPicks[app] = pick
    }

    /// The same while a meeting records: the video changes to what was picked, for this meeting only.
    public func pickRunningVideo() async {
        guard isRecording else { return }
        let started = captureState
        guard let pick = await pickVideoContent(), captureState == started else { return }
        await capture?.setVideoSource(.picked(pick))
    }

    /// "Meeting window" chosen while recording. Never switched to without the user saying so.
    public func useMeetingWindow() async {
        guard isRecording else { return }
        await capture?.setVideoSource(.meetingWindow)
    }

    private func watchVideoDetail() async {
        guard let capture else { return }
        for await next in capture.videoDetails() { videoDetail = next }
    }

    /// Saves in the order chosen, and a capture started next waits for it.
    private func save(_ work: @escaping @Sendable (any SettingsStore) async -> Void) {
        let previous = pendingSave
        let settings = settings
        pendingSave = Task {
            await previous?.value
            await work(settings)
        }
    }

    // MARK: Names

    public func plannedTitle(for app: MeetingApp) -> String {
        isPlanExpired(app, at: clock()) ? "" : plannedTitles[app] ?? ""
    }

    public func planTitle(_ title: String, for app: MeetingApp) {
        plannedTitles[app] = title
        plannedEnded[app] = nil
    }

    /// A name outlives the detection flapping (the re-detection quiet period), not the next meeting.
    private func isPlanExpired(_ app: MeetingApp, at date: Date) -> Bool {
        guard let ended = plannedEnded[app] else { return false }
        return date.timeIntervalSince(ended) >= Self.reDetectionQuietPeriod
    }

    /// Renames the running meeting. Called on Return, when the field loses focus and before a stop.
    public func rename(_ title: String) {
        guard isCapturing || captureState == .stopping else { return }
        titleDraft = title
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name != meetingTitle, let capture else { return }
        meetingTitle = name
        let previous = pendingRename
        pendingRename = Task {
            await previous?.value
            await capture.setTitle(name.isEmpty ? nil : name)
        }
    }

    // MARK: Running meeting screen

    public func showMeetingScreen() { isMeetingScreenDismissed = false }

    public func leaveMeetingScreen() { isMeetingScreenDismissed = true }

    public func setShowsTranscriptPanel(_ shows: Bool) {
        showsTranscriptPanel = shows
        save { settings in await settings.set(shows, for: SettingsKey.meetingShowsTranscript) }
    }

    /// The floating overlay is independent of the in-app transcript. It never stops transcription or recording.
    public func setOverlay(_ enabled: Bool) async {
        guard let extras else { return }
        overlayEnabled = enabled
        await extras.setOverlayEnabled(enabled)
    }

    public func setCompanion(_ enabled: Bool) {
        companionEnabled = enabled
        isCompanionClosed = false
        save { settings in await settings.set(enabled, for: SettingsKey.meetingCompanion) }
    }

    public func closeCompanion() { isCompanionClosed = true }

    /// Adds the quick note to the meeting's notes with the time it was written. The text stays if it cannot be saved.
    public func saveQuickNote() async {
        let typed = quickNoteDraft
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let workspace, let time = workspace.currentTime() else { return }
        // Taken at once: a stop that arrives meanwhile can neither lose it nor write it twice.
        quickNoteDraft = ""
        let previous = pendingNote
        let task = Task {
            await previous?.value
            if await !write(text, at: time, in: workspace), self.workspace === workspace, quickNoteDraft.isEmpty {
                quickNoteDraft = typed
            }
        }
        pendingNote = task
        await task.value
    }

    private func write(_ text: String, at time: TimeInterval, in workspace: WorkspaceModel) async -> Bool {
        let notes = workspace.notes
        await notes.reloadIfClean()
        guard notes.isLoaded, !notes.isSummarizing else { return false }
        let line = NotesModel.timestamp(time) + " " + text
        let before = notes.markdown
        let separator = before.isEmpty || before.hasSuffix("\n") ? "" : "\n"
        notes.markdown = before + separator + line
        await notes.flush()
        services.workspace.events.send(.notesChanged(workspace.transcriptID))
        return true
    }

    /// Everything typed and not yet sent, saved while the meeting can still take it.
    private func commitDrafts() async {
        rename(titleDraft)
        await saveQuickNote()
        await pendingNote?.value
        // What is being typed in the notes is saved before the draft is finalized.
        await workspace?.notes.flush()
        await pendingRename?.value
    }

    public func bookmark() async {
        guard isCapturing else { return }
        await capture?.bookmarkMoment()
    }

    /// The menu bar writes the same switch.
    private func watchTranscriptPanel() async {
        for await _ in settings.changes(for: SettingsKey.meetingShowsTranscript) {
            showsTranscriptPanel = await settings.value(for: SettingsKey.meetingShowsTranscript, as: Bool.self) ?? true
        }
    }

    private func watchOverlay() async {
        guard let extras else { return }
        for await _ in settings.changes(for: SettingsKey.liveOverlayEnabled) { overlayEnabled = await extras.isOverlayEnabled() }
    }

    private func refreshRunningMeeting() async {
        guard capture != nil else { return }
        liveDraftID = await liveTranscriptID()
        await openWorkspace(for: liveDraftID)
        if let extras { overlayEnabled = await extras.isOverlayEnabled() }
        await refreshPause()
    }

    // MARK: Pause transcription

    /// Only the meeting's own live session can be paused here, never captions the user started.
    public var canPauseTranscription: Bool { isCapturing && showsLiveTranscript && capture != nil && extras != nil }

    /// Pauses or resumes the meeting's transcript. The recording has its own sources and carries on.
    public func setTranscriptionPaused(_ paused: Bool) async {
        guard canPauseTranscription, let capture, let extras, await capture.ownsLiveSession() else { return }
        await extras.setPaused(paused)
        await refreshPause()
    }

    private func refreshPause() async {
        guard let extras else { return }
        let paused = await extras.isPaused()
        // Read after the await: the meeting may have ended meanwhile.
        transcriptionPaused = canPauseTranscription && paused
    }

    /// Live and the menu bar pause the same session.
    private func watchPause() async {
        guard let extras else { return }
        for await notice in extras.notices() where notice.kind == .paused || notice.kind == .resumed {
            await refreshPause()
        }
    }

    /// Opens the notes, chat and slides of the running meeting's transcript. Safe to call again.
    private func openWorkspace(for id: TranscriptID?) async {
        guard let id, workspace?.transcriptID != id else { return }
        closeWorkspace()
        let page = WorkspaceModel(transcriptID: id, services: services)
        workspace = page
        // The live page's clock: time since the draft began (Insert time, "Slide changes here").
        let began = (try? await transcripts.transcript(id))?.createdAt
        page.currentTime = { [clock] in began.map { max(0, clock().timeIntervalSince($0)) } }
        page.hasClock = { began != nil }
        page.onOpenSource = { [weak self] source in self?.show(source) }
        // A picture for chat comes from the video of the recorded window only, and only while it is recording.
        page.screenUnavailableReason = { [weak self] in
            self?.videoState == .recording ? nil : "Video is off for this meeting."
        }
        page.screenFrame = { [weak self] in
            guard let self, videoState == .recording else { return nil }
            return await capture?.videoFrame()
        }
        await startAutoSlides(on: page)
        await page.start()
        await page.autoSlides.start()
        // The meeting ended while the page was loading.
        if workspace !== page { await page.stop() }
    }

    /// Automatic slide capture reads this meeting's choices from Settings (on, Balanced, 200 by default) and then watches the
    /// video only while it is recording.
    private func startAutoSlides(on page: WorkspaceModel) async {
        let settings = services.settings
        let enabled = await settings.value(for: SettingsKey.autoSlidesEnabled, as: Bool.self) ?? true
        let level = await settings.value(for: SettingsKey.autoSlidesSensitivity, as: SlideCaptureSensitivity.self) ?? .balanced
        let maximum = await settings.value(for: SettingsKey.autoSlidesMaximum, as: Int.self) ?? SlideCaptureTuning.defaultMaximum
        let auto = page.autoSlides
        auto.configure(enabled: enabled, sensitivity: level, maximum: maximum)
        auto.isRecordingVideo = { [weak self] in self?.videoState == .recording }
        auto.gridSource = { [weak self] in await self?.capture?.videoGrid() }
        auto.pictureSource = { [weak self] in await self?.capture?.videoFrame() }
    }

    private func closeWorkspace() {
        guard let page = workspace else { return }
        workspace = nil
        captureSlideMessage = nil
        inspectorTab = .transcript
        Task { await page.stop() }
    }

    /// A chat source was clicked: the notes are already in the middle, the rest is in the inspector.
    private func show(_ source: ChatSource) {
        switch source.kind {
        case .transcript: inspectorTab = .transcript
        case .page: inspectorTab = .slides
        case .notes, .summary: break
        }
    }

    /// Why the last "Capture slide" gave nothing.
    public private(set) var captureSlideMessage: String?
    /// Offered only while the video is actually recording: a paused or closed window has no current picture.
    public var canCaptureSlide: Bool { videoState == .recording && workspace?.files.canAdd == true }
    @ObservationIgnored private var isCapturingSlide = false

    /// "Capture slide": the video's newest picture becomes a slide, up from now. One at a time.
    public func captureSlide() async -> Int? {
        guard canCaptureSlide, !isCapturingSlide, let workspace, let capture else { return nil }
        isCapturingSlide = true
        defer { isCapturingSlide = false }
        captureSlideMessage = nil
        let time = workspace.currentTime()
        guard let frame = await capture.videoFrame() else {
            captureSlideMessage = "The video has no picture yet. Try again in a moment."
            return nil
        }
        return await workspace.addCapturedSlide(frame, at: time)
    }

    /// PDFs and images dropped or chosen during the meeting become its slides. Anything else is refused.
    public func addSlides(_ urls: [URL]) -> Bool {
        guard let workspace, workspace.files.canAdd, !urls.isEmpty, urls.allSatisfy(Self.isSlideFile) else { return false }
        inspectorTab = .slides
        Task {
            let before = Set(workspace.files.slideDecks.map(\.id))
            await workspace.files.add(urls, role: .slides)
            await workspace.refreshDeck()
            if let added = workspace.files.slideDecks.first(where: { !before.contains($0.id) }) { await workspace.select(deck: added) }
            workspace.showSlides()
        }
        return true
    }

    static func isSlideFile(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .pdf) || type.conforms(to: .image)
    }

    // MARK: Video file

    /// Where the meeting's video is on disk and how big it is; nil when there is no video or its file is gone (cleanup or an
    /// unmounted folder).
    func videoFile(for row: MeetingRowInfo) async -> (url: URL, bytes: Int64)? {
        guard let path = row.videoPath else { return nil }
        let roots = await services.mediaRoots()
        guard let url = MediaFiles.resolve(path, roots: roots) else { return nil }
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return (url, Int64(bytes))
    }

    // MARK: Thumbnails

    /// Bounded: each still is about half a megabyte and the list of past meetings only grows.
    @ObservationIgnored private let thumbnails: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 60
        return cache
    }()

    /// A still from the meeting's video, or nil (no video, file gone or unreadable): the card then shows its glyph.
    func thumbnail(for row: MeetingRowInfo) async -> CGImage? {
        guard let path = row.videoPath else { return nil }
        // "Show thumbnails" off (screen sharing): no still is read or kept.
        guard await services.settings.value(for: SettingsKey.libraryShowThumbnails, as: Bool.self) ?? true else { return nil }
        let roots = await services.mediaRoots()
        guard let url = MediaFiles.resolve(path, roots: roots) else { return nil }
        let key = url.path as NSString
        if let cached = thumbnails.object(forKey: key) { return cached }
        let image = await MeetingThumbnail.make(url: url)
        if let image { thumbnails.setObject(image, forKey: key) }
        return image
    }

    // MARK: Processing

    public func processingProgress(for row: MeetingRowInfo) -> Double? {
        row.meeting.transcriptID.flatMap { processing[$0] }
    }

    private func watchJobs() async {
        let events = jobs.events()
        for job in await jobs.jobs() { track(job) }
        for await event in events {
            guard case .updated(let job) = event, job.kind == .finalizeMeeting else { continue }
            let wasProcessing = job.input.map { processingInputs[$0] != nil } ?? false
            track(job)
            // Finished: the meeting now points at its final transcript.
            if wasProcessing, let input = job.input, processingInputs[input] == nil { await load() }
        }
    }

    /// The draft each running job started on: the job's own transcript becomes the final one when it ends.
    @ObservationIgnored private var processingInputs: [URL: TranscriptID] = [:]

    private func track(_ job: Job) {
        guard job.kind == .finalizeMeeting, let input = job.input else { return }
        let ongoing = job.state == .pending || job.state == .running || job.state == .paused
        if ongoing {
            guard let id = processingInputs[input] ?? job.transcriptID else { return }
            processingInputs[input] = id
            processing[id] = job.progress
        } else if let id = processingInputs.removeValue(forKey: input) {
            processing[id] = nil
        }
    }

    // MARK: Following

    private func watchDetector() async {
        for await event in detector.events() { await handle(event) }
    }

    private func watchResponses() async {
        guard let prompter else { return }
        for await response in prompter.responses() { await handle(response) }
    }

    private func watchScans() async {
        guard let scanner else { return }
        apply(scan: await scanner.scan())
        for await result in scanner.results() { apply(scan: result) }
    }

    private func apply(scan result: MeetingScanResult) {
        available = result.candidates
        scanNotes = result.notes
        needsAccessibilityForMeet = result.needsAccessibilityForMeet
        if !result.candidates.isEmpty { detectFoundNothing = false }
    }

    /// "Detect meetings": looks again right now (no waiting) and lists every call that can be transcribed. Always answers:
    /// when nothing is found, ``scanNotes`` says what was seen.
    public func detect() async {
        guard let scanner, !isDetecting else { return }
        isDetecting = true
        let result = await scanner.scan()
        apply(scan: result)
        detectFoundNothing = result.candidates.isEmpty
        isDetecting = false
    }

    public func dismissDetectResult() { detectFoundNothing = false }

    /// The transcript the running meeting is writing, so the workspace (notes, files, chat) can open next to it.
    public func liveTranscriptID() async -> TranscriptID? {
        if let capture, await !capture.ownsLiveSession() { return nil }
        return await live.activeTranscriptID()
    }

    /// Starts capture of a listed call. An explicit choice from the list is the consent to be asked, so the per-app behaviour
    /// ("Do nothing", an earlier Ignore) does not apply; recording still goes through the consent notice.
    public func startCapture(_ candidate: LiveMeetingCandidate, mode: MeetingCaptureMode) async {
        await startCapture(candidate.app, mode: mode, targetBundleID: candidate.targetBundleID)
    }

    private func watchCapture() async {
        guard let capture else { return }
        for await next in capture.state() {
            let wasCapturing = isCapturing
            if case .capturing = next { showsLiveTranscript = await capture.ownsLiveSession() }
            apply(captureState: next)
            // A stop from the menu bar, Live or the runtime: commit before reading the state that closes the meeting.
            if next == .stopping { await commitDrafts() }
            if case .capturing = next { await refreshRunningMeeting() }
            if wasCapturing != isCapturing { await load() }
            if case .capturing = next, headphoneHint == nil, captureChoice.microphone, captureChoice.computerAudio != .off {
                headphoneHint = await HeadphoneHint.take(devices: audioDevices, settings: settings)
            }
        }
    }

    private func watchVideo() async {
        guard let capture else { return }
        for await state in capture.videoStates() {
            // "No picture yet" is about the video as it was then.
            if state != videoState { captureSlideMessage = nil }
            videoState = state
        }
    }

    /// Video of the running meeting only: the app's own setting is not changed.
    public func setVideo(_ on: Bool) async {
        guard isRecording else { return }
        await capture?.setVideo(on)
    }

    public func chooseVideoQuality(_ quality: MeetingVideoQuality) {
        videoQuality = quality
        save { settings in await settings.set(quality, for: SettingsKey.meetingVideoQuality) }
    }

    public func levels() async -> MeetingLevels? { await capture?.levels() }

    private func watchNotices() async {
        guard let capture else { return }
        for await current in capture.notices() {
            captureNotices = current
        }
    }

    private func watchLines() async {
        let stream = capture?.lines() ?? live.lines()
        for await next in stream where captureState.isActive || !next.isEmpty { lines = next }
    }

    private func watchLive() async {
        for await state in live.state() {
            liveState = state
            captionsRunning = state == .running || state == .starting
            guard usesLiveFallback else { continue }
            switch state {
            case .idle: apply(captureState: .idle)
            case .failed(let message): apply(captureState: .failed(message))
            default: break
            }
        }
    }

    private func apply(captureState next: MeetingCaptureState) {
        // Stop was pressed while starting: a late "capturing" is about to be stopped and is not shown.
        if stopRequested, case .capturing = next { return }
        // A new capture opens its screen again, however the last one was left.
        if case .starting = next { isMeetingScreenDismissed = false }
        if case .capturing = next, !isCapturing, captureState != .starting { isMeetingScreenDismissed = false }
        captureState = next
        if next != .starting { startingApp = nil }
        if case .capturing(let app, _, _) = next {
            lastApp = app
            watchConnection(of: app)
            // The call ended while capture was still starting: count down as soon as there is something to stop.
            if endedWhileStarting == app {
                endedWhileStarting = nil
                beginEnding(app)
            }
        }
        if next == .idle || next.isFailed { stopWatchingConnection() }
        if next == .idle {
            lines = []
            usesLiveFallback = false
            captureNotices = []
            captureStatus = LiveCaptureStatus()
            headphoneHint = nil
            meetingTitle = ""
            titleDraft = ""
            captureTargetBundleID = nil
            captureChoice = MeetingSourceChoice()
            liveDraftID = nil
            videoState = .off
            videoDetail = MeetingVideoDetail()
            transcriptionPaused = false
            isCompanionClosed = false
            quickNoteDraft = ""
            closeWorkspace()
        }
        switch next {
        case .idle, .failed:
            cancelEnding()
            keepRecording = false
            endedWhileStarting = nil
        case .starting, .capturing, .stopping:
            break
        }
    }

    // MARK: Auto-stop (MTG-AC-07)

    private func beginEnding(_ app: MeetingApp) {
        guard ending == nil, !keepRecording else { return }
        ending = EndingCountdown(app: app, deadline: clock().addingTimeInterval(Self.autoStopCountdown))
        let sleep = sleep
        endingTask = Task { [weak self] in
            do { try await sleep(Self.autoStopCountdown) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.finishEnding(app)
        }
        Task { [prompter] in await prompter?.announceEnding(app: app, seconds: Int(Self.autoStopCountdown)) }
    }

    private func finishEnding(_ app: MeetingApp) async {
        guard ending?.app == app else { return }
        // Forget the task before stopping: stopping cancels any countdown, and this is the countdown.
        endingTask = nil
        ending = nil
        await prompter?.withdraw(app: app)
        await stopCapture()
    }

    private func cancelEnding() {
        endingTask?.cancel()
        endingTask = nil
        guard let app = ending?.app else { return }
        ending = nil
        Task { [prompter] in await prompter?.withdraw(app: app) }
    }

    /// "Keep recording": cancels the countdown and turns auto-stop off for the rest of this capture.
    public func keepRecordingAfterEnd() async {
        guard captureState.isActive else { return }
        keepRecording = true
        cancelEnding()
        // A gap left open by the lost call ends here, so video and the transcript are not left waiting for a call.
        await receive(.keepRecording)
    }

    // MARK: Connection loss and resume (N5)

    private func watchConnection(of app: MeetingApp) {
        guard watchedApp != app else { return }
        stopWatchingConnection()
        watchedApp = app
        let signals = connectionSignals
        let settings = settings
        signalTask = Task { [weak self] in
            let minutes = await settings.value(for: SettingsKey.meetingResumeMinutes, as: Int.self)
            self?.configureResume(minutes: minutes)
            guard let signals else { return }
            for await signal in signals.signals(for: app) {
                if Task.isCancelled { return }
                await self?.receive(signal.input)
            }
        }
    }

    /// What the decision code knows now (tests wait on it after sending a signal).
    var resumeFacts: ConnectionResumeMachine { resumeMachine }

    private func configureResume(minutes: Int?) {
        resumeMachine.windowMinutes = minutes ?? ConnectionResumeMachine.defaultWindowMinutes
    }

    private func stopWatchingConnection() {
        signalTask?.cancel()
        signalTask = nil
        tickTask?.cancel()
        tickTask = nil
        watchedApp = nil
        resumeMachine = ConnectionResumeMachine()
        connection = nil
        waitExpired = false
        noticeTask?.cancel()
        noticeTask = nil
        resumeNotice = nil
    }

    /// Feeds one fact or event to the decision code and carries out what it says.
    func receive(_ input: ConnectionResumeMachine.Input) async {
        guard case .capturing(let app, _, _) = captureState else { return }
        let effects = resumeMachine.apply(input, at: clock())
        await perform(effects, app: app)
    }

    private func perform(_ effects: [ConnectionResumeMachine.Effect], app: MeetingApp) async {
        for effect in effects {
            switch effect {
            case .enteredWaiting(let waiting):
                connection = waiting
                waitExpired = false
                dismissResumeNotice()
                cancelEnding()
                scheduleTick()
                await capture?.connectionLost(reason: waiting.origin)
                let minutes = Int(waiting.window / 60)
                Task { [prompter] in await prompter?.announceConnectionLost(app: app, minutes: minutes) }
            case .waitingChanged(let waiting):
                connection = waiting
                scheduleTick()
            case .reentered(let waiting):
                connection = waiting
                waitExpired = false
                cancelEnding()
                scheduleTick()
            case .resumed(let gap):
                connection = nil
                waitExpired = false
                tickTask?.cancel()
                cancelEnding()
                await capture?.connectionResumed()
                let seconds = gap.duration(at: clock())
                resumeNotice = ResumeNotice(seconds: seconds)
                scheduleNoticeDismissal()
                Task { [prompter] in
                    await prompter?.withdraw(app: app)
                    await prompter?.announceResumed(app: app, seconds: Int(seconds.rounded()))
                }
            case .beginStopCountdown(let gap):
                connection = nil
                waitExpired = gap != nil
                tickTask?.cancel()
                beginEnding(app)
                // "Keep recording" was chosen earlier: no countdown runs, so the gap must not stay open with video paused.
                if keepRecording { await receive(.keepRecording) }
            case .stopNow:
                connection = nil
                tickTask?.cancel()
                await stopCapture()
            }
        }
    }

    private func scheduleTick() {
        tickTask?.cancel()
        tickTask = nil
        guard let waiting = connection, !waiting.asleep else { return }
        let remaining = waiting.remaining(at: clock())
        let sleep = sleep
        tickTask = Task { [weak self] in
            do { try await sleep(remaining) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.tickFired()
        }
    }

    /// The sleep ran on a clock that is not the one the deadline counts on, so the deadline may still be ahead: wait again.
    private func tickFired() async {
        await receive(.tick)
        if let waiting = connection, !waiting.asleep, waiting.remaining(at: clock()) > 0 { scheduleTick() }
    }

    /// "Keep waiting" / "Wait 10 more minutes": a fresh wait, as long as the first.
    public func keepWaitingForCall() async { await receive(.keepWaiting) }

    /// "Change Wait Time": this wait lasts `minutes` from when it began.
    public func changeWaitTime(minutes: Int) async { await receive(.changeWait(minutes: minutes)) }

    /// "Show the Gap": the transcript of this meeting should scroll to the newest gap when it opens. Returns the
    /// transcript to open, nil when this meeting has none.
    public func requestGapReveal() -> TranscriptID? {
        guard let id = liveDraftID else { return nil }
        GapRevealCenter.shared.request(key: id)
        dismissResumeNotice()
        return id
    }

    /// Minutes of waiting this capture was given.
    public var resumeWindowMinutes: Int { resumeMachine.windowMinutes }

    public func dismissResumeNotice() {
        noticeTask?.cancel()
        noticeTask = nil
        resumeNotice = nil
    }

    private func scheduleNoticeDismissal() {
        noticeTask?.cancel()
        guard let shown = resumeNotice?.id else { return }
        let sleep = sleep
        noticeTask = Task { [weak self] in
            do { try await sleep(Self.resumeNoticeSeconds) } catch { return }
            guard !Task.isCancelled else { return }
            self?.dismissResumeNotice(ifShowing: shown)
        }
    }

    private func dismissResumeNotice(ifShowing id: UUID) {
        if resumeNotice?.id == id { dismissResumeNotice() }
    }

    // MARK: Detector events and policy

    /// Handles one detector event (MTG-AC-01..06). Repeated `.started` for an active app is ignored; `.ended` clears only
    /// that app's detection, its "ignore this meeting" suppression and its delivered notification.
    public func handle(_ event: MeetingEvent) async {
        switch event {
        case .started(let app, let date):
            // The call came back: it had not ended after all.
            if ending?.app == app { cancelEnding() }
            if case .capturing(let current, _, _) = captureState, current == app { await receive(.callStarted) }
            if endedWhileStarting == app { endedWhileStarting = nil }
            guard detections[app] == nil else { return }
            if isPlanExpired(app, at: date) { plannedTitles[app] = nil }
            plannedEnded[app] = nil
            let policy = await loadPolicy(app)
            policies[app] = policy
            let decision = MeetingPromptPolicy.decide(policy: policy, hour: MeetingPromptPolicy.hour(of: date, calendar: calendar))
            var detected = DetectedMeeting(app: app, startedAt: date, decision: decision)
            if decision == .prompt, let until = quietUntil[app], date < until { detected.isDismissed = true }
            detections[app] = detected
            // Already capturing this app (Keep recording, or a short gap): nothing to ask.
            if case .capturing(let current, _, _) = captureState, current == app {
                detections[app]?.isDismissed = true
                return
            }
            lastApp = app
            if detected.isDismissed { return }
            switch decision {
            case .none: break
            case .prompt: await prompter?.present(MeetingPrompt(app: app, startedAt: date))
            case .auto(let record): await startCapture(app, mode: record ? .transcribeAndRecord : .transcribeOnly, automatic: true)
            }
        case .ended(let app, let date):
            if dismissedByUser.remove(app) != nil { quietUntil[app] = date.addingTimeInterval(Self.reDetectionQuietPeriod) }
            detections[app] = nil
            if !captureState.isActive, pendingRecording?.app != app, plannedTitles[app] != nil { plannedEnded[app] = date }
            if pendingRecording?.app == app { pendingRecording = nil }
            await prompter?.withdraw(app: app)
            switch captureState {
            case .capturing(let current, _, _) where current == app: await receive(.callEnded)
            case .starting where startingApp == app: endedWhileStarting = app
            default: break
            }
        }
    }

    /// Handles a notification action (MTG-AC-04): Record, Transcribe only, Ignore this meeting, Always, Never.
    public func handle(_ response: MeetingPromptResponse) async {
        let app = response.app
        guard let action = response.action else {
            navigate?()
            return
        }
        if let behavior = MeetingPromptPolicy.behavior(after: action) { await setBehavior(behavior, for: app) }
        switch action {
        case .record: await startCapture(app, mode: .transcribeAndRecord)
        case .transcribeOnly, .alwaysForApp: await startCapture(app, mode: .transcribeOnly)
        case .ignoreThisMeeting, .neverForApp: await dismissDetection(app)
        case .keepRecording: await keepRecordingAfterEnd()
        case .keepWaiting: await keepWaitingForCall()
        }
    }

    // MARK: User actions

    /// Starts capture. Recording needs the consent notice first; automatic recording starts anyway and shows a one-time
    /// reminder instead (MTG-AC-05, MTG-AC-11). Transcribe-only never involves consent.
    public func startCapture(
        _ app: MeetingApp, mode: MeetingCaptureMode, automatic: Bool = false, targetBundleID: String? = nil
    ) async {
        guard !captureState.isActive, !isEnteringCapture else { return }
        isEnteringCapture = true
        defer { isEnteringCapture = false }
        actionError = nil
        if mode.recordsAudio {
            if !consent.isLoaded { await consent.load() }
            if consent.isPending {
                if automatic {
                    let video = await loadPolicy(app).recordVideo
                    consentReminderDetail = video ? MeetingSourceText.videoConsentNote(.meetingWindow) : nil
                    consentReminder = app
                    await prompter?.remindConsent(app: app, video: video)
                    await consent.acknowledge()
                } else {
                    pendingRecording = PendingRecording(app: app, mode: mode, targetBundleID: targetBundleID)
                    navigate?()
                    return
                }
            }
        }
        await begin(app, mode: mode, targetBundleID: targetBundleID, automatic: automatic)
    }

    /// "Stop captions and transcribe this meeting": ends the user's own captions, then gives the meeting its transcript.
    public func stopCaptionsAndTranscribe() async {
        guard let current = currentMeeting else { return }
        switch current.phase {
        case .capturing:
            guard let capture else { return }
            if await capture.attachLiveTranscript() {
                showsLiveTranscript = await capture.ownsLiveSession()
                await refreshRunningMeeting()
            }
        case .failed:
            _ = await live.stop()
            captionsRunning = false
            await startCapture(current.app, mode: .transcribeOnly)
        case .detected, .starting, .stopping:
            break
        }
    }

    public func confirmConsent() async {
        guard !isEnteringCapture else { return }
        isEnteringCapture = true
        defer { isEnteringCapture = false }
        await consent.acknowledge()
        // Read after the await: the meeting may have ended, or the request been cancelled, meanwhile.
        guard let pending = pendingRecording, !captureState.isActive else { return }
        pendingRecording = nil
        await begin(pending.app, mode: pending.mode, targetBundleID: pending.targetBundleID)
    }

    public func cancelConsent() {
        pendingRecording = nil
    }

    public func dismissConsentReminder() { consentReminder = nil }

    public func dismissError() {
        actionError = nil
        if case .failed = captureState { apply(captureState: .idle) }
    }

    /// "Dismiss" and "Ignore this meeting": hides the banner and withdraws the notification until the meeting ends.
    public func dismissDetection(_ app: MeetingApp) async {
        detections[app]?.isDismissed = true
        if detections[app] != nil { dismissedByUser.insert(app) }
        await prompter?.withdraw(app: app)
    }

    /// Stops the capture and opens the finalization flow (the runtime enqueues it).
    public func stopCapture() async {
        if case .starting = captureState {
            stopRequested = true
            captureState = .stopping
            _ = await capture?.stop()
            return
        }
        guard case .capturing = captureState else { return }
        _ = resumeMachine.apply(.userStop, at: clock())
        connection = nil
        // The name first, while the state still allows it.
        rename(titleDraft)
        captureState = .stopping
        await commitDrafts()
        let id: TranscriptID?
        if let capture {
            id = await capture.stop()
        } else {
            id = await live.stop()
            usesLiveFallback = false
        }
        finishedTranscriptID = id
        apply(captureState: .idle)
        await load()
    }

    /// The "Start / stop meeting capture" shortcut: stops the running capture, else captures the detected meeting. It
    /// records only for an app set to record automatically (consent still applies). With nothing detected it looks again
    /// and shows Meetings; it never starts a capture nobody can name.
    public func toggleCaptureFromShortcut() async {
        if case .capturing = captureState {
            await stopCapture()
            return
        }
        guard !captureState.isActive else { return }
        guard let detected = detections.values.min(by: { $0.startedAt < $1.startedAt }) else {
            navigate?()
            await detect()
            return
        }
        let records = await loadPolicy(detected.app).behavior == .autoTranscribeAndRecord
        await startCapture(detected.app, mode: records ? .transcribeAndRecord : .transcribeOnly)
    }

    public func setBehavior(_ behavior: MeetingBehavior, for app: MeetingApp) async {
        select(behavior, for: app)
        await pendingSave?.value
        policies[app] = await loadPolicy(app)
    }

    /// The Detection choice: shown at once, then saved in order with the other choices, keeping the policy's other fields.
    public func select(_ behavior: MeetingBehavior, for app: MeetingApp) {
        var shown = policy(for: app)
        shown.behavior = behavior
        policies[app] = shown
        save { settings in
            let key = SettingsKey.meetingPolicy(app.rawValue)
            var stored = await settings.value(for: key, as: MeetingPolicy.self) ?? MeetingPolicy(app: app)
            stored.behavior = behavior
            await settings.set(stored, for: key)
        }
    }

    /// MTG-AC-17: flips between auto-record and ask-first for the app.
    public func toggleAutoRecord(for app: MeetingApp) async {
        await setBehavior(policy(for: app).behavior == .autoTranscribeAndRecord ? .askFirst : .autoTranscribeAndRecord, for: app)
    }

    // MARK: Internals

    private func loadPolicy(_ app: MeetingApp) async -> MeetingPolicy {
        await settings.value(for: SettingsKey.meetingPolicy(app.rawValue), as: MeetingPolicy.self) ?? MeetingPolicy(app: app)
    }

    private static func startFailure(_ error: any Error) -> String {
        CaptureErrorText.message(for: error, microphone: true, computerAudio: true) ?? "Capture was cancelled."
    }

    private func finishStoppedStart() {
        stopRequested = false
        usesLiveFallback = false
        apply(captureState: .idle)
    }

    /// Live captions standing in for a meeting runtime hear what the meeting's choice says (B-23).
    private func fallbackConfig(for app: MeetingApp) async -> LiveSessionConfig {
        let key = SettingsKey.meetingSources(app.rawValue)
        let choice = await settings.value(for: key, as: MeetingSourceChoice.self) ?? MeetingSourceChoice()
        let uid = await MicrophonePreference.deviceUID(for: .meetings, store: settings)
        let source: CaptureSource
        if choice.computerAudio == .off {
            source = .mic(deviceUID: uid)
        } else if choice.microphone {
            source = .micAndSystem(deviceUID: uid, lanes: true)
        } else {
            source = .system
        }
        return LiveSessionConfig(source: source, diarize: choice.computerAudio != .off, saveAsTranscript: true)
    }

    private func begin(_ app: MeetingApp, mode: MeetingCaptureMode, targetBundleID: String?, automatic: Bool = false) async {
        stopRequested = false
        detections[app]?.isDismissed = true
        lastApp = app
        await prompter?.withdraw(app: app)
        apply(captureState: .starting)
        startingApp = app
        if let capture {
            await pendingSave?.value
            // Read from the store: an automatic start can come before this page ever loaded its choices.
            let key = SettingsKey.meetingSources(app.rawValue)
            let choice = await settings.value(for: key, as: MeetingSourceChoice.self) ?? MeetingSourceChoice()
            guard choice.isValid else {
                sources[app] = choice
                detections[app]?.isDismissed = false
                actionError = "\(app.title): \(MeetingSourceText.chooseAudio)."
                apply(captureState: .idle)
                return
            }
            captureChoice = choice
            let planned = plannedTitle(for: app).trimmingCharacters(in: .whitespacesAndNewlines)
            await capture.setTitle(planned.isEmpty ? nil : planned)
            meetingTitle = planned
            titleDraft = planned
            captureTargetBundleID = targetBundleID
            // An automatic capture follows the automatic setting alone; one the user starts, what they chose.
            let policy = await loadPolicy(app)
            policies[app] = policy
            sources[app] = choice
            let video: MeetingVideoChoice =
                automatic ? (policy.recordVideo ? .meetingWindow : .off) : videoChoice(for: app)
            await capture.setNextVideo(mode.recordsAudio ? video : .off)
            if stopRequested { return finishStoppedStart() }
            do {
                try await capture.start(app: app, mode: mode, targetBundleID: targetBundleID)
                if stopRequested {
                    // The runtime had not got far enough to hear the stop: stop what it has just started.
                    finishedTranscriptID = await capture.stop()
                    finishStoppedStart()
                    await load()
                    return
                }
                plannedTitles[app] = nil
                videoPicks[app] = nil
            } catch {
                if stopRequested { return finishStoppedStart() }
                actionError = Self.startFailure(error)
                apply(captureState: .failed(actionError ?? "Capture failed"))
            }
            return
        }
        guard !mode.recordsAudio else {
            actionError = "Recording is not available in this build yet. You can still transcribe."
            apply(captureState: .idle)
            return
        }
        guard liveState == .idle else {
            actionError = "Live captions are already running. Stop them first."
            apply(captureState: .idle)
            return
        }
        do {
            usesLiveFallback = true
            try await live.start(await fallbackConfig(for: app))
            if stopRequested {
                _ = await live.stop()
                finishStoppedStart()
                return
            }
            apply(captureState: .capturing(app, mode: mode, since: clock()))
        } catch {
            if stopRequested { return finishStoppedStart() }
            usesLiveFallback = false
            actionError = Self.startFailure(error)
            apply(captureState: .failed(actionError ?? "Capture failed"))
        }
    }
}
