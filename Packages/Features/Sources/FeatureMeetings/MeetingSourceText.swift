import AppCore
import FeatureSupport

/// The words for what a meeting capture listens to and records. One place, so the ready card, the running screen and the
/// tests say the same thing, and never more than what the capture really does.
public enum MeetingSourceText {
    /// "Zoom", "Google Chrome", or what Earmark will look for when it does not know the browser yet.
    public static func meetingAppName(_ app: MeetingApp, targetBundleID: String?) -> String {
        guard app == .meet || app == .browser else { return app.title }
        guard let targetBundleID else { return "Meeting browser" }
        return AudioSourceText.browserName(targetBundleID) ?? "Meeting browser"
    }

    public static func computerAudioName(
        _ audio: MeetingSourceChoice.ComputerAudio, app: MeetingApp, targetBundleID: String?
    ) -> String {
        switch audio {
        case .meetingApp: meetingAppName(app, targetBundleID: targetBundleID)
        case .allApps: "All apps"
        case .off: "Off"
        }
    }

    /// The control's value: the apps picked, else the simple choice.
    public static func computerAudioName(_ choice: MeetingSourceChoice, app: MeetingApp, targetBundleID: String?) -> String {
        if let custom = choice.custom, choice.computerAudio == .meetingApp { return AudioSourceText.computerName(custom) }
        if choice.needsBrowser(app: app, targetBundleID: targetBundleID), app == .browser { return "Choose browser" }
        return computerAudioName(choice.computerAudio, app: app, targetBundleID: targetBundleID)
    }

    public static func customNote(_ audio: AppCore.ComputerAudio, followsChoice: Bool) -> String {
        let names = audio.apps.map(AudioSourceText.name(of:)).joined(separator: ", ")
        var note: String
        if audio.mode == .allExcept {
            note = "Everything the Mac plays except \(names) is recorded"
        } else {
            note = "Only \(names) is recorded"
        }
        note += followsChoice ? " and transcribed from the computer." : ". The live transcript hears all computer audio."
        if audio.apps.contains(where: { AudioSourceText.isBrowser($0.bundleID) }) { note += " A browser means all its tabs." }
        return note
    }

    /// The running meeting's computer audio, as its session resolved it. Only without any status is it worked out from
    /// the choice the meeting started with.
    public static func runningComputerAudio(
        _ selection: LiveSourceSelection?, choice: MeetingSourceChoice, app: MeetingApp, targetBundleID: String?
    ) -> String {
        guard let selection else { return computerAudioName(choice, app: app, targetBundleID: targetBundleID) }
        return AudioSourceText.computerName(selection.computerAudio)
    }

    /// The one app (or apps) a transcribe-only meeting hears from the computer; nil when it hears all of them or none.
    public static func onlyHeard(_ audio: AppCore.ComputerAudio?) -> String? {
        guard let audio, audio.mode == .chosenApps else { return nil }
        if audio.apps.isEmpty { return "the browser you choose" }
        return audio.apps.map(AudioSourceText.name(of:)).joined(separator: ", ")
    }

    public static let chooseAudio = "Choose a microphone or computer audio"

    /// What the next capture would hear, in a sentence or two. `followsChoice` says the live transcript hears the same
    /// computer audio as the recording (N7).
    public static func note(
        _ choice: MeetingSourceChoice, app: MeetingApp, targetBundleID: String?, followsChoice: Bool = false
    ) -> String {
        guard choice.isValid else { return chooseAudio + "." }
        var note = computerAudioNote(choice.computerAudio, app: app, targetBundleID: targetBundleID, followsChoice: followsChoice)
        if let custom = choice.custom, choice.computerAudio == .meetingApp { note = customNote(custom, followsChoice: followsChoice) }
        return choice.microphone ? note : note + " The microphone is off."
    }

    /// What a call without its own source controls says it would record.
    public static func records(_ choice: MeetingSourceChoice, app: MeetingApp, targetBundleID: String?) -> String {
        guard choice.isValid else { return chooseAudio }
        if choice.computerAudio == .off { return "Records: microphone only" }
        let name = "Records: " + computerAudioName(choice, app: app, targetBundleID: targetBundleID)
        return choice.microphone ? name : name + ", microphone off"
    }

    /// Without N7 the live transcript still listens to all computer audio, whatever the recording captures.
    public static func computerAudioNote(
        _ audio: MeetingSourceChoice.ComputerAudio, app: MeetingApp, targetBundleID: String?, followsChoice: Bool = false
    ) -> String {
        switch audio {
        case .allApps: return "Everything the Mac plays is recorded and transcribed."
        case .off: return "Computer audio is off. Only the microphone is recorded and transcribed."
        case .meetingApp:
            let name = meetingAppName(app, targetBundleID: targetBundleID)
            if app.isBrowserCall, targetBundleID == nil {
                return
                    "If Earmark can't tell which browser the call is in, only your microphone is recorded until you choose one. "
                    + "A browser means all its tabs."
            }
            var note = "The recording captures \(name). The live transcript hears all computer audio."
            if followsChoice { note = "Only \(name) is recorded and transcribed from the computer." }
            if app == .meet || app == .browser { note += " A browser means all its tabs." }
            return note
        }
    }

    public static func videoOnNote(_ video: MeetingVideoChoice, quality: MeetingVideoQuality) -> String {
        var note = "Video of \(videoSubject(video)) is recorded with Transcribe and record. " + quality.estimate + "."
        if video == .meetingWindow { note += " Meeting window needs Screen Recording access." }
        if video.isWholeScreen { note += " " + MeetingVideoText.wholeScreen }
        return note
    }

    /// What the consent notice adds when video is recorded.
    public static func videoConsentNote(_ video: MeetingVideoChoice) -> String {
        "Video of \(videoSubject(video)) is recorded too."
    }

    private static func videoSubject(_ video: MeetingVideoChoice) -> String {
        switch video {
        case .off, .meetingWindow: return "the meeting window"
        case .picked(let pick): return pick.isWholeScreen ? "your whole screen" : pick.label
        }
    }

    /// The final transcript is made from the recording, so a paused stretch is still in it.
    public static func pausedNote(recording: Bool) -> String {
        guard recording else { return "What is said now is not transcribed." }
        return "Recording carries on. After you stop, the whole recording is transcribed, including this part."
    }

    /// `onlyApp` names the one app a transcribe-only meeting hears from the computer (N7); nil means all of them.
    public static func transcribeOnlyNote(_ choice: MeetingSourceChoice, onlyApp: String? = nil) -> String {
        if let onlyApp, choice.computerAudio == .meetingApp {
            let heard = choice.microphone ? "Your microphone and \(onlyApp) are transcribed." : "Only \(onlyApp) is transcribed."
            return heard + " Nothing is recorded."
        }
        if choice.computerAudio == .off { return "Only the microphone is transcribed. Nothing is recorded." }
        if !choice.microphone { return "Everything the Mac plays is transcribed; the microphone is off. Nothing is recorded." }
        return "Everything the Mac plays is transcribed. Nothing is recorded."
    }

    public static func captureState(recording: Bool, video: Bool) -> String {
        guard recording else { return "Transcribing only" }
        return video ? "Recording audio and video" : "Recording audio"
    }
}
