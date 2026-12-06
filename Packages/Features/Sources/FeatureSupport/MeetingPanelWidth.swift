import CoreGraphics
import DesignSystem
import Foundation

/// The width rules of the divider between the notes and the right panel (Transcript, Chat, Slides) in the running
/// meeting (1.2.4 N1). Pure, so the limits, the snap and the keyboard steps are tested without a window.
public enum MeetingPanelWidth {
    /// The width of the panel at first use, and the width a double-click or Home returns to.
    public static let defaultWidth: CGFloat = 370
    /// The panel never gets narrower: chat and slides stop being readable.
    public static let minimum: CGFloat = 300
    /// The notes keep at least this much while the window allows it.
    public static let minimumNotes: CGFloat = 420
    /// The pointer area of the divider, wider than the quiet gap it sits in.
    public static let hitWidth: CGFloat = 20
    /// Within this distance of the default (or a limit) the line locks and the trackpad gives one tick.
    public static let snapRadius: CGFloat = 12
    /// Arrow keys on the focused divider; Shift takes the larger step.
    public static let keyStep: CGFloat = 16
    public static let largeKeyStep: CGFloat = 64
    /// The stored width, a `Double` in the user defaults.
    public static let storageKey = SettingsKey.meetingPanelWidth

    /// The widest the panel may be in a row `container` points wide with `gap` between the columns. In a narrow window the
    /// notes give way before the panel goes under its minimum, so this is never below `minimum`.
    public static func maximum(container: CGFloat, gap: CGFloat) -> CGFloat {
        max(minimum, container - minimumNotes - gap)
    }

    public static func clamp(_ width: CGFloat, container: CGFloat, gap: CGFloat) -> CGFloat {
        min(max(width, minimum), maximum(container: container, gap: gap))
    }

    /// The width to lay out for a stored value: a missing, zero or non-finite value means the default.
    public static func resolve(stored: Double, container: CGFloat, gap: CGFloat) -> CGFloat {
        let value = stored.isFinite && stored > 0 ? CGFloat(stored) : defaultWidth
        return clamp(value, container: container, gap: gap)
    }

    /// What a reset stores: the default itself, not what fits this window. A narrow window shows less (`resolve`), but the
    /// choice stays 370 for the next wide one.
    public static var resetStored: Double { Double(defaultWidth) }

    public struct Drag: Equatable, Sendable {
        public var width: CGFloat
        /// The line is at the default width or at a limit: the moment for the one haptic tick.
        public var atRest: Bool
        /// Specifically the default, for the "Default" label.
        public var atDefault: Bool
    }

    /// The width while dragging: `startWidth` is the width when the drag began, `translation` the pointer's horizontal
    /// travel since (to the right makes the panel narrower).
    public static func drag(startWidth: CGFloat, translation: CGFloat, container: CGFloat, gap: CGFloat) -> Drag {
        let upper = maximum(container: container, gap: gap)
        var width = min(max(startWidth - translation, minimum), upper)
        var atDefault = false
        if defaultWidth >= minimum, defaultWidth <= upper, abs(width - defaultWidth) <= snapRadius {
            width = defaultWidth
            atDefault = true
        }
        let atLimit = width == minimum || width == upper
        return Drag(width: width, atRest: atDefault || atLimit, atDefault: atDefault)
    }

    public enum Direction: Sendable { case wider, narrower }

    /// One keyboard or accessibility step. A step that would cross the default stops on it first, so the default is
    /// always reachable.
    public static func step(
        _ width: CGFloat, direction: Direction, large: Bool = false, container: CGFloat, gap: CGFloat
    ) -> CGFloat {
        let size = large ? largeKeyStep : keyStep
        let proposed = direction == .wider ? width + size : width - size
        let stopsOnDefault =
            (width < defaultWidth && proposed > defaultWidth) || (width > defaultWidth && proposed < defaultWidth)
        return clamp(stopsOnDefault ? defaultWidth : proposed, container: container, gap: gap)
    }

    /// "370 points" for the adjustable value read by VoiceOver.
    public static func valueText(_ width: CGFloat) -> String { "\(Int(width.rounded())) points" }
}
