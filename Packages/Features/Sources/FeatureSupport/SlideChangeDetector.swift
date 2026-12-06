import Foundation

/// A small grey picture of the recorded window: 64 by 36 cells, one byte of brightness each. Nothing here keeps pixels.
public struct FrameGrid: Sendable, Equatable {
    public static let columns = 64
    public static let rows = 36
    public let cells: [UInt8]

    /// `nil` unless `cells` holds exactly one byte per cell.
    public init?(cells: [UInt8]) {
        guard cells.count == Self.columns * Self.rows else { return nil }
        self.cells = cells
    }

    /// A flat picture, for tests.
    public init(level: UInt8) { cells = Array(repeating: level, count: Self.columns * Self.rows) }

    /// The picture with `body` run on a mutable copy: draws blocks in tests.
    public func drawing(_ body: (inout [UInt8]) -> Void) -> FrameGrid {
        var copy = cells
        body(&copy)
        return FrameGrid(cells: copy) ?? self
    }

    /// Fills the cells of a rectangle (inclusive of `x`, `y`, exclusive of the far edge).
    public static func fill(_ cells: inout [UInt8], x: Int, y: Int, width: Int, height: Int, level: UInt8) {
        for row in max(0, y)..<min(rows, y + height) {
            for column in max(0, x)..<min(columns, x + width) { cells[row * columns + column] = level }
        }
    }
}

/// How eagerly automatic capture saves a slide. Plain words in the menu, never a number.
public enum SlideCaptureSensitivity: String, Codable, Sendable, CaseIterable, Hashable {
    case low, balanced, high

    public var title: String {
        switch self {
        case .low: "Low"
        case .balanced: "Balanced"
        case .high: "High"
        }
    }

    public var detail: String {
        switch self {
        case .low: "Only a new slide, document or shared screen"
        case .balanced: "A new view that holds still for 2 seconds"
        case .high: "Also smaller changes, such as a scrolled page"
        }
    }

    /// What is never captured, whatever the level.
    public static let alwaysIgnored = "The cursor, speaker highlights, small animations and gallery video tiles are always ignored."
}

/// The numbers behind a sensitivity level.
public struct SlideCaptureTuning: Sendable, Equatable {
    /// Brightness difference at which a cell counts as different from the last capture.
    public var cellDelta: Int
    /// Share of the watched cells that must differ for the view to count as new.
    public var changedShare: Double
    /// Seconds the picture must hold still before it is captured.
    public var settleSeconds: TimeInterval
    /// Seconds between two captures.
    public var minimumInterval: TimeInterval
    /// A view that differs from an earlier capture by less than this share is the same slide again.
    public var duplicateShare: Double
    /// Most captures in one meeting.
    public var maximumCaptures: Int

    public static let defaultMaximum = 200
    /// Earlier captures a new view is compared with for duplicates.
    public static let duplicateMemory = 12

    public static func tuning(for sensitivity: SlideCaptureSensitivity, maximum: Int = defaultMaximum) -> SlideCaptureTuning {
        switch sensitivity {
        case .low:
            SlideCaptureTuning(
                cellDelta: 40, changedShare: 0.30, settleSeconds: 3, minimumInterval: 10, duplicateShare: 0.10, maximumCaptures: maximum)
        case .balanced:
            SlideCaptureTuning(
                cellDelta: 28, changedShare: 0.15, settleSeconds: 2, minimumInterval: 6, duplicateShare: 0.06, maximumCaptures: maximum)
        case .high:
            SlideCaptureTuning(
                cellDelta: 20, changedShare: 0.06, settleSeconds: 1.5, minimumInterval: 4, duplicateShare: 0.025, maximumCaptures: maximum)
        }
    }
}

public enum SlideDecision: Sendable, Equatable {
    case none
    /// The picture just fed is a new, steady view: save it.
    case capture
    /// The meeting's limit is reached: capture is paused until the count drops or the limit rises.
    case limitReached
}

/// Decides, frame by frame, when the recorded window has settled on a new view worth saving. Pure and deterministic: every call
/// carries its own time, so tests step explicit seconds and nothing sleeps.
///
/// What it ignores, and how: a cursor or a small animation changes a few cells, far below the changed share; the corners where
/// speaker highlights and video tiles sit are masked; any cell that keeps changing (a video tile, a gallery, a playing video)
/// is treated as noise and dropped from the comparison; a picture that is still changing (a fade, a scroll, a video over the
/// whole window) never counts as steady; a view close to one of the last captures is a duplicate; and a burst of captures slows
/// the pace down.
public struct SlideChangeDetector: Sendable {
    public var tuning: SlideCaptureTuning
    public private(set) var captureCount: Int
    public private(set) var paused = false

    private var previous: FrameGrid?
    private var reference: FrameGrid?
    private var recent: [FrameGrid] = []
    private var seeded: [FrameGrid] = []
    private var volatility: [Float] = Array(repeating: 0, count: FrameGrid.columns * FrameGrid.rows)
    private var steadySince: TimeInterval?
    private var decidedThisRun = false
    private var lastCapture: TimeInterval?
    private var captureTimes: [TimeInterval] = []
    /// What the last `.capture` replaced, so a save that failed can be taken back.
    private struct Committed {
        var reference: FrameGrid?
        var recent: [FrameGrid]
        var lastCapture: TimeInterval?
        var captureTimes: [TimeInterval]
        var captureCount: Int
    }
    private var beforeCapture: Committed?

