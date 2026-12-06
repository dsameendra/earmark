import CoreGraphics
import Foundation

/// One display as the floating controls see it, in AppKit coordinates (origin bottom-left, y up).
public struct PlacementScreen: Sendable, Equatable {
    public var id: String
    public var frame: CGRect
    /// The part not covered by the menu bar and the Dock.
    public var visibleFrame: CGRect
    public init(id: String, frame: CGRect, visibleFrame: CGRect) {
        self.id = id
        self.frame = frame
        self.visibleFrame = visibleFrame
    }
}

/// Where the floating meeting controls sit (1.2.4 N3): eight snap places, clamping to a visible display, and the
/// choice of display after a layout change. Pure geometry; `FloatingPlacementStore` remembers the positions.
public enum FloatingPlacement {
    /// Distance from the display edge to the panel at a snap place.
    public static let inset: CGFloat = 16
    /// Within this distance of a snap place the panel locks and the trackpad gives one tick.
    public static let snapDistance: CGFloat = 14
    /// A keyboard or VoiceOver move.
    public static let keyStep: CGFloat = 16

    /// Top right, the default.
    public static func defaultOrigin(size: CGSize, visible: CGRect) -> CGPoint {
        clamp(CGPoint(x: visible.maxX - size.width - inset, y: visible.maxY - size.height - inset), size: size, visible: visible)
    }

    /// The origin moved the least so the whole panel is inside `visible`. A panel larger than the area is pinned to the
    /// top left.
    public static func clamp(_ origin: CGPoint, size: CGSize, visible: CGRect) -> CGPoint {
        let maxX = visible.maxX - size.width
        let minY = visible.minY
        let maxY = visible.maxY - size.height
        let x = min(max(origin.x, visible.minX), max(visible.minX, maxX))
        let y = maxY < minY ? maxY : min(max(origin.y, minY), maxY)
        return CGPoint(x: x, y: y)
    }

    public struct Snap: Equatable, Sendable {
        public var origin: CGPoint
        public var left = false
        public var right = false
        public var top = false
        public var bottom = false
        public var centeredX = false
        public var centeredY = false
        public var isSnapped: Bool { left || right || top || bottom || centeredX || centeredY }
        /// A name for the snap place, used to tell one tick from another.
        public var place: String {
            [left ? "left" : nil, right ? "right" : nil, top ? "top" : nil, bottom ? "bottom" : nil,
             centeredX ? "centerX" : nil, centeredY ? "centerY" : nil].compactMap { $0 }.joined(separator: "+")
        }
    }

