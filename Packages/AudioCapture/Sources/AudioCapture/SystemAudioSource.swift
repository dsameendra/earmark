import AVFoundation
import AppCore
import CoreMedia
import Foundation
import ScreenCaptureKit
import Synchronization

/// What a ``SystemAudioSource`` captures.
public enum SystemAudioTarget: Sendable, Hashable {
    /// Everything the Mac plays (Earmark's own audio excluded).
    case system
    /// One app by its bundle ID, e.g. `us.zoom.xos`, with whatever processes `AudioAppResolver` attributes to it.
    case app(bundleID: String)
    /// Several apps mixed into one lane. A tap takes the processes present when it starts.
    case apps(bundleIDs: [String])
    /// Everything but these apps (and Earmark). Never captured any other way than a tap.
    case allExcept(bundleIDs: [String])

    /// The target for a computer-audio choice. Anything that cannot be captured exactly throws; it never widens.
    public init(_ audio: ComputerAudio, features: CaptureFeatures = .off) throws {
        let ids = audio.apps.map(\.bundleID)
        switch audio.mode {
        case .allApps: self = .system
        case .allExcept:
            if ids.isEmpty {
                self = .system
            } else {
                guard features[.allExcept] else { throw AppError.other("Excluding apps from computer audio is not available yet.") }
                self = .allExcept(bundleIDs: ids)
            }
        case .chosenApps:
            guard let first = ids.first else { throw AppError.other("Choose at least one app to record its audio.") }
            self = ids.count == 1 ? .app(bundleID: first) : .apps(bundleIDs: ids)
        }
    }

    /// The chosen apps; empty for all computer audio.
    var appBundleIDs: [String] {
        switch self {
        case .system, .allExcept: []
        case .app(let id): [id]
        case .apps(let ids): ids
        }
    }

    var excludedBundleIDs: [String] {
        if case .allExcept(let ids) = self { return ids }
        return []
    }

    /// True when the tap names what it hears; false when it hears everything but what it names.
    var isInclusive: Bool {
        switch self {
        case .app, .apps: true
        case .system, .allExcept: false
        }
    }
}

/// System or per-app audio (AUD-AC-04, 07, 14). By default a Core Audio process tap. For all computer audio only,
/// ScreenCaptureKit audio is tried if the tap cannot be created and Screen Recording is already granted; one app never
/// falls back, so its own error is reported. A permission denial is not retried on another backend.
///
/// A chosen app does not have to be open: the source waits for it, follows it as its processes come and go, and never
/// widens to other audio. `health` says what is happening with the cases of SCR-022; a quiet source is never reported as
/// `.silent`. Single use, like ``MicrophoneSource``.
public final class SystemAudioSource: ErrorReportingAudioSource, RetargetableAudioSource, RetryableAudioSource, Sendable {
    public let tag: AudioSourceTag
    public let levels: AsyncStream<Float>
    public let health: AsyncStream<AudioSourceHealth>
    public let errors: AsyncStream<AppError>
    private let controller: SystemAudioController
    private let features: CaptureFeatures

    /// - Parameters:
    ///   - backends: Injected for tests; defaults to ``defaultBackends(for:features:)``.
    ///   - permissions: Optional; a `.denied` system-audio-recording status fails fast with `permissionDenied`.
    ///   - onAudio: Called once, when the first non-silent audio arrives: proof that recording is allowed. Silence never
    ///     proves the opposite, so there is no counterpart for it.
    ///   - restartDelays: Waits between attempts to rebuild a capture that failed to restart; the last one repeats.
    ///     Meanwhile `health` says `.interrupted`, then `.running` once it is back. Only `stop()` ends the source.
    ///   - stablePeriod: How long a rebuilt capture must last before the waits start over. A capture that fails again
    ///     sooner keeps backing off instead of being rebuilt in a tight loop.
    ///   - features: The hardware-unverified behaviour to use (SCR-025).
    ///   - retriesFailedStart: A capture that cannot be built at start does not throw: the source starts `.interrupted`
    ///     and keeps trying. For a session that has another source to carry on with (B-16). A denial still throws.
    public convenience init(
        target: SystemAudioTarget = .system, configuration: CaptureConfiguration = CaptureConfiguration(),
        permissions: (any PermissionsServicing)? = nil, backends: [any AudioCaptureBackend]? = nil,
        restartDelays: [Duration] = SystemAudioSource.defaultRestartDelays, stablePeriod: Duration = .seconds(30),
        features: CaptureFeatures = .off, retriesFailedStart: Bool = false, onAudio: (@Sendable () async -> Void)? = nil
    ) {
        self.init(
            target: target, configuration: configuration, permissions: permissions, backends: backends,
            restartDelays: restartDelays, stablePeriod: stablePeriod, features: features, monitoring: .live,
            retriesFailedStart: retriesFailedStart, onAudio: onAudio)
    }

