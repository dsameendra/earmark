# Earmark 1.2.4: meetings audit (captions, video, workspace, screen)

Read-only audit of `main` (a426301). For the [1.2.4 plan](../../releases/1.2.4/plan.md). Nothing was built, launched or recorded. Everything comes from reading code; anything that depends on macOS or hardware behaviour is labelled **Needs hardware test**. Companion to `audit-capture.md` (per-app audio).

Labels: **Works**, **Partly**, **Broken**, **Missing**, **Needs hardware test**.

Short paths: `Mtg/` = `Packages/Meetings/Sources/Meetings/`, `Feat/` = `Packages/Features/Sources/`, `LC/` = `Packages/LiveCaptions/Sources/LiveCaptions/`.

## 0. Cross-cutting: auto-stop never runs

**Broken.** A meeting records until the user presses Stop or quits.
- `MeetingSessionController.start()` (the detector listener, `Mtg/MeetingSessionController.swift:126-135`) is never called. `App/MeetingRuntime.swift:18-21` says so on purpose.
- The replacement, `MeetingsModel.handle(.ended)` (`Feat/FeatureMeetings/MeetingsModel.swift:348-353`), clears the detection and withdraws the notification. It never calls `stopCapture()`.
- The only callers of stop are the card's Stop button (`MeetingsView.swift:305`) and quit (`App/AppEnvironment.swift:123-127`).
- So "Stop N seconds after the meeting ends" (`Feat/FeatureSettings/PreferenceViews.swift:272-277`) does nothing, `endedWhileStarting` is dead code, MTG-AC-07 is not met, and disk use is unbounded while forgotten.
- `ControllerTests.viaDetector` tests the path production does not use. No `MeetingsModel` test asserts a stop on `.ended`.

## 1. Live captions during a meeting

| Item | State | Evidence |
|---|---|---|
| Live transcription of a meeting (You / Them lanes) | **Partly** | `Mtg/MeetingSessionController.swift:194-205`. Global system tap, not the meeting app (see `audit-capture.md`). |
| Rolling transcript in the Meetings card | **Works** | `Feat/FeatureMeetings/MeetingsView.swift:248,317-338`; `MeetingsModel.swift:301-304`. No hide, resize or pop-out control. |
| Floating overlay appears | **Partly** | Shows because meetings share the Live orchestrator (`App/LiveSupport.swift:97-110`); governed by the global `liveCaptions.overlayEnabled` (default on). |
| Show / hide overlay | **Partly** | Only the Live screen side panel (`Feat/FeatureLive/LiveView.swift:344-350`, id `live.overlay`). Nothing in Meetings, menu bar or the overlay itself; click-through hotkey never registered. |
| Overlay position, display, preset | **Works** (same as Live) | `LC/CaptionOverlayController.swift`; Settings > Live captions; Live side panel. |
| Pause captions | **Partly** | Only Live screen toolbar (`LiveView.swift:99-110`). Pauses captions, not the recorder. |
| Stop captions elsewhere | **Broken** | Live Stop (`LiveView.swift:113`) and menu bar "Stop captions" (`Feat/FeatureMenuBar/MenuBarContentView.swift:179-181`, shown whenever `isLiveRunning`) call `live.stop()`. The meeting's transcription ends while the recorder and the "capturing" card carry on. `LC/LiveSessionOrchestrator.swift:133-154` then drops the ID (`session = nil`, `completedTranscriptID` not set), so the meeting's later `live?.stop()` gets nil: `meeting.transcriptID` is nil, notes/chat/slides stay on a separate "Live captions" transcript, and (if not recording) the meeting has no transcript link. |
| Live captions already running when a meeting starts | **Broken** | `live.start` throws; recording continues with no transcription and no visible error (`:200-204`; `.failed` only stored, `App/MeetingRuntime.swift:248-250`). "Notes and chat" then opens the unrelated session, and meeting stop ends it. |
| Translation | **Missing** | Meeting config has no `translateTo` (`:196-199`); Live translation preferences are ignored. |
| Language | **Missing** | Config uses `LanguageMode.default` = English (`Packages/AppCore/Sources/AppCore/Foundation.swift:121`), not the user's choice. |
| Per-meeting caption settings | **Missing** | `MeetingPolicy` has behaviour, grace, video, quiet hours, keywords only (`AppCore/MeetingsJobsExport.swift`). Adding any needs AppCore (SCR) or a separate settings key. |
| Capture notices (silence, device change) | **Missing** in Meetings | Shown only on the Live screen. |
| Overlay over full-screen call; overlay visible in the user's screen share | **Needs hardware test** | `.floating`, `.fullScreenAuxiliary`, `.canJoinAllSpaces` set (`CaptionOverlayController.swift:11-26`); no `sharingType` anywhere. |

