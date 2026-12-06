import AppCore
import Foundation
import Testing

@testable import AudioCapture

@Suite struct TapReconcilerTests {
    @Test func changesAreCollectedUntilTheySettle() {
        var reconciler = TapReconciler()
        #expect(reconciler.deadline == nil)
        reconciler.changed(at: .zero)
        reconciler.changed(at: .milliseconds(200))
        let answer1 = reconciler.take(at: .milliseconds(400))
        #expect(!answer1)
        let answer2 = reconciler.take(at: .milliseconds(500))
        #expect(answer2)
        let answer3 = reconciler.take(at: .seconds(9))
        #expect(!answer3)
    }

    @Test func aStreamOfChangesCannotPostponeForEver() {
        var reconciler = TapReconciler()
        for step in 0..<20 { reconciler.changed(at: .milliseconds(100 * step)) }
        let answer4 = reconciler.take(at: .seconds(2))
        #expect(answer4)
    }

    @Test func aChangeInsideTheMinimumIntervalWaitsAndIsNotDropped() {
        var reconciler = TapReconciler()
        reconciler.rebuilt(at: .seconds(10))
        reconciler.changed(at: .seconds(10))
        let answer5 = reconciler.take(at: .seconds(11))
        #expect(!answer5)
        let answer6 = reconciler.take(at: .seconds(12))
        #expect(answer6)
    }

    @Test func rebuildsAreBoundedWithinAWindow() {
        var reconciler = TapReconciler()
        reconciler.perWindow = 3
        for second in [0, 10, 20] { reconciler.rebuilt(at: .seconds(second)) }
        reconciler.changed(at: .seconds(30))
        let answer7 = reconciler.take(at: .seconds(59))
        #expect(!answer7)
        let answer8 = reconciler.take(at: .seconds(60))
        #expect(answer8)
    }
}

@Suite struct TapHealthMonitorTests {
    private func run(
        _ monitor: inout TapHealthMonitor, _ sample: TapHealthMonitor.Sample, from: Int, through: Int
    ) -> (changes: [AudioSourceHealth], rebuilds: [Int]) {
        var changes: [AudioSourceHealth] = []
        var rebuilds: [Int] = []
        for second in from...through {
            let verdict = monitor.step(sample, at: .seconds(second))
            if let change = verdict.change { changes.append(change) }
            if verdict.rebuild { rebuilds.append(second) }
        }
        return (changes, rebuilds)
    }

    @Test func noChosenAppIsWaiting() {
        var monitor = TapHealthMonitor()
        let result = run(&monitor, .init(hasProcesses: false), from: 0, through: 120)
        #expect(result.changes == [.waitingForApp])
        #expect(result.rebuilds.isEmpty)
        let answer9 = monitor.step(.init(), at: .seconds(121))
        #expect(answer9.change == .quiet)
    }

    @Test func anAppWithNothingPlayingIsQuietAndNeverRebuilt() {
        var monitor = TapHealthMonitor()
        let result = run(&monitor, .init(), from: 0, through: 300)
        #expect(result.changes == [.quiet])
        #expect(result.rebuilds.isEmpty)
    }

    @Test func soundIsReceivingAndSilenceAfterItIsQuiet() {
        var monitor = TapHealthMonitor()
        let answer10 = monitor.step(.init(sawSignal: true, sawCallbacks: true), at: .zero)
        #expect(answer10.change == .running)
        let result = run(&monitor, .init(sawCallbacks: true), from: 1, through: 20)
        #expect(result.changes == [.quiet])
        #expect(result.rebuilds.isEmpty)
    }

    @Test func zerosWhilePlayingRebuildOnceThenSuspectPermission() {
        var monitor = TapHealthMonitor()
        let result = run(&monitor, .init(outputRunning: true, sawCallbacks: true), from: 0, through: 120)
        #expect(result.rebuilds == [10])
        #expect(result.changes == [.quiet, .permissionSuspected])
    }

    @Test func zerosAfterAudioNeverSuspectPermission() {
        var monitor = TapHealthMonitor()
        _ = monitor.step(.init(sawSignal: true, sawCallbacks: true), at: .zero)
        let result = run(&monitor, .init(outputRunning: true, sawCallbacks: true), from: 1, through: 120)
        #expect(result.rebuilds.count == 1)
        #expect(result.changes == [.quiet])
    }

    @Test func quittingTheAppAllowsAFreshTapForZerosAgainButSoundHeardOnceIsRemembered() {
        var monitor = TapHealthMonitor()
        _ = monitor.step(.init(sawSignal: true, sawCallbacks: true), at: .zero)
        let playing = TapHealthMonitor.Sample(outputRunning: true, sawCallbacks: true)
        let first = run(&monitor, playing, from: 1, through: 40)
        #expect(first.rebuilds.count == 1)
        _ = monitor.step(.init(hasProcesses: false), at: .seconds(41))
        let second = run(&monitor, playing, from: 80, through: 200)
        #expect(second.rebuilds.count == 1)
        #expect(!second.changes.contains(.permissionSuspected))
    }

