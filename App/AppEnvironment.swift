import os
import AppCore
import AppKit
import AudioCapture
import Diarization
import Dictation
import EarmarkIntelligence
import EarmarkTranslation
import FeatureMeetings
import FeatureMenuBar
import FeatureSettings
import FeatureShell
import FeatureSupport
import Foundation
import Jobs
import LiveCaptions
import Meetings
import ModelStore
import Permissions
import Persistence
import Processing
import QwenASR
import Transcription

#if DEBUG
    import AppCoreTesting
#endif

/// Composition root: builds the concrete services behind the AppCore protocols and the feature models that use them.
///
/// Real implementations are wired where they exist (`AppDatabase`, `ModelManager`, `SystemHardwareTierProvider`, the
/// `PersistentJobQueue` with its engines);
/// `Placeholder*` stand-ins cover protocols without a real implementation yet (meeting detector). Live captions
/// (`LiveSessionOrchestrator` and overlay) and dictation are wired here too. Debug builds launched with `-UseMocks` (or `EARMARK_USE_MOCKS=1`) use fully in-memory
/// services with sample data and the `AppCoreTesting` model manager.
@MainActor
final class AppEnvironment {
    let startupFailure: String?
    /// True while a pending database migration (which first copies the whole file to `*.premigration.bak`) runs off the main
    /// thread: the window shows "Opening library..." and the app is replaced by a ready environment when it finishes.
    let isOpeningLibrary: Bool
    let updates = AppUpdateController()
    let services: AppServices
    /// Full wiring for the Settings scene (rules and presets persist through the database).
    let settingsDependencies: SettingsDependencies
    let shell: ShellModel
    private var companion: MeetingCompanionController?
    let menuBar: MenuBarModel
    private let activation: ActivationPolicyController
    /// Live captions and dictation runtime (nil under `-UseMocks`); held here so they live as long as the app.
    private let live: LiveRuntime?
    private let dictation: DictationRuntime?
    private let meetings: MeetingRuntime?
    private let maintenance: MediaMaintenance?
    /// Host state for Apple language-pack installs (nil under `-UseMocks`); `TranslationPackHost` attaches it to a window.
    let translationPacks: ApplePackInstaller?
    /// The Apple-aware router, shared with onboarding so its model recommendations match what live and dictation will use.
    let engineRouter: any EngineRouter

    /// Launch intervals for Instruments (Points of Interest / os_signpost): the composition, which runs on the main thread
    /// before the first window can appear, is where startup time goes.
    private static let signposter = OSSignposter(subsystem: "lk.dumindu.earmark", category: "Startup")

    /// - Parameter prepared: the outcome of opening the database elsewhere (see ``openLibraryInBackground()``).
    init(prepared: Result<AppDatabase, any Error>? = nil) {
        let launch = Self.signposter.beginInterval("AppEnvironment.init")
        defer { Self.signposter.endInterval("AppEnvironment.init", launch) }
        let composition = Self.makeServices(prepared: prepared)
        let services = composition.services
        startupFailure = composition.startupFailure
        isOpeningLibrary = composition.isOpeningLibrary
        self.services = services
        var dependencies = composition.settingsDependencies
        dependencies.microphonePreviewErrors = { source in
            (source as? any ErrorReportingAudioSource)?.errors ?? AsyncStream { $0.finish() }
        }
        if updates.isConfigured {
            dependencies.checkForUpdates = { [updates] in updates.checkForUpdates() }
            dependencies.automaticUpdateChecks = { [updates] in updates.automaticallyChecks }
            dependencies.setAutomaticUpdateChecks = { [updates] in updates.setAutomaticallyChecks($0) }
        }
        settingsDependencies = dependencies
        live = composition.live
        dictation = composition.dictation
        meetings = composition.meetings
        maintenance = composition.maintenance
        translationPacks = composition.translationPacks
        engineRouter = composition.engineRouter ?? DefaultEngineRouter()
        shell = ShellModel(services: services)
        menuBar = MenuBarModel(services: services)
        activation = ActivationPolicyController(settings: services.settings)
        guard startupFailure == nil, !isOpeningLibrary else { return }
        menuBar.start()
        // The single shared model key became one key per use case; copy the old choice to file transcription once.
        let settingsStore = services.settings
        Task { await PreferredModel.migrateLegacy(settings: settingsStore) }
        shell.startBackgroundWork()
        companion = MeetingCompanionController(model: shell.meetings)
        activation.start()
        live?.extras.start()
        if let dictation {
            let store = services.settings
            let controller = dictation.controller
            Task { await DictationSettingsBridge.run(store: store, controller: controller) }
        }
        // FILE-AC-08: jobs left running by a crash or quit continue from their last checkpoint.
        let queue = services.jobQueue
        Task { await queue.resumeInterrupted() }
        startMeetings(composition)
        if let maintenance {
            let center = shell.playback
            composition.playing.set { await MainActor.run { center.session.map { [$0.transcriptID] } ?? [] } }
            maintenance.start()
        }
        followActivation()
    }

