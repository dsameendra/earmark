import AppCore
import AudioCapture
import FeatureSupport
import Foundation
import LiveCaptions
import Permissions
import os

/// Builds the capture lanes for a live session over the `AudioCapture` sources (LIVE-AC-04): the mic, computer audio
/// (all of it or chosen apps), or both as two labelled lanes ("You" mic, "Them" computer). Sources are single use, so each session gets new ones.
/// Also fans the level of every running lane into one meter stream for the Live screen.
final class LiveAudioProvider: LiveAudioProviding, Sendable {
    private let permissions: any PermissionsServicing
    private let settings: any SettingsStore
    private let deviceProvider: any AudioDeviceProviding
    private let features: CaptureFeatures
    /// A meeting's own captures, lent to its captions.
    let captures: SharedCapture
    private let levelBus = FeatureSupport.Broadcaster<Float>()
    private let laneLevels = OSAllocatedUnfairLock<[Int: Float]>(initialState: [:])
    private let sharedOrigin = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
    private let trackBus = FeatureSupport.Broadcaster<LiveTrackLevels>()
    /// What the lanes made last listen to, and every change of it.
    private let current = OSAllocatedUnfairLock<LiveSourceSelection?>(initialState: nil)
    private let selectionBus = FeatureSupport.Broadcaster<LiveSourceSelection>()

    init(
        permissions: any PermissionsServicing, settings: any SettingsStore, deviceProvider: any AudioDeviceProviding,
        features: CaptureFeatures
    ) {
        self.features = features
        captures = SharedCapture(isEnabled: features[.meetingTranscriptUsesMeetingApp])
        self.permissions = permissions
        self.settings = settings
        self.deviceProvider = deviceProvider
    }

    func levels() -> AsyncStream<Float> { levelBus.stream() }

    func trackLevels() -> AsyncStream<LiveTrackLevels> { trackBus.stream() }
    var selection: LiveSourceSelection? { current.withLock { $0 } }
    func selections() -> AsyncStream<LiveSourceSelection> { selectionBus.stream() }

    private func note(_ selection: LiveSourceSelection) {
        current.withLock { $0 = selection }
        selectionBus.send(selection)
    }

    /// The running session's computer audio was changed.
    private func noteComputer(_ audio: ComputerAudio) {
        guard var selection else { return }
        selection.computerAudio = audio
        note(selection)
    }

    /// A computer lane with the ways to change it and to try it again.
    private func computerLane(label: String?, source: any AudioSource) -> LiveAudioLane {
        let retarget: @Sendable (ComputerAudio) async throws -> Void = { [weak self] audio in
            if let branch = source as? SharedAudioBranch {
                try await branch.retarget(to: audio)
            } else if let source = source as? any RetargetableAudioSource {
                try await source.retarget(to: audio)
            } else {
                throw AppError.other("The audio source cannot be changed in this session.")
            }
            self?.noteComputer(audio)
        }
        let retry: @Sendable () async -> Void = { await (source as? any RetryableAudioSource)?.retry() }
        return LiveAudioLane(label: label, source: source, retarget: retarget, retry: retry)
    }

    /// The next lanes count time from `hostTime` (a meeting's recording clock) until this is set to nil.
    func shareOrigin(_ hostTime: UInt64?) { sharedOrigin.withLock { $0 = hostTime } }

    /// Whether macOS says one of the permissions live capture uses is denied.
    func captureDenied() async -> Bool {
        if await permissions.status(.systemAudioRecording) == .denied { return true }
        return await permissions.status(.microphone) == .denied
    }

