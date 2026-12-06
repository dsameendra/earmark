import AppCore
import DesignSystem
import Foundation

// Seams between the UI and the meeting runtime (T23). AppCore is frozen and the `Recorder` protocol needs raw audio
// streams the UI cannot produce, so the UI talks to this small capture seam; the composition root fills it in.

extension MeetingApp {
    /// Full product name ("Zoom", "Microsoft Teams").
    public var title: String {
        switch self {
        case .zoom: "Zoom"
        case .teams: "Microsoft Teams"
        case .meet: "Google Meet"
        case .discord: "Discord"
        case .browser: "Browser call"
        }
    }
    /// What to call one occurrence: "Zoom meeting", "Google Meet call". Names that already say it are not followed by "meeting".
    public var occurrenceName: String {
        switch self {
        case .meet, .browser: title + (self == .meet ? " call" : "")
        case .zoom, .teams, .discord: "\(title) meeting"
        }
    }
    /// Short badge text.
    public var badgeTitle: String {
        switch self {
        case .zoom: "Zoom"
        case .teams: "Teams"
        case .meet: "Meet"
        case .discord: "Discord"
        case .browser: "Browser call"
        }
    }
    /// Symbol name for rows and banners (rule A3).
    public var symbol: DSSymbol { .meetings }
    public var systemImage: String { symbol.systemImageName }
}

extension MeetingBehavior {
    public var title: String {
        switch self {
        case .doNothing: "Do nothing"
        case .askFirst: "Ask first"
        case .autoTranscribe: "Auto-transcribe"
        case .autoTranscribeAndRecord: "Auto-transcribe + record"
        }
    }
}

/// What a started meeting capture does. Recording always includes transcription.
public enum MeetingCaptureMode: String, Codable, Sendable, Hashable {
    case transcribeOnly, transcribeAndRecord
    public var recordsAudio: Bool { self == .transcribeAndRecord }
}

public enum MeetingCaptureState: Sendable, Equatable {
    case idle, starting
    case capturing(MeetingApp, mode: MeetingCaptureMode, since: Date)
    case stopping
    case failed(String)

    public var isActive: Bool {
        switch self {
        case .starting, .capturing, .stopping: true
        case .idle, .failed: false
        }
    }
    public var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// Window video of the running meeting, always said apart from the audio.
public enum MeetingVideoState: Sendable, Equatable {
    case off, starting, recording
    /// The window is minimised or hidden: no picture until it returns.
    case paused
    case windowClosed
    case failed(String)
    /// Stopped, or not started, to keep room for the audio.
    case diskLow
    /// Nothing is being recorded (transcribe only, or recording halted), so there is no video to turn on.
    case unavailable

    public var title: String {
        switch self {
        case .off, .unavailable: "Off"
        case .starting: "Starting video"
        case .recording: "Recording video"
        case .paused: "Video paused: window minimised"
        case .windowClosed: "Window closed: choose again"
        case .failed: "Video failed"
        case .diskLow: "Disk low"
        }
    }

    /// Video is on its way or running: the control reads what is recorded.
    public var isOn: Bool {
        switch self {
        case .starting, .recording, .paused: true
        case .off, .windowClosed, .failed, .diskLow, .unavailable: false
        }
    }

    /// What went wrong, in a sentence. Audio is still recording in every one of these.
    public var problem: String? {
        switch self {
        case .paused: "The recorded window is minimised or hidden. Video continues when it returns; audio is still recording."
        case .windowClosed: "The recorded window was closed. Audio is still recording."
        case .failed(let reason): reason + " Audio is still recording."
        case .diskLow: "The disk is getting full, so video stopped. Audio is still recording."
        case .off, .starting, .recording, .unavailable: nil
        }
    }

    public var canRetry: Bool {
        switch self {
        case .windowClosed, .failed, .diskLow: true
        case .off, .starting, .recording, .paused, .unavailable: false
        }
    }
}

/// How sharp window video is. The sizes are estimates from the bit rate: a mostly still screen usually comes in lower.
public enum MeetingVideoQuality: String, Codable, Sendable, CaseIterable {
    case small, standard, sharp

