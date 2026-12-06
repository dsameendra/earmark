import AppCore
import Foundation

/// What a failed or interrupted capture says to the user, never a raw error value. Live, the menu bar and Meetings share it.
public enum CaptureErrorText {
    /// - Parameters:
    ///   - microphone: The capture includes the microphone.
    ///   - computerAudio: The capture includes computer or app audio.
    /// - Returns: `nil` for a cancellation, which is not worth mentioning.
    public static func message(for error: any Error, microphone: Bool, computerAudio: Bool) -> String? {
        guard let error = error as? AppError else {
            return "Audio capture could not start. Review the audio and model settings."
        }
        switch error {
        case .cancelled: return nil
        case .permissionDenied:
            return "Audio access is needed. Open Privacy & Permissions in Settings to allow it, then try again."
        case .deviceUnavailable:
            return unavailable(microphone: microphone, computerAudio: computerAudio)
        case .modelNotInstalled:
            return "Download a compatible speech model in Settings → Models, then try again."
        case .unsupportedLanguage(let code):
            return "No speech model is available for \(TranscriptionLanguageChoice.name(code)). Choose another language or model."
        case .outOfMemory:
            return "There is not enough memory. Close another demanding app or choose a smaller speech model."
        case .engineFailure(_, let reason), .modelDownloadFailed(_, let reason), .captureSilent(let reason), .other(let reason):
            return reason
        default:
            return "Audio capture could not start. Review the audio and model settings."
        }
    }

    private static func unavailable(microphone: Bool, computerAudio: Bool) -> String {
        if !computerAudio { return "No microphone is available. Reconnect it or choose another input." }
        if !microphone { return "Computer audio could not be captured. Try again, or choose another source." }
        return "The microphone or computer audio could not be captured. Check the input, then try again."
    }
}

extension CaptureErrorText {
    /// The reason a start failed. Computer audio alone that could not be captured names what was asked for (plan 3.4);
    /// it is never replaced by all apps.
    public static func startMessage(for error: any Error, selection: LiveSourceSelection) -> String? {
        let usesComputer = selection.computerAudio != nil
        let general = message(for: error, microphone: selection.microphone, computerAudio: usesComputer)
        guard general != nil, !selection.microphone, let audio = selection.computerAudio, audio.mode == .chosenApps else {
            return general
        }
        if case .permissionDenied = error as? AppError { return general }
        let names = audio.apps.map(AudioSourceText.name(of:)).joined(separator: " and ")
        return "Earmark could not capture the audio of \(names)."
    }
}
