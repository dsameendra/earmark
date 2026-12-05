import AVFoundation
import AppCore
import CoreAudio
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

    /// The target for a computer-audio choice. Anything that cannot be captured exactly throws; it never widens.
    public init(_ audio: ComputerAudio) throws {
        let ids = audio.apps.map(\.bundleID)
        switch audio.mode {
        case .allApps: self = .system
        case .allExcept:
            // A fixed list of processes would let an excluded app that starts later be heard.
            guard ids.isEmpty else { throw AppError.other("Excluding apps from computer audio is not available yet.") }
            self = .system
        case .chosenApps:
            guard let first = ids.first else { throw AppError.other("Choose at least one app to record its audio.") }
            self = ids.count == 1 ? .app(bundleID: first) : .apps(bundleIDs: ids)
        }
    }

    /// The chosen apps; empty for all computer audio.
    var appBundleIDs: [String] {
        switch self {
        case .system: []
        case .app(let id): [id]
        case .apps(let ids): ids
        }
    }
}

/// System or per-app audio (AUD-AC-04, 07, 14). By default a Core Audio process tap. For all computer audio only,
/// ScreenCaptureKit audio is tried if the tap cannot be created and Screen Recording is already granted; one app never
/// falls back, so its own error is reported. A permission denial is not retried on another backend.
/// Silent TCC denial (the tap runs but delivers zeros) surfaces as `.silent` + `AppError.captureSilent` on the streams.
/// Single use, like ``MicrophoneSource``.
public final class SystemAudioSource: ErrorReportingAudioSource, Sendable {
    public let tag: AudioSourceTag
    public let levels: AsyncStream<Float>
    public let health: AsyncStream<AudioSourceHealth>
    public let errors: AsyncStream<AppError>
    private let controller: SystemAudioController

    /// - Parameters:
    ///   - backends: Injected for tests; defaults to ``defaultBackends(for:)``.
    ///   - permissions: Optional; a `.denied` system-audio-recording status fails fast with `permissionDenied`.
    ///   - onAudio: Called once, when the first non-silent audio arrives: proof that recording is allowed. Silence never
    ///     proves the opposite, so there is no counterpart for it.
    ///   - restartDelays: Waits between attempts to rebuild a capture that failed to restart; the last one repeats.
    ///     Meanwhile `health` says `.interrupted`, then `.running` once it is back. Only `stop()` ends the source.
    ///   - stablePeriod: How long a rebuilt capture must last before the waits start over. A capture that fails again
    ///     sooner keeps backing off instead of being rebuilt in a tight loop.
    public init(
        target: SystemAudioTarget = .system, configuration: CaptureConfiguration = CaptureConfiguration(),
        permissions: (any PermissionsServicing)? = nil, backends: [any AudioCaptureBackend]? = nil,
        restartDelays: [Duration] = SystemAudioSource.defaultRestartDelays, stablePeriod: Duration = .seconds(30),
        onAudio: (@Sendable () async -> Void)? = nil
    ) {
        var firstSignal: (@Sendable () -> Void)?
        if let onAudio { firstSignal = { Task { await onAudio() } } }
        switch target {
        case .system: tag = .system
        case .app(let bundleID): tag = .app(bundleID: bundleID)
        case .apps(let bundleIDs): tag = .apps(bundleIDs: bundleIDs)
        }
        let channels = CaptureChannels(chunkBufferCount: configuration.chunkBufferCount)
        levels = channels.levels
        health = channels.health
        errors = channels.errors
        // Injected backends are test doubles, so the real audio system is not asked about them.
        var expected: @Sendable () -> Bool = { false }
        if backends == nil { expected = { !HAL.isOutputRunning(target) } }
        controller = SystemAudioController(
            tag: tag, configuration: configuration, channels: channels, permissions: permissions,
            backends: backends ?? Self.defaultBackends(for: target),
            silenceIsExpected: expected, restartDelays: restartDelays, stablePeriod: stablePeriod, onFirstSignal: firstSignal)
    }

    static func defaultBackends(for target: SystemAudioTarget) -> [any AudioCaptureBackend] {
        let tap = ProcessTapBackend(target: target)
        switch target {
        case .system: return [tap, ScreenCaptureKitBackend(target: target)]
        case .app, .apps: return [tap]
        }
    }