    func lanes(for source: CaptureSource) async throws -> [LiveAudioLane] {
        note(LiveSourceSelection(microphone: source.microphone != nil, computerAudio: source.computerAudio))
        let voiceProcessing = await settings.value(for: SettingsKey.voiceProcessing, as: Bool.self) ?? false
        // Two lanes count from one host time, so a lane that starts later keeps its place.
        var origin = sharedOrigin.withLock { $0 }
        if origin == nil, source.microphone != nil, source.computerAudio != nil { origin = mach_absolute_time() }
        let configuration = CaptureConfiguration(originHostTime: origin)
        func mic(_ uid: String?) -> any AudioSource {
            if let shared = captures.lent(.microphone) { return shared }
            return MicrophoneSource(
                deviceUID: uid, voiceProcessing: voiceProcessing, configuration: configuration, permissions: permissions,
                deviceProvider: deviceProvider)
        }
        // With a microphone to carry on with, a tap that cannot be built is retried instead of ending the start (B-16).
        let carriesOn = source.microphone != nil
        func computer(_ target: () throws -> SystemAudioTarget) throws -> any AudioSource {
            if let shared = captures.lent(.computer) { return shared }
            return SystemAudioSource(
                target: try target(), configuration: configuration, permissions: permissions, features: features,
                retriesFailedStart: carriesOn, onAudio: permissions.audioActivityReport())
        }
        let lanes: [LiveAudioLane]
        switch source {
        case .mic(let uid):
            lanes = [LiveAudioLane(source: mic(uid), diarize: false)]
        case .system:
            lanes = [computerLane(label: nil, source: try computer { .system })]
        case .app(let bundleID):
            lanes = [computerLane(label: nil, source: try computer { .app(bundleID: bundleID) })]
        case .micAndSystem(let uid, let labelled):
            // Both lanes feed one caption list; labelled lanes tag the mic "You" and the system audio "Them".
            lanes = [
                LiveAudioLane(label: labelled ? "You" : nil, source: mic(uid), diarize: false),
                computerLane(label: labelled ? "Them" : nil, source: try computer { .system }),
            ]
        case .computer(let audio, let microphone):
            let remote = try computer {
                // Nothing chosen yet (a browser call whose browser is unknown): the lane waits and never widens.
                if audio.mode == .chosenApps, audio.apps.isEmpty { return .apps(bundleIDs: []) }
                return try SystemAudioTarget(audio, features: features)
            }
            let others = computerLane(label: microphone == nil ? nil : "Them", source: remote)
            if let microphone {
                lanes = [LiveAudioLane(label: "You", source: mic(microphone.deviceUID), diarize: false), others]
            } else {
                lanes = [others]
            }
        }
        publishLevels(of: lanes, hasMicrophone: source.microphone != nil)
        return lanes
    }

    private func publishLevels(of lanes: [LiveAudioLane], hasMicrophone: Bool) {
        laneLevels.withLock { $0 = [:] }
        for (index, lane) in lanes.enumerated() {
            let stream = lane.source.levels
            Task.detached { [levelBus, laneLevels, trackBus] in
                @Sendable func publish(_ levels: [Int: Float]) {
                    // The microphone lane, when there is one, is always first.
                    let computer = hasMicrophone ? levels[1] : levels[0]
                    trackBus.send(LiveTrackLevels(microphone: hasMicrophone ? levels[0] : nil, computer: computer))
                    levelBus.send(levels.values.max() ?? 0)
                }
                for await level in stream {
                    let all = laneLevels.withLock { levels -> [Int: Float] in
                        levels[index] = level
                        return levels
                    }
                    publish(all)
                }
                publish(
                    laneLevels.withLock { levels in
                        levels.removeValue(forKey: index)
                        return levels
                    })
            }
        }
    }
}

/// App-side `LiveSessionExtras`: pause, level meter, notices, the caption overlay (bound to the orchestrator) and presets.
/// The overlay follows the session itself, instead of `CaptionOverlayController.bind(to:)`, so the "Show overlay" toggle
/// can suppress it without a flash.
final class LiveExtrasService: LiveSessionExtras, Sendable {
    private let session: LiveSessionOrchestrator
    private let audio: LiveAudioProvider
    private let overlay: CaptionOverlayController
    private let presetStore: CaptionPresetStore
    private let settings: any SettingsStore
    private let noticeBus = FeatureSupport.Broadcaster<LiveNotice>()
    private let isRunning = OSAllocatedUnfairLock(initialState: false)
    private let status = OSAllocatedUnfairLock(initialState: LiveCaptureStatus())
    private let statusBus = FeatureSupport.Broadcaster<LiveCaptureStatus>()

