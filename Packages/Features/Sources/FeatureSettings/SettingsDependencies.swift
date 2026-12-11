import AppCore
import FeatureSupport
import Foundation
import LiveCaptions
import ServiceManagement
import os

/// Registers the app as a login item (SET-AC-02).
public protocol LaunchAtLoginControlling: Sendable {
    var isEnabled: Bool { get }
    func setEnabled(_ enabled: Bool) throws
}

/// `SMAppService.mainApp`-backed implementation.
public struct SMAppServiceLaunchAtLogin: LaunchAtLoginControlling {
    public init() {}
    public var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    public func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}

/// In-memory login item for tests and previews.
public final class InMemoryLaunchAtLogin: LaunchAtLoginControlling {
    private let state = OSAllocatedUnfairLock(initialState: false)
    public init() {}
    public var isEnabled: Bool { state.withLock { $0 } }
    public func setEnabled(_ enabled: Bool) throws { state.withLock { $0 = enabled } }
}

/// Everything the Settings scene needs, expressed as AppCore protocols (built by the composition root).
public struct SettingsDependencies: Sendable {
    /// Removes expired Recently Deleted items together with their library-owned media files; nil removes rows only.
    public var mediaPurger: MediaPurger?
    /// The Library's thumbnails, for the size line, Clear thumbnails and the library move; nil hides that section.
    public var thumbnails: ThumbnailService?
    public var store: any SettingsStore
    public var models: any ModelManaging
    /// Offline lookup of reviewed recipes. Never acquires weights or executes repository code.
    public var reviewedHuggingFaceModels: (@Sendable (String) throws -> [ModelID])?
    public var hardware: any HardwareTierProviding
    public var audioDevices: any AudioDeviceProviding
    /// Creates a microphone source only after the user chooses Test Microphone. Capture requests its permission at start.
    public var microphonePreview: (@Sendable (String?) -> any AudioSource)?
    /// Optional typed capture errors, supplied by the app without adding an AudioCapture dependency to Features.
    public var microphonePreviewErrors: (@Sendable (any AudioSource) -> AsyncStream<AppError>)?
    /// Explicit update actions, absent in development builds without a signed update feed.
    public var checkForUpdates: (@MainActor @Sendable () -> Void)?
    public var automaticUpdateChecks: (@MainActor @Sendable () -> Bool)?
    public var setAutomaticUpdateChecks: (@MainActor @Sendable (Bool) -> Void)?
    public var permissions: any PermissionsServicing
    public var rules: any RuleRepository
    public var presets: any PresetRepository
    public var hotkeys: (any HotkeyServicing)?
    public var transcripts: (any TranscriptRepository)?
    /// Global hotkey health for Settings > Shortcuts (nil when no hotkey service is wired).
    public var hotkeyDiagnostics: (any HotkeyDiagnosing)?
    /// Retries a failed global hotkey registration (after the user grants access).
    public var retryHotkeys: (@Sendable () async -> Void)?
    public var launchAtLogin: any LaunchAtLoginControlling
    /// Connected displays for the caption overlay picker (nil means the system's).
    public var displays: (any DisplayProviding)?
    /// Moves the live caption overlay and shows the test caption (nil disables the preview).
    public var overlayPlacement: (any OverlayPlacementControlling)?
    /// Voice profile storage for Settings > Privacy (nil hides the section).
    public var voiceProfiles: (any VoiceProfileRepository)?
    /// Removes regenerable caches and returns the bytes freed.
    public var clearCaches: @Sendable () async -> Int64
    /// Meeting detection readings and the test prompt for Settings > Meetings (nil hides the diagnostics section).
    public var meetingDiagnostics: (any MeetingDiagnosing)?
    /// On-device summaries and chat, for the Intelligence pane's status row (nil shows it as unavailable).
    public var intelligence: (any IntelligenceServicing)?
    /// The apps a source picker offers; nil leaves only recent apps.
    public var audioApps: (any AudioAppListing)?
    /// The hardware-unverified capture behaviour this run uses (SCR-025).
    public var captureFeatures: CaptureFeatures = .off
    /// Keys, consent and models for the AI providers (nil hides the provider section).
    public var aiProviders: (any AIProviderManaging)?
    /// Deletes every saved chat conversation.
    public var clearAllChats: (@Sendable () async -> Void)?
    /// Automatic cleanup of old meeting recordings (nil hides that section).
    public var mediaCleanup: MediaCleanupService?
    /// Moves meeting videos into the chosen video folder (nil hides the move offer).
    public var videoMover: MeetingVideoMover?
    /// The folder new meeting recordings are written to first (the default for videos); nil shows no path.
    public var recordingsRoot: (@Sendable () async -> URL)?

