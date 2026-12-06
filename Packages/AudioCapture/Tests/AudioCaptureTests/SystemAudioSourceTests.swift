import AppCore
import AudioToolbox
import Foundation
import Synchronization
import Testing

@testable import AudioCapture

@Suite(.timeLimit(.minutes(1))) struct SystemAudioSourceTests {
    // AUD-AC-07
    @Test func usesFirstBackendThatStarts() async throws {
        let tap = ScriptedCaptureBackend(sampleRate: 48_000)
        let sck = ScriptedCaptureBackend(sampleRate: 48_000)
        let source = SystemAudioSource(target: .app(bundleID: "us.zoom.xos"), configuration: testConfiguration(), backends: [tap, sck])
        #expect(source.tag == .app(bundleID: "us.zoom.xos"))
        let chunks = Recorder(try await source.start())
        tap.push(sine(count: 9_600, rate: 48_000))
        #expect(await chunks.wait { $0.count >= 1 })
        #expect(chunks.values[0].source == .app(bundleID: "us.zoom.xos"))
        #expect(source.activeBackendName == "scripted")
        #expect(sck.snapshot.startCount == 0)
        await source.stop()
    }

    @Test func fallsBackToSecondBackendWhenTapCannotBeCreated() async throws {
        let tap = ScriptedCaptureBackend()
        tap.failNextStart(with: .deviceUnavailable)
        let sck = ScriptedCaptureBackend()
        let source = SystemAudioSource(target: .system, configuration: testConfiguration(), backends: [tap, sck])
        let chunks = Recorder(try await source.start())
        #expect(tap.snapshot.startCount == 0)
        #expect(sck.snapshot.startCount == 1)
        sck.push(sine(count: 3_200, rate: 16_000))
        #expect(await chunks.wait { $0.count >= 2 })
        #expect(chunks.values[0].source == .system)
        await source.stop()
    }

    @Test func oneAppNeverFallsBackToScreenCapture() {
        let app = SystemAudioSource.defaultBackends(for: .app(bundleID: "us.zoom.xos"))
        #expect(app.map(\.name) == ["processTap"])
        let all = SystemAudioSource.defaultBackends(for: .system)
        #expect(all.map(\.name) == ["processTap", "screenCaptureKit"])
    }

    /// A fallback that would need a permission nobody granted is skipped, and the first error is the one reported.
    @Test func unavailableFallbackIsSkippedAndTheRealErrorSurfaces() async {
        let tap = ScriptedCaptureBackend()
        tap.failNextStart(with: .other("the real reason"))
        let source = SystemAudioSource(
            target: .system, configuration: testConfiguration(), backends: [tap, UnavailableBackend()])
        await #expect(throws: AppError.other("the real reason")) { try await source.start() }
    }

    @Test func permissionDenialIsNotRetriedOnFallback() async throws {
        let tap = ScriptedCaptureBackend()
        tap.failNextStart(with: .permissionDenied(.systemAudioRecording))
        let sck = ScriptedCaptureBackend()
        let source = SystemAudioSource(target: .system, configuration: testConfiguration(), backends: [tap, sck])
        await #expect(throws: AppError.permissionDenied(.systemAudioRecording)) { try await source.start() }
        #expect(sck.snapshot.startCount == 0)
    }

    @Test func throwsWhenEveryBackendFails() async throws {
        let tap = ScriptedCaptureBackend()
        tap.failNextStart(with: .deviceUnavailable)
        let source = SystemAudioSource(target: .system, configuration: testConfiguration(), backends: [tap])
        await #expect(throws: AppError.deviceUnavailable) { try await source.start() }
    }

    @Test func knownDeniedPermissionFailsFast() async throws {
        let tap = ScriptedCaptureBackend()
        let source = SystemAudioSource(
            target: .system, configuration: testConfiguration(), permissions: StubPermissions(status: .denied), backends: [tap])
        await #expect(throws: AppError.permissionDenied(.systemAudioRecording)) { try await source.start() }
        #expect(tap.snapshot.startCount == 0)
    }

    /// SCR-022: computer audio is never `.silent`; the capture states say what is happening instead.
    @Test func zerosFromComputerAudioAreQuietNotAFault() async throws {
        let tap = ScriptedCaptureBackend()
        let clock = ManualClock()
        let source = SystemAudioSource(
            target: .system, configuration: testConfiguration(silenceWindow: 0.1), permissions: nil, backends: [tap],
            restartDelays: [], stablePeriod: .seconds(30), features: .off,
            monitoring: SystemAudioMonitoring(interval: .milliseconds(2), now: { clock.now }), onAudio: nil)
        let health = Recorder(source.health)
        let errors = Recorder(source.errors)
        _ = try await source.start()
        tap.pushConstant(0, seconds: 0.6)
        #expect(await eventually({ clock.advance(.seconds(1)) }) { health.values.contains(.quiet) })
        #expect(!health.values.contains(.silent))
        #expect(errors.values.isEmpty)
        await source.stop()
    }

    @Test func realAudioIsReportedOnceAndSilenceNever() async throws {
        let reports = Mutex(0)
        let tap = ScriptedCaptureBackend()
        let source = SystemAudioSource(
            target: .system, configuration: testConfiguration(silenceWindow: 0.1), backends: [tap],
            onAudio: { reports.withLock { $0 += 1 } })
        let chunks = Recorder(try await source.start())
        tap.pushConstant(0, seconds: 0.4)
        #expect(await chunks.wait { $0.count >= 4 })
        #expect(reports.withLock { $0 } == 0)
        tap.push(sine(count: 3_200, rate: 16_000))
        tap.push(sine(count: 3_200, rate: 16_000))
        #expect(await chunks.wait { $0.count >= 8 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(reports.withLock { $0 } == 1)
        await source.stop()
    }

    @Test func backendEventRestartsTheBackend() async throws {
        let tap = ScriptedCaptureBackend()
        let source = SystemAudioSource(target: .system, configuration: testConfiguration(), backends: [tap])
        let chunks = Recorder(try await source.start())
        tap.emit(.configurationChanged)  // e.g. the default output device switched
        #expect(await chunks.wait { _ in tap.snapshot.startCount == 2 })
        await source.stop()
    }

    @Test func failedRestartIsRetriedUntilItComesBack() async throws {
        let tap = ScriptedCaptureBackend()
        let source = SystemAudioSource(
            target: .system, configuration: testConfiguration(), backends: [tap], restartDelays: [.milliseconds(5), .milliseconds(5)])
        let chunks = Recorder(try await source.start())
        tap.failNextStart(with: .deviceUnavailable)
        tap.emit(.configurationChanged)
        #expect(await chunks.wait { _ in tap.snapshot.startCount == 2 })
        tap.push(sine(count: 3_200, rate: 16_000))
        #expect(await chunks.wait { $0.count >= 2 })
        await source.stop()
    }

    @Test func restartThatKeepsFailingIsShownAsInterruptedAndKeepsRetrying() async throws {
        let tap = FailsAfterFirstStart()
        let source = SystemAudioSource(
            target: .system, configuration: testConfiguration(), backends: [tap], restartDelays: [.milliseconds(5), .milliseconds(5)])
        let health = Recorder(source.health)
        let errors = Recorder(source.errors)
        let chunks = Recorder(try await source.start())
        tap.emit(.configurationChanged)
        #expect(await health.wait { $0.contains(.interrupted) })
        #expect(await errors.wait { $0.contains(.deviceUnavailable) })
        #expect(await health.wait { _ in tap.attempts > 5 })  // past the listed delays
        #expect(!health.values.contains(.stopped))
        await source.stop()
        let attempts = tap.attempts
        try await Task.sleep(for: .milliseconds(50))
        #expect(tap.attempts == attempts)
        #expect(health.values.last == .stopped)
        _ = chunks
    }

    @Test func anInterruptedCaptureSaysWhenItIsBack() async throws {
        let tap = ScriptedCaptureBackend()
        let source = SystemAudioSource(
            target: .system, configuration: testConfiguration(), backends: [tap], restartDelays: [.milliseconds(5)])
        let health = Recorder(source.health)
        let chunks = Recorder(try await source.start())
        tap.failNextStart(with: .deviceUnavailable)
        tap.emit(.configurationChanged)
        #expect(await health.wait { $0.suffix(2) == [.interrupted, .running] })
        _ = chunks
        await source.stop()
    }

    @Test func aRestartThatSucceedsButFailsAgainSoonStillBacksOff() async throws {
        let tap = ScriptedCaptureBackend()
        let source = SystemAudioSource(
            target: .system, configuration: testConfiguration(), backends: [tap], restartDelays: [.milliseconds(600)])
        let chunks = Recorder(try await source.start())
        tap.emit(.failed(reason: "stream"))
        #expect(await chunks.wait { _ in tap.snapshot.startCount == 2 })
        tap.emit(.failed(reason: "stream"))
        try await Task.sleep(for: .milliseconds(150))
        #expect(tap.snapshot.startCount == 2)
        #expect(await chunks.wait { _ in tap.snapshot.startCount == 3 })
        await source.stop()
    }

    @Test func aRestartNeverStartsABackendThatLostItsPermission() async throws {
        let backend = RevocableBackend()
        let source = SystemAudioSource(
            target: .system, configuration: testConfiguration(), backends: [backend], restartDelays: [.milliseconds(5)])
        let health = Recorder(source.health)
        _ = try await source.start()
        backend.available.withLock { $0 = false }
        backend.emit(.configurationChanged)
        #expect(await health.wait { $0.contains(.interrupted) })
        try await Task.sleep(for: .milliseconds(40))
        #expect(backend.starts.withLock { $0 } == 1)
        backend.available.withLock { $0 = true }
        #expect(await health.wait { $0.last == .running })
        await source.stop()
    }
}