    /// Pulls `origin` to the nearest of the four corners and four edge middles, per axis, within `snapDistance`.
    /// An edge middle only counts while the other axis sits on an edge, so the display's centre is not a snap place.
    public static func snap(_ origin: CGPoint, size: CGSize, visible: CGRect) -> Snap {
        let clamped = clamp(origin, size: size, visible: visible)
        var result = Snap(origin: clamped)
        let leftX = visible.minX + inset
        let rightX = visible.maxX - size.width - inset
        let midX = visible.midX - size.width / 2
        let bottomY = visible.minY + inset
        let topY = visible.maxY - size.height - inset
        let midY = visible.midY - size.height / 2
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= snapDistance }
        if near(clamped.x, leftX) {
            result.origin.x = leftX
            result.left = true
        } else if near(clamped.x, rightX) {
            result.origin.x = rightX
            result.right = true
        }
        if near(clamped.y, topY) {
            result.origin.y = topY
            result.top = true
        } else if near(clamped.y, bottomY) {
            result.origin.y = bottomY
            result.bottom = true
        }
        if !result.left, !result.right, (result.top || result.bottom), near(clamped.x, midX) {
            result.origin.x = midX
            result.centeredX = true
        }
        if !result.top, !result.bottom, (result.left || result.right), near(clamped.y, midY) {
            result.origin.y = midY
            result.centeredY = true
        }
        result.origin = clamp(result.origin, size: size, visible: visible)
        return result
    }

    /// The display holding most of `frame`; the nearest one when it is on none.
    public static func screen(for frame: CGRect, in screens: [PlacementScreen]) -> PlacementScreen? {
        var best: (PlacementScreen, CGFloat)?
        for screen in screens {
            let overlap = screen.frame.intersection(frame)
            let area = overlap.isNull ? 0 : overlap.width * overlap.height
            if area > (best?.1 ?? 0) { best = (screen, area) }
        }
        if let best { return best.0 }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        func distance(_ screen: PlacementScreen) -> CGFloat {
            let dx = center.x - screen.frame.midX
            let dy = center.y - screen.frame.midY
            return dx * dx + dy * dy
        }
        return screens.min { distance($0) < distance($1) }
    }

    /// Where to show the panel when it appears or the displays change. The remembered display if it is connected,
    /// otherwise the first (the main display), at its remembered position or the default, always inside the visible area.
    public static func resolve(size: CGSize, screens: [PlacementScreen], store: FloatingPlacementStore) -> (origin: CGPoint, screenID: String)? {
        guard let first = screens.first else { return nil }
        let target = store.lastDisplay.flatMap { id in screens.first { $0.id == id } } ?? first
        if let offset = store.offset(for: target.id) {
            let origin = CGPoint(x: target.frame.minX + offset.x, y: target.frame.minY + offset.y)
            return (clamp(origin, size: size, visible: target.visibleFrame), target.id)
        }
        return (defaultOrigin(size: size, visible: target.visibleFrame), target.id)
    }

    /// After a display change: a panel still on a connected display only moves enough to be fully visible; one whose
    /// display is gone goes where `resolve` says.
    public static func reconcile(frame: CGRect, screens: [PlacementScreen], store: FloatingPlacementStore) -> CGPoint? {
        guard !screens.isEmpty else { return nil }
        let onScreen = screens.contains { !$0.frame.intersection(frame).isNull }
        if onScreen, let screen = screen(for: frame, in: screens) {
            return clamp(frame.origin, size: frame.size, visible: screen.visibleFrame)
        }
        return resolve(size: frame.size, screens: screens, store: store)?.origin
    }

    /// One keyboard or VoiceOver step, kept inside the display.
    public enum Move: Sendable { case left, right, up, down }

    public static func nudged(_ origin: CGPoint, _ move: Move, size: CGSize, visible: CGRect) -> CGPoint {
        var next = origin
        switch move {
        case .left: next.x -= keyStep
        case .right: next.x += keyStep
        case .up: next.y += keyStep
        case .down: next.y -= keyStep
        }
        return clamp(next, size: size, visible: visible)
    }
}

/// Remembers the panel's position for each display, as an offset from the display's own origin so a rearranged
/// desktop does not lose it, and which display it was last on.
public struct FloatingPlacementStore {
    public static let positionsKey = "meetings.companion.positions"
    public static let lastDisplayKey = "meetings.companion.display"

    private let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public var lastDisplay: String? { defaults.string(forKey: Self.lastDisplayKey) }

    public func offset(for display: String) -> CGPoint? {
        guard let all = defaults.dictionary(forKey: Self.positionsKey) as? [String: [Double]],
            let pair = all[display], pair.count == 2, pair[0].isFinite, pair[1].isFinite
        else { return nil }
        return CGPoint(x: pair[0], y: pair[1])
    }

    public func save(origin: CGPoint, on screen: PlacementScreen) {
        var all = (defaults.dictionary(forKey: Self.positionsKey) as? [String: [Double]]) ?? [:]
        all[screen.id] = [Double(origin.x - screen.frame.minX), Double(origin.y - screen.frame.minY)]
        defaults.set(all, forKey: Self.positionsKey)
        defaults.set(screen.id, forKey: Self.lastDisplayKey)
    }

    /// "Return Home": forget this display's position so the default applies.
    public func forget(_ display: String) {
        var all = (defaults.dictionary(forKey: Self.positionsKey) as? [String: [Double]]) ?? [:]
        all[display] = nil
        defaults.set(all, forKey: Self.positionsKey)
    }
}
