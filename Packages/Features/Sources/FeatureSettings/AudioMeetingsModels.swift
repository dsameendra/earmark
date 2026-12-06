import AppCore
import FeatureSupport
import Foundation
import Observation

/// Audio: global input device with per-feature overrides, voice processing (SET-AC-09).
@MainActor @Observable
public final class AudioSettingsModel {
    public private(set) var inputs: [AudioDevice] = []
    public private(set) var systemDefaultName: String?
    /// Empty string means "System Default" (global) or "Use global" (overrides).
    public let globalDevice: Pref<String>
    public let liveDevice: Pref<String>
    public let meetingsDevice: Pref<String>
    public let dictationDevice: Pref<String>
    public let voiceProcessing: Pref<Bool>
    public private(set) var inputLevel: Float = 0
    public private(set) var isTestingMicrophone = false
    public private(set) var meterError: String?
    /// True when the last test failed because microphone access is missing (the pane then offers "Request access").
    public private(set) var meterNeedsPermission = false
    /// Set when the chosen device is not connected, so the test used the system default instead.
    public private(set) var meterNote: String?
    /// True when the default output is speakers: a mic that hears system audio can echo it into captions.
    public private(set) var outputIsSpeakers = false
    public let microphoneSettingsURL: URL?
    /// Microphone permission gate for the inline "Request access" in this pane (nil without a permissions service).
    public let permissionGate: PermissionGateModel?
    public var canTestMicrophone: Bool { microphonePreview != nil }

    @ObservationIgnored private let provider: any AudioDeviceProviding
    @ObservationIgnored private let store: any SettingsStore
    @ObservationIgnored private var knownNames: [String: String] = [:]
    @ObservationIgnored private let microphonePreview: (@Sendable (String?) -> any AudioSource)?
    @ObservationIgnored private let sourceErrors: (@Sendable (any AudioSource) -> AsyncStream<AppError>)?
    @ObservationIgnored private var meterSource: (any AudioSource)?
    @ObservationIgnored private var meterTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var meterGeneration = 0

    public init(
        provider: any AudioDeviceProviding, store: any SettingsStore, microphonePreview: (@Sendable (String?) -> any AudioSource)? = nil,
        microphoneSettingsURL: URL? = nil, sourceErrors: (@Sendable (any AudioSource) -> AsyncStream<AppError>)? = nil,
        permissions: (any PermissionsServicing)? = nil
    ) {
        self.provider = provider
        self.store = store
        permissionGate = permissions.map { PermissionGateModel(kinds: [.microphone], service: $0) }
        self.microphonePreview = microphonePreview
        self.microphoneSettingsURL = microphoneSettingsURL
        self.sourceErrors = sourceErrors
        globalDevice = Pref(SettingsKey.inputDeviceUID, default: "", store: store)
        liveDevice = Pref(SettingsKey.liveInputDeviceUID, default: "", store: store)
        meetingsDevice = Pref(SettingsKey.meetingsInputDeviceUID, default: "", store: store)
        dictationDevice = Pref(SettingsKey.dictationInputDeviceUID, default: "", store: store)
        voiceProcessing = Pref(SettingsKey.voiceProcessing, default: false, store: store)
    }

    public func load() async {
        await globalDevice.load()
        await liveDevice.load()
        await meetingsDevice.load()
        await dictationDevice.load()
        await voiceProcessing.load()
        knownNames = await store.value(for: SettingsKey.knownInputDeviceNames, as: [String: String].self) ?? [:]
        await refreshDevices()
    }

    /// Follows device hot-plug until cancelled.
    public func observe() async {
        for await _ in provider.changes() { await refreshDevices() }
    }

    private func refreshDevices() async {
        inputs = await provider.devices().filter(\.isInput)
        systemDefaultName = await provider.defaultInput()?.name
        outputIsSpeakers = !(await provider.defaultOutputLooksLikeHeadphones())
        var names = knownNames
        for device in inputs { names[device.id] = device.name }
        if names != knownNames {
            knownNames = names
            await store.set(names, for: SettingsKey.knownInputDeviceNames)
        }
    }

    /// Effective device UID for a feature override (`nil` means the system default).
    public func effectiveDevice(override: Pref<String>) -> String? {
        MicrophonePreference.resolve(override: override.value, global: globalDevice.value)
    }

    /// True when a stored UID no longer matches any connected input (device unplugged).
    public func isMissing(_ uid: String) -> Bool { !uid.isEmpty && !inputs.contains { $0.id == uid } }

    /// Picker text for a connected input. Same-named devices are told apart by transport ("USB", "Bluetooth").
    public func label(for device: AudioDevice) -> String {
        guard inputs.contains(where: { $0.id != device.id && $0.name == device.name }) else { return device.name }
        return "\(device.name) (\(device.transportLabel ?? String(device.id.suffix(4))))"
    }

