# Earmark 1.2.4: per-app audio capture, codebase audit

Read-only audit of `main` (a426301, 1.2.3). For the [1.2.4 plan](../../releases/1.2.4/plan.md); see also the [research](research-per-app-audio.md). Nothing was built or launched; no audio recorded. Files named "x 2.*" ignored. All claims come from reading code unless marked **unverified** (hardware or OS behaviour).

Paths are relative to the repository root. Short names: `AC/` = `Packages/AudioCapture/Sources/AudioCapture/`, `Core/` = `Packages/AppCore/Sources/AppCore/`, `Mtg/` = `Packages/Meetings/Sources/Meetings/`, `Feat/` = `Packages/Features/Sources/`, `LC/` = `Packages/LiveCaptions/Sources/LiveCaptions/`.

## 0. Headline: meetings are only half per-app

- The recorder taps the meeting app (`Mtg/MeetingSessionController.swift:236` -> `App/MeetingRuntime.swift:130-132`).
- The meeting's **live transcript** starts `.micAndSystem` (`Mtg/MeetingSessionController.swift:196-199`), which `App/LiveSupport.swift:40-45` turns into a **global** `.system` tap.
- So a transcribe-only meeting never uses a per-app tap. A recorded meeting runs two taps and two mic sources at once (`MeetingSessionController.swift:235`; `LiveSupport.swift:28-31,43`), and the live transcript hears every other app.
- The no-runtime fallback does the same and also ignores the Meetings mic override (`Feat/FeatureMeetings/MeetingsModel.swift:482`).

## 1. The five suspected weak points

### 1. Fixed process list: CONFIRMED
- The process list is built inside `start` (`AC/SystemAudioSource.swift:155-194`, `.app` at 185-192). It is rebuilt only on a restart.
- The only tap restart trigger is a default-output change (`:168-172` -> `restartBackend` `:111-126`). Nothing listens to `kAudioHardwarePropertyProcessObjectList` in AudioCapture.
- Waits up to 5 s for a matching process object, then `deviceUnavailable` (`:149`, `:186-191`).
- `bundleIDs` and `processRestoreEnabled` are not used anywhere.
- Same static-list problem for "system": own-process exclusion is fixed at creation and skipped if Earmark has no process object yet (`:183-184`, `AC/CoreAudioHAL.swift:133-141`).
- What a live tap delivers after its processes exit: **unverified**.

### 2. Prefix matching misses helpers: CONFIRMED, and it also over-captures
- Rule: exact ID or `<id>.` prefix (`AC/CoreAudioHAL.swift:124-131`; SCK copy at `AC/SystemAudioSource.swift:272-276`).
- Under-capture: target `us.zoom.xos` misses `us.zoom.caphost`; any app's `com.apple.WebKit.GPU` is missed for Zoom/Mail webviews (observed responsible processes, research section 3.1). Chrome and Discord helpers observed on a development Mac (`com.google.Chrome.helper`, `com.hnc.Discord.helper*`) do match.
- Detection and capture disagree: detection matches `us.zoom.` (`Mtg/CoreAudioMeetingProbe.swift:28`), capture uses one full ID. The comment that Zoom helpers carry no call audio (`:24-25`) is unverified.
- Over-capture: Safari's capture ID is `com.apple.WebKit` (`Mtg/BrowserCalls.swift:36-38`), which matches **every** app's `com.apple.WebKit.GPU` (Mail, Zoom and others) and does not match `com.apple.Safari` itself.
- The same prefix `com.apple.WebKit.` makes Safari look running or using the mic when another app's WebKit process is (`CoreAudioMeetingProbe.swift:133-142`, `:69-75`).
- The unit test `bundleIDMatchingIncludesHelpersButNotLookalikes` (`Packages/AudioCapture/Tests/AudioCaptureTests/SystemAudioSourceTests.swift:84`) re-implements the rule locally and never calls `HAL.processObjects`.