## 2. Video recording

### Why a user would say it does not work
1. **Broken: the video is never shown.** The finalizer picks the media asset from `[.mix, .remote, .mic]` with `kind: .audio` (`Mtg/MeetingFinalizer.swift:361-371`). The editor therefore plays audio only. Nothing in the app opens or reveals `video.mov`. The only trace is the word "video" on the row (`MeetingsModel.swift:42`). The editor's video player itself exists and works for video assets (`Feat/FeatureEditor/PlayerViews.swift:40-106`).
2. **Missing: no way to turn it on where you record.** Needs per-app policy `recordVideo` (default off, Settings only, `PreferenceViews.swift:278-280`) and record mode (`App/MeetingRuntime.swift:207`). No toggle on banner, card, Available row or notification. Settings lists `MeetingApp.allCases` (`:233-234`), which excludes `.browser`: plain browser calls can never record video.
3. **Broken: failures are silent.** `.recorder(.videoFailed)` falls into `default: break` (`MeetingRuntime.swift:238-256`). The UI shows a normal recording. `info.recordsVideo` stays true even when video failed (`MeetingSessionController.swift:190-191`).
4. **Partly: permission.** The first `SCShareableContent` call is what prompts, mid-call (`Mtg/ScreenCaptureVideoRecorder.swift:43`). `.screenRecording` is in no capture permission gate (Onboarding lists it). Turning the Settings toggle on asks nothing. Whether a relaunch is needed after granting: **Needs hardware test**.
5. **Partly: start is blocked.** `recorder.start` awaits video start (`Mtg/MeetingRecorder.swift:111-118`), and the controller awaits that before starting live transcription (`MeetingSessionController.swift:255-258,194`). An unanswered prompt delays captions.

### Other video findings
| Item | State | Evidence |
|---|---|---|
| HEVC `.mov` writer, 10 s fragments, 10 fps, 1.5 Mbps | **Needs hardware test** | `ScreenCaptureVideoRecorder.swift:26,95-110`; class comment says compile-checked only (`:16-17`). |
| Window choice | **Partly** | Once, largest on-screen window of the signature (`:34-54`). Ignores the chosen browser; can pick Zoom's home window or a join/preview window; auto-start may run before the meeting window exists. |
| No window found (minimised, other Space) | **Broken** (silent) | `onScreenWindowsOnly: true` (`:43`), no retry. Which window states count as off screen: **Needs hardware test**. |
| Stream stops mid-call (window closed or replaced) | **Broken** (undetected) | `SCStream(..., delegate: nil)` (`:66`); no re-selection. |
| Move, resize, minimise, full screen, Zoom swapping windows for screen share or waiting room | **Needs hardware test** | Single `desktopIndependentWindow` filter, size fixed at start. |
| Browser calls | **Partly** | Captures the window, so switching tabs records the other tab (privacy). **Needs hardware test** for exact behaviour. |
| Resolution | **Broken** (low) | Output size taken from `window.frame` in points (`:55-56`), so Retina windows are likely recorded at 1x. Visual check: hardware. |
| Audio in the video file | **Missing** | `capturesAudio = false` (`:65`); no muxing with `mix.m4a`. |
| A/V sync | **Missing** | Movie time zero is the first complete frame (`:120-123`); video starts after the audio consumers; no offset stored in the manifest. Only complete frames are appended and no end time is set, so a static window likely shortens the movie (**Needs hardware test**). |
| Low disk | **Broken** | `halt()` closes audio writers but leaves video running until Stop (`MeetingRecorder.swift:233-249`); event not shown. Start needs 1 GB, halt below 200 MB (`:23-26`). |
| Storage size | **Missing** (no display or limit) | Computed: video about 0.7 GB/h; two 16 kHz Int16 CAF tracks about 230 MB/h; mix about 22 MB/h. CAF tracks are kept. |
| Deletion | **Works** | Purge removes all recording tracks (`Feat/FeatureSupport/MediaFiles.swift:140-176`). |
| Finalizer | **Partly** | Keeps the video track on `Meeting.recording`; does not link it to the transcript. |
| Crash recovery | **Partly** | Video track added to the manifest after start (`MeetingRecorder.swift:134-139`) and kept if non-empty (`:300-302`). Playability of an interrupted file: **Needs hardware test**. Still not viewable (item 1). |
| Unit tests | **Works** for fakes only | `RecorderTests.swift:273-330`, `PolicyTests.swift:89`. Nothing covers window selection, writer or playback. |