    @Test func missingCallbacksWhilePlayingIsReconnectingWithBoundedRebuilds() {
        var monitor = TapHealthMonitor()
        let result = run(&monitor, .init(outputRunning: true), from: 0, through: 65)
        #expect(result.changes.contains(.reconnecting))
        #expect(result.rebuilds == [5, 35, 65])
    }

    @Test func aDenialMacOSReportsIsSaidAtOnce() {
        var monitor = TapHealthMonitor()
        let answer11 = monitor.step(.init(denied: true), at: .zero)
        #expect(answer11.change == .permissionSuspected)
    }
}

@Suite(.timeLimit(.minutes(1))) struct FollowingSourceTests {
    private let clock = ManualClock()

    private func source(
        _ target: SystemAudioTarget, _ hardware: FakeTapHardware, features: CaptureFeatures = .off
    ) -> SystemAudioSource {
        let clock = clock
        return SystemAudioSource(
            target: target, configuration: testConfiguration(), permissions: nil,
            backends: [ProcessTapBackend(target: target, features: features, hardware: hardware)],
            restartDelays: [.milliseconds(5)], stablePeriod: .seconds(30), features: features,
            monitoring: SystemAudioMonitoring(interval: .milliseconds(2), now: { clock.now }), onAudio: nil)
    }

    private let zoom = SystemAudioTarget.app(bundleID: "us.zoom.xos")

    private func until(_ condition: () -> Bool) async -> Bool {
        await eventually({ clock.advance(.milliseconds(500)) }, condition)
    }

    @Test func armedBeforeTheAppOpensThenFollowsItThroughARelaunch() async throws {
        let hardware = FakeTapHardware()
        let source = source(zoom, hardware)
        let health = Recorder(source.health)
        let chunks = Recorder(try await source.start())
        #expect(await until { health.values.contains(.waitingForApp) })
        #expect(hardware.tapsCreated == 0)

        hardware.setMembers([3])
        #expect(await until { hardware.tapsCreated == 1 })
        hardware.push(0.5)
        let received = await until { health.values.last == .running && !chunks.values.isEmpty }
        #expect(received)

        hardware.setMembers([])  // the app quit
        let waitingAgain = await until { health.values.last == .waitingForApp && hardware.snapshot.running.isEmpty }
        #expect(waitingAgain)
        #expect(hardware.snapshot.taps.isEmpty)
        #expect(hardware.tapsCreated == 1)

        hardware.setMembers([8, 9])  // and came back with a helper
        #expect(await until { hardware.tapsCreated == 2 })
        #expect(hardware.snapshot.specs.last?.processes == [8, 9])
        #expect(hardware.snapshot.specs.allSatisfy { !$0.isExclusive })
        #expect(hardware.snapshot.mostRunning == 1)
        await source.stop()
        #expect(hardware.snapshot.taps.isEmpty)
        #expect(hardware.snapshot.running.isEmpty)
    }

    @Test func aListChangeThatDoesNotConcernTheAppRebuildsNothing() async throws {
        let hardware = FakeTapHardware(members: [3])
        let source = source(zoom, hardware)
        _ = try await source.start()
        hardware.fire(.processList)
        _ = await until { clock.now > .seconds(10) }
        #expect(hardware.tapsCreated == 1)
        await source.stop()
    }

    @Test func aNewHelperUpdatesTheRunningTapInPlaceOnlyAfterItDelivered() async throws {
        let hardware = FakeTapHardware(members: [3])
        let source = source(zoom, hardware, features: CaptureFeatures(enabled: [.liveRetargeting]))
        let health = Recorder(source.health)
        _ = try await source.start()
        hardware.setMembers([3, 4])
        #expect(await until { hardware.tapsCreated == 2 })  // nothing delivered yet: rebuilt
        #expect(!hardware.snapshot.log.contains("updateTap"))
        hardware.push(0.5)
        #expect(await until { health.values.last == .running })
        hardware.setMembers([3, 4, 5])
        #expect(await until { hardware.snapshot.taps.values.first == [3, 4, 5] })
        #expect(hardware.tapsCreated == 2)
        // A refused update falls back to a rebuild.
        hardware.change { $0.acceptsUpdate = false }
        hardware.push(0.5)
        #expect(await until { health.values.last == .running })
        hardware.setMembers([3, 4, 5, 6])
        #expect(await until { hardware.tapsCreated == 3 })
        await source.stop()
    }

    @Test func withTheFlagOffAChangeAlwaysRebuilds() async throws {
        let hardware = FakeTapHardware(members: [3])
        let source = source(zoom, hardware)
        let health = Recorder(source.health)
        _ = try await source.start()
        hardware.push(0.5)
        #expect(await until { health.values.last == .running })
        hardware.setMembers([3, 4])
        #expect(await until { hardware.tapsCreated == 2 })
        #expect(!hardware.snapshot.log.contains("updateTap"))
        await source.stop()
    }

    @Test func aRebuildThatFailsIsInterruptedAndNeverWidens() async throws {
        let hardware = FakeTapHardware(members: [3])
        let source = source(zoom, hardware)
        let health = Recorder(source.health)
        _ = try await source.start()
        hardware.change { $0.failCreateTap = true }
        hardware.setMembers([3, 4])
        #expect(await until { health.values.contains(.interrupted) })
        hardware.change { $0.failCreateTap = false }
        #expect(await until { hardware.tapsCreated == 2 })
        #expect(hardware.snapshot.specs.allSatisfy { !$0.isExclusive })
        await source.stop()
    }

    @Test func retargetingChangesWhatIsHeardWithoutEndingTheStream() async throws {
        let hardware = FakeTapHardware(members: [3])
        let source = source(zoom, hardware)
        let chunks = Recorder(try await source.start())
        try await source.retarget(to: .allApps)
        #expect(await until { hardware.tapsCreated == 2 })
        #expect(hardware.snapshot.specs.last?.isExclusive == true)
        hardware.push(0.5)
        #expect(await until { !chunks.values.isEmpty })
        await #expect(throws: AppError.self) { try await source.retarget(to: .allExcept([CapturedApp(bundleID: "a", name: "A")])) }
        await source.stop()
    }

    // A burst of output, rate and layout reports is one restart, and a user's retarget does not wait for any limit.
    @Test func aBurstOfDeviceEventsRebuildsOnce() async throws {
        let hardware = FakeTapHardware(members: [3])
        let source = source(zoom, hardware)
        let health = Recorder(source.health)
        _ = try await source.start()
        for _ in 0..<5 { hardware.fire(.defaultOutput) }
        #expect(await until { hardware.tapsCreated == 2 })
        // A later change is seen after whatever was still queued, so a second restart would have shown by now.
        hardware.setMembers([3, 4])
        #expect(await until { hardware.snapshot.specs.last?.processes == [3, 4] })
        #expect(hardware.tapsCreated == 3)
        #expect(!health.values.contains(.interrupted))
        await source.stop()
    }

    @Test func aRetargetIsTakenWhileWaitingToRetryAndIgnoresTheLimits() async throws {
        let hardware = FakeTapHardware(members: [3])
        var monitoring = SystemAudioMonitoring(interval: .milliseconds(2), now: { .zero })
        monitoring.reconciler.minimumInterval = .seconds(600)
        let second = SystemAudioSource(
            target: zoom, configuration: testConfiguration(), permissions: nil,
            backends: [ProcessTapBackend(target: zoom, features: .off, hardware: hardware)],
            restartDelays: [.seconds(600)], stablePeriod: .seconds(30), features: .off, monitoring: monitoring,
            retriesFailedStart: true, onAudio: nil)
        let states = Recorder(second.health)
        hardware.change { $0.failCreateTap = true }
        _ = try await second.start()
        #expect(await states.wait { $0.contains(.interrupted) })
        hardware.change { $0.failCreateTap = false }
        try await second.retarget(to: .allApps)
        #expect(await states.wait { $0.contains(.running) })
        #expect(hardware.snapshot.specs.last?.isExclusive == true)
        // And again straight away, though following the processes may not rebuild for ten minutes.
        try await second.retarget(to: .chosen([CapturedApp(bundleID: "us.zoom.xos", name: "Zoom")]))
        #expect(await eventually { hardware.snapshot.specs.last?.isExclusive == false })
        await second.stop()
    }

    @Test func aStopWhileTheStartIsInFlightLeavesNothingRunning() async throws {
        let hardware = FakeTapHardware(members: [3])
        let hold = DispatchSemaphore(value: 0)
        hardware.change { $0.holdCreateTap = hold }
        let backend = ProcessTapBackend(target: zoom, features: .off, hardware: hardware)
        let source = SystemAudioSource(
            target: zoom, configuration: testConfiguration(), permissions: nil, backends: [backend],
            restartDelays: [.milliseconds(1)], stablePeriod: .seconds(30), features: .off,
            monitoring: SystemAudioMonitoring(interval: .milliseconds(2), now: { .zero }), retriesFailedStart: true,
            onAudio: nil)
        let health = Recorder(source.health)
        let starting = Task { _ = try await source.start() }
        #expect(await eventually { hardware.snapshot.createTapEntered })
        await source.stop()
        hold.signal()
        await #expect(throws: AppError.cancelled) { try await starting.value }
        #expect(hardware.snapshot.running.isEmpty)
        #expect(hardware.snapshot.taps.isEmpty)
        #expect(hardware.snapshot.observers.isEmpty)
        #expect(!health.values.contains(.interrupted))
    }
}