### 3. Quiet tap reported as a permission failure: CONFIRMED (broader than suspected)
- Exact zeros (threshold 0) for 3 s raise `.silent` plus `captureSilent` "check the audio recording permission" (`AC/CaptureSession.swift:205-230`, `AC/CaptureTypes.swift:12-15,26`).
- Live: health `.silent` -> `captureProblem` (`LC/LiveSessionOrchestrator.swift:244-257`) -> red notice "Check the microphone and System Audio Recording permissions" (`App/LiveSupport.swift:130-135`).
- Applies to `.system` today whenever nothing is playing.
- The notice is not cleared when audio returns: `.running` is ignored (`LiveSessionOrchestrator.swift:253`).
- Meetings never shows it: `.remoteAudioSilent` (`MeetingSessionController.swift:250`) falls into `default: break` (`App/MeetingRuntime.swift:238-256`). This does not meet the intent of MTG-AC-16.
- `PermissionsService.reportSilentDenial` / `reportAudioActivity` (`Packages/Permissions/Sources/Permissions/PermissionsService.swift:131-141`) have no callers, so permission status never reflects silence.
- Whether an idle per-app tap delivers zeros or no callbacks at all: **unverified** (with no callbacks, nothing would be raised).
- Implication: the tapped processes' `kAudioProcessPropertyIsRunningOutput` can separate "app is quiet" from "denied"; the probe already reads it (`CoreAudioMeetingProbe.swift:139`).

### 4. Contract allows one app only: CONFIRMED
- `CaptureSource` = `mic`, `system`, `app(bundleID:)`, `micAndSystem` (`Core/Services.swift:132-138`). `AudioSourceTag.app(bundleID:)` (`Core/Audio.swift:6-12`). `SystemAudioTarget` (`AC/SystemAudioSource.swift:10-15`).
- No several apps, no mic + app, no exclude list.
- `micAndSystem(lanes: false)` is documented as "mixed" but only drops the two labels; there are still two lanes (`App/LiveSupport.swift:40-45`).

### 5. No per-app UI: CONFIRMED for Live and menu bar; PARTLY REFUTED for Meetings
- `LiveSourceChoice` = mic, system, micAndSystem (`Feat/FeatureLive/LiveModel.swift:8-61`); Live picker `LiveView.swift:136-149`; menu `Feat/FeatureMenuBar/MenuBarContentView.swift:182-193`.
- `.app` is implemented in `LiveSupport.swift:38-39` but no caller ever produces it.
- Meetings: "Detect meetings" does let the user pick which browser (`App/MeetingScanner.swift:62-68` -> `MeetingsModel.swift:290-294` -> `App/MeetingRuntime.swift:203-204`). Native candidates, banners, the current-meeting card, notifications and auto-capture pass nil, and no override exists.

## 2. Other bugs in current capture

Ordered by severity.

