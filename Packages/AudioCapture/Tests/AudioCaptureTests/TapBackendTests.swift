import AppCore
import AudioToolbox
import Foundation
import Testing

@testable import AudioCapture

private let zoom = SystemAudioTarget.app(bundleID: "us.zoom.xos")

private func sink() -> AudioRenderSink { AudioRenderSink(ringCapacity: 4_096) }

private func features(_ flags: CaptureFeatures.Flag...) -> CaptureFeatures { CaptureFeatures(enabled: Set(flags)) }

@Suite struct TapBackendTests {
    @Test func anAppThatIsNotOpenIsWaitedForWithoutAnyTap() async throws {
        let hardware = FakeTapHardware()
        let backend = ProcessTapBackend(target: zoom, features: .off, hardware: hardware)
        let format = try await backend.start(deviceUID: nil, sink: sink())
        #expect(format.isWaiting)
        #expect(hardware.snapshot.log.isEmpty)
        #expect(!backend.hasProcesses)
        #expect(!backend.needsRebuild())
        hardware.setMembers([3])
        #expect(backend.needsRebuild())
        await backend.stop()
        #expect(hardware.snapshot.observers.isEmpty)
    }

    @Test func aTapNamesOnlyTheChosenProcessesAndIsTornDownInOrder() async throws {
        let hardware = FakeTapHardware(members: [3, 4])
        let backend = ProcessTapBackend(target: zoom, features: .off, hardware: hardware)
        _ = try await backend.start(deviceUID: nil, sink: sink())
        let spec = try #require(hardware.snapshot.specs.first)
        #expect(spec.processes == [3, 4])
        #expect(!spec.isExclusive)
        #expect(spec.excludedBundleIDs.isEmpty)
        await backend.stop()
        let order: [String] = ["createTap", "createAggregate", "startIO", "stopIO", "destroyAggregate", "destroyTap"]
        #expect(hardware.snapshot.log == order)
        #expect(hardware.snapshot.observers.isEmpty)
    }

    @Test func allExceptIsAnExclusiveTapWithBundleIDsAndProcesses() async throws {
        let hardware = FakeTapHardware(members: [1, 9])
        let backend = ProcessTapBackend(target: .allExcept(bundleIDs: ["com.spotify.client"]), features: .off, hardware: hardware)
        _ = try await backend.start(deviceUID: nil, sink: sink())
        let spec = try #require(hardware.snapshot.specs.first)
        #expect(spec.isExclusive)
        #expect(spec.processes == [1, 9])
        #expect(spec.excludedBundleIDs == ["com.spotify.client"])
        // One that left changes nothing; one to leave out that appeared does.
        hardware.setMembers([1])
        #expect(!backend.needsRebuild())
        hardware.setMembers([1, 12])
        #expect(backend.needsRebuild())
        #expect(await backend.updateInPlace() == false)
        await backend.stop()
    }

    @Test func withB07TheRateComesFromTheAggregateAndWithoutItFromTheTap() async throws {
        let hardware = FakeTapHardware(members: [3])
        hardware.change { $0.aggregateRate = 24_000 }
        let on = ProcessTapBackend(target: zoom, features: features(.b07AggregateRate), hardware: hardware)
        #expect(try await on.start(deviceUID: nil, sink: sink()).sampleRate == 24_000)
        await on.stop()
        let off = ProcessTapBackend(target: zoom, features: .off, hardware: hardware)
        #expect(try await off.start(deviceUID: nil, sink: sink()).sampleRate == 48_000)
        await off.stop()
    }

    @Test func withTheFlagsOffAutoStartIsOnEveryBufferIsReadAndRatesAreNotWatched() async throws {
        let hardware = FakeTapHardware(members: [3])
        hardware.change {
            $0.deviceLayout = [1]
            $0.aggregateLayout = [1, 2]
        }
        let backend = ProcessTapBackend(target: zoom, features: .off, hardware: hardware)
        _ = try await backend.start(deviceUID: nil, sink: sink())
        #expect(hardware.snapshot.autoStarts == [true])
        #expect(hardware.snapshot.buffers == [nil])
        let watched = hardware.snapshot.observers.values.map(\.notice)
        #expect(Set(watched) == [.processList, .serviceRestarted, .defaultOutput])
        await backend.stop()
    }

