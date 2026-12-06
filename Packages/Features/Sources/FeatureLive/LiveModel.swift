import AppCore
import DesignSystem
import FeatureSupport
import Foundation
import Observation

/// Source choices offered for live captions (NAV-AC-13, MENU-AC-03).
public enum LiveSourceChoice: String, CaseIterable, Identifiable, Sendable {
    case mic, system, micAndSystem
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .mic: "Microphone"
        case .system: "System Audio"
        case .micAndSystem: "Mic + System"
        }
    }

    /// Symbol name for the picker (rule A3: symbols reach the view through the model).
    public var symbol: DSSymbol {
        switch self {
        case .mic: .dictation
        case .system: .systemAudio
        case .micAndSystem: .meetings
        }
    }

    /// Stock fallback name of `symbol`.
    public var systemImage: String { symbol.systemImageName }

    /// The stored form of this choice.
    public var selection: LiveSourceSelection {
        switch self {
        case .mic: .microphoneOnly
        case .system: LiveSourceSelection(microphone: false, computerAudio: .allApps)
        case .micAndSystem: LiveSourceSelection(microphone: true, computerAudio: .allApps)
        }
    }

    /// The choice that is exactly `selection`, nil for a per-app selection.
    public init?(selection: LiveSourceSelection) {
        guard let value = selection.legacyValue else { return nil }
        self.init(rawValue: value)
    }

    /// Whether the choice involves an input device.
    public var usesMicrophone: Bool { selection.microphone }

    /// The permissions this source needs.
    public var requiredPermissions: [PermissionKind] { selection.requiredPermissions }
}

/// Shared catalog-driven language choice, also used by the menu-bar controls.
public typealias LiveLanguageChoice = TranscriptionLanguageChoice

/// Drives the Live screen from `LiveSessionControlling` plus the optional `LiveSessionExtras`.
@MainActor @Observable
public final class LiveModel {
    public private(set) var state: LiveSessionState = .idle
    public private(set) var lines: [CaptionLine] = [] { didSet { summary = LiveSessionSummary(lines: lines) } }
    /// Counts for the side panel, kept here so the view does not walk every line each time it is drawn.
    public private(set) var summary = LiveSessionSummary(lines: [])
    public private(set) var languageChoices: [LiveLanguageChoice] = [.auto, .english]
    public var selection = LiveSourceSelection.microphoneOnly { didSet { if selection != oldValue { persistSelection() } } }
    /// The three simple choices of the source control; nil while a per-app selection is in use.
    public var source: LiveSourceChoice? {
        get { LiveSourceChoice(selection: selection) }
        set { if let newValue { selection = newValue.selection } }
    }
    public var language: LiveLanguageChoice = .english {
        didSet { if language != oldValue { persistLanguage() } }
    }
    /// `nil` means the system default input.
    public var deviceUID: String? { didSet { if deviceUID != oldValue { persist(SettingsKey.liveInputDeviceUID, deviceUID ?? "") } } }
    public var saveAsTranscript = false {
        didSet { if saveAsTranscript != oldValue { persist(SettingsKey.liveSaveAsTranscript, saveAsTranscript) } }
    }
    public var translationEnabled = false { didSet { saveTranslationPreferences() } }
    public var translationTarget = "" { didSet { saveTranslationPreferences() } }
    public var translationEngine = "auto" { didSet { saveTranslationPreferences() } }
    public var translationEngineChoices: [TranslationEngineChoice] {
        TranslationEngineChoice.choices(in: translationCatalog, selected: translationEngine)
    }
    private var translationCatalog: [ModelDescriptor] = []
    public private(set) var translationLanguages: [LanguageCode] = []
    public private(set) var translationPreparation: TranslationReadiness?
    @ObservationIgnored private let translation: (any TranslationPreparing)?
    @ObservationIgnored private var translationSaveTask: Task<Void, Never>?