    init(
        target: SystemAudioTarget, configuration: CaptureConfiguration, permissions: (any PermissionsServicing)?,
        backends: [any AudioCaptureBackend]?, restartDelays: [Duration], stablePeriod: Duration, features: CaptureFeatures,
        monitoring: SystemAudioMonitoring, retriesFailedStart: Bool = false, onAudio: (@Sendable () async -> Void)?
    ) {
        var firstSignal: (@Sendable () -> Void)?
        if let onAudio { firstSignal = { Task { await onAudio() } } }
        switch target {
        case .system, .allExcept: tag = .system
        case .app(let bundleID): tag = .app(bundleID: bundleID)
        case .apps(let bundleIDs): tag = .apps(bundleIDs: bundleIDs)
        }
        self.features = features
        let channels = CaptureChannels(chunkBufferCount: configuration.chunkBufferCount)
        levels = channels.levels
        health = channels.health
        errors = channels.errors
        // Injected backends are test doubles, so the real audio system is not asked about them.
        var outputRunning: @Sendable () -> Bool = { false }
        if backends == nil { outputRunning = { HAL.isOutputRunning(target) } }
        controller = SystemAudioController(
            tag: tag, configuration: configuration, channels: channels, permissions: permissions,
            backends: backends ?? Self.defaultBackends(for: target, features: features),
            outputRunning: outputRunning, features: features, monitoring: monitoring,
            restartDelays: restartDelays, stablePeriod: stablePeriod, retriesFailedStart: retriesFailedStart,
            onFirstSignal: firstSignal)
    }

    static func defaultBackends(for target: SystemAudioTarget, features: CaptureFeatures = .off) -> [any AudioCaptureBackend] {
        let tap = ProcessTapBackend(target: target, features: features)
        switch target {
        case .system: return [tap, ScreenCaptureKitBackend(target: target)]
        case .app, .apps, .allExcept: return [tap]
        }
    }

    public static let defaultRestartDelays: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8)]

    /// Name of the backend that is capturing (`"processTap"`, `"screenCaptureKit"`), nil before `start()`.
    public var activeBackendName: String? { controller.activeBackendName }
    public func start() async throws -> AsyncStream<AudioChunk> { try await controller.start() }
    public func stop() async { await controller.stop() }
    public func metrics() async -> CaptureMetrics { await controller.session.metrics() }

    /// Changes what a running tap hears without ending its stream or timeline. The stream's `tag` stays as it was.
    public func retarget(to audio: ComputerAudio) async throws {
        try await controller.retarget(to: try SystemAudioTarget(audio, features: features))
    }

    /// Builds the capture again now: the user's Retry. Cuts short any wait between automatic attempts.
    public func retry() async { await controller.retry() }
}

/// How often the controller looks, and what time it thinks it is.
struct SystemAudioMonitoring: Sendable {
    var interval: Duration
    var now: @Sendable () -> Duration
    var reconciler = TapReconciler()
    var thresholds = TapHealthMonitor.Thresholds()

    static var live: SystemAudioMonitoring {
        let start = ContinuousClock.now
        return SystemAudioMonitoring(interval: .milliseconds(250), now: { ContinuousClock.now - start })
    }
}