    /// Brightness difference between two frames that still counts as "moving".
    private static let motionDelta = 12
    /// Share of watched cells that may move between two frames while the picture counts as steady.
    private static let steadyShare = 0.012
    /// A cell moving this often is noise.
    private static let volatileAbove: Float = 0.6
    /// Fewer watched cells than this share of the picture means the rest is noise: no judgement.
    private static let minimumWatched = 0.35
    private static let burstWindow: TimeInterval = 60
    private static let burstCount = 5
    private static let burstInterval: TimeInterval = 30

    public init(tuning: SlideCaptureTuning, existingCount: Int = 0, existing: [FrameGrid] = []) {
        self.tuning = tuning
        captureCount = existingCount
        seeded = Array(existing.suffix(200))
    }

    /// Cells outside the corner areas where speaker highlights and video tiles change.
    private static let masked: [Bool] = {
        var mask = Array(repeating: false, count: FrameGrid.columns * FrameGrid.rows)
        for row in 0..<FrameGrid.rows {
            for column in 0..<FrameGrid.columns {
                let right = column >= FrameGrid.columns * 78 / 100
                let top = row < FrameGrid.rows * 28 / 100
                let bottom = row >= FrameGrid.rows * 72 / 100
                mask[row * FrameGrid.columns + column] = right && (top || bottom)
            }
        }
        return mask
    }()

    /// A capture was removed, or the limit was raised: capture may carry on.
    public mutating func setCount(_ count: Int) {
        captureCount = max(0, count)
        if captureCount < tuning.maximumCaptures { resume() }
    }

    private mutating func resume() {
        guard paused else { return }
        paused = false
        decidedThisRun = false
    }

    public mutating func setTuning(_ tuning: SlideCaptureTuning) {
        self.tuning = tuning
        if captureCount < tuning.maximumCaptures { resume() }
    }

    /// Feeds one picture seen at `time` (seconds on any steady clock).
    public mutating func feed(_ grid: FrameGrid, at time: TimeInterval) -> SlideDecision {
        defer { previous = grid }
        guard let before = previous else {
            steadySince = time
            return .none
        }
        let movedCells = updateVolatility(grid, before: before)
        let watched = watchedCells()
        guard Double(watched.count) >= Self.minimumWatched * Double(grid.cells.count) else {
            // Nearly everything is moving (a video over the window, a busy gallery).
            steadySince = nil
            decidedThisRun = false
            return .none
        }
        let moving = watched.filter { movedCells[$0] }.count
        if Double(moving) > Self.steadyShare * Double(watched.count) {
            steadySince = nil
            decidedThisRun = false
            return .none
        }
        if steadySince == nil { steadySince = time }
        guard !decidedThisRun, let since = steadySince, time - since >= tuning.settleSeconds else { return .none }
        if captureCount >= tuning.maximumCaptures {
            let first = !paused
            paused = true
            decidedThisRun = true
            return first ? .limitReached : .none
        }
        guard differs(grid, from: reference, over: watched, share: tuning.changedShare) else {
            decidedThisRun = true
            return .none
        }
        if (recent + seeded).contains(where: { !differs(grid, from: $0, over: watched, share: tuning.duplicateShare) }) {
            decidedThisRun = true
            return .none
        }
        guard pacing(allows: time) else { return .none }
        decidedThisRun = true
        beforeCapture = Committed(
            reference: reference, recent: recent, lastCapture: lastCapture, captureTimes: captureTimes, captureCount: captureCount)
        reference = grid
        recent.append(grid)
        if recent.count > SlideCaptureTuning.duplicateMemory { recent.removeFirst() }
        lastCapture = time
        captureTimes = captureTimes.filter { time - $0 < Self.burstWindow } + [time]
        captureCount += 1
        return .capture
    }

    /// The picture that was just reported as `.capture` could not be saved: forget it, so the view is offered again while it
    /// stays on the screen instead of counting as a duplicate for the rest of the meeting.
    public mutating func rollbackLastCapture() {
        guard let before = beforeCapture else { return }
        beforeCapture = nil
        reference = before.reference
        recent = before.recent
        lastCapture = before.lastCapture
        captureTimes = before.captureTimes
        captureCount = before.captureCount
        decidedThisRun = false
    }

    /// The minimum interval, doubled and more while captures come in bursts.
    private func pacing(allows time: TimeInterval) -> Bool {
        guard let last = lastCapture else { return true }
        let interval = time - last
        if interval < tuning.minimumInterval { return false }
        let inBurst = captureTimes.filter { time - $0 < Self.burstWindow }.count
        return inBurst < Self.burstCount || interval >= Self.burstInterval
    }

    private mutating func updateVolatility(_ grid: FrameGrid, before: FrameGrid) -> [Bool] {
        var moved = Array(repeating: false, count: grid.cells.count)
        for index in grid.cells.indices {
            let delta = abs(Int(grid.cells[index]) - Int(before.cells[index]))
            let isMoving = delta > Self.motionDelta
            moved[index] = isMoving
            volatility[index] = volatility[index] * 0.95 + (isMoving ? 0.05 : 0)
        }
        return moved
    }

    /// Cells that are neither in a masked corner nor busy.
    private func watchedCells() -> [Int] {
        var watched: [Int] = []
        watched.reserveCapacity(volatility.count)
        for index in volatility.indices where !Self.masked[index] && volatility[index] <= Self.volatileAbove { watched.append(index) }
        return watched
    }

    /// Whether more than `share` of `cells` differ. With nothing to compare to, the picture differs.
    private func differs(_ grid: FrameGrid, from other: FrameGrid?, over cells: [Int], share: Double) -> Bool {
        guard let other else { return true }
        var count = 0
        for index in cells where abs(Int(grid.cells[index]) - Int(other.cells[index])) >= tuning.cellDelta { count += 1 }
        return Double(count) >= share * Double(cells.count)
    }
}