## 3. Notes, slides and chat during a meeting

### Entry points
- **Partly:** card button "Notes and chat" (`meetings.current.workspace`, `MeetingsView.swift:299-304`) and menu bar row `menuBar.liveWorkspace` (`MenuBarContentView.swift:261-263`; `App/EarmarkApp.swift:169-176`). Both open the full transcript editor, leaving Meetings. Both do nothing, silently, if there is no live transcript. No Stop or elapsed time in the editor. The Live screen has no entry.

### Identity
- **Works:** live start creates a transcript row at once when saving (`LC/LiveSessionOrchestrator.swift:86-95`); `activeTranscriptID()` (`:128-131`). Notes, attachments and chat key on that draft ID.
- **Partly:** the draft is titled "Live captions <date>" with source `.liveCaptions` and no `meetingID` until stop, so Library and editor show it as live captions.

### Survival through finalization
| Item | State | Evidence |
|---|---|---|
| Notes, versions, attachments, chat move to the final transcript | **Works** (normal stop) | `MeetingFinalizer.swift:388-389`; `Persistence/SQLiteWorkspaceRepositories.swift:125-147`; test `WorkspaceRepositoryTests.swift:128`. Errors are swallowed with `try?`. |
| Pin, folder, tags | **Works** | `MeetingFinalizer.swift:378-385`. |
| Crash or kill during a meeting | **Broken** | `Meeting` is saved without `transcriptID` (`MeetingSessionController.swift:182`), set only at stop (`:308`); the manifest has none. Recovery queues finalization with nil (`MeetingRuntime.swift:87`), so nothing is moved and no `revisionOf` is set: notes, slides, chat stay on a stray "Live captions" transcript beside the new meeting transcript. |
| Typing while finalization runs | **Partly** | Editor stays on the draft until the job completes (`Feat/FeatureWorkspace/WorkspaceModel.swift:117-136`). Autosave or the flush on disappear after `moveWorkspace` writes under the draft ID: a race that can strand the last edits. |
| Opening the draft after finalization | **Broken** | The supersede redirect only tracks jobs seen while ongoing. "Open last transcript" holds the draft ID (`MeetingsModel.swift:432`; `MeetingsView.swift:249-252`) and the list reloads only on appear and manual stop. |
| Bookmarks and highlights made in the editor while live | **Broken** | `addBookmark` bypasses the read-only guard (`TranscriptEditorModel+Collections.swift:105-110`) and defaults to `currentTime` 0; bookmarks and highlights are not moved. |
| Draft title renamed by the user | **Broken** | Final transcript gets a generated title (`MeetingFinalizer.swift:373`); transcribe-only stop also overwrites it (`MeetingSessionController.swift:292-297`). |
| Speaker names | **Broken** | During live, rename/colour go through `perform`, which silently ignores them while read-only (`TranscriptEditorModel.swift:524-525`) although the Speakers button is enabled. After stop and before finalization they apply to the draft only; the finalizer job passes no live speakers (`MeetingFinalizer.swift:181`). |
| Translate / Re-transcribe while live | **Broken** (by gating) | Enabled, since they only check `isLockedByJob` (`TranscriptEditorView.swift:292-303`); results on the draft are not carried over. Exact outcome unverified. |