1. **Meeting stop kills unrelated live captions.** `stopSession` calls `live?.stop()` even when this meeting did not start live (record-only, or start failed because Live captions were already running), then adopts that transcript ID as the meeting's (`MeetingSessionController.swift:194-205`, `:289-308`). If recording is also off it renames it and marks it `.meeting` (`:290-298`).
2. **Tap restart failure is silent and permanent.** The error goes only to `errors` (`AC/SystemAudioSource.swift:120-126`), which only the Settings mic test reads (`App/AppEnvironment.swift:60`). The backend is stopped (listener gone), the session stays "running", the stream never ends (`AC/CaptureSession.swift:122-137`). With `.app`, a restart while the app has no process object hits exactly this.
3. **Restart gaps collapse the timeline.** `startSeconds` is derived from samples emitted (`CaptureSession.swift:276-285`), so the time spent restarting vanishes. `MeetingRecorder.ingest` pads from `startSeconds` (`Mtg/MeetingRecorder.swift:180-189`), so the remote track drifts earlier than the mic after an output switch.
4. **Screen Recording fallback hides the real cause.** App not found -> tap throws after 5 s -> ScreenCaptureKit backend is tried; without Screen Recording it throws `permissionDenied(.screenRecording)` (`SystemAudioSource.swift:261-265`), rethrown at once (`:90-94`). No capture permission gate includes `.screenRecording` (`LiveModel.swift:124`, `MeetingsModel.swift:136`, `MenuBarModel.swift:39`). With permission, SCK can "succeed" for a silent or helper-based app with different coverage (**unverified**).
5. **Remote audio failure is invisible in Meetings.** `.remoteAudioUnavailable` is only logged (`App/MeetingRuntime.swift:251-253`); the UI shows a normal recording that is mic-only. `.recorder(...)` events (low disk, write failure) are also dropped (`:254`).
6. **Live lanes are not time-aligned.** Lanes start one after another (`LiveSessionOrchestrator.swift:97-101`) and each counts from its own zero; Live ignores `hostTime`. A per-app wait of up to 5 s would shift "Them" against "You".
7. **No partial start in Mic + System.** If the second lane fails, the whole session aborts (`:98-101`, `:115-125`).
8. **Raw or wrong error text for app capture.** Live shows `String(describing:)` (`LiveModel.swift:372-375`); the menu bar maps `deviceUnavailable` to "No microphone is available" (`MenuBarModel.swift:264-265`).
9. **Three global shortcuts do nothing.** `toggleLiveCaptions`, `toggleMeetingCapture`, `toggleOverlayClickThrough` are offered with default combos (`Feat/FeatureSettings/ShortcutsModel.swift:8,146-149`) but never registered; only `.dictation` (`Packages/Dictation/Sources/Dictation/DictationController.swift:195`) and `.bookmarkMoment` (`App/BookmarkHotkey.swift:23`) are. `toggleClickThrough()` has no caller (`LC/CaptionOverlayController.swift:125-126`).
10. **Browser target fallback can pick the wrong app.** For Meet or browser calls with no chosen target, the browser using the mic at that instant, else Chrome even if absent (`MeetingRuntime.swift:136-140`, `:148`). A muted join or a notification "Record" can tap the wrong browser.
11. **Native target choice is loose.** First running app matching the signature (`MeetingRuntime.swift:141-154`): `us.zoom.` can pick a non-meeting Zoom product that is not named helper/CptHost/caphost; classic and new Teams order is arbitrary.
12. **Video ignores the chosen browser.** Largest window of any known browser, preferring a Meet title (`Mtg/ScreenCaptureVideoRecorder.swift:32-54`); `MeetingVideoRecording.start` takes no target (`Mtg/RecordingSupport.swift:119-124`). Can record an unrelated browser window.
13. **Stale pending target.** `startCapture(candidate)` sets `pendingTarget`; the early return when a capture is active does not clear it (`MeetingsModel.swift:290-294`, `:376`). Minor (buttons are disabled while busy).
14. **Live picker can disagree with a menu-bar session.** The menu bar neither reads nor writes `liveSource` (`MenuBarModel.swift:221-248`).
15. **Meeting start can drop mic audio.** Mic starts before the remote source (`MeetingSessionController.swift:235-258`); the chunk buffer holds 64 x 0.1 s (`CaptureTypes.swift:26-27`). A slow remote start (5 s wait plus SCK) beyond about 6.4 s loses the start.

## 3. Every place capture starts