    /// The name typed for the running or next saved session; empty keeps "Live captions <date>".
    public var sessionName = ""
    /// The transcript the running session writes, when it is the user's own.
    public private(set) var sessionTranscriptID: TranscriptID?
    @ObservationIgnored private var appliedName = ""
    @ObservationIgnored private var nameSaveTask: Task<Void, Never>?
    @ObservationIgnored private let transcripts: any TranscriptRepository
    public private(set) var overlayEnabled = true
    public private(set) var isPaused = false
    /// Smoothed 0...1 input level (0 when no session is running).
    public private(set) var level: Float = 0
    public private(set) var devices: [AudioDevice] = []
    /// Inputs that are really connected, `nil` until the first device read.
    @ObservationIgnored private var connectedDevices: [AudioDevice]?
    public private(set) var notice: LiveNotice?
    public private(set) var savedTranscriptID: TranscriptID?
    public private(set) var presets: [CaptionPreset] = []
    public private(set) var preset: CaptionPreset = CaptionPreset(name: "Subtle")

    /// What the running session listens to and what is happening with its computer audio.
    public private(set) var status = LiveCaptureStatus()
    public private(set) var trackLevels = LiveTrackLevels()
    /// The apps the Sources card describes.
    public private(set) var audioApps: [AudioApp] = []
    /// The source picker, while it is open.
    public var picker: SourcePickerModel?
    /// A meeting's captions can be hidden here without stopping anything.
    public private(set) var captionsHidden = false
    @ObservationIgnored private var overlayHiddenWithCaptions = false
    @ObservationIgnored private var meetingStatus = LiveCaptureStatus()

    /// Microphone and System Audio Recording; the banner shows only what the chosen source needs.
    @ObservationIgnored public let permissionGate: PermissionGateModel
    @ObservationIgnored private let live: any LiveSessionControlling
    @ObservationIgnored private let meetingCapture: (any MeetingCapturing)?
    /// The captions on screen belong to a running meeting: Stop here stops that meeting.
    public private(set) var meetingOwnsSession = false
    @ObservationIgnored private let extras: (any LiveSessionExtras)?
    @ObservationIgnored private let models: any ModelManaging
    @ObservationIgnored private let settings: any SettingsStore
    @ObservationIgnored private let audioDevices: any AudioDeviceProviding
    @ObservationIgnored private let listing: (any AudioAppListing)?
    @ObservationIgnored private let features: CaptureFeatures
    @ObservationIgnored private var isLoadingPreferences = false
    @ObservationIgnored private var languageSaveTask: Task<Void, Never>?
    @ObservationIgnored private var sourceSaveTask: Task<Void, Never>?

    public init(services: AppServices) {
        translation = services.translation
        live = services.live
        meetingCapture = services.meetingCapture
        extras = services.liveExtras
        settings = services.settings
        transcripts = services.transcripts
        models = services.models
        audioDevices = services.audioDevices
        listing = services.audioApps
        features = services.captureFeatures
        permissionGate = PermissionGateModel(kinds: [.microphone, .systemAudioRecording], service: services.permissions)
    }

    public var isRunning: Bool { state == .running || state == .starting }
    public var hasExtras: Bool { extras != nil }

    /// Why Start is unavailable, or `nil` when it can start.
    public var startDisabledReason: String? {
        // `devices` also lists a saved-but-unplugged microphone, so ask the connected list (nil until the first read).
        if !selection.isValid { return "Choose a microphone or computer audio" }
        if selection.microphone, let connected = connectedDevices, connected.isEmpty { return "No input device available" }
        if selection.microphone, connectedDevices == nil, devices.isEmpty { return "No input device available" }
        return nil
    }

    /// The preset editor is shown while captions can be styled (always, when the overlay is available).
    public var canEditPreset: Bool { extras != nil }

    // MARK: Following services