### Live transcript and chat
| Item | State | Evidence |
|---|---|---|
| Transcript tab follows | **Partly** | Re-reads the repository on new lines, at most once per second, no trailing refresh (`TranscriptEditorView.swift:409-427`); checkpoints every 3 s; no volatile text; the list does not auto-scroll (6.5). |
| Empty state at the start | **Broken** | Shows "No speech detected / This recording contains no recognisable speech" while live (`TranscriptEditorView.swift:430-455`). |
| Chat sees the growing transcript | **Works** | Each question reloads segments (`Intelligence/.../IntelligenceService.swift:90-130`); header shows "Up to ..." (`ChatView.swift:59-61`). At most about 3 s plus utterance behind. |
| Who said what in live chat | **Partly** | Mic-lane segments have no speaker (only diarized lanes do), so "You" is lost (`LiveSessionOrchestrator.swift:413-416`; `TranscriptText.swift:19-28`). |
| Summarise | **Works** as designed | Blocked while live and finalizing (`WorkspaceModel.swift:162-170`). File summaries are not blocked. |
| Leaving the page mid-answer | **Partly** | `workspace.stop()` cancels the answer (`WorkspaceModel.swift:86-91`). |
| Attach slides or files mid-meeting | **Works** by code path, **Needs hardware test** | Files tab (`files.add`); stage switch appears once a deck exists. |
| Note timestamps live | **Partly** | "Insert time" uses the end of the last saved segment (`TranscriptEditorView.swift:64-72`): lags, freezes in silence, nil before the first segment while the button is enabled. |
| Linking slides to time live | **Partly** | Manual "Slide changes here" only (`SlideStage.swift:126-127`); same clock; silently does nothing before the first segment (`WorkspaceModel.swift:213-220`). No auto-record of page turns. |
| Clock alignment with the recording | **Broken** | Recorder starts before `live.start` (engine load included) (`MeetingSessionController.swift:187-205`). Live times, `[mm:ss]` and slide links are on the later live clock; final transcript uses recording time. Hotkey bookmarks use `timelineStart`, also reset after live start (`:211`), so they are early too. |
| On-device model contention with live ASR | **Needs hardware test** | Foundation Models chat runs beside ASR, diarization and video encode; `ResidencyCoordinator` manages ASR engines only (`App/AppEnvironment.swift:213-218`). |

## 4. Current Meetings screen

### Structure (`Feat/FeatureMeetings/MeetingsView.swift`)
1. Permission banner (`:30`).
2. Inline stack (`:50-72`): detection banners, consent notice, consent reminder, current-meeting card, error banner.
3. "Available now" (`:422-517`).
4. Stored list: skeleton, error, empty, list (`:83-104`).
5. Toolbar: Detect meetings, Detection menu (`:106-167`).

One solid panel; no search, filter, delete, context menu, playback, reveal, finalization progress or detail pane. Rows without a transcript do nothing.

### States and controls to keep, with identifiers
| State / control | Identifiers |
|---|---|
| Permission gate (microphone, system audio) | `meetings.permissions`, `meetings.permissions.<kind>.status` and its buttons |
| Toolbar | `meetings.detect`, `meetings.policy`, `meetings.policy.<app>.<behavior>`; `meetings.policy` accessibilityValue summarises all apps |
| Detection banner | `meetings.banner.<app>`, `.dismiss`, `.transcribe`, `.record` |
| Consent | `meetings.consent`, `.cancel`, `.acknowledge`; `meetings.consentReminder`, `.dismiss` |
| Current card (detected, starting, capturing, stopping, failed) | `meetings.current`, `.transcribe`, `.record`, `.workspace`, `.stop`, `.openTranscript`, `.dismissFailure`; `meetings.liveTranscript`; recording indicator and elapsed time |
| Error banner | `meetings.error`, `meetings.error.dismiss` |
| Available now | `meetings.available`, `.dismiss`, `.<id>`, `.<id>.transcribe`, `.<id>.record`, `.browserNote`, `.nothing`, `.accessibility` |
| List | `meetings.list`, `meetings.row.<id>`, `meetings.row.<id>.open` |
| Related, outside the screen | `sidebar.recording`, `menuBar.meetings`, `menuBar.detectMeetings`, `menuBar.liveWorkspace`, `menuBar.autoRecord`, `home.meeting`, `settings.meetings.*`, `meetings.diagnostics.*` |

Also keep: the browser all-tabs note, scan notes, Accessibility hint, badges, "speakers / captures / duration" row facts, consent gating, one call listed once (`MeetingsModel.swift:143-177`), VoiceOver labels and provisional-speaker value.