    init(
        session: LiveSessionOrchestrator, audio: LiveAudioProvider, overlay: CaptionOverlayController,
        presetStore: CaptionPresetStore, settings: any SettingsStore
    ) {
        self.session = session
        self.audio = audio
        self.overlay = overlay
        self.presetStore = presetStore
        self.settings = settings
    }

    /// Starts following the session (call once, from the main actor).
    @MainActor func start() {
        let lines = session.lines()
        let states = session.state()
        let events = session.events()
        let selections = audio.selections()
        Task { [weak self] in
            for await selection in selections {
                // A changed choice is a new capture: what was said about the old one is over.
                self?.updateStatus { $0 = LiveCaptureStatus(selection: selection) }
            }
        }
        Task { @MainActor [overlay] in
            for await next in lines { overlay.model.ingest(next) }
        }
        Task { @MainActor [self] in
            for await state in states {
                switch state {
                case .running:
                    isRunning.withLock { $0 = true }
                    overlay.model.isCaptioning = true
                    if await isOverlayEnabled() { await overlay.show(preset: await presentationPreset(await presetStore.activeOrDefault())) }
                case .idle, .failed:
                    updateStatus { $0 = LiveCaptureStatus() }
                    isRunning.withLock { $0 = false }
                    overlay.model.isCaptioning = false
                    overlay.model.isPaused = false
                    await overlay.hide()
                    overlay.model.reset()
                case .starting, .stopping:
                    break
                }
            }
        }
        Task { @MainActor [self] in
            for await event in events {
                if case .paused = event { overlay.setPaused(true) }
                if case .resumed = event { overlay.setPaused(false) }
                var denied = false
                if case .captureProblem(.captureSilent) = event { denied = await audio.captureDenied() }
                if case .captureState(let health) = event {
                    if health == .permissionSuspected { denied = await audio.captureDenied() }
                    let isDenied = denied
                    updateStatus {
                        $0.health = health == .running ? nil : health
                        $0.permissionDenied = isDenied
                    }
                }
                if let notice = Self.notice(for: event, permissionDenied: denied) { noticeBus.send(notice) }
            }
        }
    }

    private func updateStatus(_ change: @Sendable (inout LiveCaptureStatus) -> Void) {
        let next = status.withLock { value -> LiveCaptureStatus in
            change(&value)
            return value
        }
        statusBus.send(next)
    }

    func captureStatus() -> AsyncStream<LiveCaptureStatus> {
        var now = status.withLock { $0 }
        if now.selection == nil, isRunning.withLock({ $0 }) { now.selection = audio.selection }
        return statusBus.stream(initial: now)
    }
    func retryComputerAudio() async { await session.retryComputerAudio() }
    func trackLevels() -> AsyncStream<LiveTrackLevels> { audio.trackLevels() }