    @Test func b10TurnsAutoStartOff() async throws {
        let hardware = FakeTapHardware(members: [3])
        let backend = ProcessTapBackend(target: zoom, features: features(.b10NoAutoStart), hardware: hardware)
        _ = try await backend.start(deviceUID: nil, sink: sink())
        #expect(hardware.snapshot.autoStarts == [false])
        await backend.stop()
    }

    @Test func b06ReadsOnlyTheTapsBuffers() async throws {
        let hardware = FakeTapHardware(members: [3])
        hardware.change {
            $0.deviceLayout = [1]
            $0.aggregateLayout = [1, 2]
        }
        let backend = ProcessTapBackend(target: zoom, features: features(.b06TapBuffersOnly), hardware: hardware)
        _ = try await backend.start(deviceUID: nil, sink: sink())
        #expect(hardware.snapshot.buffers == [TapBuffers(range: 1..<2, total: 2)])
        await backend.stop()
    }

    // Stereo headset beside the stereo tap: the channel counts alone cannot say which is which.
    @Test func b06TellsASymmetricLayoutApartByTheStreamsTerminalTypes() async throws {
        let hardware = FakeTapHardware(members: [3])
        let microphone = kAudioStreamTerminalTypeHeadsetMicrophone
        hardware.change {
            $0.deviceLayout = [2]
            $0.deviceTerminals = [microphone]
            $0.aggregateLayout = [2, 2]
            $0.aggregateTerminals = [microphone, 0]
        }
        let backend = ProcessTapBackend(target: zoom, features: features(.b06TapBuffersOnly), hardware: hardware)
        _ = try await backend.start(deviceUID: nil, sink: sink())
        #expect(hardware.snapshot.buffers == [TapBuffers(range: 1..<2, total: 2)])
        #expect(hardware.snapshot.aggregateOutputs == ["speakers"])
        await backend.stop()
    }

    @Test func b06LeavesTheDeviceOutWhenTheTapCannotBeIdentified() async throws {
        let hardware = FakeTapHardware(members: [3])
        hardware.change {
            $0.deviceLayout = [2]
            $0.aggregateLayout = [2, 2]
        }
        let backend = ProcessTapBackend(target: zoom, features: features(.b06TapBuffersOnly), hardware: hardware)
        _ = try await backend.start(deviceUID: nil, sink: sink())
        #expect(hardware.snapshot.aggregateOutputs == ["speakers", nil])
        #expect(hardware.snapshot.buffers == [nil])
        let order: [String] = ["createTap", "createAggregate", "destroyAggregate", "createAggregate", "startIO"]
        #expect(hardware.snapshot.log == order)
        await backend.stop()
        #expect(hardware.snapshot.log.filter { $0 == "destroyAggregate" }.count == 2)
    }

    @Test func b07RebuildsOnlyWhenTheRateOrLayoutReallyChanged() async throws {
        let hardware = FakeTapHardware(members: [3])
        let backend = ProcessTapBackend(target: zoom, features: features(.b07AggregateRate), hardware: hardware)
        var events = backend.events.makeAsyncIterator()
        _ = try await backend.start(deviceUID: nil, sink: sink())
        hardware.fire(.format(device: 55))  // unchanged
        hardware.fire(.processList)
        #expect(await events.next() == .processesChanged)
        hardware.change { $0.aggregateRate = 16_000 }
        hardware.fire(.format(device: 55))
        #expect(await events.next() == .configurationChanged)
        await backend.stop()
    }

    @Test func anUpdateIsReadBackAndOneThatDidNothingFails() async throws {
        let hardware = FakeTapHardware(members: [3])
        let backend = ProcessTapBackend(target: zoom, features: .off, hardware: hardware)
        _ = try await backend.start(deviceUID: nil, sink: sink())
        hardware.setMembers([3, 4])
        hardware.change { $0.appliesUpdate = false }
        #expect(await backend.updateInPlace() == false)
        #expect(backend.needsRebuild())
        hardware.change { $0.appliesUpdate = true }
        #expect(await backend.updateInPlace())
        #expect(!backend.needsRebuild())
        #expect(hardware.snapshot.specs.count == 1)
        await backend.stop()
    }