    /// Follows session state until cancelled.
    public func watchState() async {
        for await next in live.state() {
            // A later session (also one started from the menu bar) reports its own failures.
            if next == .starting || next == .running { startFailure = nil }
            if case .failed = next, let startFailure { state = .failed(startFailure) } else { state = next }
            // The meeting screen or the menu bar may have paused it while this page was away.
            if next == .running, let extras { isPaused = await extras.isPaused() }
            if !isRunning {
                level = 0
                isPaused = false
                trackLevels = LiveTrackLevels()
                if captionsHidden { await setCaptionsHidden(false) }
            }
            // Also covers a session started or stopped from the menu bar.
            switch next {
            case .running: await adoptSession()
            case .idle, .failed: await closeSession()
            case .starting, .stopping: break
            }
        }
    }

    // MARK: Sources

    /// What the control shows: the running session's choice, else the stored one.
    public var shownSelection: LiveSourceSelection {
        guard isRunning else { return selection }
        if meetingOwnsSession, let heard = meetingStatus.selection { return heard }
        return status.selection ?? selection
    }

    /// The running computer lane's state, whoever owns the session.
    public var captureHealth: AudioSourceHealth? {
        guard isRunning else { return nil }
        return meetingOwnsSession ? meetingStatus.health : status.health
    }

    public var permissionDenied: Bool { meetingOwnsSession ? meetingStatus.permissionDenied : status.permissionDenied }
    /// `<app>` in the words of plan 3.3.
    public var captureName: String { CaptureStateText.name(of: shownSelection.computerAudio) }
    public var sourceSummary: String { AudioSourceText.summary(shownSelection) }

    public func openSourcePicker() {
        picker = SourcePickerModel(
            selection: shownSelection, deviceUID: deviceUID, listing: listing, settings: settings, audioDevices: audioDevices,
            features: features, isRunning: isRunning)
    }

    /// Done in the picker: stores the choice, or changes what the running session hears.
    public func finishSourcePicker() async {
        guard let picker, picker.canFinish else { return }
        self.picker = nil
        await picker.remember()
        guard isRunning else {
            deviceUID = picker.deviceUID
            selection = picker.selection
            return
        }
        guard let audio = picker.computerAudio, audio != shownSelection.computerAudio, shownSelection.computerAudio != nil else {
            return
        }
        do {
            if meetingOwnsSession {
                // For this meeting only: the stored Live choice stays.
                try await meetingCapture?.changeComputerAudio(to: audio)
            } else {
                try await live.changeComputerAudio(to: audio)
                var next = selection
                next.computerAudio = audio
                selection = next
            }
        } catch {
            notice = LiveNotice(kind: .warning, message: CaptureErrorText.message(for: error, microphone: false, computerAudio: true) ?? "The source could not be changed.")
        }
    }

    public func retryComputerAudio() async {
        if meetingOwnsSession {
            await meetingCapture?.retryComputerAudio()
        } else {
            await extras?.retryComputerAudio()
        }
    }

    public func watchStatus() async {
        guard let extras else { return }
        for await next in extras.captureStatus() { status = next }
    }

    public func watchMeetingStatus() async {
        guard let meetingCapture else { return }
        for await next in meetingCapture.captureStatus() { meetingStatus = next }
    }

    public func watchTrackLevels() async {
        guard let extras else { return }
        for await next in extras.trackLevels() { trackLevels = isRunning ? next : LiveTrackLevels() }
    }

    public func watchApps() async {
        guard let listing else { return }
        for await next in listing.updates() { audioApps = next }
    }

    /// One stored choice: a source picked in the menu bar shows here too (B-26).
    public func watchStoredSource() async {
        let streams = [SettingsKey.liveSource, SettingsKey.liveSourceSelection, SettingsKey.liveInputDeviceUID]
            .map { settings.changes(for: $0) }
        await withTaskGroup(of: Void.self) { group in
            for stream in streams {
                group.addTask { for await _ in stream { await self.reloadStoredSource() } }
            }
        }
    }

