import AppCore
import Foundation

/// The one-time suggestion to use headphones when the microphone and computer audio are captured together (AUD-AC-12).
public enum HeadphoneHint {
    public static let message = "Use headphones if you can: through speakers, the microphone also picks up the computer audio."

    /// The hint the first time it applies, otherwise `nil`.
    public static func take(devices: any AudioDeviceProviding, settings: any SettingsStore) async -> String? {
        if await settings.value(for: SettingsKey.headphoneHintShown, as: Bool.self) == true { return nil }
        if await devices.defaultOutputLooksLikeHeadphones() { return nil }
        await settings.set(true, for: SettingsKey.headphoneHintShown)
        return message
    }
}