/// Owns one capture session. Everything that rebuilds the capture goes through one queue of commands, so two rebuilds
/// never overlap and the sink keeps a single producer. Nothing waits inside that queue: a wait before another attempt is
/// a task of its own that posts a command, so a retry, a retarget or a stop is taken at once.
actor SystemAudioController {
    private enum Command: Sendable {
        /// `serial` orders events, so ones older than the last rebuild can be told apart.
        case backend(AudioBackendEvent, serial: Int)
        case tick
        case retry
        case retarget
        /// A wait before another attempt ran out.
        case attempt(Int)
    }

    let session: CaptureSession
    private let channels: CaptureChannels
    private let permissions: (any PermissionsServicing)?
    private let backends: [any AudioCaptureBackend]
    private let activeName = Mutex<String?>(nil)
    private var started = false
    private var stopped = false
    private var tasks: [Task<Void, Never>] = []
    private var commands: AsyncStream<Command>.Continuation?
    private var active: (any AudioCaptureBackend)?
    private let restartDelays: [Duration]
    private let stablePeriod: Duration
    /// Restart attempts since the capture was last stable, and when one last succeeded.
    private var attempts = 0
    private var lastRestart: ContinuousClock.Instant?
    /// The wait before the next attempt, and which wait it is.
    private var backoff: Task<Void, Never>?
    private var backoffNumber = 0
    private let retriesFailedStart: Bool
    /// The capture is not running and the source has said so.
    private var interrupted = false
    /// Output, rate and layout changes, collected until they settle.
    private var configuration: TapReconciler
    private var configurationSerial = 0
    /// Events up to this one are answered by a rebuild that has happened.
    private var answered = 0
    private let serial = Mutex(0)

    private let features: CaptureFeatures
    private let monitoring: SystemAudioMonitoring
    private let outputRunning: @Sendable () -> Bool
    private var reconciler: TapReconciler
    private var monitor: TapHealthMonitor
    private var seen = (signal: 0, blocks: 0)
    /// The current tap has delivered sound, so macOS has certainly allowed it.
    private var delivered = false
    /// Slow questions are asked at most once a second.
    private var askedAt: Duration?
    private var running = false
    private var denied = false
    private let tickWaiting = Mutex(false)

    nonisolated var activeBackendName: String? { activeName.withLock { $0 } }

    init(
        tag: AudioSourceTag, configuration: CaptureConfiguration, channels: CaptureChannels, permissions: (any PermissionsServicing)?,
        backends: [any AudioCaptureBackend], outputRunning: @escaping @Sendable () -> Bool, features: CaptureFeatures,
        monitoring: SystemAudioMonitoring, restartDelays: [Duration], stablePeriod: Duration, retriesFailedStart: Bool = false,
        onFirstSignal: (@Sendable () -> Void)? = nil
    ) {
        self.retriesFailedStart = retriesFailedStart
        self.stablePeriod = stablePeriod
        self.restartDelays = restartDelays
        self.channels = channels
        self.permissions = permissions
        self.backends = backends
        self.features = features
        self.monitoring = monitoring
        self.outputRunning = outputRunning
        reconciler = monitoring.reconciler
        self.configuration = monitoring.reconciler
        monitor = TapHealthMonitor(thresholds: monitoring.thresholds)
        // The session never calls silence a fault for computer audio: the monitor judges it.
        session = CaptureSession(
            tag: tag, config: configuration, channels: channels, silenceIsExpected: { true }, onFirstSignal: onFirstSignal)
    }

    func start() async throws -> AsyncStream<AudioChunk> {
        guard !started, !stopped else { throw AppError.deviceUnavailable }
        started = true
        if let permissions, await permissions.status(.systemAudioRecording) == .denied {
            await session.stop()
            throw AppError.permissionDenied(.systemAudioRecording)
        }
        var lastError: any Error = AppError.deviceUnavailable
        for backend in backends where backend.isAvailable {
            // A stop during the start ends it: no other backend, no retries.
            if stopped { throw AppError.cancelled }
            do {
                try await session.begin(backend: backend, deviceUID: nil)
                if stopped { throw AppError.cancelled }
                activeName.withLock { $0 = backend.name }
                watch(backend)
                return channels.chunks
            } catch let error as AppError {
                if case .permissionDenied = error {
                    await session.stop()
                    throw error
                }
                if error == .cancelled || stopped { throw AppError.cancelled }
                lastError = error
            } catch {
                if stopped { throw AppError.cancelled }
                lastError = error
            }
        }
        if retriesFailedStart, let backend = backends.first(where: { $0.isAvailable }) {
            await session.beginFailed(backend: backend)
            if stopped { throw AppError.cancelled }
            activeName.withLock { $0 = backend.name }
            interrupted = true
            channels.healthContinuation.yield(.interrupted)
            channels.errorContinuation.yield((lastError as? AppError) ?? .deviceUnavailable)
            watch(backend)
            // A capture that never started is tried again after the first wait.
            attempts = 1
            wait()
            return channels.chunks
        }
        await session.stop()
        throw lastError
    }

    func retry() { commands?.yield(.retry) }

    func stop() async {
        stopped = true
        for task in tasks { task.cancel() }
        tasks = []
        endWait()
        commands?.finish()
        commands = nil
        active = nil
        await session.stop()
    }

    func retarget(to target: SystemAudioTarget) throws {
        guard let tap = active as? any MembershipCaptureBackend, let commands else {
            throw AppError.other("The audio source cannot be changed in this session.")
        }
        tap.setTarget(target)
        commands.yield(.retarget)
    }

    private func watch(_ backend: any AudioCaptureBackend) {
        active = backend
        let (stream, input) = AsyncStream.makeStream(of: Command.self)
        commands = input
        // Said at once, so a source waiting for its app does not look alive.
        tickWaiting.withLock { $0 = true }
        input.yield(.tick)
        let events = backend.events
        let interval = monitoring.interval
        tasks = [
            Task { [weak self] in
                for await event in events {
                    guard let self else { return }
                    input.yield(.backend(event, serial: self.nextSerial()))
                }
            },
            Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: interval) } catch { return }
                    self?.requestTick(input)
                }
            },
            Task { [weak self] in
                for await command in stream {
                    guard let self else { return }
                    await self.handle(command, backend)
                }
            },
        ]
    }

    private nonisolated func nextSerial() -> Int {
        serial.withLock { value -> Int in
            value += 1
            return value
        }
    }

    private nonisolated func requestTick(_ input: AsyncStream<Command>.Continuation) {
        let queued = tickWaiting.withLock { waiting -> Bool in
            let was = waiting
            waiting = true
            return was
        }
        if !queued { input.yield(.tick) }
    }

    private func handle(_ command: Command, _ backend: any AudioCaptureBackend) async {
        guard !stopped, !Task.isCancelled else { return }
        switch command {
        case .backend(.processesChanged, _):
            reconciler.changed(at: monitoring.now())
        case .backend(.configurationChanged, let number):
            // Output-device, rate and layout changes arrive in bursts: one restart answers them together.
            guard number > answered else { return }
            configurationSerial = number
            configuration.changed(at: monitoring.now())
        case .backend(.failed, let number):
            guard number > answered else { return }
            await restart(backend)
        case .retry:
            attempts = 0
            endWait()
            await restart(backend)
        case .retarget:
            await applyRetarget(backend)
        case .attempt(let number):
            guard number == backoffNumber, backoff != nil else { return }
            backoff = nil
            await attempt(backend)
        case .tick:
            tickWaiting.withLock { $0 = false }
            // Engine failures and output switches restart the same backend (AUD edge case: switching while tapping).
            if configuration.take(at: monitoring.now()) { await restart(backend) }
            // While interrupted the state stays said, and the next attempt reads the processes afresh.
            guard !interrupted, !stopped else { return }
            await reconcile(backend)
            await look(backend)
        }
    }

    /// Follows the chosen apps: a changed set of processes updates or rebuilds the tap.
    private func reconcile(_ backend: any AudioCaptureBackend) async {
        guard !interrupted, let tap = backend as? any MembershipCaptureBackend, reconciler.take(at: monitoring.now()),
            tap.needsRebuild()
        else { return }
        if features[.liveRetargeting], delivered, await tap.updateInPlace() {
            reconciler.rebuilt(at: monitoring.now())
            return
        }
        reconciler.rebuilt(at: monitoring.now())
        await rebuild(backend)
    }

    /// The user's own choice: applied now, whatever the limits on following processes say.
    private func applyRetarget(_ backend: any AudioCaptureBackend) async {
        guard let tap = backend as? any MembershipCaptureBackend else { return }
        if interrupted || backoff != nil {
            attempts = 0
            endWait()
            await restart(backend)
            return
        }
        guard tap.needsRebuild() else { return }
        if features[.liveRetargeting], delivered, await tap.updateInPlace() { return }
        await rebuild(backend)
    }

    /// One rebuild that is not a failure, so it does not count toward the waits between retries.
    private func rebuild(_ backend: any AudioCaptureBackend) async {
        guard !stopped else { return }
        let covered = serial.withLock { $0 }
        do {
            guard backend.isAvailable else { throw AppError.permissionDenied(.screenRecording) }
            try await session.restart(deviceUID: nil)
            succeeded(covering: covered)
        } catch {
            guard !stopped else { return }
            // With an attempt already waiting nothing is tried now, so the dead capture is said at once.
            if backoff != nil { interrupt(error) }
            await restart(backend)
        }
    }

    private func interrupt(_ error: any Error) {
        guard !interrupted else { return }
        interrupted = true
        channels.healthContinuation.yield(.interrupted)
        channels.errorContinuation.yield((error as? AppError) ?? .deviceUnavailable)
    }

    private func succeeded(covering: Int) {
        guard !stopped else { return }
        answered = covering
        if configurationSerial <= covering { configuration = monitoring.reconciler }
        endWait()
        delivered = false
        askedAt = nil
        monitor.restarted(at: monitoring.now())
        if interrupted {
            interrupted = false
            channels.healthContinuation.yield(.running)
        }
    }

    private func look(_ backend: any AudioCaptureBackend) async {
        guard !stopped else { return }
        let now = monitoring.now()
        let activity = await session.activity()
        var sample = TapHealthMonitor.Sample()
        sample.sawSignal = activity.signal > seen.signal
        sample.sawCallbacks = activity.blocks > seen.blocks
        seen = activity
        if sample.sawSignal { delivered = true }
        let tap = backend as? any MembershipCaptureBackend
        sample.hasProcesses = tap?.hasProcesses ?? true
        if !sample.sawSignal {
            var due = true
            if let askedAt { due = now - askedAt >= .seconds(1) }
            if due {
                askedAt = now
                running = tap?.isOutputRunning() ?? outputRunning()
                if let permissions { denied = await permissions.status(.systemAudioRecording) == .denied }
            }
            sample.outputRunning = running
            sample.denied = denied
        }
        guard !stopped else { return }
        let verdict = monitor.step(sample, at: now)
        if let change = verdict.change { channels.healthContinuation.yield(change) }
        if verdict.rebuild {
            reconciler.rebuilt(at: monitoring.now())
            await rebuild(backend)
        }
    }

    /// A failed restart leaves no running backend, so it is retried until it comes back or the source is stopped. The
    /// source says `.interrupted` meanwhile: it never looks alive while delivering nothing. The first restart is
    /// immediate; further ones wait longer until a rebuilt capture has lasted `stablePeriod`.
    private func restart(_ backend: any AudioCaptureBackend) async {
        // An attempt is already on its way and will see the latest state.
        guard !stopped, backoff == nil else { return }
        if let lastRestart, lastRestart.duration(to: .now) >= stablePeriod { attempts = 0 }
        if attempts == 0 {
            await attempt(backend)
        } else {
            wait()
        }
    }

    private func attempt(_ backend: any AudioCaptureBackend) async {
        attempts += 1
        let covered = serial.withLock { $0 }
        do {
            // A non-prompting check: restarting without it could raise the Screen Recording prompt.
            guard backend.isAvailable else { throw AppError.permissionDenied(.screenRecording) }
            try await session.restart(deviceUID: nil)
            guard !stopped else { return }
            lastRestart = .now
            succeeded(covering: covered)
        } catch {
            guard !stopped else { return }
            interrupt(error)
            wait()
        }
    }

    /// Posts the next attempt after the delay for the attempts made so far.
    private func wait() {
        guard !stopped, let commands else { return }
        endWait()
        var delay: Duration = .seconds(8)
        if !restartDelays.isEmpty {
            let index: Int = max(0, min(attempts, restartDelays.count) - 1)
            delay = restartDelays[index]
        }
        let number = backoffNumber
        backoff = Task {
            do { try await Task.sleep(for: delay) } catch { return }
            commands.yield(.attempt(number))
        }
    }

    private func endWait() {
        backoff?.cancel()
        backoff = nil
        backoffNumber += 1
    }
}