    func reloadStoredSource() async {
        await sourceSaveTask?.value
        let override = await settings.value(for: SettingsKey.liveInputDeviceUID, as: String.self)
        if !isRunning, let override, !override.isEmpty, override != deviceUID {
            isLoadingPreferences = true
            deviceUID = override
            isLoadingPreferences = false
        }
        guard let stored = await LiveSourceSelection.stored(in: settings), stored != selection else { return }
        isLoadingPreferences = true
        selection = stored
        isLoadingPreferences = false
    }

    /// Hides or shows the captions of a running meeting; transcription and recording carry on.
    public func setCaptionsHidden(_ hidden: Bool) async {
        captionsHidden = hidden
        if hidden {
            overlayHiddenWithCaptions = overlayEnabled && extras != nil
            if overlayHiddenWithCaptions { await setOverlayEnabled(false) }
        } else if overlayHiddenWithCaptions {
            overlayHiddenWithCaptions = false
            await setOverlayEnabled(true)
        }
    }

    // MARK: Naming

    /// A name can be given to a session that is saved as a transcript. A meeting names its own.
    public var canNameSession: Bool {
        guard !meetingOwnsSession else { return false }
        return isRunning ? sessionTranscriptID != nil : saveAsTranscript
    }

    /// Writes the typed name to the running transcript. Safe to call again: a name already written is written again only
    /// when the transcript still has its generated name (a checkpoint saved over it), so a rename made on the transcript
    /// itself is not undone.
    public func commitSessionName() async {
        let name = sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let id = sessionTranscriptID else { return }
        let changed = name != appliedName
        appliedName = name
        let previous = nameSaveTask
        let transcripts = transcripts
        let task = Task {
            await previous?.value
            guard var header = try? await transcripts.transcript(id),
                changed || header.title.hasPrefix("Live captions ")
            else { return }
            header.title = name
            header.modifiedAt = Date()
            try? await transcripts.save(header)
        }
        nameSaveTask = task
        await task.value
    }

    private func adoptSession() async {
        guard await meetingCapture?.ownsLiveSession() != true, let id = await live.activeTranscriptID() else { return }
        // A different session than the one last seen: its name is not this one's.
        if let old = sessionTranscriptID, old != id { await closeSession() }
        sessionTranscriptID = id
        await commitSessionName()
    }

    /// The session that was being named is over. A name typed for the next one is kept.
    private func closeSession() async {
        guard sessionTranscriptID != nil else { return }
        await commitSessionName()
        sessionTranscriptID = nil
        sessionName = ""
        appliedName = ""
    }

    /// Follows caption lines until cancelled. Volatile lines finalize in place (same id).
    public func watchLines() async {
        for await next in live.lines() { lines = next }
    }

    /// Follows the input level meter until cancelled.
    public func watchLevels() async {
        guard let extras else { return }
        for await next in extras.levels() {
            guard isRunning else {
                level = 0
                continue
            }
            // Fast attack, slower release so the meter is readable.
            level = next > level ? next : level * 0.7 + next * 0.3
        }
    }

    /// Follows session notices (device fallback, silent capture, pause) until cancelled.
    public func watchNotices() async {
        guard let extras else { return }
        for await next in extras.notices() {
            switch next.kind {
            case .paused: isPaused = true
            case .resumed: isPaused = false
            default: break
            }
            notice = next
        }
    }

    /// Follows the input device list until cancelled.
    public func watchDevices() async {
        await reloadDevices()
        for await _ in audioDevices.changes() { await reloadDevices() }
    }

    private func reloadDevices() async {
        let connected = await audioDevices.devices().filter(\.isInput)
        connectedDevices = connected
        devices = connected
        // A vanished device falls back to the system default for capture (MENU-AC-10) but the saved choice is kept, shown
        // as a disconnected entry, so it applies again when the device returns.
        if let uid = deviceUID, !connected.contains(where: { $0.id == uid }) {
            devices.append(AudioDevice(id: uid, name: "Disconnected device (using system default)", isInput: true, isOutput: false))
        }
    }

