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

    /// The next lanes count time from `hostTime` (a meeting's recording clock) until this is set to nil.
    func shareOrigin(_ hostTime: UInt64?) { sharedOrigin.withLock { $0 = hostTime } }

    /// What the current computer lane is called in the capture states.
    private let computerName = OSAllocatedUnfairLock(initialState: CaptureStateText.computerAudio)
    var computerAudioName: String { computerName.withLock { $0 } }

    /// Whether macOS says one of the permissions live capture uses is denied.
    func captureDenied() async -> Bool {
        if await permissions.status(.systemAudioRecording) == .denied { return true }
        return await permissions.status(.microphone) == .denied
    }

    func lanes(for source: CaptureSource) async throws -> [LiveAudioLane] {
        let name = CaptureStateText.name(of: source.computerAudio)
        computerName.withLock { $0 = name }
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
        func computer(_ target: SystemAudioTarget) -> any AudioSource {
            if let shared = captures.lent(.computer) { return shared }
            return SystemAudioSource(
                target: target, configuration: configuration, permissions: permissions, features: features,
                onAudio: permissions.audioActivityReport())
        }
        let lanes: [LiveAudioLane]
        switch source {
        case .mic(let uid):
            lanes = [LiveAudioLane(source: mic(uid), diarize: false)]
        case .system:
            lanes = [LiveAudioLane(source: computer(.system))]
        case .app(let bundleID):
            lanes = [LiveAudioLane(source: computer(.app(bundleID: bundleID)))]
        case .micAndSystem(let uid, let labelled):
            // Both lanes feed one caption list; labelled lanes tag the mic "You" and the system audio "Them".
            lanes = [
                LiveAudioLane(label: labelled ? "You" : nil, source: mic(uid), diarize: false),
                LiveAudioLane(label: labelled ? "Them" : nil, source: computer(.system)),
            ]
        case .computer(let audio, let microphone):
            let others = LiveAudioLane(label: microphone == nil ? nil : "Them", source: computer(try SystemAudioTarget(audio, features: features)))
            if let microphone {
                lanes = [LiveAudioLane(label: "You", source: mic(microphone.deviceUID), diarize: false), others]
            } else {
                lanes = [others]
            }
        }
        laneLevels.withLock { $0 = [:] }
        for (index, lane) in lanes.enumerated() {
            let stream = lane.source.levels
            Task.detached { [levelBus, laneLevels] in
                for await level in stream {
                    let loudest = laneLevels.withLock { levels -> Float in
                        levels[index] = level
                        return levels.values.max() ?? level
                    }
                    levelBus.send(loudest)
                }
                laneLevels.withLock { _ = $0.removeValue(forKey: index) }
                levelBus.send(laneLevels.withLock { $0.values.max() ?? 0 })
            }
        }
        return lanes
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
                if case .captureState(.permissionSuspected) = event { denied = await audio.captureDenied() }
                if let notice = Self.notice(for: event, permissionDenied: denied, computerAudio: audio.computerAudioName) { noticeBus.send(notice) }
            }
        }
    }

    static func notice(
        for event: LiveSessionEvent, permissionDenied: Bool = false, computerAudio: String = CaptureStateText.computerAudio
    ) -> LiveNotice? {
        if case .captureState(let health) = event {
            return stateNotice(health, permissionDenied: permissionDenied, computerAudio: computerAudio)
        }
        return switch event {
        // Handled above.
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

    private static func stateNotice(_ health: AudioSourceHealth, permissionDenied: Bool, computerAudio: String) -> LiveNotice? {
        if health == .permissionSuspected, permissionDenied { return silentNotice(permissionDenied: true) }
        guard let message = CaptureStateText.message(for: health, name: computerAudio) else { return nil }
        var kind = LiveNotice.Kind.warning
        if health == .quiet { kind = .info }
        if health == .waitingForApp { kind = .info }
        return LiveNotice(kind: kind, message: message)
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