### Tests that depend on it
- UI (`UITests/EarmarkUITests.swift`): section loops (`:51`, `:690`), `testMeetingPolicyMenusChangeSelection` (`:477`, ⌘3, menu title "Auto-transcribe + record"), `testAvailableNowListsLiveCalls` (`:497`), `testDetectMeetingsExplainsWhenNothingIsFound` (`:512`), `testMeetingsSettingsRespondPerApp` (`:403`), the settings-switch test (`:366`), menu bar test (`:658-682`).
- Unit: `MeetingsTests.swift` (policy, consent, detection, capture, list), `DetectMeetingsTests.swift`, `MicrophonePermissionTests.swift:329`, `MeetingDiagnosticsTests.swift`.
- **Source-string guard:** `ScreensReviewTests.swift:135-149` requires `MeetingsView.swift` to contain `ForEach(MeetingApp.allCases` and `DetectMeetingsButton(model: model)`.
- Design guards: DesignSystem tokens only, at most three glass layers, Swift 6.3 toolbar limits (CLAUDE.md).
- `-UseMocks` has no `meetingCapture`, no live extras and a silent detector: only "Available now", empty and toolbar states are UI-testable. A redesign needs scripted capture, detection and video states.

### Other gaps seen
- **Partly:** `sidebar.recording` covers recording meetings only; transcribe-only relies on `LiveModel.state`, which is followed only while the Live screen is visible (`LiveView.swift:54`, `ShellModel.swift:73`), so it can be missing or stale.
- **Partly:** menu bar has no "Stop meeting"; its Stop captions is the broken path above.
- **Missing:** headphone/echo hint of MTG-AC-19 (`CaptureHints.shouldShowHeadphoneHint` has no caller).
- **Partly:** Home card copy "Zoom and Teams, ask first" is stale (`Feat/FeatureHome/HomeView.swift:105`).

## 5. Contract impact (indicative)
- Fixing auto-stop, Stop ownership, silent failures, video linking, timestamps and draft carry-over can be done outside AppCore, with two likely exceptions: a transcript with both an audio mix and a video asset (`Transcript.mediaAssetID` is single; alternatively mux into one file), and any new per-meeting preference stored in `MeetingPolicy`.

## 6. Naming a running meeting or live session, and getting to its transcript

Added when naming and transcript routing came into scope. Same labels. Verified against current `main`, which includes PR #18 (8f19b43).

### 6.1 Where the title comes from
- Live draft: `"Live captions <date, time>"`, set once at start (`LC/LiveSessionOrchestrator.swift:86-92`). Meetings use this too.
- Transcribe-only meeting at stop: overwritten with `MeetingFinalizer.title(for:)`, for example "Zoom meeting, <date>" (`Mtg/MeetingSessionController.swift:290-297`).
- Recorded meeting: the final transcript gets the same generated title (`Mtg/MeetingFinalizer.swift:374`, `:531-536`).
- `Meeting` and `RecordingManifest` have no title field. The Meetings list shows the transcript title, else the app name (`Feat/FeatureMeetings/MeetingsModel.swift:225-230`).

### 6.2 Can it be renamed while running?
| Where | State | Evidence |
|---|---|---|
| Meetings screen / current card | **Missing** | Header shows `current.app.occurrenceName` only (`MeetingsView.swift:262-272`). |
| Transcript editor | **Missing** | `navigationTitle` is read-only (`TranscriptEditorView.swift`, `editorSurface`); no rename in toolbar or More menu. |
| Live screen, menu bar | **Missing** | No title field. |
| Library list/grid context menu "Rename…" | **Partly** (hidden route) | `Feat/FeatureLibrary/LibraryView.swift:261-265`, `LibraryModel.swift:255-259`. The running draft is listed there as live captions. Live sessions without "Save as transcript" have nothing to name. |
| Name before a transcript exists (detected, starting, live failed) | **Missing** | Nowhere to store it. Needs `Meeting.title` (AppCore, SCR) or app-side state applied to the draft. |

### 6.3 Does organisation survive?
| Value | Live checkpoint | Transcribe-only stop | MeetingFinalizer (recorded) |
|---|---|---|---|
| Title | **Works** (`LiveSessionOrchestrator.swift:636-642`) | **Broken**: overwritten | **Broken**: regenerated, also on a re-run of finalization |
| Folder | **Works** | **Works** | **Works** (`MeetingFinalizer.swift:378-385`) |
| Tags | **Works** | **Works** | **Works** |
| Pin | **Works** | **Works** | **Works** (revised drafts are excluded from lists, so no double pin) |
| Deleted (moved to Recently Deleted while live) | **Works** | **Works** | **Broken**: `deletedAt` is not copied, so the meeting reappears |
| Speakers renamed | **Broken**: checkpoint writes session speakers (`:630-633`); editor rename is ignored while read-only | n/a | **Broken**: not carried |

