import AppCore

/// `SettingsStore` keys shared by the shell, menu bar and Settings scene.
public enum SettingsKey {
    /// `Bool`; show thumbnails in the Library and on the Meetings home (default `true`). Off for screen sharing.
    public static let libraryShowThumbnails = "library.showThumbnails"
    /// `String`; the Library grid density, `comfortable` or `compact`.
    public static let libraryGridDensity = "library.gridDensity"
    /// `Bool`; a recording that has both slides and video shows a video frame instead of the first slide (default `false`).
    public static let libraryThumbnailPrefersVideo = "library.thumbnailPrefersVideo"
    /// `Bool`; the one-time headphone hint has been shown (AUD-AC-12).
    public static let headphoneHintShown = "capture.headphoneHintShown"
    /// `String` raw value of the last selected sidebar section (NAV-AC-15).
    public static let lastSection = "ui.lastSection"
    /// `Bool`; Dock icon visible (default `true`, MENU-AC-08).
    public static let showDockIcon = "general.showDockIcon"
    /// `Bool`; keep running in the menu bar after the main window closes (NAV-AC-16).
    public static let keepRunning = "general.keepRunning"
    /// `Bool`; menu bar item visible (default `true`).
    public static let showMenuBarIcon = "general.showMenuBarIcon"
    /// `Bool`; launch at login (mirrors `SMAppService`, default `false`).
    public static let launchAtLogin = "general.launchAtLogin"
    /// `Bool`; notifications enabled (default `true`).
    public static let notificationsEnabled = "general.notificationsEnabled"
    /// `Bool`; notify when a file job finishes (default `true`).
    public static let notifyJobCompleted = "general.notifyJobCompleted"
    /// `LanguageMode`; default for the next session (MENU-AC-09).
    public static let languageMode = "defaults.languageMode"
    /// LEGACY single shared model key. Read only by the one-time migration and as the `.file` fallback (see
    /// ``PreferredModel/migrateLegacy(settings:)``); new code uses ``preferredModelKey(for:)``.
    public static let preferredModel = "defaults.preferredModel"
    /// `String`; chosen ASR model id for file transcription; empty or absent means "Auto" (ADR-008).
    public static let preferredModelFile = "defaults.preferredModel.file"
    /// `String`; chosen ASR model id for live captions (own key so a file-only model never reaches streaming).
    public static let preferredModelLive = "defaults.preferredModel.live"
    /// `String`; chosen ASR model id for dictation.
    public static let preferredModelDictation = "defaults.preferredModel.dictation"
    /// The preferred-model key for one use case.
    public static func preferredModelKey(for useCase: UseCase) -> String {
        switch useCase {
        case .file: preferredModelFile
        case .live: preferredModelLive
        case .dictation: preferredModelDictation
        }
    }
    /// `Bool`; show the Transcribe sheet before adding files (default `true`, SCR-013).
    public static let askBeforeAdding = "files.askBeforeAdding"
    /// `Bool`; "Identify speakers" as last chosen when adding files.
    public static let filesDiarize = "files.diarize"
    /// `String`; a `VoiceProcessingLevel` raw value: the voice-processing choice last made when adding files, which is also the
    /// "Voice processing default" in Settings (absent or unknown is off, SCR-014).
    public static let filesVoiceProcessing = "files.voiceProcessing"
    /// `Int`; expected speaker count as last chosen (0 or absent is automatic).
    public static let filesSpeakerCount = "files.speakerCount"
    /// `String`; model last picked in the add sheet (empty is Automatic). File-scoped: live captions never read it.
    public static let filesLastModel = "files.lastModel"
    /// `[String]`; recently used languages for files, most recent first (at most 5).
    public static let filesRecentLanguages = "files.recentLanguages"
    /// `[CapturedApp]`; apps chosen before, most recent first (plan section 7).
    public static let captureRecentApps = "capture.recentApps"
    /// `String`; chosen input device UID (absent means system default).
    public static let inputDeviceUID = "audio.inputDeviceUID"
    /// `String`; per-feature input device overrides (empty means "use global").
    public static let liveInputDeviceUID = "audio.live.inputDeviceUID"
    public static let meetingsInputDeviceUID = "audio.meetings.inputDeviceUID"
    public static let dictationInputDeviceUID = "audio.dictation.inputDeviceUID"
    /// `[String: String]`; last known name per input device UID, so a disconnected choice is still shown by name.
    public static let knownInputDeviceNames = "audio.knownInputDeviceNames"
    /// `Bool`; voice processing (echo cancellation / noise suppression) on the microphone.
    public static let voiceProcessing = "audio.voiceProcessing"
    /// `Bool`; auto-record meetings.
    public static let autoRecord = "meetings.autoRecord"
    /// `MeetingPolicy` for one app, e.g. `meetings.policy.zoom`.
    public static func meetingPolicy(_ appRawValue: String) -> String { "meetings.policy.\(appRawValue)" }
    /// `MeetingSourceChoice` (JSON) per meeting app. Absent means the meeting app's own audio.
    public static func meetingSources(_ appRawValue: String) -> String { "meetings.sources.\(appRawValue)" }
    /// `Bool`; the live transcript panel on the running meeting screen is shown (default `true`).
    public static let meetingShowsTranscript = "meetings.showTranscript"
    /// `Double`; width in points of the panel beside the notes on the running meeting screen (1.2.4 N1; default 370).
    public static let meetingPanelWidth = "meetings.panelWidth"
    /// The divider's "Drag to resize" hint has been shown once.
    public static let meetingPanelDividerHintSeen = "meetings.panelDividerHintSeen"
    /// `MeetingVideoQuality` for window video. Absent means the suggestion for this Mac's memory.
    public static let meetingVideoQuality = "meetings.videoQuality"
    /// `Bool`; automatic slide capture while video records (1.2.4 N4; default `true`).
    public static let autoSlidesEnabled = "meetings.autoSlides"
    /// `SlideCaptureSensitivity` raw value (default balanced).
    public static let autoSlidesSensitivity = "meetings.autoSlides.sensitivity"
    /// `Int`; most automatic captures in one meeting (default 200).
    public static let autoSlidesMaximum = "meetings.autoSlides.maximum"
    /// `Bool`; floating meeting controls while Earmark is not in front (default `false`).
    /// Int: minutes Earmark waits for a call to come back after the connection is lost (2 to 60, default 10).
    public static let meetingResumeMinutes = "meetings.resumeMinutes"
    public static let meetingCompanion = "meetings.companion"
    /// `Bool`; show the one-time recording consent notice (default `true`).
    public static let meetingConsentNotice = "meetings.consentNotice"
    /// `TimeInterval`; how long after the recording began a meeting's live draft did. Written when the meeting is finalized.
    public static func meetingLiveStartOffset(_ draft: TranscriptID) -> String { "meetings.liveStartOffset.\(draft)" }
    /// `MeetingFinalizationNotice` (JSON): what could not be done for this finished transcript.
    public static func meetingFinalizationNotice(_ final: TranscriptID) -> String { "meetings.finalizationNotice.\(final)" }
    /// `String`; folder for meeting recordings (empty means the library default).
    public static let meetingStorageLocation = "meetings.storageLocation"
    /// `String`; a separate folder for meeting videos only (empty means they stay with the other recordings). Issue #44.
    public static let meetingVideoFolder = "meetings.videoFolder"
    /// `[String]`; every video folder ever chosen, so videos moved there earlier still resolve after a change.
    public static let meetingVideoFolderHistory = "meetings.videoFolderHistory"
    /// `Double` (seconds since 1970); when the current video folder was chosen. Only recordings that start after it move there on their own.
    public static let meetingVideoFolderSince = "meetings.videoFolderSince"
    /// `String`; why the last video could not go to the chosen folder (empty when it did).
    public static let meetingVideoFolderWarning = "meetings.videoFolderWarning"
    /// `CleanupPolicy` (JSON): automatic cleanup of old recordings. Off by default.
    public static let meetingCleanupPolicy = "meetings.cleanup.policy"
    /// `CleanupReport` (JSON): what the last cleanup did.
    public static let meetingCleanupReport = "meetings.cleanup.lastReport"
    /// `String` (UUID) of the active live-caption preset.
    public static let activeCaptionPreset = "liveCaptions.activePreset"
    /// `Bool`; show the floating caption overlay while a live session runs (default `true`).
    public static let liveOverlayEnabled = "liveCaptions.overlayEnabled"
    /// `Bool`; "Save as transcript" default for live sessions (default `false`).
    public static let liveSaveAsTranscript = "liveCaptions.saveAsTranscript"
    /// `Bool`; explicit live translation choice, migrated once from the active appearance preset.
    public static let liveTranslationEnabled = "liveCaptions.translationEnabled"
    /// `String` raw value of the last live source (`mic`, `system`, `micAndSystem`, or `apps`; see `LiveSourceSelection`).
    public static let liveSource = "liveCaptions.source"
    /// `LiveSourceSelection`; read only when `liveSource` is `apps`.
    public static let liveSourceSelection = "liveCaptions.selection"
    /// `Bool`; caption overlay ignores the mouse (click-through, default `true`).
    public static let liveClickThrough = "liveCaptions.clickThrough"
    /// `String` (`main`, `follow` or `display:<id>`); which display the caption overlay appears on (default `main`).
    public static let liveOverlayDisplayChoice = "liveCaptions.overlayDisplayChoice"
    /// `String` raw `OverlayPosition` for "Main display" and "Follow the active window" (default `bottomCenter`).
    public static let liveOverlayPosition = "liveCaptions.overlayPosition"
    /// `String` raw `OverlayPosition` for one specific display.
    public static func liveOverlayPosition(display id: UInt32) -> String { "liveCaptions.overlayPosition.\(id)" }
    /// `StoredOverlayFrame`; dragged (Custom) frame for one display and caption preset, relative to the display origin.
    public static func liveOverlayCustomFrame(display id: UInt32, preset presetID: String) -> String {
        "liveCaptions.overlayCustomFrame.\(id).\(presetID)"
    }
    /// Dictation: `HotkeyMode`, `TextInsertionMethod`, `Bool`s and `Int`.
    public static let dictationMode = "dictation.mode"
    public static let dictationInsertion = "dictation.insertionMethod"
    public static let dictationRemoveFillers = "dictation.removeFillers"
    public static let dictationAutoPunctuate = "dictation.autoPunctuate"
    public static let dictationTranslateBeforeInsert = "dictation.translateBeforeInsert"
    public static let dictationHistorySize = "dictation.historySize"
    /// Transcript appearance.
    public static let appearanceFontSize = "appearance.fontSize"
    public static let appearanceLineSpacing = "appearance.lineSpacing"
    public static let appearanceShowTimestamps = "appearance.showTimestamps"
    public static let appearanceShowLanguageBadges = "appearance.showLanguageBadges"
    public static let appearanceShowIgnored = "appearance.showIgnored"
    /// Ignored segments: `Bool` seeded flag, hallucination toggle and thresholds.
    public static let ignoreRulesSeeded = "ignore.seeded"
    public static let hallucinationFilterEnabled = "ignore.hallucinationFilter"
    public static let lowConfidenceThreshold = "ignore.lowConfidenceThreshold"
    public static let noSpeechThreshold = "ignore.noSpeechThreshold"
    /// `[String]` custom vocabulary fed to engines (FR-AC-13).
    public static let customVocabulary = "replacements.customVocabulary"
    /// `Bool`; apply replacement rules to new jobs by default.
    public static let applyReplacementsByDefault = "replacements.applyByDefault"
    /// Translation defaults.
    public static let translationTarget = "translation.targetLanguage"
    public static let translationEngine = "translation.engine"
    public static let translationAllowNonCommercial = "translation.allowNonCommercial"
    public static let translationParallelTrack = "translation.parallelTrack"
    /// `ExportOptions`; default export options.
    public static let exportDefaultOptions = "export.defaultOptions"
    /// `Data`; security-scoped bookmark for the user's Obsidian vault or folder, authorized on this Mac.
    public static let obsidianVaultBookmark = "export.obsidianVaultBookmark"
    /// `String`; relative folder path selected within the active Obsidian vault or manual destination.
    public static let obsidianDestinationSubfolder = "export.obsidianDestinationSubfolder"
    /// `String`; path of the vault that `obsidianDestinationSubfolder` belongs to, so a subfolder is never reused in another vault.
    public static let obsidianDestinationVault = "export.obsidianDestinationVault"
    /// `String`; library folder path (empty means the default location).
    public static let libraryLocation = "storage.libraryLocation"
    /// `Int`; Recently Deleted retention in days (default 30).
    public static let recentlyDeletedRetentionDays = "storage.recentlyDeletedRetentionDays"
    /// `KeyCombo`-valued shortcut, e.g. `shortcuts.dictation`.
    public static func shortcut(_ actionRawValue: String) -> String { "shortcuts.\(actionRawValue)" }
    /// `String` ("grid" or "list"); Library layout (LIB-AC-04).
    public static let libraryLayout = "library.layout"
    /// `String` (`LibrarySort` raw value); the Library's sort order, restored on launch.
    public static let librarySort = "library.sort"
    /// `Int`; days soft-deleted items are kept before auto-purge (LIB-AC-08). 0 means never.
    public static let libraryRetentionDays = recentlyDeletedRetentionDays  // one shared setting (Settings > Storage and Library)
    /// Legacy: folders used to be stored here. They live in the `folder` table since 1.2.0 (migration v4); the key is only read
    /// by that migration.
    public static let libraryFolders = "library.folders"
    /// `String` (`LibraryGrouping` raw value); how the Library list is grouped.
    public static let libraryGrouping = "library.grouping"
    /// `[String]`; ids of Library groups the user collapsed.
    public static let libraryCollapsedGroups = "library.collapsedGroups"
    /// `Bool`; show the folders row at the top of the Library (default true).
    public static let libraryShowFolders = "library.showFolders"
    /// `Bool`; list pinned folders and transcripts under Library in the sidebar (default true).
    public static let sidebarShowPinned = "sidebar.showPinned"
    /// `String` (`SummaryStyle` raw value or "auto"); the style Summarise starts with.
    public static let intelligenceSummaryStyle = "intelligence.summaryStyle"
    /// `String`; "transcript" or the app language: the language summaries are written in.
    public static let intelligenceSummaryLanguage = "intelligence.summaryLanguage"
    /// `Bool`; summarise automatically when a meeting finishes (default false).
    public static let intelligenceAutoSummarize = "intelligence.autoSummarize"
    /// `Bool`; Summarise and Chat read the user's notes (default true).
    public static let intelligenceIncludeNotes = "intelligence.includeNotes"
    /// `Bool`; Summarise and Chat read attached files (default true).
    public static let intelligenceIncludeFiles = "intelligence.includeFiles"
    /// `Bool`; chat conversations are kept with the transcript (default true).
    public static let intelligenceKeepChat = "intelligence.keepChat"
    /// `ExportPackChoices`; what the Export sheet remembers (never names or places) (N6, SCR-029).
    public static let exportPackChoices = "export.pack.choices"
    /// `Bool`; the Export sheet opens the way it was left (default true).
    public static let exportPackRemember = "export.pack.remember"
    /// `Bool`; Export includes the notes page (default false).
    public static let exportIncludeNotes = "export.includeNotes"
    /// `Bool`; first-run onboarding was completed or skipped (ONB-AC-01). Setting it to `false` shows the welcome flow again.
    public static let onboardingCompleted = "onboarding.completed"
    /// `Int`; raw index of the onboarding step to resume at (absent means the first step).
    public static let onboardingStep = "onboarding.step"
    /// `Int`; maximum parallel jobs (FILE-AC-07).
    public static let queueMaxConcurrency = "queue.maxConcurrency"
    /// `ReconciliationReport` for one transcript (live to offline speaker relabel, shown once).
    public static func speakerReconciliation(_ transcriptID: String) -> String { "speakers.reconciliation.\(transcriptID)" }
}