    public var title: String {
        switch self {
        case .small: "Small (720p)"
        case .standard: "Standard (1080p)"
        case .sharp: "Sharp (up to 1440p)"
        }
    }
    public var maxLongEdge: Int {
        switch self {
        case .small: 1280
        case .standard: 1920
        case .sharp: 2560
        }
    }
    /// Bits a second.
    public var framesPerSecond: Int {
        switch self {
        case .small: 8
        case .standard: 15
        case .sharp: 30
        }
    }
    public var bitRate: Int {
        switch self {
        case .small: 800_000
        case .standard: 1_800_000
        case .sharp: 4_000_000
        }
    }
    public var estimate: String {
        switch self {
        case .small: "Estimate: up to about 0.4 GB per hour"
        case .standard: "Estimate: up to about 0.8 GB per hour"
        case .sharp: "Estimate: up to about 1.8 GB per hour"
        }
    }
    /// What the free space means for video at this quality. The thresholds are the recorder's: nothing starts below
    /// 1 GB, and video stops while there is still 200 MB plus as much as it has written, so it can be joined afterwards.
    /// The hours are an estimate from the bit rate.
    public func roomNote(freeBytes: Int64) -> String {
        let free = freeBytes.formatted(.byteCount(style: .file))
        let minimumToRecord: Int64 = 1_000_000_000
        guard freeBytes >= minimumToRecord else {
            return "\(free) free: not enough to record. At least 1 GB is needed."
        }
        let hourly: Int64 = Int64(bitRate / 8) * 3600
        let margin: Int64 = 200_000_000
        let forVideo: Int64 = (freeBytes - margin) / 2
        let hours: Int64 = forVideo / hourly
        let joining = "Joining it afterwards needs as much again."
        if hours < 1 { return "\(free) free: less than an hour of video at this quality. \(joining)" }
        let unit = hours == 1 ? "hour" : "hours"
        return "\(free) free: room for about \(hours) \(unit) of video at this quality. \(joining)"
    }
    /// Small on a Mac with 8 GB of memory or less, otherwise Standard.
    public static func suggested(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> MeetingVideoQuality {
        physicalMemory <= 8 * 1_073_741_824 ? .small : .standard
    }
}

/// How loud each side is right now, 0...1.
public struct MeetingLevels: Sendable, Equatable {
    public var microphone: Double
    public var computer: Double
    public init(microphone: Double, computer: Double) {
        self.microphone = microphone
        self.computer = computer
    }
}

extension MeetingApp {
    public var isBrowserCall: Bool { self == .meet || self == .browser }

    /// The app a native meeting runs in. Empty for a browser call, whose browser is never guessed (plan 3.5).
    public var knownMeetingApps: [CapturedApp] {
        switch self {
        case .zoom: [CapturedApp(bundleID: "us.zoom.xos", name: title)]
        case .teams: [CapturedApp(bundleID: "com.microsoft.teams2", name: title)]
        case .discord: [CapturedApp(bundleID: "com.hnc.Discord", name: title)]
        case .meet, .browser: []
        }
    }
}

/// What a meeting capture listens to and shows, remembered per app.
public struct MeetingSourceChoice: Codable, Sendable, Equatable {
    /// The three simple choices; ``custom`` refines `meetingApp` with other apps, so a value read by an older build
    /// still means something no wider.
    public enum ComputerAudio: String, Codable, Sendable, CaseIterable {
        case meetingApp, allApps, off
    }
    public var computerAudio: ComputerAudio
    /// Apps picked instead of the meeting app (or everything but them); only with `computerAudio == .meetingApp`.
    public var custom: AppCore.ComputerAudio?
    public var microphone: Bool
    /// The spoken language of this app's meetings; `nil` follows Settings.
    public var captionLanguage: LanguageMode?
    public init(
        computerAudio: ComputerAudio = .meetingApp, microphone: Bool = true, captionLanguage: LanguageMode? = nil,
        custom: AppCore.ComputerAudio? = nil, video: Video? = nil
    ) {
        self.video = video
        self.custom = custom
        self.computerAudio = computerAudio
        self.microphone = microphone
        self.captionLanguage = captionLanguage
    }
    /// Video for captures the user starts. `nil` follows the app's automatic setting (`MeetingPolicy.recordVideo`),
    /// which alone decides what an automatic capture does.
    public var video: Video?
    public enum Video: String, Codable, Sendable { case off, meetingWindow }
    /// A capture needs at least one audio part.
    public var isValid: Bool { microphone || computerAudio != .off }

