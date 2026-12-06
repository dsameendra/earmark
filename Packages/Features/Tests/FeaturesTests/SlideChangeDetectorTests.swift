import Foundation
import Testing

@testable import FeatureSupport

/// Synthetic pictures through the detector: no capture, no clock.
@Suite struct SlideChangeDetectorTests {
    // MARK: Pictures

    static func slide(_ blocks: [(x: Int, y: Int, w: Int, h: Int)], background: UInt8 = 225) -> FrameGrid {
        FrameGrid(level: background).drawing { cells in
            for block in blocks { FrameGrid.fill(&cells, x: block.x, y: block.y, width: block.w, height: block.h, level: 40) }
        }
    }

    static let slideA = slide([(2, 2, 30, 14), (4, 22, 20, 8)])
    static let slideB = slide([(30, 18, 30, 14), (6, 4, 16, 6)])
    static let slideC = slide([(10, 10, 40, 16)], background: 90)

    /// Feeds pictures every half second and keeps the times that gave a decision.
    struct Run {
        var detector: SlideChangeDetector
        var clock: TimeInterval = 0
        var captures: [TimeInterval] = []
        var limits: [TimeInterval] = []

        init(_ sensitivity: SlideCaptureSensitivity = .balanced, maximum: Int = 200) {
            detector = SlideChangeDetector(tuning: .tuning(for: sensitivity, maximum: maximum))
        }

        mutating func show(_ grid: FrameGrid, for seconds: TimeInterval) {
            show(for: seconds) { _ in grid }
        }

        mutating func show(for seconds: TimeInterval, _ make: (Int) -> FrameGrid) {
            let frames = Int(seconds * 2)
            for index in 0..<frames {
                switch detector.feed(make(index), at: clock) {
                case .capture: captures.append(clock)
                case .limitReached: limits.append(clock)
                case .none: break
                }
                clock += 0.5
            }
        }
    }

    // MARK: Slides

    @Test func aSlideThatHoldsStillIsCapturedOnceAfterTheSettleTime() {
        var run = Run()
        run.show(Self.slideA, for: 30)
        #expect(run.captures.count == 1)
        #expect((run.captures.first ?? 0) >= 2)
        #expect((run.captures.first ?? 99) <= 3.5)
    }

    @Test func anotherSlideIsCapturedAfterItSettlesAndTheMinimumInterval() {
        var run = Run()
        run.show(Self.slideA, for: 20)
        run.show(Self.slideB, for: 20)
        run.show(Self.slideC, for: 20)
        #expect(run.captures.count == 3)
        #expect(run.captures[1] > 20 && run.captures[1] < 24)
    }

    @Test func aSlideShownBrieflyIsNotCaptured() {
        var run = Run()
        run.show(Self.slideA, for: 20)
        run.show(Self.slideB, for: 1)
        run.show(Self.slideC, for: 20)
        #expect(run.captures.count == 2)
    }

    @Test func aSlideThatComesBeforeTheMinimumIntervalWaitsForIt() {
        var run = Run()
        run.show(Self.slideA, for: 3.5)
        #expect(run.captures.count == 1)
        run.show(Self.slideB, for: 10)
        #expect(run.captures.count == 2)
        #expect((run.captures.last ?? 0) - (run.captures.first ?? 0) >= 6)
    }

    // MARK: Noise

    @Test func aMovingCursorIsIgnored() {
        var run = Run()
        run.show(Self.slideA, for: 10)
        run.show(for: 40) { index in
            Self.slideA.drawing { cells in
                FrameGrid.fill(&cells, x: (index * 3) % 55, y: (index * 5) % 30, width: 2, height: 3, level: 0)
            }
        }
        #expect(run.captures.count == 1)
    }

    @Test func aBlinkingTextCursorOrSmallAnimationIsIgnored() {
        var run = Run(.high)
        run.show(Self.slideA, for: 10)
        run.show(for: 40) { index in
            Self.slideA.drawing { cells in
                if index % 2 == 0 { FrameGrid.fill(&cells, x: 20, y: 30, width: 8, height: 3, level: 255) }
            }
        }
        #expect(run.captures.count == 1)
    }

    @Test func speakerHighlightsInTheCornersAreIgnored() {
        var run = Run()
        run.show(Self.slideA, for: 10)
        run.show(for: 40) { index in
            Self.slideA.drawing { cells in
                let level: UInt8 = index % 3 == 0 ? 255 : 10
                FrameGrid.fill(&cells, x: 52, y: 0, width: 12, height: 9, level: level)
                FrameGrid.fill(&cells, x: 52, y: 27, width: 12, height: 9, level: level)
            }
        }
        #expect(run.captures.count == 1)
    }

    @Test func aGalleryOfMovingTilesBesideASlideIsIgnoredWhereverItSits() {
        var run = Run()
        run.show(Self.slideA, for: 10)
        var seed: UInt64 = 7
        run.show(for: 60) { _ in
            Self.slideA.drawing { cells in
                // A tile in the middle of the picture, outside every corner, changing every frame.
                for row in 12..<24 {
                    for column in 36..<50 {
                        seed = seed &* 6364136223846793005 &+ 1442695040888963407
                        cells[row * FrameGrid.columns + column] = UInt8(truncatingIfNeeded: seed >> 33)
                    }
                }
            }
        }
        #expect(run.captures.count == 1)
    }

