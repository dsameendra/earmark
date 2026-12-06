import AppCore
import Foundation
import Synchronization

/// A backend that hears named processes, which come and go while it runs.
protocol MembershipCaptureBackend: AudioCaptureBackend {
    /// False while none of the chosen apps has an audio process.
    var hasProcesses: Bool { get }
    /// The processes on the system no longer match what the tap was built with.
    func needsRebuild() -> Bool
    func isOutputRunning() -> Bool
    /// Changes the running tap's processes without rebuilding. False means the caller must rebuild.
    func updateInPlace() async -> Bool
    /// What to hear from the next rebuild or update.
    func setTarget(_ target: SystemAudioTarget)
}

/// Core Audio process tap (macOS 14.2+) wrapped in a private aggregate device and read with an IOProc.
/// The tap is unmuted so the user keeps hearing the meeting. Needs the System Audio Recording permission; without it the
/// tap still runs but delivers zeros (judged by ``TapHealthMonitor``).
///
/// While none of the chosen apps has an audio process there is no tap at all: the backend only listens for one, and
/// ``events`` says when to rebuild. It never widens to other audio. Behaviour on hardware is unverified.
public final class ProcessTapBackend: AudioCaptureBackend, @unchecked Sendable {
    public let name = "processTap"
    public let events: AsyncStream<AudioBackendEvent>
    private let continuation: AsyncStream<AudioBackendEvent>.Continuation
    private let hardware: any TapHardware
    private let features: CaptureFeatures
    private let updateTimeout: Duration

    private struct State {
        var target: SystemAudioTarget
        var spec: TapSpec?
        /// The members the tap was built or last updated with; empty while waiting.
        var members: [UInt32] = []
        /// The target the tap was built for, so a changed choice is never mistaken for an unchanged one.
        var builtFor: SystemAudioTarget?
        var tap: UInt32?
        var aggregate: UInt32?
        var io: TapIO?
        var observers: [any Sendable] = []
    }
    private let state: Mutex<State>

    public convenience init(target: SystemAudioTarget, features: CaptureFeatures = .off) {
        self.init(target: target, features: features, hardware: CoreAudioTapHardware())
    }

    init(
        target: SystemAudioTarget, features: CaptureFeatures, hardware: any TapHardware, updateTimeout: Duration = .seconds(2)
    ) {
        self.hardware = hardware
        self.features = features
        self.updateTimeout = updateTimeout
        state = Mutex(State(target: target))
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(8))
    }

    public func start(deviceUID: String?, sink: AudioRenderSink) async throws -> CaptureFormat {
        await stop()
        let events = continuation
        // Listening before looking, so an app that appears in between is not missed.
        let processes = hardware.observe(.processList) { events.yield(.processesChanged) }
        // An audio service restart destroys the tap and the aggregate without any other notice.
        let service = hardware.observe(.serviceRestarted) { events.yield(.configurationChanged) }
        state.withLock { $0.observers = [processes, service] }

        let target = state.withLock { $0.target }
        let members = hardware.members(of: target)
        state.withLock {
            $0.members = members
            $0.builtFor = target
        }
        if target.isInclusive, members.isEmpty { return CaptureFormat(sampleRate: AudioChunk.sampleRate, isWaiting: true) }
        do {
            return try open(target: target, members: members, sink: sink)
        } catch {
            await stop()
            throw error
        }
    }

    private func open(target: SystemAudioTarget, members: [UInt32], sink: AudioRenderSink) throws -> CaptureFormat {
        let spec = TapSpec(
            uuid: UUID(), processes: members, excludedBundleIDs: target.excludedBundleIDs, isExclusive: !target.isInclusive)
        let tap = try hardware.createTap(spec)
        state.withLock {
            $0.spec = spec
            $0.tap = tap
        }
        let output = hardware.defaultOutput()
        var aggregate = try makeAggregate(tap: spec.uuid, outputUID: output?.uid)
        var layout = hardware.inputChannelsPerBuffer(aggregate)
        var buffers: TapBuffers?
        if features[.b06TapBuffersOnly], let output {
            if hardware.inputChannelsPerBuffer(output.device).isEmpty {
                // Every buffer is the tap's. Saying so drops the audio should the device grow an input of its own.
                if !layout.isEmpty { buffers = TapBuffers(range: 0..<layout.count, total: layout.count) }
            } else {
                buffers = tapBuffers(tap: tap, aggregate: aggregate, output: output.device, layout: layout)
                if buffers == nil {
                    // The device's own input must never be heard here, so the device is left out altogether.
                    AppLog.logger("audioTap").notice("The tap's stream cannot be identified: using the tap alone")
                    state.withLock { $0.aggregate = nil }
                    hardware.destroyAggregate(aggregate)
                    aggregate = try makeAggregate(tap: spec.uuid, outputUID: nil)
                    layout = hardware.inputChannelsPerBuffer(aggregate)
                }
            }
        }
        let io = try hardware.startIO(device: aggregate, sink: sink, buffers: buffers)
        state.withLock { $0.io = io }

        let rate = rate(of: aggregate, tap: tap)
        let events = continuation
        let device = aggregate
        let opened = layout
        // Rebuild when the default output changes: the aggregate is clocked by the output device.
        var observers = [hardware.observe(.defaultOutput) { events.yield(.configurationChanged) }]
        if features[.b07AggregateRate] {
            let hardware = hardware
            // Reported changes that leave rate and layout as they were are ignored, or a rebuild would cause the next.
            let check: @Sendable () -> Void = {
                let now = hardware.nominalSampleRate(device)
                let moved = now > 0 && now != rate
                if moved || hardware.inputChannelsPerBuffer(device) != opened { events.yield(.configurationChanged) }
            }
            observers.append(hardware.observe(.format(device: device), handler: check))
            if let output { observers.append(hardware.observe(.format(device: output.device), handler: check)) }
        }
        state.withLock { $0.observers += observers }
        return CaptureFormat(sampleRate: rate)
    }

    private func makeAggregate(tap: UUID, outputUID: String?) throws -> UInt32 {
        let aggregate = try hardware.createAggregate(tap: tap, outputUID: outputUID, autoStart: !features[.b10NoAutoStart])
        state.withLock { $0.aggregate = aggregate }
        return aggregate
    }

    /// Where the tap's audio is among the aggregate's buffers, from the HAL's description of each input stream.
    private func tapBuffers(tap: UInt32, aggregate: UInt32, output: UInt32, layout: [Int]) -> TapBuffers? {
        let streams = hardware.inputStreams(aggregate)
        // One stream per buffer, or the streams say nothing about the buffers.
        guard streams.map(\.channels) == layout else { return nil }
        return TapLayout.tapBuffers(
            aggregate: streams, device: hardware.inputStreams(output), tapChannels: hardware.tapChannels(tap))
    }

    /// With B-07, the aggregate's own rate (in Bluetooth call mode it differs from the tap's); without it, the tap's.
    private func rate(of aggregate: UInt32, tap: UInt32) -> Double {
        if features[.b07AggregateRate] {
            let own = hardware.nominalSampleRate(aggregate)
            if own > 0 { return own }
        }
        let tapped = hardware.tapSampleRate(tap)
        return tapped > 0 ? tapped : 48_000
    }

    /// Releases the listeners, then the IOProc, the aggregate and the tap, in that order.
    public func stop() async {
        let old = state.withLock { state -> State in
            let old = state
            state = State(target: old.target)
            return old
        }
        if let io = old.io { hardware.stopIO(io) }
        if let aggregate = old.aggregate { hardware.destroyAggregate(aggregate) }
        if let tap = old.tap { hardware.destroyTap(tap) }
    }
}