    /// What is asked of the computer; nil when it is off. An empty chosen list means the browser is not known: nothing
    /// is heard from the computer until one is chosen.
    public func resolved(meetingApps: [CapturedApp]) -> AppCore.ComputerAudio? {
        switch computerAudio {
        case .off: nil
        case .allApps: .allApps
        case .meetingApp: custom ?? AppCore.ComputerAudio.chosen(meetingApps)
        }
    }

    /// Stores a choice made in the picker, as simply as it can be said.
    public mutating func choose(_ audio: AppCore.ComputerAudio?, meetingApps: [CapturedApp]) {
        custom = nil
        guard let audio else {
            computerAudio = .off
            return
        }
        if audio.mode == .allApps {
            computerAudio = .allApps
            return
        }
        computerAudio = .meetingApp
        let same = audio.mode == .chosenApps && audio.apps.map(\.bundleID) == meetingApps.map(\.bundleID)
        if !same { custom = audio }
    }

    /// A browser call whose browser is neither known nor chosen.
    public func needsBrowser(app: MeetingApp, targetBundleID: String?) -> Bool {
        app.isBrowserCall && targetBundleID == nil && computerAudio == .meetingApp && custom == nil
    }

    private enum CodingKeys: String, CodingKey { case computerAudio, microphone, captionLanguage, custom, video }
    /// A value saved before a field existed keeps what it did say.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        computerAudio = try values.decodeIfPresent(ComputerAudio.self, forKey: .computerAudio) ?? .meetingApp
        microphone = try values.decodeIfPresent(Bool.self, forKey: .microphone) ?? true
        captionLanguage = try values.decodeIfPresent(LanguageMode.self, forKey: .captionLanguage)
        custom = try values.decodeIfPresent(AppCore.ComputerAudio.self, forKey: .custom)
        video = try values.decodeIfPresent(Video.self, forKey: .video)
    }
}

/// Starts and stops a meeting capture: dual-track audio (mic = "You", remote diarized), live transcript, optional
/// recording, and the finalization pass on stop. Implemented by the Meetings runtime (T23).
public protocol MeetingCapturing: Sendable {
    func start(app: MeetingApp, mode: MeetingCaptureMode) async throws
    /// Starts capture of one specific source: the browser a Meet or browser call runs in. `nil` lets the runtime resolve it.
    func start(app: MeetingApp, mode: MeetingCaptureMode, targetBundleID: String?) async throws
    /// Stops capture and returns the transcript being finalized, if any.
    func stop() async -> TranscriptID?
    func state() -> AsyncStream<MeetingCaptureState>
    /// Live caption lines with speaker labels (mic is "You", remote speakers are provisional slots).
    func lines() -> AsyncStream<[CaptionLine]>
    /// What is wrong right now while capture carries on (no computer audio, video failed, disk full), worded for the
    /// user. Each value is the whole current list, so a problem that clears disappears.
    func notices() -> AsyncStream<[String]>
    /// Whether the running live caption session is the meeting's own transcript. Live and the menu bar then stop the
    /// whole meeting, never just its transcription.
    func ownsLiveSession() async -> Bool
    /// The meeting being captured now, so its row is not shown as a finished one.
    func activeMeetingID() async -> MeetingID?
    /// Gives a recording that has no live transcript one, stopping the captions that held the live session.
    func attachLiveTranscript() async -> Bool
    /// Names the running meeting, or the one about to start (SCR-023). `nil` leaves the naming to Earmark.
    func setTitle(_ title: String?) async
    /// Window video as it changes, starting with the current state.
    func videoStates() -> AsyncStream<MeetingVideoState>
    /// Turns window video on or off for this meeting only. On again after a problem tries the window again.
    func setVideo(_ on: Bool) async
    /// What the next capture's video shows. Said before `start`.
    func setNextVideo(_ choice: MeetingVideoChoice) async
    /// Changes what the running meeting's video shows, only ever on the user's word.
    func setVideoSource(_ choice: MeetingVideoChoice) async
    /// What the running video shows; the current value, then every change.
    func videoDetails() -> AsyncStream<MeetingVideoDetail>
    /// Attaches the saved video of an earlier meeting to its transcript.
    func attachVideo(to meeting: MeetingID) async throws
    /// `nil` when levels are not known (nothing is being recorded).
    func levels() async -> MeetingLevels?
    /// The newest picture of the video being recorded, as PNG; `nil` unless video is recording.
    func videoFrame() async -> Data?
    /// The newest picture of the video as a small grey grid, for automatic slide capture; `nil` unless video is recording.
    func videoGrid() async -> FrameGrid?
    /// A bookmark at the current time of the running capture.
    func bookmarkMoment() async
    /// Free space on the disk recordings are written to; `nil` when it cannot be read.
    func recordingFreeBytes() async -> Int64?
    /// Changes what the running meeting hears from the computer, for this meeting only: recording and live transcript
    /// switch together. Turning computer audio on or off needs a stop and start.
    func changeComputerAudio(to audio: ComputerAudio) async throws
    /// Builds the running meeting's computer-audio capture again now.
    func retryComputerAudio() async
    /// What the running meeting listens to and what is happening with it; the current value, then every change.
    func captureStatus() -> AsyncStream<LiveCaptureStatus>
    /// The call went away but the meeting did not end (N5): keep everything, pad the gap, pause video.
    func connectionLost(reason: ConnectionLossReason) async
    /// The call came back: the same meeting goes on.
    func connectionResumed() async
}

extension MeetingCapturing {
    public func connectionLost(reason: ConnectionLossReason) async {}
    public func connectionResumed() async {}
    public func notices() -> AsyncStream<[String]> { AsyncStream { $0.finish() } }
    public func ownsLiveSession() async -> Bool { false }
    public func activeMeetingID() async -> MeetingID? { nil }
    public func attachLiveTranscript() async -> Bool { false }
    public func setTitle(_ title: String?) async {}
    public func videoStates() -> AsyncStream<MeetingVideoState> { AsyncStream { $0.finish() } }
    public func setVideo(_ on: Bool) async {}
    public func attachVideo(to meeting: MeetingID) async throws {
        throw AppError.other("The video cannot be added here.")
    }
    public func setNextVideo(_ choice: MeetingVideoChoice) async {}
    public func setVideoSource(_ choice: MeetingVideoChoice) async { await setVideo(choice.isOn) }
    public func videoDetails() -> AsyncStream<MeetingVideoDetail> { AsyncStream { $0.finish() } }
    public func levels() async -> MeetingLevels? { nil }
    public func bookmarkMoment() async {}
    public func videoFrame() async -> Data? { nil }
    public func videoGrid() async -> FrameGrid? { nil }
    public func recordingFreeBytes() async -> Int64? { nil }
    public func changeComputerAudio(to audio: ComputerAudio) async throws {
        throw AppError.other("The audio source cannot be changed in this session.")
    }
    public func retryComputerAudio() async {}
    public func captureStatus() -> AsyncStream<LiveCaptureStatus> { AsyncStream { $0.finish() } }