    /// Picker text for a stored UID whose device is not connected.
    public func missingLabel(_ uid: String) -> String {
        knownNames[uid].map { "\($0) (disconnected)" } ?? "Disconnected device"
    }

    /// "System default" row, naming what the default currently is.
    public var systemDefaultTitle: String { "System default\(systemDefaultName.map { " (\($0))" } ?? "")" }

    /// One line under a feature's picker saying which microphone it will really use right now.
    public func usage(for feature: MicrophonePreference.Feature) -> String {
        let override: Pref<String> =
            switch feature {
            case .live: liveDevice
            case .meetings: meetingsDevice
            case .dictation: dictationDevice
            }
        guard let uid = effectiveDevice(override: override) else { return "Uses \(systemDefaultName ?? "the system default input")." }
        if let device = inputs.first(where: { $0.id == uid }) { return "Uses \(label(for: device))." }
        return "\(missingLabel(uid)): using \(systemDefaultName ?? "the system default") until it is reconnected."
    }

    /// Shown when mic and system audio capture can feed each other: speakers as output and no voice processing.
    public var echoWarning: String? {
        guard outputIsSpeakers, !voiceProcessing.value else { return nil }
        return "Audio playing through your speakers can reach the microphone and appear twice in captions. "
            + "Use headphones, or turn on voice processing."
    }

    /// Starts an explicit microphone test. Closing the pane or pressing Stop releases capture.
    public func startMicrophoneTest() async {
        guard !isTestingMicrophone, let microphonePreview else { return }
        meterGeneration += 1
        let generation = meterGeneration
        isTestingMicrophone = true
        meterError = nil
        meterNeedsPermission = false
        let chosen = globalDevice.value.isEmpty ? nil : globalDevice.value
        meterNote = nil
        if let chosen, isMissing(chosen) {
            meterNote = "\(missingLabel(chosen)). Testing \(systemDefaultName ?? "the system default input") instead."
        }
        let source = microphonePreview(meterNote == nil ? chosen : nil)
        meterSource = source
        let levels = source.levels
        let health = source.health
        let errors = sourceErrors?(source)
        do {
            let chunks = try await source.start()
            guard generation == meterGeneration else {
                await source.stop()
                return
            }
            observeMeter(chunks: chunks, levels: levels, health: health, errors: errors, generation: generation)
        } catch {
            await source.stop()
            guard generation == meterGeneration else { return }
            meterSource = nil
            isTestingMicrophone = false
            let (message, needsPermission) = Self.describeStartFailure(error)
            meterError = message
            meterNeedsPermission = needsPermission
            if needsPermission { await permissionGate?.load() }
        }
    }

    /// A different message per cause, and whether the pane should offer to request microphone access.
    static func describeStartFailure(_ error: any Error) -> (message: String, needsPermission: Bool) {
        switch error as? AppError {
        case .permissionDenied:
            return ("Earmark does not have microphone access. Allow it to test the microphone.", true)
        case .deviceUnavailable:
            return ("The microphone is not available. Reconnect it or choose another input, then test again.", false)
        default:
            return ("The microphone test could not start. \(error.localizedDescription)", false)
        }
    }

    private func observeMeter(
        chunks: AsyncStream<AudioChunk>, levels: AsyncStream<Float>, health: AsyncStream<AudioSourceHealth>,
        errors: AsyncStream<AppError>?, generation: Int
    ) {
        meterTasks = [
            Task { [weak self] in
                for await _ in chunks { guard !Task.isCancelled else { return } }
                guard !Task.isCancelled else { return }
                await self?.finishMicrophoneTest(
                    generation: generation, message: "The microphone test stopped. Check the input device.")
            },
            Task { [weak self] in
                for await level in levels {
                    guard !Task.isCancelled else { return }
                    self?.inputLevel = min(1, max(0, level))
                }
                guard !Task.isCancelled else { return }
                await self?.finishMicrophoneTest(generation: generation, message: "The microphone stopped providing input levels.")
            },
            Task { [weak self] in
                for await status in health {
                    guard !Task.isCancelled else { return }
                    switch status {
                    case .silent:
                        await self?.finishMicrophoneTest(
                            generation: generation, message: "No audio was received. Check microphone access and the selected input.")
                        return
                    case .stopped:
                        await self?.finishMicrophoneTest(generation: generation, message: "The microphone test stopped.")
                        return
                    // The last four are tap states; a microphone test never sees them.
                    case .running, .deviceChanged, .interrupted, .waitingForApp, .quiet, .reconnecting, .permissionSuspected: break
                    }
                }
            },
        ]
        if let errors {
            meterTasks.append(
                Task { [weak self] in
                    for await error in errors {
                        guard !Task.isCancelled else { return }
                        await self?.finishMicrophoneTest(generation: generation, message: "The microphone test stopped: \(error)")
                        return
                    }
                })
        }
    }