    @Test func aTapThatCannotBeBuiltLeavesNothingBehind() async {
        let hardware = FakeTapHardware(members: [3])
        hardware.change { $0.failCreateTap = true }
        let backend = ProcessTapBackend(target: zoom, features: .off, hardware: hardware)
        await #expect(throws: AppError.deviceUnavailable) { _ = try await backend.start(deviceUID: nil, sink: sink()) }
        #expect(hardware.snapshot.observers.isEmpty)
        #expect(hardware.snapshot.running.isEmpty)
    }
}

@Suite struct TapLayoutTests {
    @Test func theTapIsFoundOnlyWhenOneArrangementFits() {
        func found(_ aggregate: [Int], _ device: [Int], _ tapChannels: Int) -> TapBuffers? {
            TapLayout.tapBuffers(
                aggregate: aggregate.map { TapStream(channels: $0) }, device: device.map { TapStream(channels: $0) },
                tapChannels: tapChannels)
        }
        #expect(found([1, 2], [1], 2) == TapBuffers(range: 1..<2, total: 2))
        #expect(found([2, 1], [1], 2) == TapBuffers(range: 0..<1, total: 2))
        #expect(found([2, 1, 1], [2], 2) == TapBuffers(range: 1..<3, total: 3))
        // A stereo device beside a stereo tap, or a mono one beside a mono tap, cannot be told apart.
        #expect(found([2, 2], [2], 2) == nil)
        #expect(found([1, 1], [1], 1) == nil)
        // No device input, or a layout that does not add up.
        #expect(found([2], [], 2) == nil)
        #expect(found([1, 4], [1], 2) == nil)
        #expect(found([], [1], 2) == nil)
        // The stream left over is a microphone's, so it is not the tap whatever its channels.
        let microphone = TapStream(channels: 2, terminal: kAudioStreamTerminalTypeMicrophone)
        let line = TapStream(channels: 2)
        #expect(TapLayout.tapBuffers(aggregate: [line, microphone], device: [line], tapChannels: 2) == nil)
    }

    @Test func theSinkReadsTheChosenBuffersAndNothingWhenTheListIsNotAsExpected() {
        var microphone: [Float] = [1, 1]
        var tapped: [Float] = [0.5, 0.5]
        let sink = AudioRenderSink(ringCapacity: 64)
        microphone.withUnsafeMutableBytes { first in
            tapped.withUnsafeMutableBytes { second in
                let list = AudioBufferList.allocate(maximumBuffers: 2)
                defer { free(list.unsafeMutablePointer) }
                list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: first.baseAddress)
                list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: second.baseAddress)
                let pointer = UnsafePointer(list.unsafeMutablePointer)
                sink.deliver(audioBufferList: pointer, hostTime: 0, only: TapBuffers(range: 1..<2, total: 2))
                sink.deliver(audioBufferList: pointer, hostTime: 0, only: TapBuffers(range: 2..<3, total: 3))
            }
        }
        #expect(sink.ring.read(maxCount: 8) == [0.5, 0.5])
    }
}

@Suite struct AllExceptTargetTests {
    private let spotify = CapturedApp(bundleID: "com.spotify.client", name: "Spotify")

    @Test func exclusionNeedsItsFlagAndNeverFallsBackToScreenCapture() throws {
        let on = CaptureFeatures(enabled: [.allExcept])
        let target = try SystemAudioTarget(.allExcept([spotify]), features: on)
        #expect(target == .allExcept(bundleIDs: ["com.spotify.client"]))
        #expect(SystemAudioSource.defaultBackends(for: target).map(\.name) == ["processTap"])
        #expect(throws: AppError.self) { try SystemAudioTarget(.allExcept([spotify]), features: .off) }
        #expect(try SystemAudioTarget(.allExcept([]), features: on) == .system)
    }
}