    public init(
        store: any SettingsStore, models: any ModelManaging, hardware: any HardwareTierProviding,
        audioDevices: any AudioDeviceProviding, permissions: any PermissionsServicing, rules: any RuleRepository,
        presets: any PresetRepository, hotkeys: (any HotkeyServicing)? = nil, transcripts: (any TranscriptRepository)? = nil,
        hotkeyDiagnostics: (any HotkeyDiagnosing)? = nil, retryHotkeys: (@Sendable () async -> Void)? = nil,
        launchAtLogin: any LaunchAtLoginControlling = SMAppServiceLaunchAtLogin(),
        displays: (any DisplayProviding)? = nil, overlayPlacement: (any OverlayPlacementControlling)? = nil,
        voiceProfiles: (any VoiceProfileRepository)? = nil,
        microphonePreview: (@Sendable (String?) -> any AudioSource)? = nil,
        clearCaches: @escaping @Sendable () async -> Int64 = { SettingsDependencies.clearDefaultCaches() }
    ) {
        self.store = store
        self.models = models
        self.hardware = hardware
        self.audioDevices = audioDevices
        self.microphonePreview = microphonePreview
        self.permissions = permissions
        self.rules = rules
        self.presets = presets
        self.hotkeys = hotkeys
        self.transcripts = transcripts
        self.hotkeyDiagnostics = hotkeyDiagnostics
        self.retryHotkeys = retryHotkeys
        self.launchAtLogin = launchAtLogin
        self.displays = displays
        self.overlayPlacement = overlayPlacement
        self.voiceProfiles = voiceProfiles
        self.clearCaches = clearCaches
    }

    /// Placeholder wiring used when the app only supplies a `SettingsStore`.
    public static func standalone(store: any SettingsStore) -> SettingsDependencies {
        SettingsDependencies(
            store: store, models: StaticModels(), hardware: PlaceholderHardware(), audioDevices: PlaceholderAudioDevices(),
            permissions: PlaceholderPermissions(), rules: InMemoryRuleRepository(), presets: InMemoryPresetRepository())
    }

    /// This app's folder in the user caches directory.
    public static var defaultCachesDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent(AppLog.subsystem)
    }

    /// Deletes the contents of this app's folder in the user caches directory.
    public static func clearDefaultCaches() -> Int64 {
        let fm = FileManager.default
        guard let base = defaultCachesDirectory,
            let items = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
        else { return 0 }
        var freed: Int64 = 0
        for item in items {
            let size = (try? item.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0
            if (try? fm.removeItem(at: item)) != nil { freed += Int64(size) }
        }
        return freed
    }
}

/// In-memory `RuleRepository` (tests, previews, standalone wiring).
public actor InMemoryRuleRepository: RuleRepository {
    private var ignore: [IgnoreRule]
    private var replacements: [ReplacementRule]
    public init(ignore: [IgnoreRule] = [], replacements: [ReplacementRule] = []) {
        self.ignore = ignore
        self.replacements = replacements
    }
    public func ignoreRules() -> [IgnoreRule] { ignore }
    public func saveIgnoreRule(_ rule: IgnoreRule) {
        if let index = ignore.firstIndex(where: { $0.id == rule.id }) { ignore[index] = rule } else { ignore.append(rule) }
    }
    public func removeIgnoreRule(_ id: RuleID) { ignore.removeAll { $0.id == id } }
    public func replaceAllIgnoreRules(_ rules: [IgnoreRule]) { ignore = rules }
    public func replacementRules() -> [ReplacementRule] { replacements }
    public func saveReplacementRule(_ rule: ReplacementRule) {
        if let index = replacements.firstIndex(where: { $0.id == rule.id }) {
            replacements[index] = rule
        } else {
            replacements.append(rule)
        }
    }
    public func removeReplacementRule(_ id: RuleID) { replacements.removeAll { $0.id == id } }
}

/// In-memory `PresetRepository` (tests, previews, standalone wiring).
public actor InMemoryPresetRepository: PresetRepository {
    private var caption: [CaptionPreset]
    private var export: [ExportPreset]
    public init(caption: [CaptionPreset] = [], export: [ExportPreset] = []) {
        self.caption = caption
        self.export = export
    }
    public func captionPresets() -> [CaptionPreset] { caption }
    public func save(_ preset: CaptionPreset) {
        if let index = caption.firstIndex(where: { $0.id == preset.id }) { caption[index] = preset } else { caption.append(preset) }
    }
    public func exportPresets() -> [ExportPreset] { export }
    public func save(_ preset: ExportPreset) {
        if let index = export.firstIndex(where: { $0.id == preset.id }) { export[index] = preset } else { export.append(preset) }
    }
    public func softDeletePreset(_ id: PresetID) {
        if let index = caption.firstIndex(where: { $0.id == id }) { caption[index].deletedAt = Date() }
        if let index = export.firstIndex(where: { $0.id == id }) { export[index].deletedAt = Date() }
    }
}