private final class UnavailableBackend: AudioCaptureBackend {
    let name = "unavailable"
    let events = AsyncStream<AudioBackendEvent> { $0.finish() }
    var isAvailable: Bool { false }
    func start(deviceUID: String?, sink: AudioRenderSink) async throws -> CaptureFormat {
        throw AppError.permissionDenied(.screenRecording)
    }
    func stop() async {}
}

/// Stands for the ScreenCaptureKit backend, whose permission can be withdrawn while it runs.
private final class RevocableBackend: AudioCaptureBackend, @unchecked Sendable {
    let name = "revocable"
    let events: AsyncStream<AudioBackendEvent>
    private let continuation: AsyncStream<AudioBackendEvent>.Continuation
    let available = Mutex(true)
    let starts = Mutex(0)
    var isAvailable: Bool { available.withLock { $0 } }
    init() { (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(8)) }
    func emit(_ event: AudioBackendEvent) { continuation.yield(event) }
    func start(deviceUID: String?, sink: AudioRenderSink) async throws -> CaptureFormat {
        starts.withLock { $0 += 1 }
        return CaptureFormat(sampleRate: 16_000)
    }
    func stop() async {}
}

/// Starts once; every later start fails.
private final class FailsAfterFirstStart: AudioCaptureBackend, @unchecked Sendable {
    let name = "flaky"
    let events: AsyncStream<AudioBackendEvent>
    private let continuation: AsyncStream<AudioBackendEvent>.Continuation
    private let count = Mutex(0)
    var attempts: Int { count.withLock { $0 } }
    init() { (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(8)) }
    func emit(_ event: AudioBackendEvent) { continuation.yield(event) }
    func start(deviceUID: String?, sink: AudioRenderSink) async throws -> CaptureFormat {
        let attempt = count.withLock { value -> Int in
            value += 1
            return value
        }
        if attempt > 1 { throw AppError.deviceUnavailable }
        return CaptureFormat(sampleRate: 16_000)
    }
    func stop() async {}
}

