import AppCore
import CoreGraphics
import FeatureSupport
import Foundation
import ImageIO
import Observation

/// Automatic slide capture for one meeting (1.2.4 N4): watches the small grey pictures of the recorded window, and when the
/// detector says a new view has settled, saves a slide to the deck "Captured automatically" with its time.
///
/// Cheap by construction: one small grid per half second, analysed one at a time (a slow save simply skips the pictures that
/// came meanwhile), no picture is kept unless captured, and nothing leaves the Mac.
@MainActor @Observable
public final class AutoSlideCapture {
    public struct Item: Identifiable {
        public let id = UUID()
        /// Seconds on the meeting's clock when it came up; nil when the link could not be written.
        public var time: TimeInterval?
        public var thumbnail: CGImage?
        /// Deleted, and kept for Undo until the time is up.
        public var removed = false
    }

    /// The deck automatic captures go to. A separate deck from "Captured slides", so they stay identifiable as automatic.
    public static let deckTitle = SlideDeckNames.automatic
    /// Long enough to notice the deletion, reach the Undo button and decide.
    public static let undoSeconds = 20

    public private(set) var items: [Item] = []
    /// This meeting only; starts from Settings.
    public private(set) var isOn = true
    public private(set) var sensitivity = SlideCaptureSensitivity.balanced
    public private(set) var maximum = SlideCaptureTuning.defaultMaximum
    public private(set) var isLimitReached = false
    /// Saving kept failing, so automatic capture paused itself instead of trying the same view every half second.
    public private(set) var isCaptureFailing = false
    /// How many saves in a row may fail before it pauses.
    static let failureLimit = 3
    /// The capture that just arrived, for its ring.
    public private(set) var newestID: Item.ID?
    public var selectedID: Item.ID?
    /// The last deleted capture, while Undo is offered.
    public private(set) var undoableID: Item.ID?
    /// Said to VoiceOver when a capture arrives.
    public private(set) var announcement: String?

    public var visibleItems: [Item] { items.filter { !$0.removed } }
    public var count: Int { visibleItems.count }

