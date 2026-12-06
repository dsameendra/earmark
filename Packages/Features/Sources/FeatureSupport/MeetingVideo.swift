import AppCore
import Foundation

/// A window, an app's windows or a screen picked in the system picker. It lasts as long as the app runs.
public struct MeetingVideoPick: Sendable, Equatable {
    public var id: UUID
    /// "Zoom window", "All of Zoom's windows" or "Whole screen".
    public var label: String
    public var isWholeScreen: Bool
    public init(id: UUID = UUID(), label: String, isWholeScreen: Bool = false) {
        self.id = id
        self.label = label
        self.isWholeScreen = isWholeScreen
    }
}

/// What a meeting's video shows.
public enum MeetingVideoChoice: Sendable, Equatable {
    case off, meetingWindow
    case picked(MeetingVideoPick)

    public var isOn: Bool { self != .off }

    public var title: String {
        switch self {
        case .off: "Off"
        case .meetingWindow: "Meeting window"
        case .picked(let pick): pick.label
        }
    }

    public var isWholeScreen: Bool {
        if case .picked(let pick) = self { return pick.isWholeScreen }
        return false
    }
}

/// The system content picker. `nil` means the user closed it without choosing.
public protocol MeetingVideoPicking: Sendable {
    func pick() async throws -> MeetingVideoPick?
}

/// What the running recording's video shows, and how much of it there is.
public struct MeetingVideoDetail: Sendable, Equatable {
    public var source: MeetingVideoChoice
    public var bytes: Int64
    /// Asked for, but the browser whose window to record is not known yet.
    public var awaitsBrowser: Bool
    /// What is on the picture, once known: "Zoom window".
    public var shown: String?
    public init(source: MeetingVideoChoice = .off, bytes: Int64 = 0, awaitsBrowser: Bool = false, shown: String? = nil) {
        self.shown = shown
        self.source = source
        self.bytes = bytes
        self.awaitsBrowser = awaitsBrowser
    }
}

/// The words about video that the app, Meetings and the menu bar share.
public enum MeetingVideoText {
    public static let chooseSource = "Choose window or screen…"
    public static let chooseAgain = "Choose window again"
    public static let wholeScreen = "A whole screen also shows notifications."
    public static let automaticCost =
        "Automatic video needs Screen Recording access, and macOS may ask again from time to time."
    public static let awaitingBrowser = "Video starts once you choose the browser."
}