| Path | Where | Source |
|---|---|---|
| Live screen Start | `LiveModel.swift:285-305` -> `LiveSessionOrchestrator.swift:97-101` | lanes from `App/LiveSupport.swift:26-63` |
| Menu bar Live captions | `MenuBarModel.swift:221-248` | same |
| Meeting live transcript | `MeetingSessionController.swift:194-199` | mic + **global system** |
| Meeting fallback (no runtime) | `MeetingsModel.swift:480-482` | mic + global system |
| Meeting recording | `MeetingSessionController.swift:226-258` | mic + `.app` tap (`MeetingRuntime.swift:120-132`) |
| Meeting video | `Mtg/ScreenCaptureVideoRecorder.swift:32-73` | window, no audio |
| Dictation | `DictationController.swift:270`; wired `App/AppEnvironment.swift:369` | **mic only; out of scope** |
| Settings mic test | `App/AppEnvironment.swift:286`; `Feat/FeatureSettings/AudioMeetingsModels.swift` `startMicrophoneTest` | mic only |
| Permission probe | `Permissions/SystemPermissionProbe.swift:67-76` | tap created and destroyed |
| Home "Live captions" | `Feat/FeatureHome/HomeView.swift:103`, `Feat/FeatureShell/ShellModel.swift:214` | only navigates to Live |
| Global hotkeys | none (bug 9) | - |

Detection (`CoreAudioMeetingProbe`, `MeetingDetector`) reads process flags and does not capture.

## 4. Consumers of the capture types

- `CaptureSource`: `Core/Services.swift:132-160` (`LiveSessionConfig`), `LC/LiveSessionDependencies.swift:18-22`, `App/LiveSupport.swift:26-46`, `LiveModel.swift:33-48`, `MenuBarModel.swift:231-239`, `MeetingSessionController.swift:198`, `MeetingsModel.swift:482`. Never persisted.
- `AudioSourceTag`: `Core/Audio.swift:6-31` (`AudioChunk.source`), `Core/Audio.swift:53`, `AC/CaptureSession.swift:50,285`, `AC/MicrophoneSource.swift:18`, `AC/SystemAudioSource.swift:35-37`, `AC/CaptureHelpers.swift:5` (`AudioChunkMixer`), `AC/VoiceProcessingDecoder.swift:52,85`, `AppCoreTesting/Mocks.swift:39-41`, tests. No production logic branches on the tag that I found.
- `SystemAudioTarget`: only `AC/SystemAudioSource.swift` (both backends) and the two App call sites.
- `LiveSourceChoice`: `LiveModel`, `LiveView.swift:68,138-143,243`, `MenuBarModel.swift:49-51,221-238`, `MenuBarContentView.swift:184`.
- `MeetingCaptureTargets`: `App/MeetingRuntime.swift:36,44,112,131,157-162,170,204`. In-memory only, keyed by `MeetingApp`, one bundle ID each.
- `MeetingCapturing.start(app:mode:targetBundleID:)`, `LiveMeetingCandidate.targetBundleID`: `Feat/FeatureSupport/MeetingSupport.swift:76-114` (one string).
- `MeetingApp` target tables: `Core/MeetingsJobsExport.swift` (`bundleIDs`), `Mtg/CoreAudioMeetingProbe.swift:26-33`, `Mtg/BrowserCalls.swift:28-39`, `MeetingRuntime.swift:144-149`.
- Reusable: `AudioListenerHub` (process-list listeners, `CoreAudioMeetingProbe.swift:230-347`) and `activeAudioProcesses()` (`:114-121`, shown in Settings diagnostics). Both live in Meetings, which depends on AppCore only, not AudioCapture.

## 5. Persistence, transcripts, exports

- **No capture source is stored anywhere.** `Transcript.source` is only file/meeting/liveCaptions/dictation (`Core/Domain.swift:109-124`). `Meeting` holds `MeetingApp` but no bundle ID; `RecordingManifest` the same (`Mtg/RecordingSupport.swift`); `RecordingTrack.Role` is mic/remote/mix/video.
- Meeting list labels any remote track "Mic + system audio" / "System audio", even for an app tap (`MeetingsModel.swift:28-44`). A remote track full of zeros still counts.
- Export: only JSON carries `source` (`TranscriptSource`) and `meetingID` (`Packages/Export/Sources/Export/TextExporters.swift:190-225`). Nothing about the captured app.
- "You"/"Them" are caption labels only (`LC/CaptionLineStore.swift:41-86`); saved Live segments carry a speaker only from diarization (`LiveSessionOrchestrator.swift:413-416`). The finalizer adds "You" for recorded meetings (`Mtg/MeetingFinalizer.swift:307,333-337`); transcribe-only meetings do not get it.
- Library, workspace and chat key off `TranscriptSource` only (`Feat/FeatureLibrary/LibraryItemViews.swift:37-50`, `LibraryFilters.swift:127-129`, `FeatureWorkspace/ChatModel.swift:107-109`).