    public func start(app: MeetingApp, mode: MeetingCaptureMode, targetBundleID: String?) async throws {
        try await start(app: app, mode: mode)
    }
}

/// Notices that report a change rather than a fault, so they are not shown as warnings.
public enum MeetingNotice {
    public static let microphoneChanged = "The microphone changed. Capture continues with the current input device."

    /// A browser call whose browser Earmark cannot tell: the computer lane waits, and nothing else is heard.
    public static let unknownBrowser =
        "Earmark can't tell which browser the call is in, so only your microphone is captured. Choose the browser."

    public static let unknownBrowserNoMicrophone =
        "Earmark can't tell which browser the call is in, and the microphone is off, so nothing is captured. Choose the browser."

    /// A changed microphone, a quiet source and one not open yet are states, not faults.
    public static func isNeutral(_ notice: String) -> Bool {
        if notice == microphoneChanged { return true }
        if notice.hasPrefix("Waiting for "), notice.hasSuffix(" to open") { return true }
        if notice.hasSuffix(" is quiet") { return true }
        return notice.hasSuffix(" are quiet")
    }
}

// MARK: - Detect meetings

/// A call that is running right now and can be transcribed.
public struct LiveMeetingCandidate: Sendable, Equatable, Identifiable {
    public var id: String
    public var app: MeetingApp
    /// "Zoom", "Google Meet in Chrome", "Browser call in Safari".
    public var label: String
    /// Why Earmark lists it, in plain words.
    public var detail: String
    /// The browser whose audio is captured for Meet and browser calls.
    public var targetBundleID: String?
    public init(id: String, app: MeetingApp, label: String, detail: String, targetBundleID: String? = nil) {
        self.id = id
        self.app = app
        self.label = label
        self.detail = detail
        self.targetBundleID = targetBundleID
    }
}

/// The outcome of one look at the Mac: the calls found and, otherwise, what was seen.
public struct MeetingScanResult: Sendable, Equatable {
    public var candidates: [LiveMeetingCandidate]
    public var notes: [String]
    /// A browser has the microphone open but window titles cannot be read, so Meet cannot be told apart from other calls.
    public var needsAccessibilityForMeet: Bool
    public init(candidates: [LiveMeetingCandidate] = [], notes: [String] = [], needsAccessibilityForMeet: Bool = false) {
        self.candidates = candidates
        self.notes = notes
        self.needsAccessibilityForMeet = needsAccessibilityForMeet
    }
}

/// Looks for live calls on demand and reports changes. Implemented by the Meetings runtime.
public protocol MeetingScanning: Sendable {
    func scan() async -> MeetingScanResult
    func results() -> AsyncStream<MeetingScanResult>
}

// MARK: - Notification prompts

/// Actions offered on the "meeting detected" notification (MTG-AC-04).
public enum MeetingPromptAction: String, CaseIterable, Codable, Sendable {
    case record, transcribeOnly, ignoreThisMeeting, alwaysForApp, neverForApp
    /// Offered when a meeting being captured has ended and the stop countdown is running.
    case keepRecording
    /// N5: "Keep waiting" on the connection-lost notification.
    case keepWaiting

