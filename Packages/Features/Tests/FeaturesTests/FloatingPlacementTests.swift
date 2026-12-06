import FeatureSupport
import Foundation
import Testing

@Suite struct FloatingPlacementTests {
    private let size = CGSize(width: 280, height: 220)
    private let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)

    private func store() -> (FloatingPlacementStore, () -> Void) {
        let name = "FloatingPlacementTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        return (FloatingPlacementStore(defaults: defaults), { defaults.removePersistentDomain(forName: name) })
    }

    private let main = PlacementScreen(
        id: "main", frame: CGRect(x: 0, y: 0, width: 1440, height: 900), visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875))
    private let side = PlacementScreen(
        id: "side", frame: CGRect(x: 1440, y: -200, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 1440, y: -200, width: 2560, height: 1415))

    @Test func theDefaultIsTopRightInsideTheVisibleArea() {
        let origin = FloatingPlacement.defaultOrigin(size: size, visible: visible)
        #expect(origin == CGPoint(x: 1440 - 280 - 16, y: 875 - 220 - 16))
    }

    @Test func clampKeepsThePanelFullyVisible() {
        #expect(FloatingPlacement.clamp(CGPoint(x: -50, y: -50), size: size, visible: visible) == .zero)
        #expect(
            FloatingPlacement.clamp(CGPoint(x: 5000, y: 5000), size: size, visible: visible)
                == CGPoint(x: 1160, y: 655))
    }

    @Test func aPanelLargerThanTheAreaIsPinnedToTheTopLeft() {
        let tiny = CGRect(x: 0, y: 0, width: 200, height: 100)
        let origin = FloatingPlacement.clamp(CGPoint(x: 80, y: 80), size: size, visible: tiny)
        #expect(origin.x == 0)
        #expect(origin.y == tiny.maxY - size.height)
    }

    @Test func snapPullsToACornerWithinFourteenPoints() {
        let snap = FloatingPlacement.snap(CGPoint(x: 25, y: 640), size: size, visible: visible)
        #expect(snap.left && snap.top && snap.isSnapped)
        #expect(snap.origin == CGPoint(x: 16, y: 875 - 220 - 16))
        let far = FloatingPlacement.snap(CGPoint(x: 60, y: 300), size: size, visible: visible)
        #expect(!far.isSnapped && far.origin == CGPoint(x: 60, y: 300))
    }

    @Test func theEdgeMiddlesSnapOnlyWhileTheOtherAxisIsOnAnEdge() {
        let midX = visible.midX - size.width / 2
        let top = FloatingPlacement.snap(CGPoint(x: midX + 5, y: 640), size: size, visible: visible)
        #expect(top.top && top.centeredX && top.origin.x == midX)
        let inside = FloatingPlacement.snap(CGPoint(x: midX + 5, y: 300), size: size, visible: visible)
        #expect(!inside.isSnapped)
        let rightMiddle = FloatingPlacement.snap(
            CGPoint(x: 1440 - 280 - 20, y: visible.midY - 110 + 4), size: size, visible: visible)
        #expect(rightMiddle.right && rightMiddle.centeredY)
    }

    @Test func eachSnapPlaceHasItsOwnName() {
        let a = FloatingPlacement.snap(CGPoint(x: 20, y: 640), size: size, visible: visible)
        let b = FloatingPlacement.snap(CGPoint(x: 1150, y: 640), size: size, visible: visible)
        #expect(a.place != b.place && !a.place.isEmpty)
    }

    @Test func theDisplayHoldingMostOfThePanelWinsAndAnOffscreenPanelGoesToTheNearest() {
        let straddling = CGRect(x: 1400, y: 100, width: 280, height: 220)
        #expect(FloatingPlacement.screen(for: straddling, in: [main, side])?.id == "side")
        let lost = CGRect(x: -3000, y: 100, width: 280, height: 220)
        #expect(FloatingPlacement.screen(for: lost, in: [main, side])?.id == "main")
        #expect(FloatingPlacement.screen(for: lost, in: []) == nil)
    }

    @Test func positionsAreRememberedPerDisplayAsOffsets() {
        let (store, cleanup) = store()
        defer { cleanup() }
        store.save(origin: CGPoint(x: 1500, y: 100), on: side)
        store.save(origin: CGPoint(x: 40, y: 60), on: main)
        #expect(store.offset(for: "side") == CGPoint(x: 60, y: 300))
        #expect(store.offset(for: "main") == CGPoint(x: 40, y: 60))
        #expect(store.lastDisplay == "main")
        store.forget("main")
        #expect(store.offset(for: "main") == nil)
        #expect(store.offset(for: "side") != nil)
    }

    @Test func resolveUsesTheRememberedDisplayAndPosition() {
        let (store, cleanup) = store()
        defer { cleanup() }
        store.save(origin: CGPoint(x: 1500, y: 100), on: side)
        let spot = FloatingPlacement.resolve(size: size, screens: [main, side], store: store)
        #expect(spot?.screenID == "side" && spot?.origin == CGPoint(x: 1500, y: 100))
    }

    @Test func aDisconnectedDisplayReturnsThePanelToTheMainDisplay() {
        let (store, cleanup) = store()
        defer { cleanup() }
        store.save(origin: CGPoint(x: 1500, y: 100), on: side)
        let spot = FloatingPlacement.resolve(size: size, screens: [main], store: store)
        #expect(spot?.screenID == "main")
        #expect(spot?.origin == FloatingPlacement.defaultOrigin(size: size, visible: main.visibleFrame))
    }

    @Test func aSmallerDisplayPullsARememberedPositionBackInside() {
        let (store, cleanup) = store()
        defer { cleanup() }
        store.save(origin: CGPoint(x: 3700, y: 1000), on: side)
        let smaller = PlacementScreen(
            id: "side", frame: CGRect(x: 1440, y: -200, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 1440, y: -200, width: 1920, height: 1055))
        let spot = FloatingPlacement.resolve(size: size, screens: [main, smaller], store: store)
        #expect(spot?.origin == CGPoint(x: 1440 + 1920 - 280, y: -200 + 1055 - 220))
    }

    @Test func reconcileMovesOnlyWhatIsNoLongerVisible() {
        let (store, cleanup) = store()
        defer { cleanup() }
        let fine = CGRect(origin: CGPoint(x: 300, y: 300), size: size)
        #expect(FloatingPlacement.reconcile(frame: fine, screens: [main, side], store: store) == fine.origin)
        let hanging = CGRect(origin: CGPoint(x: 1300, y: 800), size: size)
        #expect(
            FloatingPlacement.reconcile(frame: hanging, screens: [main], store: store) == CGPoint(x: 1160, y: 655))
        let gone = CGRect(origin: CGPoint(x: 2000, y: 300), size: size)
        #expect(
            FloatingPlacement.reconcile(frame: gone, screens: [main], store: store)
                == FloatingPlacement.defaultOrigin(size: size, visible: main.visibleFrame))
        #expect(FloatingPlacement.reconcile(frame: gone, screens: [], store: store) == nil)
    }

    @Test func keyboardMovesSixteenPointsAndStaysInside() {
        let start = CGPoint(x: 100, y: 100)
        #expect(FloatingPlacement.nudged(start, .left, size: size, visible: visible) == CGPoint(x: 84, y: 100))
        #expect(FloatingPlacement.nudged(start, .up, size: size, visible: visible) == CGPoint(x: 100, y: 116))
        #expect(FloatingPlacement.nudged(.zero, .left, size: size, visible: visible) == .zero)
    }
}