    @ObservationIgnored weak var workspace: WorkspaceModel?
    @ObservationIgnored public var gridSource: @MainActor () async -> FrameGrid? = { nil }
    @ObservationIgnored public var pictureSource: @MainActor () async -> Data? = { nil }
    @ObservationIgnored public var isRecordingVideo: @MainActor () -> Bool = { false }
    @ObservationIgnored var removalDelay: Duration = .seconds(AutoSlideCapture.undoSeconds)
    @ObservationIgnored var pollInterval: Duration = .milliseconds(500)
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var detector = SlideChangeDetector(tuning: .tuning(for: .balanced))
    @ObservationIgnored private var watcher: Task<Void, Never>?
    @ObservationIgnored private var tail: Task<Void, Never>?
    @ObservationIgnored private var timers: [Item.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private let origin = ContinuousClock.now

    public init() {}

    private var seconds: TimeInterval {
        let elapsed = origin.duration(to: .now)
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    // MARK: Lifecycle

    /// Sets this meeting's choices from Settings. Before `start`.
    public func configure(enabled: Bool, sensitivity: SlideCaptureSensitivity, maximum: Int) {
        isOn = enabled
        self.sensitivity = sensitivity
        self.maximum = max(1, maximum)
        detector.setTuning(.tuning(for: sensitivity, maximum: self.maximum))
    }

    /// Reads the captures an earlier run of this meeting saved (a recovered draft), so they are shown, counted against the
    /// limit and not captured twice; then starts watching.
    public func start() async {
        await loadExisting()
        watcher?.cancel()
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: self?.pollInterval ?? .milliseconds(500))
                if Task.isCancelled { break }
                await self?.tick()
            }
        }
    }

    /// Ends the watch and carries out the deletions still waiting for their Undo time.
    public func stop() async {
        watcher?.cancel()
        watcher = nil
        await flush()
    }

    // MARK: Watching

    func tick() async {
        guard isOn, isRecordingVideo(), let grid = await gridSource() else { return }
        await process(grid, at: seconds)
    }

    /// One picture seen at `time`. Returns whether a slide was saved. Tests call this with explicit times.
    @discardableResult
    func process(_ grid: FrameGrid, at time: TimeInterval) async -> Bool {
        guard isOn, !isCaptureFailing else { return false }
        switch detector.feed(grid, at: time) {
        case .none: return false
        case .limitReached:
            isLimitReached = true
            return false
        case .capture:
            guard await capture() else {
                // Nothing was saved: the view is offered again, and the count must not run ahead of the deck.
                detector.rollbackLastCapture()
                detector.setCount(count)
                failures += 1
                if failures >= Self.failureLimit {
                    isCaptureFailing = true
                    announcement = "Automatic slide capture paused. Slides could not be saved"
                }
                return false
            }
            failures = 0
            return true
        }
    }

    private func capture() async -> Bool {
        guard let workspace, let png = await pictureSource() else { return false }
        let time = workspace.currentTime()
        var saved = false
        await serialized { [self] in
            // The deck was removed from the Files tab: start again.
            if workspace.autoDeck == nil, !items.isEmpty { items = [] }
            guard let page = await workspace.saveAutomaticSlide(png, at: time) else { return }
            saved = true
            while items.count < page { items.append(Item(time: nil, thumbnail: nil)) }
            let item = Item(time: time, thumbnail: Self.thumbnail(from: png))
            items.append(item)
            newestID = item.id
            announcement = "Slide captured at \(Self.clock(time))"
            detector.setCount(count)
        }
        return saved
    }

    // MARK: Choices in the meeting

    public func setOn(_ value: Bool) {
        isOn = value
        if value { retryAfterFailure() }
    }

    /// Lets automatic capture try again after it paused because saving failed.
    public func retryAfterFailure() {
        failures = 0
        isCaptureFailing = false
    }

    public func setSensitivity(_ value: SlideCaptureSensitivity) {
        sensitivity = value
        detector.setTuning(.tuning(for: value, maximum: maximum))
    }

    // MARK: Delete and Undo

    /// Hides the capture at once and removes it for good after the Undo time.
    public func remove(_ id: Item.ID) {
        guard let index = items.firstIndex(where: { $0.id == id }), !items[index].removed else { return }
        items[index].removed = true
        undoableID = id
        if selectedID == id { selectedID = nil }
        detector.setCount(count)
        if !detector.paused { isLimitReached = false }
        let delay = removalDelay
        timers[id]?.cancel()
        timers[id] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            if Task.isCancelled { return }
            await self?.commitRemoval(of: id)
        }
    }

    /// Takes back the last deletion while it is still waiting.
    public func undo() {
        guard let id = undoableID, let index = items.firstIndex(where: { $0.id == id }), items[index].removed else { return }
        timers[id]?.cancel()
        timers[id] = nil
        items[index].removed = false
        undoableID = nil
        detector.setCount(count)
    }

    /// The Undo time of the last deletion is over, or another deletion replaced it.
    private func clearUndo(if id: Item.ID) { if undoableID == id { undoableID = nil } }

    /// Removes every waiting deletion now: the meeting is ending or being handed to its final transcript.
    public func flush() async {
        let waiting = items.filter(\.removed).map(\.id)
        for id in waiting {
            timers[id]?.cancel()
            await commitRemoval(of: id)
        }
        await tail?.value
    }

    func commitRemoval(of id: Item.ID) async {
        timers[id] = nil
        await serialized { [self] in
            guard let index = items.firstIndex(where: { $0.id == id }), items[index].removed, let workspace,
                let deck = workspace.autoDeck
            else { return }
            if await workspace.removeSlidePage(index, of: deck.id) {
                items.remove(at: index)
                clearUndo(if: id)
            } else if let again = items.firstIndex(where: { $0.id == id }) {
                // The files stayed as they were: the slide is back, not hidden for good.
                items[again].removed = false
                clearUndo(if: id)
                detector.setCount(count)
                announcement = "The slide could not be deleted and was kept"
            }
        }
    }

    // MARK: Existing captures

    private func loadExisting() async {
        guard let workspace else { return }
        await workspace.files.load()
        var grids: [FrameGrid] = []
        if let deck = workspace.autoDeck, let folder = await workspace.files.location(of: deck) {
            let links = (try? await workspace.links(of: deck.id)) ?? []
            var loaded: [Item] = []
            for page in 0..<deck.pageCount {
                let file = folder.appendingPathComponent(String(format: "%04d.png", page + 1))
                let item = Item(time: links.first { $0.page == page }?.time, thumbnail: Self.thumbnail(at: file))
                loaded.append(item)
            }
            items = loaded
            grids += await Self.grids(in: folder, count: deck.pageCount)
        } else {
            items = []
        }
        // The manual captures count for duplicates, not for the limit.
        if let manual = workspace.files.slideDecks.first(where: { $0.kind == .images && $0.title == WorkspaceModel.capturedDeckTitle }),
            let folder = await workspace.files.location(of: manual)
        {
            grids += await Self.grids(in: folder, count: manual.pageCount)
        }
        detector = SlideChangeDetector(
            tuning: .tuning(for: sensitivity, maximum: maximum), existingCount: items.count, existing: grids)
        isLimitReached = detector.paused
    }

    private nonisolated static func grids(in folder: URL, count: Int) async -> [FrameGrid] {
        await Task.detached(priority: .utility) {
            (0..<count).compactMap { page in
                FrameGrid.make(at: folder.appendingPathComponent(String(format: "%04d.png", page + 1)))
            }
        }.value
    }

    // MARK: Pieces

    /// One at a time: appends, removals and the deck's own bookkeeping must not overlap (SCR-024, SCR-030).
    private func serialized(_ operation: @escaping @MainActor () async -> Void) async {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        tail = task
        await task.value
    }

    /// "12:44" or "1:12:44".
    public static func clock(_ time: TimeInterval?) -> String {
        guard let time else { return "" }
        return NotesModel.timestamp(time).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    }

    static func thumbnail(from data: Data) -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap(downsample)
    }

    static func thumbnail(at url: URL) -> CGImage? {
        CGImageSourceCreateWithURL(url as CFURL, nil).flatMap(downsample)
    }

    private static func downsample(_ source: CGImageSource) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 320,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

extension FrameGrid {
    /// The picture stretched to the grid, the way a video frame is: both sides of a comparison see the same shape.
    static func make(at url: URL) -> FrameGrid? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        return make(from: image)
    }

    static func make(from image: CGImage) -> FrameGrid? {
        var cells = [UInt8](repeating: 0, count: columns * rows)
        let drawn = cells.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: columns, height: rows, bitsPerComponent: 8, bytesPerRow: columns,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: columns, height: rows))
            return true
        }
        return drawn ? FrameGrid(cells: cells) : nil
    }
}