extension ProcessTapBackend: MembershipCaptureBackend {
    var hasProcesses: Bool { state.withLock { !$0.target.isInclusive || !$0.members.isEmpty } }

    func needsRebuild() -> Bool {
        let (target, members, builtFor) = state.withLock { ($0.target, $0.members, $0.builtFor) }
        if builtFor != target { return true }
        let now = hardware.members(of: target)
        if target.isInclusive { return now != members }
        // A process that left changes nothing for a global tap; one to leave out that appeared does.
        return !Set(now).isSubset(of: members)
    }

    func isOutputRunning() -> Bool { hardware.isOutputRunning(state.withLock { $0.target }) }

    func setTarget(_ target: SystemAudioTarget) { state.withLock { $0.target = target } }

    func updateInPlace() async -> Bool {
        let (target, spec, tap, builtFor) = state.withLock { ($0.target, $0.spec, $0.tap, $0.builtFor) }
        // Only a list of processes can be rewritten: not a global or exclusive tap, and not a tap that does not exist.
        guard target.isInclusive, builtFor?.isInclusive == true, var spec, let tap else { return false }
        let members = hardware.members(of: target)
        guard !members.isEmpty else { return false }
        spec.processes = members
        let updated = await Self.write(spec, to: tap, hardware: hardware, timeout: updateTimeout)
        guard updated else { return false }
        return state.withLock {
            guard $0.tap == tap else { return false }
            $0.spec = spec
            $0.members = members
            $0.builtFor = target
            return true
        }
    }

    /// Off the caller's executor and bounded: the write may stall. A write that "succeeds" is read back.
    private static func write(_ spec: TapSpec, to tap: UInt32, hardware: any TapHardware, timeout: Duration) async -> Bool {
        await withCheckedContinuation { continuation in
            let answer = SingleAnswer(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                let accepted = hardware.updateTap(tap, spec)
                answer.send(accepted && hardware.tapProcesses(tap) == spec.processes)
            }
            let (seconds, attoseconds) = timeout.components
            let delay = Double(seconds) + Double(attoseconds) / 1e18
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { answer.send(false) }
        }
    }
}

/// Resumes a continuation once, whichever of two callers comes first.
private final class SingleAnswer: Sendable {
    private let pending: Mutex<CheckedContinuation<Bool, Never>?>
    init(_ continuation: CheckedContinuation<Bool, Never>) { pending = Mutex(continuation) }
    func send(_ value: Bool) {
        let continuation = pending.withLock { current -> CheckedContinuation<Bool, Never>? in
            let taken = current
            current = nil
            return taken
        }
        continuation?.resume(returning: value)
    }
}