    public static let defaultRestartDelays: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8)]

    /// Name of the backend that is capturing (`"processTap"`, `"screenCaptureKit"`), nil before `start()`.
    public var activeBackendName: String? { controller.activeBackendName }
    public func start() async throws -> AsyncStream<AudioChunk> { try await controller.start() }
    public func stop() async { await controller.stop() }
    public func metrics() async -> CaptureMetrics { await controller.session.metrics() }
}

actor SystemAudioController {
    let session: CaptureSession
    private let channels: CaptureChannels
    private let permissions: (any PermissionsServicing)?
    private let backends: [any AudioCaptureBackend]
    private let activeName = Mutex<String?>(nil)
    private var started = false
    private var watcher: Task<Void, Never>?
    private let restartDelays: [Duration]
    private let stablePeriod: Duration
    /// Restart attempts since the capture was last stable, and when one last succeeded.
    private var attempts = 0
    private var lastRestart: ContinuousClock.Instant?

    nonisolated var activeBackendName: String? { activeName.withLock { $0 } }

    init(
        tag: AudioSourceTag, configuration: CaptureConfiguration, channels: CaptureChannels, permissions: (any PermissionsServicing)?,
        backends: [any AudioCaptureBackend], silenceIsExpected: @escaping @Sendable () -> Bool = { false },
        restartDelays: [Duration] = SystemAudioSource.defaultRestartDelays, stablePeriod: Duration = .seconds(30),
        onFirstSignal: (@Sendable () -> Void)? = nil
    ) {
        self.stablePeriod = stablePeriod
        self.restartDelays = restartDelays
        self.channels = channels
        self.permissions = permissions
        self.backends = backends
        session = CaptureSession(
            tag: tag, config: configuration, channels: channels, silenceIsExpected: silenceIsExpected, onFirstSignal: onFirstSignal)
    }

    func start() async throws -> AsyncStream<AudioChunk> {
        guard !started else { throw AppError.deviceUnavailable }
        started = true
        if let permissions, await permissions.status(.systemAudioRecording) == .denied {
            await session.stop()
            throw AppError.permissionDenied(.systemAudioRecording)
        }
        var lastError: any Error = AppError.deviceUnavailable
        for backend in backends where backend.isAvailable {
            do {
                try await session.begin(backend: backend, deviceUID: nil)
                activeName.withLock { $0 = backend.name }
                watch(backend)
                return channels.chunks
            } catch let error as AppError {
                if case .permissionDenied = error {
                    await session.stop()
                    throw error
                }
                lastError = error
            } catch {
                lastError = error
            }
        }
        await session.stop()
        throw lastError
    }

    func stop() async {
        watcher?.cancel()
        watcher = nil
        await session.stop()
    }

    /// Output-device switches and engine failures restart the same backend (AUD edge case: output switching while tapping).
    private func watch(_ backend: any AudioCaptureBackend) {
        watcher = Task { [weak self] in
            for await _ in backend.events {
                guard let self else { return }
                await self.restartBackend(backend)
            }
        }
    }

    /// A failed restart leaves no running backend, so it is retried until it comes back or the source is stopped. The
    /// source says `.interrupted` meanwhile: it never looks alive while delivering nothing. The first rebuild is
    /// immediate; further ones wait longer until a rebuilt capture has lasted `stablePeriod`.
    private func restartBackend(_ backend: any AudioCaptureBackend) async {
        if let lastRestart, lastRestart.duration(to: .now) >= stablePeriod { attempts = 0 }
        var interrupted = false
        while !Task.isCancelled {
            if attempts > 0 {
                let delay = restartDelays.isEmpty ? .seconds(8) : restartDelays[min(attempts, restartDelays.count) - 1]
                do { try await Task.sleep(for: delay) } catch { return }
            }
            attempts += 1
            do {
                // A non-prompting check: restarting without it could raise the Screen Recording prompt.
                guard backend.isAvailable else { throw AppError.permissionDenied(.screenRecording) }
                try await session.restart(deviceUID: nil)
                lastRestart = .now
                if interrupted, !Task.isCancelled { channels.healthContinuation.yield(.running) }
                return
            } catch {
                guard !Task.isCancelled else { return }
                if !interrupted {
                    interrupted = true
                    channels.healthContinuation.yield(.interrupted)
                    channels.errorContinuation.yield((error as? AppError) ?? .deviceUnavailable)
                }
            }
        }
    }
}

// MARK: - Core Audio process tap backend

