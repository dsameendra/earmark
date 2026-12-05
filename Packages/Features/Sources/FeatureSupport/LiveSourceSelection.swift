import AppCore
import Foundation

/// What Live captions listen to: the microphone, computer audio (`nil` is Off), or both. One stored choice shared by the
/// Live screen, the menu bar and the global shortcut.
public struct LiveSourceSelection: Codable, Sendable, Hashable {
    public var microphone: Bool
    public var computerAudio: ComputerAudio?

    public init(microphone: Bool, computerAudio: ComputerAudio?) {
        self.microphone = microphone
        self.computerAudio = computerAudio
    }

    public static let microphoneOnly = LiveSourceSelection(microphone: true, computerAudio: nil)

    /// At least one part is on, and a chosen-apps choice names an app.
    public var isValid: Bool {
        guard let computerAudio else { return microphone }
        return computerAudio.isValid
    }

    public var requiredPermissions: [PermissionKind] {
        var kinds: [PermissionKind] = []
        if microphone { kinds.append(.microphone) }
        if computerAudio != nil { kinds.append(.systemAudioRecording) }
        return kinds
    }

    /// The session source, nil when nothing usable is chosen. The three choices of 1.2.3 give the same cases as before.
    public func captureSource(deviceUID: String?) -> CaptureSource? {
        guard isValid else { return nil }
        guard let computerAudio else { return .mic(deviceUID: deviceUID) }
        if computerAudio == .allApps {
            if microphone { return .micAndSystem(deviceUID: deviceUID, lanes: true) }
            return .system
        }
        let choice = microphone ? MicrophoneChoice(deviceUID: deviceUID) : nil
        return .computer(computerAudio, microphone: choice)
    }

    // MARK: Persistence

    /// The value of `liveCaptions.source` for the choices 1.2.3 knows, nil for the others.
    public var legacyValue: String? {
        guard let computerAudio else { return microphone ? "mic" : nil }
        guard computerAudio == .allApps else { return nil }
        return microphone ? "micAndSystem" : "system"
    }

    private static let customValue = "apps"

    /// The saved choice, nil when there is none or it cannot be read (callers then use the microphone, never anything
    /// wider). The `liveCaptions.source` value wins: the detailed selection is read only when it says `apps`, so a choice
    /// made after going back to 1.2.3 is not overridden by an older one.
    public static func stored(in settings: any SettingsStore) async -> LiveSourceSelection? {
        guard let raw = await settings.value(for: SettingsKey.liveSource, as: String.self) else { return nil }
        switch raw {
        case "mic": return .microphoneOnly
        case "system": return LiveSourceSelection(microphone: false, computerAudio: .allApps)
        case "micAndSystem": return LiveSourceSelection(microphone: true, computerAudio: .allApps)
        case customValue:
            let selection = await settings.value(for: SettingsKey.liveSourceSelection, as: LiveSourceSelection.self)
            guard let selection, selection.isValid else { return nil }
            return selection
        default: return nil
        }
    }

    /// Writes `liveCaptions.source` as 1.2.3 does when the choice is one it has, otherwise `apps` and the selection.
    /// An unusable choice is not stored.
    public func save(to settings: any SettingsStore) async {
        guard isValid else { return }
        if let legacyValue {
            await settings.set(legacyValue, for: SettingsKey.liveSource)
        } else {
            await settings.set(self, for: SettingsKey.liveSourceSelection)
            await settings.set(Self.customValue, for: SettingsKey.liveSource)
        }
    }
}
