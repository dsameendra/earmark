import AppCore
import Foundation

/// A detected call as the menu bar offers it, before anything is captured.
public struct MenuMeetingSetup: Sendable, Equatable {
    public var app: MeetingApp
    public var title: String
    public var microphone: Bool
    public var computerAudio: String
    public var video: MeetingVideoChoice
    public var captionLanguage: LanguageMode?
    public var canStart: Bool
    public init(
        app: MeetingApp, title: String, microphone: Bool, computerAudio: String, video: MeetingVideoChoice,
        captionLanguage: LanguageMode?, canStart: Bool
    ) {
        self.app = app
        self.title = title
        self.microphone = microphone
        self.computerAudio = computerAudio
        self.video = video
        self.captionLanguage = captionLanguage
        self.canStart = canStart
    }
}

/// The running meeting's header in the menu bar.
public struct MenuMeetingRunning: Sendable, Equatable {
    public var title: String
    public var since: Date
    /// "Recording audio" or "Transcribing only".
    public var state: String
    /// "Recording video" and the like; nil when there is no video.
    public var videoState: String?
    public var microphone: String
    public var computerAudio: String
    public var video: MeetingVideoChoice
    public var canChangeVideo: Bool
    public init(
        title: String, since: Date, state: String, videoState: String?, microphone: String, computerAudio: String,
        video: MeetingVideoChoice, canChangeVideo: Bool
    ) {
        self.title = title
        self.since = since
        self.state = state
        self.videoState = videoState
        self.microphone = microphone
        self.computerAudio = computerAudio
        self.video = video
        self.canChangeVideo = canChangeVideo
    }
}

/// What the menu bar needs from the Meetings model. Starting goes through it, so the consent notice is never skipped.
@MainActor
public protocol MenuMeetingControlling: AnyObject {
    var menuSetup: MenuMeetingSetup? { get }
    var menuRunning: MenuMeetingRunning? { get }
    var menuLanguages: [TranscriptionLanguageChoice] { get }
    var canPickVideo: Bool { get }
    func menuLoad() async
    /// True when the consent notice has to be read in the main window before anything starts.
    func menuStart(record: Bool) async -> Bool
    func menuSetMicrophone(_ on: Bool)
    func menuSetVideo(_ on: Bool) async
    func menuPickVideo() async
    func menuSetLanguage(_ mode: LanguageMode?)
    func menuSourcePicker() -> SourcePickerModel?
    func menuFinishSourcePicker(_ picker: SourcePickerModel) async
}