    /// The actions on a "meeting detected" notification.
    public static let detectionActions: [MeetingPromptAction] = [.record, .transcribeOnly, .ignoreThisMeeting, .alwaysForApp, .neverForApp]

    /// UNNotificationAction identifier.
    public var identifier: String { "earmark.meeting.action.\(rawValue)" }

    public init?(identifier: String) {
        guard let match = Self.allCases.first(where: { $0.identifier == identifier }) else { return nil }
        self = match
    }

    public func title(for app: MeetingApp) -> String {
        switch self {
        case .record: "Record"
        case .transcribeOnly: "Transcribe only"
        case .ignoreThisMeeting: "Ignore this meeting"
        case .alwaysForApp: "Always transcribe \(app.badgeTitle)"
        case .neverForApp: "Never ask for \(app.badgeTitle)"
        case .keepRecording: "Keep recording"
        case .keepWaiting: "Keep waiting"
        }
    }

    /// Whether the action should bring the app forward (it may need to show the consent notice).
    public var opensApp: Bool { self == .record }
}

/// The notification content for one detected meeting.
public struct MeetingPrompt: Sendable, Equatable {
    public var app: MeetingApp
    public var startedAt: Date
    public init(app: MeetingApp, startedAt: Date) {
        self.app = app
        self.startedAt = startedAt
    }
    /// One identifier per meeting so `.ended` can withdraw it.
    public var identifier: String { Self.identifier(for: app) }
    public static func identifier(for app: MeetingApp) -> String { "earmark.meeting.detected.\(app.rawValue)" }
    public static let categoryPrefix = "earmark.meeting.detected"
    public var title: String { "\(app.occurrenceName) detected" }
    public var body: String { "Transcribe? Record? Nothing is recorded until you choose." }
}

/// A user response to a prompt; `action == nil` means the notification itself was clicked.
public struct MeetingPromptResponse: Sendable, Equatable {
    public var app: MeetingApp
    public var action: MeetingPromptAction?
    public init(app: MeetingApp, action: MeetingPromptAction?) {
        self.app = app
        self.action = action
    }
}

/// Delivers prompts (the app target backs this with `UserNotifications`).
public protocol MeetingPromptPresenting: Sendable {
    func present(_ prompt: MeetingPrompt) async
    func withdraw(app: MeetingApp) async
    /// One-time reminder that the user must tell participants (auto-record path, MTG-AC-05).
    func remindConsent(app: MeetingApp) async
    /// The same, saying so when window video is recorded too.
    func remindConsent(app: MeetingApp, video: Bool) async
    /// The captured meeting ended; capture stops in `seconds` unless the user answers ``MeetingPromptAction/keepRecording``.
    /// Withdrawn with ``withdraw(app:)``.
    func announceEnding(app: MeetingApp, seconds: Int) async
    /// N5: the call went away and the meeting waits for it. Withdrawn with ``withdraw(app:)``.
    func announceConnectionLost(app: MeetingApp, minutes: Int) async
    /// N5: the same meeting resumed; `seconds` were not recorded.
    func announceResumed(app: MeetingApp, seconds: Int) async
    func responses() -> AsyncStream<MeetingPromptResponse>
}

extension MeetingPromptPresenting {
    public func remindConsent(app: MeetingApp, video: Bool) async { await remindConsent(app: app) }
}

extension MeetingPromptPresenting {
    public func announceEnding(app: MeetingApp, seconds: Int) async {}
    public func announceConnectionLost(app: MeetingApp, minutes: Int) async {}
    public func announceResumed(app: MeetingApp, seconds: Int) async {}
}

// MARK: - Speaker reconciliation (DIA-AC-06)

/// Written by the finalization pass when offline diarization relabelled segments that the live pass had labelled; read
/// by the Editor to flag the relabel once.
public struct ReconciliationReport: Codable, Sendable, Equatable {
    public var relabeledSegmentIDs: [SegmentID]
    public var totalSegments: Int
    /// Set once the user has seen (or dismissed) the indicator, so it never shows again.
    public var acknowledged: Bool

    public init(relabeledSegmentIDs: [SegmentID], totalSegments: Int, acknowledged: Bool = false) {
        self.relabeledSegmentIDs = relabeledSegmentIDs
        self.totalSegments = totalSegments
        self.acknowledged = acknowledged
    }

    public var relabeledFraction: Double { totalSegments == 0 ? 0 : Double(relabeledSegmentIDs.count) / Double(totalSegments) }
    public var isEmpty: Bool { relabeledSegmentIDs.isEmpty }

    /// Compares live-labelled segments with the final ones (matched by segment ID).
    public static func make(live: [Segment], final: [Segment]) -> ReconciliationReport {
        let liveByID = Dictionary(live.map { ($0.id, $0.speakerID) }, uniquingKeysWith: { first, _ in first })
        let changed = final.filter { segment in
            guard let before = liveByID[segment.id] else { return false }
            return before != segment.speakerID
        }
        return ReconciliationReport(relabeledSegmentIDs: changed.map(\.id), totalSegments: final.count)
    }
}
