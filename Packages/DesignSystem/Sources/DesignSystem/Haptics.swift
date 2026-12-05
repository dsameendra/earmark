import AppKit

/// Trackpad feedback, kept to what Apple's guidelines allow on the Mac: alignment and snapping while something is being
/// dragged. Never for clicks, completions or alerts. Silent on hardware without a Force Touch trackpad.
@MainActor
public enum DSHaptics {
    /// The thing being dragged reached a position it snaps to, or a target that will take it.
    public static func alignment() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
}

/// A resting position a dragged value is pulled onto.
public struct DSSnap: Sendable, Equatable {
    public var target: Double
    public var radius: Double
    public init(target: Double, radius: Double) {
        self.target = target
        self.radius = radius
    }

    /// `value`, pulled onto the target when within the radius.
    public func apply(_ value: Double) -> Double { abs(value - target) <= radius ? target : value }
}