// MARK: - ScreenCaptureKit fallback backend

/// ScreenCaptureKit audio capture (needs Screen Recording permission). Fallback for all computer audio when a process tap
/// cannot be created; never used to ask for that permission.
/// Hardware/TCC behaviour is unverified in the default test run.
public final class ScreenCaptureKitBackend: AudioCaptureBackend, @unchecked Sendable {
    public let name = "screenCaptureKit"
    public let events: AsyncStream<AudioBackendEvent>
    private let continuation: AsyncStream<AudioBackendEvent>.Continuation
    private let target: SystemAudioTarget
    private var stream: SCStream?
    private var output: SCKAudioOutput?
    /// Preflight only: this never prompts.
    public var isAvailable: Bool { CGPreflightScreenCaptureAccess() }

    public init(target: SystemAudioTarget) {
        self.target = target
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(4))
    }

    public func start(deviceUID: String?, sink: AudioRenderSink) async throws -> CaptureFormat {
        await stop()
        // `SCShareableContent` prompts when access is missing, so check again on every start.
        guard CGPreflightScreenCaptureAccess() else { throw AppError.permissionDenied(.screenRecording) }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw AppError.permissionDenied(.screenRecording)
        }
        guard let display = content.displays.first else { throw AppError.deviceUnavailable }
        let filter: SCContentFilter
        switch target {
        case .system:
            filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        case .allExcept:
            // This backend cannot promise the exclusion, so it must never stand in.
            throw AppError.deviceUnavailable
        case .app, .apps:
            let resolver = AudioAppResolver(SystemProcesses.inspection())
            let targets = Set(self.target.appBundleIDs.map { AudioAppResolver.canonical($0) })
            let apps = content.applications.filter { app in
                let process = AudioProcessInfo(objectID: 0, pid: app.processID, bundleID: app.bundleIdentifier)
                let owner = resolver.appBundleID(for: process) ?? app.bundleIdentifier
                return targets.contains(AudioAppResolver.canonical(owner))
            }
            guard !apps.isEmpty else { throw AppError.deviceUnavailable }
            filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
        }
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        // Video cannot be disabled; keep it to a 2x2 frame once per second.
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        let output = SCKAudioOutput(sink: sink, events: continuation)
        let stream = SCStream(filter: filter, configuration: configuration, delegate: output)
        do {
            try stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: DispatchQueue(label: "app.earmark.audio.sck"))
            try await stream.startCapture()
        } catch {
            throw AppError.deviceUnavailable
        }
        self.stream = stream
        self.output = output
        return CaptureFormat(sampleRate: 48_000)
    }

    public func stop() async {
        let stream = self.stream
        self.stream = nil
        output = nil
        try? await stream?.stopCapture()
    }
}

private final class SCKAudioOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let sink: AudioRenderSink
    private let events: AsyncStream<AudioBackendEvent>.Continuation

    init(sink: AudioRenderSink, events: AsyncStream<AudioBackendEvent>.Continuation) {
        self.sink = sink
        self.events = events
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid else { return }
        // SCK delivers on its own dispatch queue (not a real-time thread); host time is taken at delivery.
        let host = mach_absolute_time()
        try? sampleBuffer.withAudioBufferList { list, _ in
            sink.deliver(audioBufferList: list.unsafePointer, hostTime: host)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        events.yield(.failed(reason: error.localizedDescription))
    }
}
