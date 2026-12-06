import Observation

/// A request from another window to show a Settings section ("Open Intelligence Settings" on an error bar). The Settings scene
/// reads it when it appears or when it changes, and clears it.
@MainActor @Observable
public final class SettingsRequest {
    public static let shared = SettingsRequest()
    public var section: String?
    private init() {}
}