    isolated deinit {
        for task in meterTasks { task.cancel() }
    }

    public func stopMicrophoneTest() async {
        meterGeneration += 1
        for task in meterTasks { task.cancel() }
        meterTasks = []
        meterNote = nil
        let source = meterSource
        meterSource = nil
        isTestingMicrophone = false
        inputLevel = 0
        await source?.stop()
    }

    private func finishMicrophoneTest(generation: Int, message: String) async {
        guard generation == meterGeneration else { return }
        meterError = message
        await stopMicrophoneTest()
    }
}

/// Meetings: per-app behavior (default Ask first), grace period, quiet hours, exclusions, consent notice (SET-AC-10).
@MainActor @Observable
public final class MeetingsSettingsModel {
    public private(set) var policies: [MeetingApp: MeetingPolicy] = [:]
    public let consentNotice: Pref<Bool>
    public let storageLocation: Pref<String>
    public let videoQuality: Pref<MeetingVideoQuality>
    /// Automatic slide capture while video records (1.2.4 N4).
    public let autoSlides: Pref<Bool>
    public let autoSlidesSensitivity: Pref<SlideCaptureSensitivity>
    public let autoSlidesMaximum: Pref<Int>
    /// Minutes to wait for a call to come back after the connection is lost (N5); 2 to 60.
    public let resumeMinutes: Pref<Int>
    /// The audio sources of each app's meetings, the same values the Meetings screen edits.
    public private(set) var sources: [MeetingApp: MeetingSourceChoice] = [:]

    @ObservationIgnored private let store: any SettingsStore
    @ObservationIgnored private var lastSave: Task<Void, Never>?
    @ObservationIgnored private var lastSourceSave: Task<Void, Never>?
    @ObservationIgnored private let audioApps: (any AudioAppListing)?
    @ObservationIgnored private let features: CaptureFeatures

    public init(store: any SettingsStore, audioApps: (any AudioAppListing)? = nil, features: CaptureFeatures = .off) {
        self.audioApps = audioApps
        self.features = features
        self.store = store
        consentNotice = Pref(SettingsKey.meetingConsentNotice, default: true, store: store)
        storageLocation = Pref(SettingsKey.meetingStorageLocation, default: "", store: store)
        videoQuality = Pref(SettingsKey.meetingVideoQuality, default: .suggested(), store: store)
        autoSlides = Pref(SettingsKey.autoSlidesEnabled, default: true, store: store)
        autoSlidesSensitivity = Pref(SettingsKey.autoSlidesSensitivity, default: .balanced, store: store)
        autoSlidesMaximum = Pref(SettingsKey.autoSlidesMaximum, default: SlideCaptureTuning.defaultMaximum, store: store)
        resumeMinutes = Pref(SettingsKey.meetingResumeMinutes, default: ConnectionResumeMachine.defaultWindowMinutes, store: store)
        for app in MeetingApp.allCases { policies[app] = MeetingPolicy(app: app) }
    }

    public func load() async {
        for app in MeetingApp.allCases {
            policies[app] =
                await store.value(for: SettingsKey.meetingPolicy(app.rawValue), as: MeetingPolicy.self) ?? MeetingPolicy(app: app)
            await lastSourceSave?.value
            sources[app] = await store.value(for: SettingsKey.meetingSources(app.rawValue), as: MeetingSourceChoice.self)
        }
        await consentNotice.load()
        await storageLocation.load()
        await videoQuality.load()
        await autoSlides.load()
        await autoSlidesSensitivity.load()
        await autoSlidesMaximum.load()
        await resumeMinutes.load()
    }

    public func policy(for app: MeetingApp) -> MeetingPolicy { policies[app] ?? MeetingPolicy(app: app) }

    public func sourceChoice(for app: MeetingApp) -> MeetingSourceChoice { sources[app] ?? MeetingSourceChoice() }

    /// Changes at once, saves in order (a switch must not snap back).
    public func applySource(_ app: MeetingApp, _ change: (inout MeetingSourceChoice) -> Void) {
        var choice = sourceChoice(for: app)
        change(&choice)
        sources[app] = choice
        let store = store
        let saved = choice
        let previous = lastSourceSave
        lastSourceSave = Task {
            await previous?.value
            await store.set(saved, for: SettingsKey.meetingSources(app.rawValue))
        }
    }