    static func notice(for event: LiveSessionEvent, permissionDenied: Bool = false) -> LiveNotice? {
        return switch event {
        // Shown from `captureStatus`, with its actions.
        case .captureState: nil
        case .paused: LiveNotice(kind: .paused, message: "Paused. Audio is not being transcribed.")
        case .resumed: LiveNotice(kind: .resumed, message: "Resumed.")
        case .deviceFallback(let name):
            LiveNotice(kind: .info, message: "The input device went away. Using \(name ?? "the system default") instead.")
        case .captureProblem(let error):
            if case .captureSilent = error {
                silentNotice(permissionDenied: permissionDenied)
            } else {
                LiveNotice(
                    kind: .problem,
                    message: CaptureErrorText.message(for: error, microphone: true, computerAudio: true)
                        ?? "Audio capture was interrupted.")
            }
        case .captureResumed: LiveNotice(kind: .info, message: "Sound is arriving again.")
        case .speakerLimitReached: LiveNotice(kind: .info, message: "More than four speakers. Extra voices are labelled More speakers.")
        case .engineNotice(let message): LiveNotice(kind: .info, message: message)
        case .translationFailed(let reason):
            LiveNotice(kind: .warning, message: "Translation could not finish: \(reason). Original captions are still available.")
        case .checkpointFailed(let reason): LiveNotice(kind: .warning, message: "Could not save the transcript so far: \(reason)")
        }
    }

    /// Silence alone proves nothing: permission is named as the cause only when macOS says it is denied.
    private static func silentNotice(permissionDenied: Bool) -> LiveNotice {
        if permissionDenied {
            return LiveNotice(
                kind: .problem,
                message: "Earmark does not have permission to record this audio. Allow it in System Settings.")
        }
        return LiveNotice(kind: .warning, message: "No sound is arriving from the selected source yet.")
    }

    private func presentationPreset(_ base: CaptionPreset) async -> CaptionPreset {
        var result = base
        result.showTranslation = await session.translatesCaptions
        if !result.showTranslation { result.translatedOnly = false }
        return result
    }

    // MARK: LiveSessionExtras

    func setPaused(_ paused: Bool) async {
        if paused { await session.pause() } else { await session.resume() }
    }

    func isPaused() async -> Bool { session.isPaused }

    func levels() -> AsyncStream<Float> { audio.levels() }
    func notices() -> AsyncStream<LiveNotice> { noticeBus.stream() }

    func setOverlayEnabled(_ enabled: Bool) async {
        await settings.set(enabled, for: SettingsKey.liveOverlayEnabled)
        guard isRunning.withLock({ $0 }) else { return }
        if enabled { await overlay.show(preset: await presentationPreset(await presetStore.activeOrDefault())) } else { await overlay.hide() }
    }

    func isOverlayEnabled() async -> Bool { await settings.value(for: SettingsKey.liveOverlayEnabled, as: Bool.self) ?? true }

    func presets() async -> [CaptionPreset] { (try? await presetStore.all()) ?? CaptionPresetCatalog.builtIns }
    func activePreset() async -> CaptionPreset { await presetStore.activeOrDefault() }
    func setActivePreset(_ id: PresetID) async {
        await presetStore.setActive(id)
        if isRunning.withLock({ $0 }), await isOverlayEnabled() { await overlay.show(preset: await presentationPreset(await presetStore.activeOrDefault())) }
    }

    func commit(_ preset: CaptionPreset) async -> CaptionPreset {
        var result = preset
        do {
            if CaptionPresetCatalog.isBuiltIn(preset.id) || preset.isBuiltIn {
                result = try await presetStore.saveAs(preset, name: "\(preset.name) (custom)")
                await presetStore.setActive(result.id)
            } else {
                try await presetStore.update(preset)
            }
        } catch {
            AppLog.logger("liveExtras").error("Could not save caption preset: \(String(describing: error), privacy: .public)")
        }
        if isRunning.withLock({ $0 }), await isOverlayEnabled() { await overlay.show(preset: await presentationPreset(result)) }
        return result
    }
}

extension CaptionPresetStore {
    fileprivate func activeOrDefault() async -> CaptionPreset {
        (try? await activePreset()) ?? CaptionPresetCatalog.defaultPreset
    }
}

extension PermissionsServicing {
    /// Records that computer audio really arrived, so a permission state macOS cannot report reads as granted.
    func audioActivityReport() -> (@Sendable () async -> Void)? {
        guard let service = self as? PermissionsService else { return nil }
        return { await service.reportAudioActivity(.systemAudioRecording) }
    }
}