## 6. Settings keys

`Feat/FeatureSupport/SettingsKey.swift`:
- `liveCaptions.source` (`:77-78`): raw `mic|system|micAndSystem`; unknown values are ignored on load (`LiveModel.swift:209-211`). An app choice needs a new key (bundle IDs) or a changed encoding.
- `audio.inputDeviceUID` and per-feature overrides, `audio.voiceProcessing`.
- `meetings.policy.<app>`, `meetings.consentNotice`, `meetings.storageLocation`, `meetings.autoRecord`.
- `liveCaptions.saveAsTranscript`, `shortcuts.<action>`.
- No key for a capture app, exclude list or per-meeting-app target.

## 7. Permissions and silence

- Status: private `TCCAccessPreflight("kTCCServiceAudioCapture")`, else last observed outcome (`SystemPermissionProbe.swift:80-92`, `PermissionsService.swift:151-165`).
- Request: creates a global tap (`SystemPermissionProbe.swift:67-76`).
- `SystemAudioSource` fails fast only on `.denied` (`AC/SystemAudioSource.swift:79-82`); otherwise tap creation prompts.
- Gates/banners: Live shows only what the source needs (`LiveView.swift:65-70`, `LiveModel.swift:54-60`); menu bar only after a permission error (`MenuBarContentView.swift:118-120`); Meetings always (`MeetingsView.swift:30`). Settings pane anchor `Privacy_AudioCapture`; `Info.plist` has `NSAudioCaptureUsageDescription` (`project.yml:145`).
- Silence: see weak point 3. Screen fallback: bug 4.

## 8. Crash recovery

- `App/MeetingRuntime.swift:73-92`, `Mtg/MeetingRecorder.swift:343-394`, `MeetingFinalizer.swift:165-183`. Works from `meeting.json` and the track files; it never restarts capture, so a new target type does not break it.
- It cannot know what was tapped (not in the manifest). Any new manifest field must be optional (`RecordingManifest` is decoded with synthesized Codable).
- Taps and aggregates are private; cleanup after a crash is left to the OS (**unverified**).
- Live sessions only have 3 s transcript checkpoints.

## 9. Single-remote-source assumptions

- `Recorder.start(config:mic:remote:)` takes exactly two streams (`Core/MeetingsJobsExport.swift`).
- Two writers, `mic.caf` and `remote.caf` (`MeetingRecorder.swift:45-48,94-107`); start alignment compares "the other" track (`:204-214`).
- Mixer sums whatever tracks exist (`RecordingSupport.swift`, `TrackMixer`).
- Finalizer takes the first `.mic` and `.remote`; diarizes and voice-matches only the remote file; echo dedupe is mic against remote (`MeetingFinalizer.swift:219-232,271-283,340`).
- Live: all diarized lanes share one `ctx.timeline` (`LiveSessionOrchestrator.swift:191-198,229-242,442-455`, `LiveSessionContext.swift:24-25`). Two diarized app lanes would collide on speaker slots.
- `AudioChunkMixer` (`AC/CaptureHelpers.swift:5`) mixes two chunks and has no production caller; it is not a streaming mixer.
- Implication: capturing several apps (or all-but-these) as **one tap / one mixdown** leaves Recorder, track roles, finalizer, diarization and timelines unchanged. One lane per app would force changes to all of them.

## 10. Tests and mocks

