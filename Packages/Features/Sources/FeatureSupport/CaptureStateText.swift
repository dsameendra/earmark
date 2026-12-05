import AppCore
import Foundation

/// The words for the computer-audio capture states (plan 3.3). One place, so Live and Meetings say the same thing.
public enum CaptureStateText {
    public static let computerAudio = "Computer audio"

    /// One app by name, "A or B" for two, "the chosen apps" for more; "Computer audio" for everything else.
    public static func name(of audio: ComputerAudio?) -> String {
        guard let audio, audio.mode == .chosenApps else { return computerAudio }
        // A choice made from a bare bundle ID has no name to show.
        let names = audio.apps.map { $0.name == $0.bundleID ? "the chosen app" : $0.name }
        switch names.count {
        case 1: return names[0]
        case 2: return "\(names[0]) or \(names[1])"
        default: return "the chosen apps"
        }
    }

    /// Nil for a state that needs no words.
    public static func message(for health: AudioSourceHealth, name: String) -> String? {
        let capitalised = name.prefix(1).uppercased() + name.dropFirst()
        switch health {
        case .waitingForApp: return "Waiting for \(name) to open"
        case .quiet: return name == "the chosen apps" ? "The chosen apps are quiet" : "\(capitalised) is quiet"
        case .reconnecting: return "Reconnecting to \(name)"
        case .permissionSuspected: return "Earmark may not have permission to record audio"
        case .interrupted: return "Computer audio stopped. Earmark is retrying."
        case .running, .silent, .deviceChanged, .stopped: return nil
        }
    }
}