/// Core Audio process tap (macOS 14.2+) wrapped in a private aggregate device and read with an IOProc.
/// The tap is unmuted so the user keeps hearing the meeting. Needs the System Audio Recording permission; without it the
/// tap still runs but delivers zeros (detected by the session). Hardware/TCC behaviour is unverified in the default test run.
public final class ProcessTapBackend: AudioCaptureBackend, @unchecked Sendable {
    public let name = "processTap"
    public let events: AsyncStream<AudioBackendEvent>
    private let continuation: AsyncStream<AudioBackendEvent>.Continuation
    private let target: SystemAudioTarget
    private let appWaitTimeout: Duration
    private let queue = DispatchQueue(label: "app.earmark.audio.tap-io", qos: .userInteractive)
    private let listenerQueue = DispatchQueue(label: "app.earmark.audio.tap-events")
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var outputListener: HAL.Listener?
    private var serviceListener: HAL.Listener?

    /// - Parameter appWaitTimeout: How long `start` waits for the target app to appear (audio process objects only exist
    ///   while an app is running audio). Ignored for `.system`.
    public init(target: SystemAudioTarget, appWaitTimeout: Duration = .seconds(5)) {
        self.target = target
        self.appWaitTimeout = appWaitTimeout
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(4))
    }

    public func start(deviceUID: String?, sink: AudioRenderSink) async throws -> CaptureFormat {
        await stop()
        let description = try await makeDescription()
        description.uuid = UUID()
        description.name = "Earmark tap"
        description.muteBehavior = .unmuted
        description.isPrivate = true

        var tap = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateProcessTap(description, &tap) == noErr else { throw AppError.deviceUnavailable }
        tapID = tap
        do {
            let format = try createAggregateAndStart(description: description, sink: sink)
            // Rebuild when the default output changes: the aggregate is clocked by the output device.
            let events = continuation
            outputListener = HAL.Listener(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, queue: listenerQueue) {
                events.yield(.configurationChanged)
            }
            // An audio service restart destroys the tap and the aggregate without any other notice.
            serviceListener = HAL.Listener(HAL.system, kAudioHardwarePropertyServiceRestarted, queue: listenerQueue) {
                events.yield(.configurationChanged)
            }
            return format
        } catch {
            await stop()
            throw error
        }
    }

    private func makeDescription() async throws -> CATapDescription {
        switch target {
        case .system:
            let own = HAL.ownProcessObject().map { [$0] } ?? []
            return CATapDescription(stereoGlobalTapButExcludeProcesses: own)
        case .app, .apps:
            let bundleIDs = target.appBundleIDs
            let deadline = ContinuousClock.now + appWaitTimeout
            while true {
                let objects = SystemProcesses.processObjects(of: bundleIDs)
                if !objects.isEmpty { return CATapDescription(stereoMixdownOfProcesses: objects) }
                if ContinuousClock.now >= deadline {
                    throw AppError.other(Self.noAudioMessage(bundleID: bundleIDs.joined(separator: ", ")))
                }
                try await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    static func noAudioMessage(bundleID: String) -> String {
        "No audio could be found for the chosen app (\(bundleID)). Check that it is open and playing sound."
    }

    private func createAggregateAndStart(description: CATapDescription, sink: AudioRenderSink) throws -> CaptureFormat {
        let tapFormat = HAL.get(tapID, kAudioTapPropertyFormat, default: AudioStreamBasicDescription())
        var dictionary: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Earmark tap aggregate",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
            ],
        ]
        if let output = HAL.defaultOutputID, let uid = HAL.string(output, kAudioDevicePropertyDeviceUID) {
            dictionary[kAudioAggregateDeviceMainSubDeviceKey] = uid
            dictionary[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: uid]]
        }
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateAggregateDevice(dictionary as CFDictionary, &aggregate) == noErr else { throw AppError.deviceUnavailable }
        aggregateID = aggregate
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, queue) { _, input, inputTime, _, _ in
            sink.deliver(audioBufferList: input, hostTime: inputTime.pointee.mHostTime)
        }
        guard status == noErr, let proc else { throw AppError.deviceUnavailable }
        procID = proc
        guard AudioDeviceStart(aggregate, proc) == noErr else { throw AppError.deviceUnavailable }
        let tapRate = tapFormat?.mSampleRate ?? 0
        let rate = tapRate > 0 ? tapRate : 48_000
        return CaptureFormat(sampleRate: rate)
    }

    public func stop() async {
        outputListener = nil
        serviceListener = nil
        if aggregateID != kAudioObjectUnknown, let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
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