| Test | Covers |
|---|---|
| `Packages/AudioCapture/Tests/AudioCaptureTests/SystemAudioSourceTests.swift:10,24,38,47,54,63,75,84` | backend order, fallback, denial, silence, restart, (local copy of) ID matching |
| same file, `HardwareSmoke.realSystemTapRuns` | opt-in `EARMARK_HW_SMOKE=1`; `.system` only |
| `Packages/LiveCaptions/Tests/LiveCaptionsTests/LiveSessionOrchestratorTests.swift:364` (`labelledLanes`, silent event near `:393`) | lanes and `captureSilent` |
| `Packages/Features/Tests/FeaturesTests/LiveViewTests.swift:73,90,132,219` | config per choice, persistence, menu start |
| `.../MicrophonePermissionTests.swift:243-249,306-330` | required permissions, gate kinds |
| `.../SettingsMenuPolishTests.swift:62-77`, `ShellTests.swift:119`, `LiveTranslationTests.swift:99` | menu bar start |
| `Packages/Meetings/Tests/MeetingsTests/ControllerTests.swift:47,117` (stubs), `remoteDenied` (`:325`) | remote source and live config |
| `.../RecorderTests.swift:84` | `.app` tagged remote stream |
| `.../BrowserAndScanTests.swift:30-69,91-174`, `DetectorTests.swift:316-353` | signatures, scan, target IDs |
| `UITests/EarmarkUITests.swift:473` (`live.start` hover), `:477-522` (policy menu, Available now), `:552-554` (`live.source`), `:658-682` (menu bar) | UI |

Not covered: `HAL.processObjects`, `ProcessTapBackend`, `LiveAudioProvider.lanes`, `SystemMeetingSources.bundleID`, restart failure, live stop ownership in meetings.

`-UseMocks` (DEBUG, `App/AppEnvironment.swift:142-150,176-186,433-516`): `AppServices.preview` gives `PlaceholderLiveSession`, `PlaceholderPermissions`, `PlaceholderAudioDevices`, no `liveExtras`, no `meetingCapture`; `-EarmarkTestMeetingScan found|none` gives `MockMeetingScanner`. **There is no seam that lists running audio apps**, so an app picker needs a new protocol in `AppServices` with a mock and a launch argument.

## 11. Change points

"Contract" = needs an AppCore change under SCR-022.