- PR #18 added the checkpoint, editor-save and finalizer preservation. Title is preserved by the checkpoint and editor save but was not added to the finalizer.
- Live captions (not a meeting): rename, folder, tags and pin survive stop (**Works**).
- No test for this preservation was found in `LiveSessionOrchestratorTests` or `FinalizerTests`.
- The checkpoint reads then saves in separate calls, so a change landing between them could be lost (theoretical).

### 6.4 Routes from a running session to its transcript
| Route | State | Notes |
|---|---|---|
| `meetings.current.workspace` ("Notes and chat") | **Partly** | Only while the card is `.capturing`; silent if no transcript; opens an unrelated session if the meeting's live start failed. |
| `menuBar.liveWorkspace` | **Partly** | Shown for meeting and live statuses (`MenuBarContentView.swift:261-263`); silent for live captions without saving. |
| Library, Home recent, Quick Open (⌘K), pinned sidebar | **Partly** | Reach the draft because it is an ordinary transcript; nothing says it is the running meeting until opened (then the "Live" badge, `workspace.live`). |
| Meetings list row for the running meeting | **Broken** | The meeting is saved at start with no transcript (`MeetingSessionController.swift:182`), so, if the list loads during the call, it appears as a non-openable "Transcript only" row (`MeetingsModel.swift:28-30`). |
| Live screen, `sidebar.recording`, notification, hotkey | **Missing** | The sidebar row opens the Meetings or Live section, not the transcript. |

### 6.5 What the view supports while recording
| Capability | State | Evidence / note |
|---|---|---|
| Notes | **Works** (autosave); crash and finalize caveats in section 3 | `NotesModel` |
| Chat | **Works** (availability and language permitting) | section 3 |
| Files and slides | **Works** by code path; **Needs hardware test** under load | section 3 |
| Transcript auto-follow | **Broken** | Auto-scroll and "Follow latest" are guarded by `model.isTranscribing`, which is true only for file jobs (`TranscriptListView.swift:60-63,90-100`). A live meeting does not scroll to new text. |
| Speaker names in the live list | **Broken** | The header is read once at open; live refresh reloads segments only (`TranscriptEditorModel+Transcribing.swift:134-141,185`), so speakers diarized later have no name or chip until reopened. |
| Title and header freshness | **Broken** | Same cause: a Library rename is not reflected while the page is open. |
| Empty state | **Broken** | "No speech detected" at the start (section 3). |
| Text editing, ignore, speakers | **Partly** | Read-only; speaker controls stay enabled and silently do nothing. No explanation shown beyond the Live badge. |
| Pin, folder | **Works** while live | `TranscriptEditorView.swift:505-570`; preserved by checkpoint. |
| Bookmarks, highlights | **Broken** | Not carried to the final transcript. |
| Export, Translate, Re-transcribe | **Partly** | Enabled while live (`TranscriptEditorView.swift:292-320`); act on an incomplete draft. |
| Player / transport | **Partly** | No media; transport disabled (`PlayerViews.swift:171`). Nothing shows elapsed time, level or recording state. |
| Playing another recording during a meeting | **Partly** | Playback is paused only when capture starts (`ShellModel.swift:143-156`), not blocked afterwards; the global tap would transcribe it. |

### 6.6 Overwrite risk after the session ends
**Broken** (narrow path). If the page stays open while the session is stopped from elsewhere (menu bar "Stop captions"), its header is still the one read at open. A later header write (pin, folder, an edit) merges only title, tags, deletion, pin and folder from storage (`TranscriptEditorModel.swift:673-690`), so stale `speakers`, `duration`, `languages`, `source` and `meetingID` overwrite the finished values. Derived from code; not reproduced.

### 6.7 Getting back to the meeting controls
- **Partly:** the editor's Back button (`toolbar.back`, ⌘[) returns to whichever sidebar section was selected (`ShellModel.swift:127-134,185`). From the Meetings card that is Meetings; from the menu bar it may be anything.
- **Partly:** ⌘3 or the sidebar Meetings row works, and the card is still there (the model is app-lifetime). Opening the transcript again means pressing "Notes and chat".
- **Missing:** in the workspace there is no Stop, pause, bookmark, elapsed time, captions toggle, recording indicator for transcribe-only, or "back to meeting".
- **Partly:** leaving the page cancels a chat answer in progress (`WorkspaceModel.swift:86-91`).

Implication for design (not a finding): a live meeting needs one surface holding title (editable), controls, transcript, notes, chat and slides, with the title stored so that finalization keeps it.