    /// Re-reads every permission when the app becomes active, so a switch changed in System Settings reaches the menu bar,
    /// onboarding, dictation and live without a relaunch. The OS state is exact for microphone and notifications.
    private func followActivation() {
        guard let permissions = services.permissions as? PermissionsService else { return }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { await permissions.refresh() }
        }
    }

    /// Starts the meeting detector, recovers interrupted recordings, follows the consent switch and registers the bookmark
    /// hotkey (MTG-AC-01, -12, -11, -14).
    private func startMeetings(_ composition: Composition) {
        guard let meetings = composition.meetings else { return }
        let settings = services.settings
        let queue = services.jobQueue
        let repository = services.meetings
        let controller = meetings.controller
        // Ask for notification permission while the user is in Earmark, not mid-call when the dialog would hide behind Zoom.
        // Not before onboarding has finished: its own permission step asks, and a system dialog on the very first launch
        // would land on top of the welcome flow.
        if let prompter = services.meetingPrompts as? SystemMeetingPrompter {
            Task {
                guard await settings.value(for: SettingsKey.onboardingCompleted, as: Bool.self) == true else { return }
                await prompter.requestAuthorizationIfNeeded()
            }
        }
        // Quitting during a meeting stops and finalizes it (recorder closed, live transcript saved, finalization queued)
        // instead of leaving a half-written recording for the next launch to repair.
        AppDelegate.terminationWork = {
            // Also a meeting that is still starting or stopping: `shutdown` waits for it, within a bound.
            guard await controller.hasUnfinishedWork else { return }
            await controller.shutdown()
        }
        Task {
            // Recovery finishes before detection starts, so an auto-started recording can never be mistaken for a leftover.
            await MeetingRuntimeFactory.recover(
                root: await meetings.recordingsRoot(), meetings: repository, jobs: queue, controller: controller)
            await meetings.detector.start()
        }
        MeetingRuntimeFactory.followConsent(settings: settings)
        registerShortcuts(composition, capture: meetings.capture)
    }

    /// The global shortcuts Settings offers besides dictation (MTG-AC-14 bookmark, live captions, meeting capture,
    /// overlay click-through).
    private func registerShortcuts(_ composition: Composition, capture: MeetingCaptureAdapter) {
        guard let hotkeys = composition.dictation?.hotkeys, let overlay = composition.live?.overlay else { return }
        let settings = services.settings
        let menuBar = menuBar
        let meetingsModel = shell.meetings
        let actions: [HotkeyAction: GlobalShortcuts.Action] = [
            .bookmarkMoment: { await capture.addBookmark() },
            .toggleLiveCaptions: { await menuBar.toggleLiveFromShortcut() },
            .toggleMeetingCapture: { await meetingsModel.toggleCaptureFromShortcut() },
            .toggleOverlayClickThrough: { await overlay.toggleClickThrough() },
        ]
        Task { await GlobalShortcuts.run(hotkeys: hotkeys, settings: settings, actions: actions) }
    }

    /// `true` when the debug mock flag is set.
    static var usesMocks: Bool {
        #if DEBUG
            Bundle.main.bundleIdentifier == "lk.dumindu.earmark.uihost"
                || ProcessInfo.processInfo.arguments.contains("-UseMocks")
                || ProcessInfo.processInfo.environment["EARMARK_USE_MOCKS"] == "1"
        #else
            false
        #endif
    }

    /// Everything `init` needs from the composition.
    private struct Composition {
        var startupFailure: String?
        var isOpeningLibrary = false
        var services: AppServices
        var settingsDependencies: SettingsDependencies
        var live: LiveRuntime?
        var dictation: DictationRuntime?
        var meetings: MeetingRuntime?
        var maintenance: MediaMaintenance?
        var playing = PlayingProbe()
        var translationPacks: ApplePackInstaller?
        var engineRouter: (any EngineRouter)?
    }

    struct LiveRuntime {
        let session: LiveSessionOrchestrator
        let overlay: CaptionOverlayController
        let extras: LiveExtrasService
        let audio: LiveAudioProvider
    }

    struct DictationRuntime {
        let controller: DictationController
        let hud: DictationHUDController
        let hotkeys: GlobalHotkeyService
    }

    // Keep the composition root's service ownership and wiring in one place.
    // swiftlint:disable:next function_body_length
    private static func makeServices(prepared: Result<AppDatabase, any Error>?) -> Composition {
        #if DEBUG
            if usesMocks {
                let mocks = mockServices()
                var settings = SettingsDependencies.standalone(store: mocks.settings)
                settings.models = MockModelManager(descriptors: BuiltInCatalog.models, installed: [RoutingTargets.whisperSmall])
                settings.reviewedHuggingFaceModels = { try ReviewedHuggingFaceModels.resolve($0) }
                settings.audioApps = mocks.audioApps
                settings.captureFeatures = mocks.captureFeatures
                settings.intelligence = mocks.workspace.intelligence
                settings.aiProviders = mocks.workspace.aiProviders
                // The cleanup section of Settings, Meetings is only shown with a service: give the mock app an empty one.
                settings.mediaCleanup = MediaCleanupService(
                    settings: mocks.settings, transcripts: mocks.transcripts, meetings: mocks.meetings,
                    media: mocks.media ?? InMemoryMedia(items: []), roots: { [] })
                return Composition(services: mocks, settingsDependencies: settings)
            }
        #endif
        let database: AppDatabase
        if prepared == nil, AppDatabase.needsMigration(at: databaseURL() ?? URL(fileURLWithPath: "/")) {
            // The heavy part of launch: a backup copy of the whole library, then the migration. Show the window first.
            let placeholder = AppServices.preview()
            return Composition(
                isOpeningLibrary: true, services: placeholder, settingsDependencies: .standalone(store: placeholder.settings))
        }
        let opening = signposter.beginInterval("openDatabase")
        do {
            database = try prepared?.get() ?? openDatabase()
            signposter.endInterval("openDatabase", opening)
        } catch {
            signposter.endInterval("openDatabase", opening)
            AppLog.logger("AppEnvironment").error("Library could not be opened: \(String(describing: error), privacy: .public)")
            let recoveryServices = AppServices.preview()
            return Composition(
                startupFailure:
                    "Earmark could not open its library. Your existing database has been left in place. "
                    + "No temporary library has been substituted.\n\n\(error.localizedDescription)",
                services: recoveryServices, settingsDependencies: .standalone(store: recoveryServices.settings))
        }
        // Read once: the hardware-unverified capture behaviour this run uses (SCR-025).
        let captureFeatures = CaptureFeatures.current()
        let hardware = SystemHardwareTierProvider()
        // Apple's speech assets are system-managed; without this provider the Models screen reported them as "not available".
        let apple = AppleSpeechEngine()
        let appleReadiness = AppleSpeechReadiness()
        // Every download (batch sheet, queue, Home, onboarding, translation, diarization models) runs the manager's preflight;
        // when it needs consent (licence, under-spec hardware) this hook asks, and insufficient disk refuses it.
        let models = ModelManager(
            appleAssets: AppleSpeechAssetProvider(engine: apple, readiness: appleReadiness), hardware: hardware,
            consent: PromptingModelConsent(presenter: ModelConsentAlert()))
        let systemLanguage = LanguageCode(Locale.current.language.languageCode?.identifier ?? "en")
        Task { await appleReadiness.refresh(engine: apple, languages: [systemLanguage, .english]) }
        // One settings store instance: its change streams are tied to it, and the queue observes the same one.
        let settings = database.makeSettingsStore()
        Task {  // LIB-AC-13: playback resolves library-owned media against the chosen location.
            LibraryLocation.use(base: LibraryLocation.base(custom: await settings.value(for: SettingsKey.libraryLocation, as: String.self)))
        }
        let permissions = PermissionsService(probe: SystemPermissionProbe(features: captureFeatures))
        let audioDevices = AudioDeviceProvider()
        // One engine instance each, shared by file jobs, live captions and dictation: WhisperKit holds a single resident model.
        let whisper = WhisperKitEngine(models: models, tokenizerFolder: models.tokenizerFolder)
        // Sinhala goes to Qwen3-ASR (MLX), never to stock Whisper (ADR-004). The model loads lazily on first use.
        let qwen = QwenSinhalaEngine(models: models)
        let parakeet = ParakeetEngine(models: models)
        let cohere = CohereEngine(models: models)
        let parakeetEOU = ParakeetEOUEngine(models: models)
        let nativeSpeech = NativeSpeechEngine(models: models, helper: { NativeSpeechEngine.bundledHelper() })
        // Large on-device models are admitted one at a time: starting one releases idle peers. Whisper keeps its own lifecycle.
        let residency = ResidencyCoordinator()
        let engines: [EngineID: any TranscriptionEngine] = [
            whisper.id: whisper, apple.id: apple, qwen.id: residency.managing(qwen), parakeet.id: residency.managing(parakeet),
            cohere.id: residency.managing(cohere), parakeetEOU.id: residency.managing(parakeetEOU), nativeSpeech.id: residency.managing(nativeSpeech),
        ]
        let translation = TranslationRuntime.make(models: models, settings: settings, nllbPython: nil)
        // Live and dictation leave Apple Speech for Whisper (with a notice) when it cannot be used on this Mac.
        let router = AppleAwareEngineRouter(readiness: appleReadiness, engine: apple)

        let live = makeLive(
            database: database, models: models, hardware: hardware, settings: settings, permissions: permissions,
            audioDevices: audioDevices, engines: engines, router: router, whisper: whisper, translation: translation.router,
            captureFeatures: captureFeatures)
        let dictation = makeDictation(
            database: database, models: models, hardware: hardware, settings: settings, permissions: permissions,
            engines: engines, router: router, translation: translation.router)
        let dictationControl = DictationMenuControl.make(controller: dictation.controller, settings: settings)

        // Meeting detection prompts (notification actions).
        let meetingPrompter = SystemMeetingPrompter()
        meetingPrompter.install()
        let diarizer = FluidAudioDiarizer(models: models)
        let embeddings = FluidSpeakerEmbeddingProvider(models: models)
        // Filled in once the meeting runtime exists; finalization jobs ask it before generating anything.
        let meetingBusy = OSAllocatedUnfairLock<MeetingSessionController?>(initialState: nil)
        let finalization = MeetingFinalization(
            database: database, models: models, hardware: hardware, settings: settings, whisper: whisper, engines: engines,
            diarizer: diarizer, embeddings: embeddings, router: DefaultEngineRouter(),
            isCapturing: { [session = live.session] in
                var states = session.state().makeAsyncIterator()
                switch await states.next() {
                case .starting, .running, .stopping: return true
                case .idle, .failed, nil: break
                }
                return await meetingBusy.withLock { $0 }?.currentMeetingID != nil
            })
        let translationJob = TranslationJob(transcripts: database.transcripts, router: translation.router)
        let queue = makeJobQueue(
            database: database, models: models, hardware: hardware, settings: settings, whisper: whisper, engines: engines,
            diarizer: diarizer,
            handlers: [
                .finalizeMeeting: finalization.handler,
                .translate: { context in
                    guard let id = context.job.transcriptID, let target = context.job.settings.translateTo else {
                        throw AppError.other("The translation job has no transcript or target language.")
                    }
                    let outcome = try await translationJob.run(
                        transcriptID: id, target: target, progress: { await context.progress($0) })
                    if let message = outcome.skippedMessage { throw AppError.other(message) }
                    return JobHandlerResult(transcriptID: id, title: outcome.title)
                },
            ])
        let meetings = MeetingRuntimeFactory.make(
            database: database, settings: settings, permissions: permissions, jobs: queue, live: live.session, liveAudio: live.audio,
            prompts: meetingPrompter, models: models, features: captureFeatures)
        meetingBusy.withLock { $0 = meetings.controller }
        // Recordings are found in the recordings folder, then in the video folder (and earlier ones), then the usual places.
        let videoFolder = VideoFolderSettings(store: settings)
        let mediaRoots: @Sendable () async -> [URL] = { [recordings = meetings.recordingsRoot] in
            await [recordings()] + videoFolder.roots() + MediaFiles.defaultRoots
        }
        let explicitModel: @Sendable () async -> ModelID? = { await PreferredModel.explicitID(for: .file, settings: settings) }
        var services = AppServices(
            jobQueue: queue, transcripts: database.transcripts, meetings: database.meetings, models: models, live: live.session,
            meetingDetector: meetings.detector, hardware: hardware, permissions: permissions, audioDevices: audioDevices,
            settings: settings, media: database.media, presets: database.presets, liveExtras: live.extras, dictation: dictationControl,
            meetingCapture: meetings.capture, meetingScanner: MeetingScanner(detector: meetings.detector), meetingPrompts: meetingPrompter, voiceProfiles: database.voiceProfiles,
            speakerEmbeddings: embeddings,
            segmentRetranscriber: SegmentRetranscriptionAdapter(
                router: DefaultEngineRouter(), hardware: hardware, models: models, engines: engines, explicitModel: explicitModel),
            translation: translation.service,
            mediaRoots: mediaRoots)
        services.captureFeatures = captureFeatures
        services.audioApps = AudioAppDirectory()
        services.videoPicker = meetings.videoPicker
        services.connectionSignals = meetings.signals
        services.workspace = makeWorkspace(database: database, settings: settings)
        // Library thumbnails: made on this Mac when a card asks, kept in the caches folder.
        services.thumbnails = ThumbnailService(resolver: ServicesThumbnailResolver(services: services))
        // Live transcription has priority over chat.
        services.workspace.transcriptionBehind = { [session = live.session] in session.transcriptionBehind() }
        var settingsDependencies = SettingsDependencies(
            store: settings, models: models, hardware: hardware, audioDevices: audioDevices, permissions: permissions,
            rules: database.rules, presets: database.presets, transcripts: database.transcripts,
            hotkeyDiagnostics: dictation.hotkeys,
            retryHotkeys: { [controller = dictation.controller] in await controller.retryHotkeyRegistration() },
            overlayPlacement: live.overlay, voiceProfiles: database.voiceProfiles,
            microphonePreview: { uid in MicrophoneSource(deviceUID: uid, permissions: permissions, deviceProvider: audioDevices) })
        var removeThumbnails: (@Sendable ([TranscriptID]) async -> Void)?
        if let service = services.thumbnails { removeThumbnails = { ids in await service.remove(ids) } }
        settingsDependencies.mediaPurger = MediaPurger(
            transcripts: database.transcripts, media: database.media, meetings: database.meetings, roots: services.mediaRoots,
            attachments: services.workspace.attachmentPurge, thumbnails: removeThumbnails)
        settingsDependencies.thumbnails = services.thumbnails
        let playing = PlayingProbe()
        let thumbnailsRemoved = removeThumbnails
        let maintenance = MediaMaintenance.make(
            database: database, settings: settings, queue: queue, meetings: meetings, playing: playing, roots: services.mediaRoots,
            gate: services.mediaGate, thumbnailsChanged: { ids in await thumbnailsRemoved?(ids) })
        settingsDependencies.mediaCleanup = maintenance.cleanup
        settingsDependencies.videoMover = maintenance.videoMover
        settingsDependencies.recordingsRoot = meetings.recordingsRoot
        settingsDependencies.reviewedHuggingFaceModels = { try ReviewedHuggingFaceModels.resolve($0) }
        settingsDependencies.intelligence = services.workspace.intelligence
        settingsDependencies.audioApps = services.audioApps
        settingsDependencies.captureFeatures = captureFeatures
        // One manager for Settings and for the pages that offer "Write with" and the error bars.
        let providerManager = ProviderManager(environment: AIComposition.environment(settings: settings))
        Task { await AIComposition.removeRetiredProviders(settings: settings) }
        settingsDependencies.aiProviders = providerManager
        services.workspace.aiProviders = providerManager
        let chatPictures = services.workspace.chatPictures
        settingsDependencies.clearAllChats = {
            try? await database.chat.clearAll()
            // So do the pictures attached to chat questions (SCR-028).
            await chatPictures?.clearAll()
            // Which provider wrote each answer goes with the answers.
            let provenance = AIProvenance(store: settings)
            for transcript in (try? await database.transcripts.list(LibraryQuery())) ?? [] { await provenance.clearChat(of: transcript.id) }
        }
        settingsDependencies.meetingDiagnostics = MeetingDiagnosticsAdapter(detector: meetings.detector, prompter: meetingPrompter)
        return Composition(
            services: services, settingsDependencies: settingsDependencies, live: live, dictation: dictation, meetings: meetings,
            maintenance: maintenance, playing: playing, translationPacks: translation.packs, engineRouter: router)
    }

    /// Folders, notes, attachments and chat, with summaries and chat by the provider chosen in Settings (Apple Intelligence,
    /// on this Mac, unless the user set up and consented to another).
    private static func makeWorkspace(database: AppDatabase, settings: any SettingsStore) -> WorkspaceServices {
        let attachments = database.attachments
        let root: @Sendable () async -> URL = {
            LibraryLocation.attachmentsRoot(base: LibraryLocation.base(custom: await settings.value(for: SettingsKey.libraryLocation, as: String.self)))
        }
        var workspace = WorkspaceServices(
            folders: database.folders, notes: database.notes, attachments: attachments, chat: database.chat,
            intelligence: AIComposition.service(database: database, settings: settings),
            files: AttachmentFiles(root: root, repository: attachments))
        workspace.chatPictures = ChatPictureStore(root: root)
        workspace.attachmentPurge = AttachmentPurge(root: root, paths: { (try? await attachments.relativePaths(purging: $0)) ?? [] })
        return workspace
    }

    /// Live captions: the orchestrator over the `AudioCapture` sources, the router-chosen engine, LS-EEND streaming
    /// diarization and the shared post-processing chain, plus the caption overlay.
    private static func makeLive(
        database: AppDatabase, models: ModelManager, hardware: any HardwareTierProviding, settings: any SettingsStore,
        permissions: any PermissionsServicing, audioDevices: AudioDeviceProvider, engines: [EngineID: any TranscriptionEngine],
        router: any EngineRouter, whisper: WhisperKitEngine, translation: any TranslationRouter, captureFeatures: CaptureFeatures
    ) -> LiveRuntime {
        let audio = LiveAudioProvider(
            permissions: permissions, settings: settings, deviceProvider: audioDevices, features: captureFeatures)
        // Live captions have their own preferred model (a file-only model must never reach streaming).
        let explicitModel: @Sendable () async -> ModelID? = { await PreferredModel.explicitID(for: .live, settings: settings) }
        // Single languages and auto-detect use the router; a multilingual set of several languages code-switches through
        // `MultilingualEngine` (language ID on Whisper small, one engine per language).
        let provider = LiveLanguageEngineProvider(
            base: RouterEngineProvider(
                router: router, hardware: hardware, models: models, engine: { engines[$0] }, explicitModel: explicitModel),
            router: router, hardware: hardware, models: models, engines: engines,
            identifier: WhisperLanguageIdentifier(engine: whisper, model: RoutingTargets.whisperSmall), explicitModel: explicitModel)
        let rules = database.rules
        let session = LiveSessionOrchestrator(
            audio: audio, engines: provider, transcripts: database.transcripts, postProcessor: PostProcessingChain(),
            postProcessingContext: {
                let ignore = ((try? await rules.ignoreRules()) ?? []).filter { $0.isEnabled && $0.deletedAt == nil }
                let replace = ((try? await rules.replacementRules()) ?? []).filter { $0.isEnabled && $0.deletedAt == nil }
                return PostProcessingContext(
                    ignoreRules: ignore, replacementRules: replace,
                    applyReplacements: await settings.value(for: SettingsKey.applyReplacementsByDefault, as: Bool.self) ?? true,
                    enableHallucinationFilter: await settings.value(for: SettingsKey.hallucinationFilterEnabled, as: Bool.self) ?? true)
            },
            diarizer: LSEENDStreamingDiarizer(models: models), translation: translation)
        let overlay = CaptionOverlayController(settings: settings)
        let extras = LiveExtrasService(
            session: session, audio: audio, overlay: overlay,
            presetStore: CaptionPresetStore(repository: database.presets, settings: settings), settings: settings)
        return LiveRuntime(session: session, overlay: overlay, extras: extras, audio: audio)
    }

    /// Dictation: global hotkey (event tap with an `NSEvent` fallback), mic source, engine routed for `.dictation`,
    /// text insertion, HUD and history. The controller is started at launch; a missing permission only disables the hotkey.
    private static func makeDictation(
        database: AppDatabase, models: ModelManager, hardware: any HardwareTierProviding, settings: any SettingsStore,
        permissions: any PermissionsServicing, engines: [EngineID: any TranscriptionEngine], router: any EngineRouter,
        translation: any TranslationRouter
    ) -> DictationRuntime {
        let hud = DictationHUDController()
        let routed = RoutedEngineProvider(
            router: router, tier: { hardware.profile.tier }, installedModels: { await models.installedModels() },
            engines: engines)
        let hotkeys = GlobalHotkeyService(source: FallbackHotkeySource())
        let controller = DictationController(
            dependencies: DictationDependencies(
                hotkeys: hotkeys,
                makeAudioSource: { uid in MicrophoneSource(deviceUID: uid, permissions: permissions) },
                engineProvider: routed.provider,
                pipeline: DictationPipeline(
                    postProcessor: PostProcessingChain(), rules: database.rules,
                    // Translate before insert (TRN-AC-12): a slow or failing translation inserts the original text.
                    translation: TimeLimitedTranslationRouter(base: translation)),
                inserter: TextInserter.system(), history: DictationHistory(repository: database.dictationHistory),
                settings: settings, permissions: permissions, hud: hud, notifier: SystemDictationNotifier(),
                onboarding: AccessibilityOnboardingPresenter()))
        return DictationRuntime(controller: controller, hud: hud, hotkeys: hotkeys)
    }

    /// The real file-transcription queue: WhisperKit (tokenizer provisioned by the model manager, so no implicit network,
    /// ENG-AC-14) and Apple Speech engines behind the router, offline diarization, auto-export and notifications.
    private static func makeJobQueue(
        database: AppDatabase, models: ModelManager, hardware: any HardwareTierProviding, settings: any SettingsStore,
        whisper: WhisperKitEngine, engines: [EngineID: any TranscriptionEngine], diarizer: any Diarizer,
        handlers: [JobKind: JobHandler]
    ) -> any JobQueue {
        let decoder = AVFileDecoder()
        // Auto-detect may pick any language a catalogued ASR model covers, so Sinhala can be detected and routed to Qwen.
        var chunking = FileTranscriptionPipeline.Configuration()
        chunking.autoDetectCandidates = LanguageCapabilityTable(models: BuiltInCatalog.models).languages()
        let configuration = chunking
        let router = DefaultEngineRouter(catalog: BuiltInCatalog.models)
        // Language ID must use the model the plan routed to; a fixed model would swap WhisperKit's single resident model.
        let whisperID = whisper.id
        let pipeline: PipelineFactory = { plan in
            let model = plan.assignments.first { $0.engine == whisperID }?.model
            return FileTranscriptionPipeline(
                decoder: decoder, identifier: model.map { WhisperLanguageIdentifier(engine: whisper, model: $0) },
                configuration: configuration)
        }
        // Auto-detect and multilingual jobs resolve each detected language through the router; a single language keeps the plan.
        let resolver: FileEngineResolver = { plan, settings in
            switch settings.languageMode {
            case .single: return EngineBinding.resolver(plan: plan, engines: engines)
            case .autoDetect, .multilingual:
                return LanguageEngineResolver.make(
                    router: router, basePlan: plan, useCase: .file, tier: hardware.profile.tier, explicitModel: settings.modelID,
                    installed: { await models.installedModels() }, engines: engines)
            }
        }
        return PersistentJobQueue(
            services: JobQueueServices(
                jobs: database.jobs, transcripts: database.transcripts, media: database.media, rules: database.rules,
                settings: settings, models: models, hardware: hardware, engines: engines,
                pipeline: pipeline, decoder: decoder, diarizer: diarizer,
                autoExport: WatchFolderExport.provider(settings: settings, presets: database.presets),
                notifier: SystemJobNotifier(), handlers: handlers, engineResolver: resolver,
                libraryRoot: {
                    LibraryLocation.libraryRoot(
                        base: LibraryLocation.base(custom: await settings.value(for: SettingsKey.libraryLocation, as: String.self)))
                }))
    }

    private nonisolated static func databaseURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Earmark/earmark.sqlite")
    }

    private nonisolated static func openDatabase() throws -> AppDatabase {
        guard let url = databaseURL() else { throw AppError.persistence(reason: "Application Support is unavailable.") }
        return try AppDatabase.open(at: url)
    }

    /// Opens the library (backup and migration included) on a background thread, then composes the ready environment.
    static func openLibraryInBackground() async -> AppEnvironment {
        let signpost = signposter.beginInterval("openLibraryInBackground")
        let outcome = await Task.detached(priority: .userInitiated) { Result { try openDatabase() } }.value
        signposter.endInterval("openLibraryInBackground", signpost)
        return AppEnvironment(prepared: outcome)
    }

    #if DEBUG
        private static func mockServices() -> AppServices {
            let sample = [
                Transcript(title: "Weekly sync", source: .meeting, duration: 1830, languages: ["en"]),
                Transcript(title: "Project notes", source: .file, duration: 412, languages: ["es"]),
            ]
            let model = ModelDescriptor(
                id: "mock/asr", displayName: "On-device speech", kind: .asr, runtime: .coreML, languages: [.english, "es", "fr", .sinhala],
                sizeBytes: 100,
                license: LicenseInfo(spdx: "MIT"))
            var services = AppServices.preview(transcripts: sample)
            let speakers = [Speaker(name: "Interviewer", colorHex: "1B7A74"), Speaker(name: "Nimali Perera", colorHex: "C44B16")]
            let lines = [
                "And when you look back at the early footage, what do you keep?",
                "I always keep the first take. The second one is for the editor, but the first one is for me.",
                "Even when the audio is rough?",
                "Rough is honest. C’est la première prise qui compte.",
                "Let's talk about how you earmark a moment worth coming back to.",
                "Usually it is a pause. Someone stops, and you can hear them deciding whether to say the true thing.",
            ]
            var transcript = sample[0]
            transcript.speakers = speakers
            transcript.languages = [.english, "fr"]
            if let asset = try? MockPlaybackMedia.makeAsset() {
                transcript.mediaAssetID = asset.id
                transcript.duration = asset.duration
                services.media = InMemoryMedia(items: [asset])
            }
            var allLines = lines
            if UITestConfiguration.value("-EarmarkTestLongTranscript") == "YES" {
                // Long, uneven rows so the scroll view's lazily measured height is exercised down to the last line.
                let filler =
                    "This is a long paragraph of transcript text that wraps over several lines so rows have different heights. "
                    + "Every prediction here is a sum of these curves, so that can show why a price is either high or low. "
                allLines += (1...30).map { index in String(repeating: filler, count: 1 + index % 3) + "Line \(index)." }
                allLines.append("FINAL LINE ONE has to stay visible.")
                allLines.append("FINAL LINE TWO has to stay visible.")
            }
            let segments = allLines.enumerated().map { index, text in
                Segment(
                    start: Double(index * 12), end: Double(index * 12 + 10), text: text, speakerID: speakers[index % 2].id,
                    languageCode: index == 3 ? "fr" : .english)
            }
            MockSources.apply(to: &services)
            let meetingTranscripts = MockMeetings.apply(to: &services)
            services.transcripts = InMemoryTranscripts(
                items: [transcript, sample[1]] + meetingTranscripts,
                segments: [transcript.id: segments, MockMeetings.draftID: MockMeetings.draftSegments])
            services.workspace = MockWorkspace.make(for: transcript.id)
            services.models = MockModelManager(descriptors: [model])
            if let scenario = UITestConfiguration.value("-EarmarkTestMeetingScan") {
                services.meetingScanner = MockMeetingScanner(scenario: scenario)
            }
            if UITestConfiguration.value("-EarmarkTestQueue") == "YES" {
                let states: [(String, JobState)] = [
                    ("Running interview.wav", .running), ("Paused notes.wav", .paused), ("Waiting clip.wav", .pending),
                    ("Finished conversation.wav", .completed), ("Stopped recording.wav", .cancelled), ("Failed import.wav", .failed),
                ]
                services.jobQueue = PlaceholderJobQueue(
                    seed: states.map { title, state in
                        Job(
                            kind: .transcribeFile, state: state, input: URL(fileURLWithPath: "/tmp/\(title)"),
                            transcriptID: state == .completed ? transcript.id : nil, progress: state == .completed ? 1 : 0.35)
                    })
            }
            return services
        }
    #endif
}