    /// "Meeting app (Zoom)", "All apps", "Off" or the apps picked.
    public func computerAudioName(for app: MeetingApp) -> String {
        let choice = sourceChoice(for: app)
        if let custom = choice.custom, choice.computerAudio == .meetingApp { return AudioSourceText.computerName(custom) }
        switch choice.computerAudio {
        case .off: return "Off"
        case .allApps: return "All apps"
        case .meetingApp: return app.isBrowserCall ? "Meeting app (the browser in the call)" : "Meeting app (\(app.title))"
        }
    }

    public func makeSourcePicker(for app: MeetingApp) -> SourcePickerModel {
        let audio = sourceChoice(for: app).resolved(meetingApps: app.knownMeetingApps)
        return SourcePickerModel(
            selection: LiveSourceSelection(microphone: false, computerAudio: audio), listing: audioApps, settings: store,
            features: features, showsMicrophone: false)
    }

    public func finishSourcePicker(_ picker: SourcePickerModel, for app: MeetingApp) async {
        guard picker.canFinish else { return }
        let audio = picker.computerAudio
        applySource(app) { $0.choose(audio, meetingApps: app.knownMeetingApps) }
        await picker.remember()
    }

    /// Back to the app's own audio, or the browser in the call.
    public func useMeetingApp(for app: MeetingApp) {
        applySource(app) {
            $0.computerAudio = .meetingApp
            $0.custom = nil
        }
    }

    public func update(_ app: MeetingApp, _ change: (inout MeetingPolicy) -> Void) async {
        var policy = policy(for: app)
        change(&policy)
        policy.autoStopGraceSeconds = min(max(policy.autoStopGraceSeconds, 0), 300)
        policies[app] = policy
        await store.set(policy, for: SettingsKey.meetingPolicy(app.rawValue))
    }

    /// The Meetings screen edits the same policies. Without this, the next edit here would write the old values back.
    public func observe() async {
        let streams = MeetingApp.allCases.map { ($0, store.changes(for: SettingsKey.meetingPolicy($0.rawValue))) }
        await withTaskGroup(of: Void.self) { group in
            for (app, stream) in streams {
                group.addTask { for await _ in stream { await self.reload(app) } }
            }
            for app in MeetingApp.allCases {
                let changes = store.changes(for: SettingsKey.meetingSources(app.rawValue))
                group.addTask { for await _ in changes { await self.reloadSource(app) } }
            }
        }
    }

    private func reloadSource(_ app: MeetingApp) async {
        let pending = lastSourceSave
        await pending?.value
        let stored = await store.value(for: SettingsKey.meetingSources(app.rawValue), as: MeetingSourceChoice.self)
        guard pending == lastSourceSave, let stored, stored != sources[app] else { return }
        sources[app] = stored
    }

    private func reload(_ app: MeetingApp) async {
        let pending = lastSave
        await pending?.value
        let stored = await store.value(for: SettingsKey.meetingPolicy(app.rawValue), as: MeetingPolicy.self)
        // A change made here while reading wins; its own save reports again.
        guard pending == lastSave, let stored, stored != policies[app] else { return }
        policies[app] = stored
    }

    /// Applies a change immediately and saves it in the background. SwiftUI bindings need the value to change in the same
    /// call (the async `update` returned before the model changed, so the control snapped back and never refreshed).
    public func apply(_ app: MeetingApp, _ change: (inout MeetingPolicy) -> Void) {
        var policy = policy(for: app)
        change(&policy)
        policy.autoStopGraceSeconds = min(max(policy.autoStopGraceSeconds, 0), 300)
        policies[app] = policy
        let store = store
        let key = SettingsKey.meetingPolicy(app.rawValue)
        // Saves run in order, so a quick second change is never overwritten by the first.
        let previous = lastSave
        lastSave = Task {
            await previous?.value
            await store.set(policy, for: key)
        }
    }

    public func setBehavior(_ behavior: MeetingBehavior, for app: MeetingApp) async {
        await update(app) { $0.behavior = behavior }
    }

    public func setQuietHours(_ range: ClosedRange<Int>?, for app: MeetingApp) async {
        await update(app) { $0.quietHours = range.map { max(0, $0.lowerBound)...min(24, $0.upperBound) } }
    }

    /// Adds a keyword (case-insensitive de-duplicated) to the exclusion list.
    public func addExclusion(_ keyword: String, for app: MeetingApp) async {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        await update(app) { policy in
            if !policy.excludedKeywords.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                policy.excludedKeywords.append(trimmed)
            }
        }
    }

    public func removeExclusion(_ keyword: String, for app: MeetingApp) async {
        await update(app) { $0.excludedKeywords.removeAll { $0 == keyword } }
    }
}
