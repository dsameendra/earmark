import AppCore
import Foundation
import Synchronization

@testable import AudioCapture

/// Core Audio as a test sees it: no tap, aggregate or IOProc is ever real.
final class FakeTapHardware: TapHardware, @unchecked Sendable {
    struct State {
        var members: [UInt32] = []
        var outputRunning = false
        var tapRate = 48_000.0
        var tapChannels = 2
        var aggregateRate = 48_000.0
        var aggregateLayout = [2]
        var deviceLayout: [Int] = []
        /// Stream terminal types, in buffer order; 0 where not given.
        var aggregateTerminals: [UInt32] = []
        var deviceTerminals: [UInt32] = []
        /// The output named by each aggregate made; nil is the tap alone.
        var aggregateOutputs: [String?] = []
        /// A sample is being held back: `createTap` waits until the test releases it.
        var holdCreateTap: DispatchSemaphore?
        var createTapEntered = false
        var output: (device: UInt32, uid: String)? = (7, "speakers")
        var failCreateTap = false
        var acceptsUpdate = true
        var appliesUpdate = true

        var log: [String] = []
        var specs: [TapSpec] = []
        var autoStarts: [Bool] = []
        var buffers: [TapBuffers?] = []
        var taps: [UInt32: [UInt32]] = [:]
        var running: [ObjectIdentifier: AudioRenderSink] = [:]
        var mostRunning = 0
        var observers: [UUID: (notice: TapNotice, handler: @Sendable () -> Void)] = [:]
        var nextID: UInt32 = 100
    }
    private let state = Mutex(State())

    private final class Token: Sendable {
        let release: @Sendable () -> Void
        init(_ release: @escaping @Sendable () -> Void) { self.release = release }
        deinit { release() }
    }

    init(members: [UInt32] = []) { state.withLock { $0.members = members } }

    var snapshot: State { state.withLock { $0 } }
    func change(_ edit: (inout State) -> Void) { state.withLock { edit(&$0) } }
    var tapsCreated: Int { snapshot.specs.count }

    func fire(_ notice: TapNotice) {
        let handlers = state.withLock { $0.observers.values.filter { $0.notice == notice }.map(\.handler) }
        for handler in handlers { handler() }
    }

    /// The apps' processes change, as when one launches, quits or starts a helper.
    func setMembers(_ members: [UInt32]) {
        change { $0.members = members }
        fire(.processList)
    }

    /// Delivers mono samples to the running IOProc. False when none runs.
    @discardableResult
    func push(_ value: Float, count: Int = 14_400) -> Bool {
        guard let sink = snapshot.running.values.first else { return false }
        let samples = [Float](repeating: value, count: count)
        samples.withUnsafeBufferPointer {
            if let base = $0.baseAddress { sink.deliver(interleaved: base, frames: count, channels: 1, hostTime: 0) }
        }
        return true
    }

    func members(of target: SystemAudioTarget) -> [UInt32] { snapshot.members }
    func isOutputRunning(_ target: SystemAudioTarget) -> Bool { snapshot.outputRunning }

    func createTap(_ spec: TapSpec) throws -> UInt32 {
        let hold = state.withLock { state -> DispatchSemaphore? in
            state.createTapEntered = true
            return state.holdCreateTap
        }
        hold?.wait()
        return try state.withLock {
            if $0.failCreateTap { throw AppError.deviceUnavailable }
            $0.nextID += 1
            $0.specs.append(spec)
            $0.taps[$0.nextID] = spec.processes
            $0.log.append("createTap")
            return $0.nextID
        }
    }
    func destroyTap(_ tap: UInt32) {
        state.withLock {
            $0.taps[tap] = nil
            $0.log.append("destroyTap")
        }
    }
    func updateTap(_ tap: UInt32, _ spec: TapSpec) -> Bool {
        state.withLock {
            $0.log.append("updateTap")
            guard $0.acceptsUpdate else { return false }
            if $0.appliesUpdate { $0.taps[tap] = spec.processes }
            return true
        }
    }
    func tapProcesses(_ tap: UInt32) -> [UInt32]? { snapshot.taps[tap] }
    func tapSampleRate(_ tap: UInt32) -> Double { snapshot.tapRate }
    func tapChannels(_ tap: UInt32) -> Int { snapshot.tapChannels }
    func defaultOutput() -> (device: UInt32, uid: String)? { snapshot.output }

    func createAggregate(tap: UUID, outputUID: String?, autoStart: Bool) throws -> UInt32 {
        state.withLock {
            $0.autoStarts.append(autoStart)
            $0.aggregateOutputs.append(outputUID)
            $0.log.append("createAggregate")
            return 55
        }
    }
    func destroyAggregate(_ device: UInt32) { state.withLock { $0.log.append("destroyAggregate") } }

    func startIO(device: UInt32, sink: AudioRenderSink, buffers: TapBuffers?) throws -> TapIO {
        let io = TapIO(device: device)
        state.withLock {
            $0.running[ObjectIdentifier(io)] = sink
            $0.mostRunning = max($0.mostRunning, $0.running.count)
            $0.buffers.append(buffers)
            $0.log.append("startIO")
        }
        return io
    }
    func stopIO(_ io: TapIO) {
        state.withLock {
            $0.running[ObjectIdentifier(io)] = nil
            $0.log.append("stopIO")
        }
    }
    func nominalSampleRate(_ device: UInt32) -> Double { snapshot.aggregateRate }
    func inputChannelsPerBuffer(_ device: UInt32) -> [Int] {
        let now = snapshot
        if device == now.output?.device { return now.deviceLayout }
        // A tap-only aggregate has the tap's stream and nothing else.
        if let last = now.aggregateOutputs.last, last == nil { return [now.tapChannels] }
        return now.aggregateLayout
    }
    func inputStreams(_ device: UInt32) -> [TapStream] {
        let now = snapshot
        let terminals = device == now.output?.device ? now.deviceTerminals : now.aggregateTerminals
        return inputChannelsPerBuffer(device).enumerated().map { index, channels in
            TapStream(channels: channels, terminal: index < terminals.count ? terminals[index] : 0)
        }
    }

    func observe(_ notice: TapNotice, handler: @escaping @Sendable () -> Void) -> any Sendable {
        let id = UUID()
        state.withLock { $0.observers[id] = (notice, handler) }
        return Token { [weak self] in self?.change { $0.observers[id] = nil } }
    }
}

/// Time that moves only when the test says so.
final class ManualClock: Sendable {
    private let time = Mutex(Duration.zero)
    var now: Duration { time.withLock { $0 } }
    func advance(_ by: Duration) { time.withLock { $0 += by } }
}

/// Repeats `step` until `condition` holds, giving up after a few seconds.
func eventually(_ step: () -> Void = {}, _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        step()
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}