/// Fails to start until told otherwise.
private final class FailsUntilAllowed: AudioCaptureBackend, @unchecked Sendable {
    let name = "blocked"
    let events = AsyncStream<AudioBackendEvent> { $0.finish() }
    let allowed = Mutex(false)
    let sinks = Mutex<AudioRenderSink?>(nil)
    func start(deviceUID: String?, sink: AudioRenderSink) async throws -> CaptureFormat {
        guard allowed.withLock({ $0 }) else { throw AppError.deviceUnavailable }
        sinks.withLock { $0 = sink }
        return CaptureFormat(sampleRate: 16_000)
    }
    func stop() async {}
}

@Suite(.timeLimit(.minutes(1))) struct FailedStartTests {
    // B-16: with another source to carry on with, a tap that cannot be built is interrupted, not an error.
    @Test func aCaptureThatCannotStartIsInterruptedAndRetryRecoversIt() async throws {
        let backend = FailsUntilAllowed()
        let source = SystemAudioSource(
            target: .app(bundleID: "us.zoom.xos"), configuration: testConfiguration(), backends: [backend],
            restartDelays: [.seconds(600)], retriesFailedStart: true)
        let health = Recorder(source.health)
        _ = try await source.start()
        #expect(await health.wait { $0.contains(.interrupted) })
        #expect(!health.values.contains(.running))
        backend.allowed.withLock { $0 = true }
        // The automatic wait is ten minutes, so only the retry can bring it back.
        await source.retry()
        #expect(await health.wait { $0.contains(.running) })
        await source.stop()
    }

    @Test func withoutAnotherSourceItStillFails() async {
        let source = SystemAudioSource(
            target: .app(bundleID: "us.zoom.xos"), configuration: testConfiguration(), backends: [FailsUntilAllowed()])
        await #expect(throws: AppError.self) { _ = try await source.start() }
    }
}

