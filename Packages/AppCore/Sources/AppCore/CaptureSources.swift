import Foundation

// MARK: - Per-app capture (SCR-022)

/// An app the user chose. Identified by the app's bundle ID, never by a process or object ID.
public struct CapturedApp: Hashable, Codable, Sendable, Identifiable {
    public var bundleID: String
    /// Kept so the app can be named while it is not running.
    public var name: String
    public var id: String { bundleID }
    public init(bundleID: String, name: String) {
        self.bundleID = bundleID
        self.name = name
    }
}

/// What a computer-audio lane hears. A struct (not an enum with payloads) so the stored JSON stays stable.
public struct ComputerAudio: Hashable, Codable, Sendable {
    public enum Mode: String, Codable, Sendable { case allApps, chosenApps, allExcept }
    public var mode: Mode
    /// The chosen or excluded apps; empty for `.allApps`. Unique by bundle ID, in the order chosen.
    public var apps: [CapturedApp]

    public init(mode: Mode, apps: [CapturedApp] = []) {
        self.mode = mode
        if mode == .allApps {
            self.apps = []
        } else {
            var seen = Set<String>()
            self.apps = apps.filter { seen.insert($0.bundleID).inserted }
        }
    }

    private enum CodingKeys: String, CodingKey { case mode, apps }

    /// Decodes through `init(mode:apps:)` so stored values keep the same rules. An unknown mode fails to decode.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            mode: try values.decode(Mode.self, forKey: .mode),
            apps: try values.decodeIfPresent([CapturedApp].self, forKey: .apps) ?? [])
    }

    public static let allApps = ComputerAudio(mode: .allApps)
    public static func chosen(_ apps: [CapturedApp]) -> ComputerAudio { ComputerAudio(mode: .chosenApps, apps: apps) }
    public static func allExcept(_ apps: [CapturedApp]) -> ComputerAudio { ComputerAudio(mode: .allExcept, apps: apps) }

    /// False for chosen apps with nothing chosen. `allExcept` with nothing excluded is valid and means all apps.
    public var isValid: Bool { mode != .chosenApps || !apps.isEmpty }
}

public struct MicrophoneChoice: Hashable, Codable, Sendable {
    /// `nil` follows the system default input.
    public var deviceUID: String?
    public init(deviceUID: String? = nil) { self.deviceUID = deviceUID }
}

/// What was actually asked of a meeting capture, stored for labels and recovery.
public struct CapturedAudioInfo: Hashable, Codable, Sendable {
    public var microphone: Bool
    public var computerAudio: ComputerAudio?
    public init(microphone: Bool, computerAudio: ComputerAudio?) {
        self.microphone = microphone
        self.computerAudio = computerAudio
    }
}

/// One user-facing app that is running or producing audio, helpers folded in.
public struct AudioApp: Hashable, Sendable, Identifiable {
    public var bundleID: String
    public var name: String
    public var bundleURL: URL?  // for the icon
    public var isRunning: Bool
    public var isPlaying: Bool
    public var id: String { bundleID }
    public init(bundleID: String, name: String, bundleURL: URL? = nil, isRunning: Bool, isPlaying: Bool) {
        self.bundleID = bundleID
        self.name = name
        self.bundleURL = bundleURL
        self.isRunning = isRunning
        self.isPlaying = isPlaying
    }
}

/// Lists apps for the picker. Needs no permission. Earmark itself is never listed.
public protocol AudioAppListing: Sendable {
    func apps() async -> [AudioApp]
    /// The current list, then every change.
    func updates() -> AsyncStream<[AudioApp]>
}

/// Maps an audio process to the app a user would name, or nil when it cannot be told.
public protocol AudioProcessAttributing: Sendable {
    func appBundleID(forProcess pid: Int32, bundleID: String) -> String?
}

/// A running source whose computer-audio choice can be changed without ending its stream or timeline.
public protocol RetargetableAudioSource: AudioSource {
    func retarget(to audio: ComputerAudio) async throws
}