    @Test func aGalleryAloneNeverFloodsTheDeck() {
        var run = Run(.high)
        var seed: UInt64 = 99
        run.show(for: 120) { _ in
            FrameGrid(level: 0).drawing { cells in
                for index in cells.indices {
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    cells[index] = UInt8(truncatingIfNeeded: seed >> 33)
                }
            }
        }
        #expect(run.captures.isEmpty)
    }

    @Test func aVideoPlayingOverTheWholeWindowIsNotCaptured() {
        var run = Run(.high)
        run.show(for: 120) { index in
            FrameGrid(level: 30).drawing { cells in FrameGrid.fill(&cells, x: (index * 2) % 40, y: 4, width: 24, height: 28, level: 220) }
        }
        #expect(run.captures.isEmpty)
    }

    // MARK: Duplicates and transitions

    @Test func goingBackToAnEarlierSlideIsNotCapturedAgain() {
        var run = Run()
        run.show(Self.slideA, for: 20)
        run.show(Self.slideB, for: 20)
        run.show(Self.slideA, for: 20)
        #expect(run.captures.count == 2)
    }

    @Test func aSlightlyDifferentRenderingOfTheSameSlideIsADuplicate() {
        var run = Run()
        run.show(Self.slideA, for: 20)
        run.show(Self.slideB, for: 20)
        let nearA = Self.slideA.drawing { FrameGrid.fill(&$0, x: 5, y: 33, width: 12, height: 1, level: 0) }
        run.show(nearA, for: 20)
        #expect(run.captures.count == 2)
    }

    @Test func aFadeBetweenSlidesCapturesOnlyTheNewSlideOnce() {
        var run = Run()
        run.show(Self.slideA, for: 20)
        let from = Self.slideA.cells
        let to = Self.slideB.cells
        run.show(for: 3) { index in
            let mix = Double(index + 1) / 6
            var cells = from
            for position in cells.indices {
                cells[position] = UInt8(Double(from[position]) * (1 - mix) + Double(to[position]) * mix)
            }
            return FrameGrid(cells: cells) ?? Self.slideB
        }
        run.show(Self.slideB, for: 20)
        #expect(run.captures.count == 2)
        #expect((run.captures.last ?? 0) >= 25, "\(run.captures)")
    }

    @Test func aScrolledPageIsCapturedOnlyAtHighSensitivity() {
        let page = Self.slide([(2, 2, 50, 3), (2, 8, 48, 3), (2, 14, 52, 3), (2, 20, 46, 3), (2, 26, 50, 3)])
        let scrolled = Self.slide([(2, 3, 50, 3), (2, 9, 48, 3), (2, 15, 52, 3), (2, 21, 46, 3), (2, 27, 50, 3)])
        var counts: [SlideCaptureSensitivity: Int] = [:]
        for level in SlideCaptureSensitivity.allCases {
            var run = Run(level)
            run.show(page, for: 20)
            run.show(scrolled, for: 20)
            counts[level] = run.captures.count
        }
        #expect(counts[.low] == 1, "\(counts)")
        #expect(counts[.high] == 2)
    }

    // MARK: Limits and pace

    @Test func theLimitPausesCaptureAndSaysSoOnce() {
        var run = Run(.balanced, maximum: 2)
        run.show(Self.slideA, for: 20)
        run.show(Self.slideB, for: 20)
        run.show(Self.slideC, for: 30)
        run.show(Self.slideA.drawing { FrameGrid.fill(&$0, x: 0, y: 0, width: 64, height: 20, level: 10) }, for: 30)
        #expect(run.captures.count == 2)
        #expect(run.limits.count == 1)
        #expect(run.detector.paused)
    }

    @Test func aCaptureThatCouldNotBeSavedIsOfferedAgain() {
        var run = Run()
        run.show(Self.slideA, for: 10)
        #expect(run.captures.count == 1)
        run.detector.rollbackLastCapture()
        #expect(run.detector.captureCount == 0)
        run.show(Self.slideA, for: 3)
        #expect(run.captures.count == 2)
    }

    @Test func deletingACaptureLetsItCarryOn() {
        var run = Run(.balanced, maximum: 1)
        run.show(Self.slideA, for: 20)
        run.show(Self.slideB, for: 20)
        #expect(run.captures.count == 1)
        run.detector.setCount(0)
        run.show(Self.slideB, for: 10)
        #expect(run.captures.count == 2)
        #expect(!run.detector.paused)
    }

    @Test func aBurstOfDifferentViewsSlowsDown() {
        var run = Run(.high)
        for index in 0..<30 {
            let shade: UInt8 = index % 2 == 0 ? 20 : 170
            let grid = Self.slide([(index % 20, (index * 3) % 15, 36, 18)], background: shade)
            run.show(grid, for: 5)
        }
        #expect(run.captures.count < 25)
        #expect(!run.captures.isEmpty)
    }

    @Test func slidesAlreadyInTheDeckAreNotCapturedAgain() {
        var detector = SlideChangeDetector(tuning: .tuning(for: .balanced), existingCount: 1, existing: [Self.slideA])
        var captured = 0
        var clock = 0.0
        for _ in 0..<60 {
            if detector.feed(Self.slideA, at: clock) == .capture { captured += 1 }
            clock += 0.5
        }
        #expect(captured == 0)
        #expect(detector.captureCount == 1)
    }

    @Test func aFrameOfTheWrongSizeIsRefused() {
        #expect(FrameGrid(cells: [1, 2, 3]) == nil)
        #expect(FrameGrid(cells: Array(repeating: 0, count: FrameGrid.columns * FrameGrid.rows)) != nil)
    }
}