| # | Change point | File:line | Contract |
|---|---|---|---|
| 1 | Express several apps, mic + app(s), maybe exclude | `Core/Services.swift:132-138` | **Yes** |
| 2 | Chunk tag for multi-app / exclude | `Core/Audio.swift:6-12` | **Likely** (can stay if a generic tag is reused) |
| 3 | Optional: app-list provider protocol | new; could be `FeatureSupport` | Only if placed in AppCore |
| 4 | Optional: remember captured apps on Meeting / Transcript / export | `Core/Domain.swift:114-130`, `Core/MeetingsJobsExport.swift` (`Meeting`) | **Yes, if stored there** (needs persistence work); a manifest-only field is not |
| 5 | Per-app lanes or tracks (not recommended) | `Recorder`, `RecordingTrack.Role` in `Core/MeetingsJobsExport.swift` | **Yes** |
| 6 | Target type: multi/exclude | `AC/SystemAudioSource.swift:10-46` | No (follows 1-2) |
| 7 | Follow process changes (listener, restore, bundleIDs) | `AC/SystemAudioSource.swift:134-194`; `AC/CoreAudioHAL.swift:107-131` | No |
| 8 | Helper resolution (responsible process), WebKit | `AC/CoreAudioHAL.swift:109-131`; `Mtg/BrowserCalls.swift:36-38` | No |
| 9 | Quiet vs denied; clear notice | `AC/CaptureSession.swift:205-230`; `LC/LiveSessionOrchestrator.swift:244-257`; `App/LiveSupport.swift:124-144` | No if done with existing `AudioSourceHealth`; **Yes** for a new "waiting for app" health case (`Core/Audio.swift`) |
| 10 | Surface capture errors; survive restart failure; keep timeline across gaps | `AC/SystemAudioSource.swift:111-126`; `AC/CaptureSession.swift:122-137,276-285` | No |
| 11 | Screen fallback policy for `.app` | `AC/SystemAudioSource.swift:45,83-101,258-279` | No |
| 12 | Lane building for new sources | `App/LiveSupport.swift:26-46` | No |
| 13 | Lane time alignment | `LC/LiveSessionOrchestrator.swift:97-112,186-212` | No |
| 14 | Meeting live transcript uses the meeting target | `Mtg/MeetingSessionController.swift:194-199`; `MeetingsModel.swift:475-482` | Follows 1; also needs a way for the controller to learn the target (`MeetingAudioSourceProviding`, not AppCore) |
| 15 | Stop only the live session the meeting started | `Mtg/MeetingSessionController.swift:278-298` | No |
| 16 | Target resolution and override | `App/MeetingRuntime.swift:128-162,203-204`; `Feat/FeatureSupport/MeetingSupport.swift:76-114`; `MeetingsModel.swift:290-294,455-468` | No |
| 17 | Persist target for recovery and labels | `Mtg/RecordingSupport.swift` (`RecordingManifest`); `MeetingsModel.swift:28-44` | No (manifest) |
| 18 | Remote-silent / unavailable UI | `App/MeetingRuntime.swift:238-256`; `Feat/FeatureMeetings/MeetingsView.swift:238-313` | No (`MeetingCaptureState` is in FeatureSupport) |
| 19 | Live source choice and picker | `Feat/FeatureLive/LiveModel.swift:8-61,74,205-220,285-305`; `LiveView.swift:136-149,242-273` | No |
| 20 | Menu bar picker | `Feat/FeatureMenuBar/MenuBarModel.swift:46-51,221-278`; `MenuBarContentView.swift:182-193` | No |
| 21 | New settings keys | `Feat/FeatureSupport/SettingsKey.swift:77-78` | No |
| 22 | Meetings override UI (banner, card, rows, settings) | `MeetingsView.swift:171-199,291-312,455-482`; `Feat/FeatureSettings/PreferenceViews.swift:230-325` | No (`MeetingPolicy` in AppCore if the override is stored in the policy: **Yes**) |
| 23 | Video follows target | `Mtg/ScreenCaptureVideoRecorder.swift:32-54`; `Mtg/RecordingSupport.swift:119-124` | No |
| 24 | Wire or remove the dead hotkeys | `ShortcutsModel.swift:8-23,146-149`; App composition | No |
| 25 | Mock app list for UI tests | `App/AppEnvironment.swift:433-516`; `Feat/FeatureSupport/AppServices.swift:20-90` | No |
| 26 | Copy and spec updates | `specs/features/01-audio-capture.md:22,25`; Home subtitle `HomeView.swift:103`; usage string `project.yml:145` | No |

`CaptureSource` and `AudioSourceTag` are `Codable` but not persisted anywhere I found, so changing them breaks source, not stored data. If apps are captured as one mixdown, the AppCore change can be limited to rows 1-2.

## 12. SDK and unverified items

- `CATapDescription.bundleIDs` and `processRestoreEnabled`, both `API_AVAILABLE(macos(26.0))`, are present in the local **26.5** SDK header (Command Line Tools `MacOSX26.5.sdk`, `CATapDescription.h`). Deployment target is 26.0 (`project.yml:4-5`), so no `#available` is needed.
- **Unverified:** the exact SDK on the CI runner (`macos-latest`, `.github/workflows/ci.yml:50`) and whether 26.0-26.4 SDKs declare them.
- **Unverified (needs hardware):** whether `bundleIDs` matches helpers, allows a tap before the app launches, or combines with `processes`; restore behaviour; idle-tap callbacks; capture when an app plays to a non-default output.