#if DEBUG
    /// Fixed Detect meetings results for UI tests: `found` lists a Zoom call, a Meet call and a plain browser call; `none`
    /// finds nothing.
    struct MockMeetingScanner: MeetingScanning {
        let scenario: String
        private var found: MeetingScanResult {
            MeetingScanResult(
                candidates: [
                    LiveMeetingCandidate(id: "zoom", app: .zoom, label: "Zoom", detail: "Call audio is running"),
                    LiveMeetingCandidate(
                        id: "meet.com.google.Chrome", app: .meet, label: "Google Meet in Chrome",
                        detail: "Microphone in use and a Meet window is open", targetBundleID: "com.google.Chrome"),
                    LiveMeetingCandidate(
                        id: "browser.org.mozilla.firefox", app: .browser, label: "Browser call in Firefox", detail: "Microphone in use",
                        targetBundleID: "org.mozilla.firefox"),
                ])
        }
        private var none: MeetingScanResult {
            MeetingScanResult(notes: ["Zoom: not running", "Chrome: open, microphone not in use", "Discord: not running"])
        }
        func scan() async -> MeetingScanResult { scenario == "found" ? found : none }
        func results() -> AsyncStream<MeetingScanResult> { AsyncStream { _ in } }
    }
#endif

/// Applies the Dock-icon preference as the app's activation policy (MENU-AC-08) and follows changes.
@MainActor
final class ActivationPolicyController {
    private let settings: any SettingsStore
    private var task: Task<Void, Never>?

    init(settings: any SettingsStore) { self.settings = settings }

    func start() {
        guard task == nil else { return }
        let settings = settings
        task = Task { [weak self] in
            self?.apply(showDockIcon: await GeneralSettingsModel.loadShowDockIcon(from: settings))
            for await _ in settings.changes(for: SettingsKey.showDockIcon) {
                self?.apply(showDockIcon: await GeneralSettingsModel.loadShowDockIcon(from: settings))
            }
        }
    }

    private func apply(showDockIcon: Bool) {
        let policy: NSApplication.ActivationPolicy = showDockIcon ? .regular : .accessory
        guard NSApplication.shared.activationPolicy() != policy else { return }
        NSApplication.shared.setActivationPolicy(policy)
        if showDockIcon { NSApplication.shared.activate() }
    }
}