@Suite struct RenderSinkTests {
    @Test func downmixesStereoInterleavedToMono() {
        let sink = AudioRenderSink(ringCapacity: 1024)
        let stereo: [Float] = [1, 0, 0.5, 0.5, 0, -1]
        stereo.withUnsafeBufferPointer { sink.deliver(interleaved: $0.baseAddress!, frames: 3, channels: 2, hostTime: 42) }
        #expect(sink.ring.read(maxCount: 10) == [0.5, 0.5, -0.5])
        #expect(sink.firstHostTime == 42)
        #expect(sink.deliveredBlocks == 1)
    }

    @Test func downmixesPlanarAudioBufferList() {
        let sink = AudioRenderSink(ringCapacity: 1024)
        var left: [Float] = [1, 1, 1, 1]
        var right: [Float] = [0, 0, 0, 0]
        left.withUnsafeMutableBytes { l in
            right.withUnsafeMutableBytes { r in
                let list = AudioBufferList.allocate(maximumBuffers: 2)
                defer { free(list.unsafeMutablePointer) }
                list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: l.baseAddress)
                list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 16, mData: r.baseAddress)
                sink.deliver(audioBufferList: UnsafePointer(list.unsafeMutablePointer), hostTime: 0)
            }
        }
        #expect(sink.ring.read(maxCount: 10) == [0.5, 0.5, 0.5, 0.5])
        #expect(sink.firstHostTime == 0)
    }

    @Test func deliverDropsInsteadOfBlockingWhenFull() {
        let sink = AudioRenderSink(ringCapacity: 8)
        let block = [Float](repeating: 1, count: 100)
        block.withUnsafeBufferPointer { sink.deliver(interleaved: $0.baseAddress!, frames: 100, channels: 1, hostTime: 1) }
        #expect(sink.ring.availableToRead == 8)
        #expect(sink.ring.droppedCount == 92)
    }
}

@Suite struct MixerAndHintTests {
    // AUD-AC-15
    @Test func mixerAlignsByHostTimeWithinTwentyMilliseconds() {
        let ticksPerSecond = 1_000_000.0
        let mic = AudioChunk(
            samples: [Float](repeating: 0.25, count: 1600), hostTime: 1_000_000, startSeconds: 5, source: .mic(deviceUID: nil))
        // Remote started 50 ms (800 samples) later by host time, although its own startSeconds says otherwise.
        let remote = AudioChunk(samples: [Float](repeating: 0.5, count: 1600), hostTime: 1_050_000, startSeconds: 0, source: .system)
        let mixed = AudioChunkMixer.mix(mic, remote, ticksPerSecond: ticksPerSecond)
        #expect(mixed.source == .mixed)
        #expect(mixed.samples.count == 2400)
        #expect(mixed.hostTime == 1_000_000 && mixed.startSeconds == 5)
        #expect(mixed.samples[0] == 0.25)  // only the mic
        #expect(mixed.samples[799] == 0.25)
        #expect(mixed.samples[800] == 0.75)  // overlap begins exactly 800 samples in
        #expect(mixed.samples[1599] == 0.75)
        #expect(mixed.samples[1600] == 0.5)  // only the remote
    }

    @Test func mixerHandlesRemoteStartingEarlier() {
        let ticksPerSecond = 1_000.0
        let mic = AudioChunk(samples: [0.5, 0.5], hostTime: 1_100, startSeconds: 1, source: .mic(deviceUID: nil))
        let remote = AudioChunk(samples: [Float](repeating: 0.5, count: 4), hostTime: 1_000, startSeconds: 1, source: .system)
        let mixed = AudioChunkMixer.mix(mic, remote, ticksPerSecond: ticksPerSecond)  // mic is 100 ms = 1600 samples later
        #expect(mixed.samples.count == 1602)
        #expect(mixed.hostTime == 1_000)
        #expect(mixed.samples[0] == 0.5 && mixed.samples[1600] == 0.5)
    }

    @Test func mixerFallsBackToStartSecondsWithoutHostTime() {
        let a = AudioChunk(samples: [1, 1], startSeconds: 0, source: .file)
        let b = AudioChunk(samples: [-0.5], startSeconds: 1.0 / 16_000, source: .file)
        #expect(AudioChunkMixer.mix(a, b).samples == [1, 0.5])
    }

