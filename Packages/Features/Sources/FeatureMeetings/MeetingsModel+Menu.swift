import AppCore
import FeatureSupport
import Foundation

extension MeetingsModel: MenuMeetingControlling {
    /// The call a banner or the hero offers: nothing while something is being captured.
    private var menuApp: MeetingApp? {
        guard !captureState.isActive else { return nil }
        if let banner = bannerDetections.first { return banner.app }
        if let current = currentMeeting, current.phase == .detected { return current.app }
        return nil
    }

    public var menuSetup: MenuMeetingSetup? {
        guard let app = menuApp else { return nil }
        let choice = sourceChoice(for: app)
        return MenuMeetingSetup(
            app: app, title: "\(app.occurrenceName) detected", microphone: choice.microphone,
            computerAudio: MeetingSourceText.computerAudioName(choice, app: app, targetBundleID: nil),
            video: videoChoice(for: app), captionLanguage: choice.captionLanguage, canStart: choice.isValid)
    }

    public var menuRunning: MenuMeetingRunning? {
        guard case .capturing(let app, let mode, let since) = captureState else { return nil }
        let computer = MeetingSourceText.runningComputerAudio(
            captureStatus.selection, choice: captureChoice, app: app, targetBundleID: captureTargetBundleID)
        let name: String = meetingTitle.isEmpty ? app.occurrenceName : meetingTitle
        var words: String = MeetingSourceText.captureState(recording: mode.recordsAudio, video: false)
        if connection != nil { words = ConnectionResumeText.menuBar(app.badgeTitle) }
        let microphone: String = captureChoice.microphone ? microphoneName : "Off"
        return MenuMeetingRunning(
            title: name, since: since, state: words, videoState: menuVideoState, microphone: microphone,
            computerAudio: computer, video: menuVideo, canChangeVideo: canChangeMenuVideo(mode))
    }

    private var menuVideoState: String? {
        if videoDetail.awaitsBrowser { return MeetingVideoText.awaitingBrowser }
        if videoState == .off { return nil }
        if videoState == .unavailable { return nil }
        return videoState.title
    }

    private var menuVideo: MeetingVideoChoice {
        guard videoState.isOn else { return .off }
        let source: MeetingVideoChoice = videoDetail.source
        if source == .off { return .meetingWindow }
        return source
    }

    private func canChangeMenuVideo(_ mode: MeetingCaptureMode) -> Bool {
        guard mode.recordsAudio else { return false }
        return videoState != .unavailable
    }

    public var menuLanguages: [TranscriptionLanguageChoice] { languageChoices }

    public func menuLoad() async { await loadSources() }

    public func menuStart(record: Bool) async -> Bool {
        guard let app = menuApp else { return false }
        await startCapture(app, mode: record ? .transcribeAndRecord : .transcribeOnly)
        return pendingRecording != nil
    }

    public func menuSetMicrophone(_ on: Bool) {
        guard let app = menuApp else { return }
        chooseMicrophoneOn(on, for: app)
    }

    /// Before a start this is the choice for the next capture; while recording, this meeting's video.
    public func menuSetVideo(_ on: Bool) async {
        if isRecording {
            if on { await useMeetingWindow() } else { await setVideo(false) }
        } else if let app = menuApp {
            chooseVideo(on, for: app)
        }
    }

    public func menuPickVideo() async {
        if isRecording {
            await pickRunningVideo()
        } else if let app = menuApp {
            await pickVideo(for: app)
        }
    }

    public func menuSetLanguage(_ mode: LanguageMode?) {
        guard let app = menuApp else { return }
        chooseCaptionLanguage(mode, for: app)
    }

    public func menuSourcePicker() -> SourcePickerModel? {
        guard let app = menuApp else { return nil }
        return makeSourcePicker(app, targetBundleID: nil, running: false)
    }

    public func menuFinishSourcePicker(_ picker: SourcePickerModel) async {
        guard let app = menuApp else { return }
        await finishSourcePicker(picker, app: app, targetBundleID: nil, running: false)
    }
}