    /// The device capture will use: the chosen one while connected, else `nil` (the system default).
    var effectiveDeviceUID: String? { connectedDevices.map { MicrophonePreference.effective(deviceUID, connected: $0).uid } ?? deviceUID }

    /// Loads saved preferences and presets. Call once when the screen appears.
    public func loadPreferences() async {
        isLoadingPreferences = true
        defer { isLoadingPreferences = false }
        if let stored = await LiveSourceSelection.stored(in: settings) { selection = stored }
        if let mode = await settings.value(for: SettingsKey.languageMode, as: LanguageMode.self) {
            language = LiveLanguageChoice(mode: mode)
        }
        await reloadLanguageChoices()
        let uid = await settings.value(for: SettingsKey.liveInputDeviceUID, as: String.self)
        let global = await settings.value(for: SettingsKey.inputDeviceUID, as: String.self)
        let chosen = (uid?.isEmpty ?? true) ? global : uid
        deviceUID = (chosen?.isEmpty ?? true) ? nil : chosen
        saveAsTranscript = await settings.value(for: SettingsKey.liveSaveAsTranscript, as: Bool.self) ?? false
        if let extras {
            overlayEnabled = await extras.isOverlayEnabled()
            presets = await extras.presets()
            preset = await extras.activePreset()
        }
        let preferences = await LiveTranslationPreferences.load(settings: settings, legacyPreset: preset)
        translationEnabled = preferences.isEnabled
        translationTarget = preferences.target?.rawValue ?? ""
        translationEngine = preferences.engine
        let catalog = await models.catalog()
        translationCatalog = catalog
        var languages = Set(catalog.filter { $0.kind == .translation && $0.isRunnable }.flatMap(\.languages))
        if let target = preferences.target { languages.insert(target) }
        translationLanguages = languages.sorted { LiveLanguageChoice.name($0) < LiveLanguageChoice.name($1) }
    }

    /// Follows model availability and shared language preference changes while Live is open.
    public func watchLanguageChoices() async {
        let modelChanges = models.stateChanges()
        let languageChanges = settings.changes(for: SettingsKey.languageMode)
        let modelWatcher = Task { [weak self] in
            for await _ in modelChanges { await self?.reloadLanguageChoices() }
        }
        defer { modelWatcher.cancel() }
        for await _ in languageChanges {
            guard !Task.isCancelled else { return }
            let saved = await settings.value(for: SettingsKey.languageMode, as: LanguageMode.self)
            if !isRunning, let mode = saved {
                let wasLoading = isLoadingPreferences
                isLoadingPreferences = true
                language = LiveLanguageChoice(mode: mode)
                isLoadingPreferences = wasLoading
            }
            await reloadLanguageChoices()
        }
    }

    private func reloadLanguageChoices() async {
        let catalog = await models.catalog()
        languageChoices = LiveLanguageChoice.options(catalog: catalog, including: language.mode)
        translationCatalog = catalog
    }

    private func persistLanguage() {
        guard !isLoadingPreferences else { return }
        languageSaveTask?.cancel()
        let choice = language
        let models = models
        let settings = settings
        languageSaveTask = Task {
            let catalog = await models.catalog()
            guard !Task.isCancelled else { return }
            await choice.persist(to: settings, catalog: catalog)
        }
    }

    private func persistSelection() {
        guard !isLoadingPreferences else { return }
        let choice = selection
        let settings = settings
        let prior = sourceSaveTask
        sourceSaveTask = Task {
            await prior?.value
            await choice.save(to: settings)
        }
    }

    private func persist<T: Codable & Sendable>(_ key: String, _ value: T) {
        guard !isLoadingPreferences else { return }
        let settings = settings
        Task { await settings.set(value, for: key) }
    }

    // MARK: Actions