    @Test func mixerClampsToUnitRange() {
        let a = AudioChunk(samples: [0.9], startSeconds: 0, source: .file)
        #expect(AudioChunkMixer.mix(a, a).samples == [1])
    }

    // AUD-AC-12
    @Test func headphoneHintShownOnceOnSpeakers() {
        #expect(CaptureHints.shouldShowHeadphoneHint(capturingMicAndSystem: true, outputLooksLikeHeadphones: false, alreadyShown: false))
        #expect(!CaptureHints.shouldShowHeadphoneHint(capturingMicAndSystem: true, outputLooksLikeHeadphones: true, alreadyShown: false))
        #expect(!CaptureHints.shouldShowHeadphoneHint(capturingMicAndSystem: true, outputLooksLikeHeadphones: false, alreadyShown: true))
        #expect(!CaptureHints.shouldShowHeadphoneHint(capturingMicAndSystem: false, outputLooksLikeHeadphones: false, alreadyShown: false))
    }

    // AUD-AC-13
    @Test func bluetoothDefaultSuggestsBuiltInMic() {
        let all = [TestDevices.airpods, TestDevices.usb, TestDevices.builtIn]
        #expect(CaptureHints.suggestedMicrophone(defaultInput: TestDevices.airpods, devices: all) == TestDevices.builtIn)
        #expect(CaptureHints.suggestedMicrophone(defaultInput: TestDevices.builtIn, devices: all) == nil)
        #expect(CaptureHints.suggestedMicrophone(defaultInput: nil, devices: all) == nil)
    }
}

@Suite struct DeviceProviderTests {
    /// Core Audio device enumeration needs no TCC permission, so this runs in the default suite.
    @Test func realProviderEnumeratesWithoutCrashing() async {
        let provider = AudioDeviceProvider()
        let devices = await provider.devices()
        if let input = await provider.defaultInput() { #expect(devices.contains { $0.id == input.id } && input.isInput) }
        _ = await provider.defaultOutputLooksLikeHeadphones()
    }

    @Test func changesStreamTerminatesWhenCancelled() async {
        let provider = AudioDeviceProvider()
        let task = Task { for await _ in provider.changes() {} }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await task.value  // would hang (time limit) if cancellation did not end the stream
    }
}

/// Opt-in hardware smoke tests: `EARMARK_HW_SMOKE=1 swift test --filter HardwareSmoke`. Needs TCC permission for the
/// host process (Terminal); skipped by default so the normal run never touches hardware or prompts.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["EARMARK_HW_SMOKE"] == "1"), .timeLimit(.minutes(1)))
struct HardwareSmoke {
    @Test func realMicDeliversChunks() async throws {
        let source = MicrophoneSource()
        let chunks = Recorder(try await source.start())
        let health = Recorder(source.health)
        _ = await chunks.wait(timeout: .seconds(4)) { $0.count >= 10 }
        await source.stop()
        let peak = chunks.values.flatMap(\.samples).map(\.magnitude).max() ?? 0
        print("HW mic chunks:", chunks.values.count, "peak:", peak, "health:", health.values)
        #expect(chunks.values.count >= 10)
    }

    @Test func realSystemTapRuns() async throws {
        let source = SystemAudioSource(target: .system)
        let chunks = Recorder(try await source.start())
        _ = await chunks.wait(timeout: .seconds(4)) { $0.count >= 10 }
        let peak = chunks.values.flatMap(\.samples).map(\.magnitude).max() ?? 0
        print("HW tap backend:", source.activeBackendName ?? "nil", "chunks:", chunks.values.count, "peak:", peak)
        await source.stop()
        #expect(chunks.values.count >= 10)
    }
}

@Suite struct ExpectedSilenceTests {
    /// Nothing playing means silence is not a permission problem, so no `.silent` is raised.
    @Test func quietSourcesRaiseNothing() async throws {
        let channels = CaptureChannels(chunkBufferCount: 32)
        let session = CaptureSession(
            tag: .system, config: testConfiguration(silenceWindow: 0.1), channels: channels, silenceIsExpected: { true })
        let tap = ScriptedCaptureBackend(sampleRate: 48_000)
        let health = Recorder(channels.health)
        try await session.begin(backend: tap, deviceUID: nil)
        tap.pushConstant(0, seconds: 0.6)
        try await Task.sleep(for: .milliseconds(200))
        #expect(!(await health.wait(timeout: .milliseconds(50)) { $0.contains(.silent) }))
        await session.stop()
    }
}
