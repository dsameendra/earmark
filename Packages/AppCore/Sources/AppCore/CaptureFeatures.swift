import Foundation

/// The one switch point for capture behaviour that has not been proven on hardware (SCR-025).
///
/// Every flag off is the behaviour without it. A default build has all of them on except ``faceTimeEntry``; the plan's
/// "release defaults" table names the spike that decides each one. Override on one Mac with the hidden defaults key:
/// `defaults write <bundle id> capture.features -dict b10NoAutoStart -bool NO`.
public struct CaptureFeatures: Sendable, Equatable {
    public enum Flag: String, CaseIterable, Sendable {
        /// An interface may offer more than one app at once.
        case severalApps
        /// A running tap's process list is changed in place before falling back to a rebuild.
        case liveRetargeting
        /// A meeting is captured once, and its live transcript hears the meeting's computer-audio choice.
        case meetingTranscriptUsesMeetingApp
        /// "All apps except chosen".
        case allExcept
        /// A "FaceTime and Phone" entry in the source picker.
        case faceTimeEntry
        /// Choosing video with the system content picker.
        case systemContentPicker
        /// Only the tap's buffers are read, never the output device's own input; a tap that cannot be told apart from it
        /// gets an aggregate without the device. Off, every buffer is averaged.
        case b06TapBuffersOnly
        /// The aggregate's own rate is used (off, the tap's), and the capture is rebuilt when its rate or stream layout
        /// changes.
        case b07AggregateRate
        /// The aggregate does not wait for the first sound before delivering.
        case b10NoAutoStart
        /// Asking for System Audio Recording starts a tap-backed device, not only creates a tap.
        case b11StartIOForPermission
    }

    public static let defaultsKey = "capture.features"

    private var enabled: Set<Flag>

    public init(enabled: Set<Flag> = []) { self.enabled = enabled }

    public subscript(flag: Flag) -> Bool {
        get { enabled.contains(flag) }
        set { if newValue { enabled.insert(flag) } else { enabled.remove(flag) } }
    }

    public static let off = CaptureFeatures()
    public static let releaseDefaults = CaptureFeatures(enabled: Set(Flag.allCases).subtracting([.faceTimeEntry]))

    /// The release defaults with `overrides` applied. Unknown names and values that are not booleans are ignored.
    public static func resolved(overrides: [String: Any]?) -> CaptureFeatures {
        var features = releaseDefaults
        for (name, value) in overrides ?? [:] {
            guard let flag = Flag(rawValue: name), let isOn = value as? Bool else { continue }
            features[flag] = isOn
        }
        return features
    }

    /// What this Mac runs with.
    public static func current(_ defaults: UserDefaults = .standard) -> CaptureFeatures {
        resolved(overrides: defaults.dictionary(forKey: defaultsKey))
    }
}