    public func start() async {
        startFailure = nil
        notice = nil
        savedTranscriptID = nil
        await translationSaveTask?.value
        let preferences = await LiveTranslationPreferences.load(settings: settings, legacyPreset: preset)
        let readiness = await preferences.readiness(languageMode: language.mode, using: translation)
        translationPreparation = readiness
        if let message = await LiveTranslationPreferences.setupMessage(readiness, models: models) {
            state = .failed(message)
            return
        }
        let target = preferences.isEnabled ? preferences.target : nil
        let chosen = selection
        await RecentCaptureApps.record(chosen.computerAudio, in: settings)
        guard let captureSource = chosen.captureSource(deviceUID: effectiveDeviceUID) else { return }
        let usesComputer = chosen.computerAudio != nil
        let config = LiveSessionConfig(
            source: captureSource, languageMode: language.mode, diarize: usesComputer,
            translateTo: target, saveAsTranscript: saveAsTranscript, presetID: preset.id)
        // A name left from an earlier session this page did not see end belongs to that one.
        if sessionTranscriptID != nil { await closeSession() }
        do {
            try await live.start(config)
        } catch {
            let message = CaptureErrorText.startMessage(for: error, selection: chosen)
            guard let message else { return }
            startFailure = message
            state = .failed(message)
            return
        }
        await adoptSession()
        if chosen.microphone, usesComputer, let hint = await HeadphoneHint.take(devices: audioDevices, settings: settings) {
            notice = LiveNotice(kind: .info, message: hint)
        }
    }

    /// The worded reason a start failed; the session's own state stream only has the technical one.
    @ObservationIgnored private var startFailure: String?

    /// Installs only the explicitly requested Apple translation pair through the system sheet.
    public func prepareTranslation() async {
        guard let translation, case .needsApplePack(let source, let target) = translationPreparation else { return }
        if await translation.prepareApplePack(source: source, target: target) {
            translationPreparation = await translation.readiness(source: source, target: target)
        }
    }

    private func saveTranslationPreferences() {
        guard !isLoadingPreferences else { return }
        translationPreparation = nil
        let prior = translationSaveTask
        let settings = settings
        let enabled = translationEnabled
        let target = translationTarget
        let engine = translationEngine
        translationSaveTask = Task {
            await prior?.value
            await settings.set(enabled, for: SettingsKey.liveTranslationEnabled)
            await settings.set(target, for: SettingsKey.translationTarget)
            await settings.set(engine, for: SettingsKey.translationEngine)
        }
    }

    /// Follows meeting capture while Live is open.
    public func watchMeeting() async {
        guard let meetingCapture else { return }
        for await _ in meetingCapture.state() { meetingOwnsSession = await meetingCapture.ownsLiveSession() }
    }

    public func stop() async {
        if let meetingCapture, await meetingCapture.ownsLiveSession() {
            let finished = await meetingCapture.stop()
            meetingOwnsSession = false
            savedTranscriptID = finished
            return
        }
        // Written while the session still runs, so its last checkpoint keeps it.
        await commitSessionName()
        let id = await live.stop()
        if saveAsTranscript { savedTranscriptID = id }
        await closeSession()
    }

    public func togglePause() async {
        guard let extras, isRunning else { return }
        let next = !isPaused
        isPaused = next
        await extras.setPaused(next)
    }

    public func setOverlayEnabled(_ enabled: Bool) async {
        overlayEnabled = enabled
        await extras?.setOverlayEnabled(enabled)
    }

    public func selectPreset(_ id: PresetID) async {
        guard let extras else { return }
        await extras.setActivePreset(id)
        preset = await extras.activePreset()
    }

    /// Applies a preset edit immediately (the overlay restyles live) and persists it.
    public func updatePreset(_ edited: CaptionPreset) {
        preset = edited
        guard let extras else { return }
        pendingCommit?.cancel()
        pendingCommit = Task { [weak self] in
            // Debounce slider drags.
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let committed = await extras.commit(edited)
            guard let self, !Task.isCancelled else { return }
            if committed.id != edited.id { preset = committed }
            presets = await extras.presets()
        }
    }

    @ObservationIgnored private var pendingCommit: Task<Void, Never>?
}
