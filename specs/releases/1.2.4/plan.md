# Earmark 1.2.4: per-app audio and meetings

Status: **approved by the owner on 2026-12-05**, in progress on `feature/1.2.4`.
Owner decisions: **all five stages ship as 1.2.4**; Meetings home is **M3 (hero and grid)**; the source picker is **A (popover)**; the other defaults in section 11 are accepted. Spikes that record audio or show a permission prompt still need the owner's Mac and consent each time.
Baseline: `main` after 1.2.3 (`v1.2.3`, build 11). Release identity of the first release: Earmark 1.2.4, build 12, tag `v1.2.4`, `Earmark-1.2.4.dmg`, per `CLAUDE.md`.
Related: [SCR-022](../../changes/SCR-022-per-app-audio-sources.md), [SCR-023](../../changes/SCR-023-meeting-title.md), research on [per-app audio](../../research/1.2.4/research-per-app-audio.md) and [meetings](../../research/1.2.4/research-meetings.md), audits of [capture](../../research/1.2.4/audit-capture.md) and [meetings](../../research/1.2.4/audit-meetings.md), [release procedure](../../qa/release.md). Design mock-ups (approved: M3, popover A): [specs/design/1.2.4-mockups](../../design/1.2.4-mockups). Owner additions N1 to N6: [additions.md](additions.md), mock-ups in [specs/design/1.2.4-additions-mockups](../../design/1.2.4-additions-mockups).

## Summary

**Several things are broken in 1.2.3 today.** Meetings never stop by themselves, recorded video is never shown, recording failures are silent, "Stop captions" ends a meeting's transcript, and a crash strands notes. They are fixed first. The full list is the [bug register](#appendix-bug-register).

| Stage | What you get | Effort (days) | Recommended release |
|---|---|---|---|
| 1. Fix what is broken | Meetings stop when the call ends; video is playable with sound in the transcript; failures are visible; notes and titles survive; the Detection menu shows its choice; capture fixes | 30-41 | **1.2.4** |
| 2. Per-app audio | Choose apps in Live, menu bar and Meetings; follows relaunches; the meeting transcript hears only the meeting | 24-32 | **1.2.4** |
| 3. Meetings redesign | New Meetings home and live meeting screen; Microphone, Computer audio and Video as one set of controls; captions show/hide; naming; route to transcript and back | 22-30 | **1.2.4** |
| 4. Video controls | Off, meeting window, or chosen window or screen; quality presets with size; change mid-meeting | 22-29 | **1.2.4** |
| 5. In-meeting workspace | Notes, chat and slides inside the meeting screen; "Catch me up"; capture slide; optional floating companion | 19-25 | **1.2.4** |
| **Total** | | **117-157** | about 23-31 weeks for one developer |

Effort includes each stage's verification and release. It excludes owner time to run spikes and review designs (about 5 to 8 days in total).

**Release.** The owner chose one 1.2.4 containing Stages 1 to 5 (117-157 estimated days). Stages are milestones on the branch, not releases.

**What could change the plan.** Gate G0 (can apps be isolated and followed on real hardware) can reshape or cancel Stage 2. Gate GV (video behaviour on real hardware) can reshape Stage 4.

**Decisions** are listed in [section 11](#11-decisions-for-the-owner).

## 1. Goals and rules

- Everything the user sees in a meeting says what is being heard, recorded and shown, and failures are never silent.
- 100% local. Chat and summaries stay on device; Apple's Private Cloud Compute model is not used. No telemetry, no new network use.
- Never silently widen a per-app choice to all computer audio. Never mute another app.
- A video fault never costs audio. Stopping or hiding captions never stops recording.
- Swift 6 strict concurrency, warnings as errors, Xcode 26 and 27. `AppCore` changes only through numbered change requests (SCR-022 and SCR-023 when the plan was approved).
- DesignSystem tokens only, at most three glass layers per screen (companion included), Apple HIG and Liquid Glass, no glass in the content layer.
- Accessibility identifiers on every control; Reduce Motion, Reduce Transparency and Increase Contrast keep working; state never shown by colour alone.
- Every bug in the register is fixed in its stage. No silent deferral: a failed gate is recorded and gets a scope decision.

## 2. Evidence labels

"Code" means read in the repository at 1.2.3 (audits give file and line). "Reported" means a third party said it and nobody here has reproduced it. "Spike" or "needs hardware" means only a real machine can settle it. Almost all tap and ScreenCaptureKit run-time behaviour is reported or inferred. No audio or video was recorded while planning.

## 3. User-facing behaviour

### 3.1 Sources

One model for Live, menu bar and meetings:

- **Microphone:** on or off, plus device.
- **Computer audio:** Off, All apps, Chosen apps (one or more), All apps except chosen (may be cut).
- **Video** (meetings only): Off, Meeting window, Choose window or screen.

Rules:

- At least one audio part is on; otherwise Start is disabled ("Choose a microphone or computer audio").
- Chosen apps are mixed into one mono lane. No separate lane per app. With both audio parts, lanes are "You" and "Them".
- While running, the computer audio choice and video can change. Turning microphone or computer audio on or off needs a stop and start.
- In meetings **one choice drives both recording and live transcript**.
- Dictation stays microphone only.
- A browser means all its tabs, and the interface says so.

### 3.2 Source picker

Apps playing now, then other running apps, then recent apps (greyed, "Not running"). Search, icon, name, "playing" mark, checkboxes. Helpers are folded into their app; Earmark is never listed. A footer states what will be captured. Chosen mode with nothing selected disables Done. Unattributable web content shows as "Web content (shared)" or is hidden. "FaceTime and Phone" appears only if spike E7 passes.

Placement: **A** popover on the source control (recommended), **B** inline card, **C** sheet.

### 3.3 Capture states (same words everywhere)

`<app>` is one name, "Zoom or Safari" for two, "the chosen apps" for more; "Computer audio" for All apps.

| State | Words | Actions |
|---|---|---|
| Starting | "Starting…" | Stop |
| Waiting (no chosen app running) | "Waiting for `<app>` to open"; mic keeps recording | Stop, Switch source |
| Quiet (running, nothing audible) | "`<app>` is quiet", neutral | Switch source |
| Receiving | level meter | |
| Reconnecting | "Reconnecting to `<app>`"; timeline keeps its place | |
| Permission | "Earmark may not have permission to record audio" | Open System Settings, Retry |
| Interrupted | "Computer audio stopped. Earmark is retrying." | Retry, Stop, Switch source |

Video states, each distinct from audio: **Off**, **Starting video**, **Recording video**, **Video paused (window minimised)**, **Window closed: choose again**, **Video failed** (with reason; audio continues), **Disk low**. Meeting states: **Transcribing only**, **Recording audio**, **Recording audio and video**, **Meeting ended, stopping**, **Processing**.

Per-app capture: if a chosen app quits, keep the session waiting and offer Stop and Switch source (decision 5). Level meters appear while running, not before Start.

### 3.4 Live and menu bar

- Source control with a summary ("Mic + Zoom") replaces the Mic/System/Both segments. One stored choice shared by the Live screen and menu bar.
- Menu bar: start with last choice, Microphone, All apps, Mic + all apps, "Choose apps…". Status card shows source, state, Stop.
- Permission denied at start: refused with the permission banner. Tap cannot be built: with mic on, continue mic only in Interrupted; with mic off, fail naming the app. Never all apps.
- **While a meeting owns the live session**, Live shows that meeting: "Hide captions" and "Stop meeting". Neither Live nor the menu bar can end only its transcription.
- Live captions can be named when saved as a transcript (Stage 3).

### 3.5 Meetings

**Home (Stage 3).** "Available now" cards with the detected app and what would be captured; past meetings as a timeline with duration, speakers and a video thumbnail where there is one; each app's detection choice visible on the screen. Empty, loading, error, permission and processing states kept.

**Detection.** The menu uses a native inline `Picker` per app so the selection is shown (Stage 1); the screen also states the current choice (Stage 3). Detect meetings candidates show "Records: Google Chrome" with Change.

**Before start** (banner, ready card, menu bar, notification defaults): the same controls for Microphone, Computer audio, Video and Captions (on/off, language), a consent line that mentions video when on, and a size estimate under Video. Computer audio defaults to the detected app. Choices are remembered per app and can be overridden per session. Browser call with an unknown browser: record the mic and ask which app; never guess Chrome.

**Running meeting screen.** Editable title, timer, recording indicator, sources (changeable), captions toggles, bookmark, one prominent **Stop**; notes in the centre; trailing inspector with Transcript, Chat and Slides, reusing the existing workspace (no second one); "Open full transcript" and "Back to meeting". Stage 3 delivers the screen with notes and transcript; Stage 5 adds chat and slides inside it (until then they stay one click away in the transcript view, as today).

**Captions.** The in-app transcript and the floating overlay are shown or hidden independently, from the meeting screen and menu bar. "Pause transcription" does not pause recording. Meetings use the chosen language and translation setting (Stage 1).

**Naming.** The title can be set or changed from detection onward and is never overwritten by checkpoints, stop, finalization or a re-run.

**Ending.** A detected meeting stops after it ends (this does not happen in 1.2.3). Because a listen-only call can look ended, once the app's grace period has passed Earmark shows "Meeting ended, stopping in 30 s" with **Keep recording**; the countdown is in addition to the grace period. Keep recording turns auto-stop off for the rest of that session, even if the call is detected again. Browser calls and meetings Earmark never detected get no end signal and stop only by hand.

**Edge cases.** Captions already running when a meeting starts: say so, record anyway, offer "Stop captions and transcribe this meeting". Quit during a meeting: stop and finalize. Crash: recovery attaches notes, chat, slides and title to the recovered transcript. Meeting deleted while live stays deleted. Computer audio that never arrived: "No audio from `<app>` was captured."

**Companion panel (Stage 5, optional).** Small non-activating floating panel when the main window is not in front: timer, two levels, captions, video state, bookmark, quick note, Stop, Open. This deviates from the HIG Panels guidance (hide panels when the app is inactive; avoid typing in panels); the deviation is recorded and follows the existing caption panel. Never described as invisible to screen shares.

**After the meeting.** Processing progress, then video, transcript, notes and slides together, with bookmarks as chapters.

### 3.6 Video

| Choice | How | Permission |
|---|---|---|
| Choose window or screen | System content picker: a window, an app's windows, or a display (privacy warning) | Reportedly none (spike S1) |
| Meeting window | Earmark finds the window | Screen Recording, with the system's periodic re-confirmation |
| Automatic (per app) | Meeting window at start | Screen Recording; off by default, cost stated beside the switch |

- Video-only fragmented MOV while recording; after stop, combined with the audio mix into one playable file, attached to the transcript and played in the editor. The intermediate is deleted only after the result verifies.
- Presets (estimates until spike S6): Small 720p (about 360 MB per hour at most), Standard 1080p (about 810, default), Sharp up to 1440p (about 1800). Show estimate and free space; scale the disk start and stop limits by preset.
- The combined movie is also recorded as the meeting's `.video` track, so permanently deleting the meeting removes it along with the other tracks (today's purge deletes the transcript's own media file and every listed track).
- Mid-meeting off and on creates segments stitched on the meeting timeline. Earmark never switches windows without saying so.
- Region and webcam capture are not included.

## 4. Architecture

### 4.1 Packages

No new package edges, so `scripts/check-dependencies.py` is unchanged.

| Piece | Where |
|---|---|
| Source value types, app-listing protocols, health cases | `AppCore` (SCR-022) |
| Resolver, app directory, tap session, reconciler, health monitor, shared-source fan-out, `AudioHardware` test seam | `AudioCapture` |
| Picker, status and meeting views | `Features`, through `FeatureSupport` seams |
| Video recorder, finalizer, mux | `Meetings` |
| System content picker coordinator (main actor) | `App`, behind a `FeatureSupport` seam |
| Wiring, hub registry | `App` |

### 4.2 Resolver (process to app)

In order: regular running application; outermost `.app` in the executable path; parent chain where path or vendor prefix agrees; for XPC services `responsibility_get_pid_responsible_for_pid` through `dlsym` (**private**, decision 6, [ADR-010](../../adr/ADR-010-per-app-attribution.md)); the helper's localized name; otherwise shared web content. Never a bundle-ID prefix guess. Store app bundle IDs, never PIDs.

### 4.3 Taps

- One mono mixdown tap per computer lane, private, unmuted, `processRestoreEnabled` set explicitly; private aggregate, auto-start off; rate from the aggregate; tap-only if E4 passes, else read only the tap's buffers.
- Listeners: process list (debounced about 300 ms), running output, default output, rate, format, audio service restart.
- Reconciler: unchanged set does nothing; update in place only if E1 passes and only for an inclusive tap that has delivered audio, read back, off the main thread with a timeout; otherwise rebuild, never feeding the single-producer sink from two IOProcs. Empty set stays armed. Failure goes to Interrupted with backoff.
- All except: exclusive global tap with `bundleIDs` plus object IDs for what they miss (E2).
- No ScreenCaptureKit audio fallback for per-app capture. For All apps only, when tap creation fails and Screen Recording is **already** granted.
- State machine (pure, injected clock): running output but exact zeros for 10 s rebuilds once; Permission only if macOS says denied, or still zero and nothing ever arrived; zeros after audio are Quiet; missing callbacks mean Reconnecting. Thresholds provisional until E10 and E11. The 3 s rule stays for the microphone.

### 4.4 One timeline, one capture

- `AudioChunk.startSeconds` stays monotonic and may **jump** forward, from IOProc host time. No silent filler. Every live engine and the diarizer rebases on a jump (today they do not).
- All lanes, the recorder, live transcript, notes, slides and bookmarks share one origin host time (Stage 1).
- From Stage 2 each source is captured **once** and fanned out to the recorder and the live transcript (a `SharedAudioSource` with one branch per consumer). The App registers it so `LiveAudioProvider` returns branches for the meeting's session; no contract change. Pausing or hiding captions affects only the transcript branch. This removes today's second mic and second tap.

### 4.5 Video pipeline

`SCStream` plus `AVAssetWriter` (not `SCRecordingOutput`): HEVC, `420v`, fixed canvas with aspect fit, fragments of 5 to 10 s. The manifest records the host time of each video segment's first frame and of each audio track's first sample. Finalize: video passthrough plus AAC mix aligned by those offsets, registered as a `.video` `MediaAsset` (the kind already exists, so no contract change). Recovery opens the file and checks duration, not only size. The recorder reports events (started, paused, window lost, failed, bytes), all shown in the interface.

### 4.6 Data and chat

- Per-app meeting choices live in one `FeatureSupport` struct under `meetings.sources.<app>`; `MeetingPolicy` is unchanged.
- `Meeting` is stored as a JSON payload with synthesized decoding, so Optional fields need no database migration.
- Chat: add a time-window route for "last five minutes" and quick actions ("Catch me up", "Decisions so far", "Action items so far"); one generation at a time; transcription has priority; no background generation on 8 GB. Rolling digests are not included.
- Confirm which toolchain builds releases: a Swift 6.3 build falls back to a 4096-token window.

## 5. Stages, tasks and gates

Tasks name the main files. Bug numbers refer to the register.

### Stage 1: fix what is broken (30-41 days)

| Task | Content | Days |
|---|---|---|
| 1.1 Capture | Tap buffers only, aggregate rate, auto-start off, no per-app ScreenCaptureKit fallback, real permission request if E8 confirms, quiet versus denied, restart recovery, host-time gaps, shared origin, engines rebase (`AudioCapture`, `Permissions`, `Transcription`, `Diarization`, `QwenASR`) | 8-11 |
| 1.2 Meeting lifecycle | Auto-stop with countdown, stop ownership, "captions already running", language and translation (fields already on `LiveSessionConfig`), all capture and recorder events shown, menu bar Stop meeting (`Meetings`, `App/MeetingRuntime.swift`, `FeatureMeetings`, `FeatureMenuBar`) | 4-5 |
| 1.3 Video repair | Events surfaced, Retina size, stream delegate, chosen browser, non-blocking permission, host-time anchors, mux, `.video` asset, recovery check, stop on low disk | 5-7 |
| 1.4 Transcript integrity | Transcript ID saved at start and in the manifest; draft named and marked as a meeting; user title, deletion, speakers, bookmarks and highlights carried over (highlights remapped by time in `App`); finalization races; live view follow, empty state, header refresh, "You" label | 6-8 |
| 1.5 Small fixes | Detection menu, three global shortcuts, headphone hint, Home copy, error texts | 2-3 |
| 1.6 Spikes | E5, E6, E8, E16, video anchor check | 2-3 |
| 1.7 Verify and release | Section 8 | 3-4 |

Task 1.1 must not depend on Stage 2: quiet versus denied reads `kAudioProcessPropertyIsRunningOutput` through the existing HAL helpers and keeps the "may not have permission" wording. The new health cases of SCR-022 land here.

**N7 moves to Stage 2.** Pointing the meeting transcript at the app tap before helpers are resolved would lose audio the global tap hears today.

**Gate G1:** package tests pass; hosted macOS job read green; on hardware: a detected Zoom meeting stops by itself after the countdown; a recorded video plays in the editor with sound, audio and video within 200 ms at the end of a 30 minute test; a source quiet for 60 s raises no permission notice; a denied grant shows within 15 s; after 5 output switches the tracks differ by at most 100 ms; with a USB headset the computer lane does not contain its mic (below -60 dBFS); after a forced kill, notes and title are on the recovered transcript.

### Stage 2: per-app audio (24-32 days)

| Task | Content | Days |
|---|---|---|
| 2.1 Spikes | E1-E4, E7, E9-E12, E14 | 2-3 |
| 2.2 Contracts and resolver | Rest of SCR-022, resolver, directory, detection attribution, ADR-010, update [audio](../../features/01-audio-capture.md) and [meetings](../../features/05-meetings.md) specs | 4-5 |
| 2.3 Engine | Tap session, reconciler, health monitor, retargeting | 5-7 |
| 2.4 Fan-out | One capture per source; meeting transcript uses the meeting choice (N7) | 3-4 |
| 2.5 Interface | Picker, Live, menu bar, Meetings source choice, settings, captured-source labels, mocks and UI tests | 6-8 |
| 2.6 Verify and release | | 4-5 |

**Gate G0 (entry; can reshape or cancel the stage).** On macOS 26.x and 27:

| Criterion | Pass |
|---|---|
| Attribution (E7, E14) | For Zoom, Chrome Meet, Discord, Safari, and Teams if available, every process carrying call or playback audio resolves to that app |
| Isolation (E7) | With 440 Hz and 1 kHz playing in two apps and one chosen: its frequency is above -60 dBFS, the other's stays below |
| Follow (E1, E3) | After relaunch or a new helper, audio is back within 2 s, 10 of 10 |
| Arm early (E3, E11) | Armed with the app closed, captured within 2 s of first sound, 10 of 10, no error |
| Safety (E1, E12) | No trial stalls other apps' audio or leaves a broken device |

Forks: only Safari fails, Safari is not choosable; only FaceTime fails, no entry; only exclusion fails, cut All except; only in-place update fails, always rebuild; native or Chromium apps fail, **stop**: keep today's capture, ship the fan-out alone and continue with Stage 3 using All apps and single-app choices that proved reliable.

**Gate G2 (exit):** follow and isolation criteria repeated in the app; builds on Xcode 26 and 27; old values decode; 90 minutes with silences, sleep/wake and a relaunch keeps lanes within 200 ms; resources released within 500 ms; capture CPU under 3% on the smallest machine available.

### Stage 3: meetings redesign (22-30 days)

Entry: the owner approves the mock-ups (Meetings home, ready card and detection banner, running meeting screen, transcript view with the way back, menu bar, after-meeting view, source picker, every capture and video state in 3.3).

| Task | Content | Days |
|---|---|---|
| 3.1 Home | New layout; keep every state and identifier listed in the meetings audit section 4 | 5-6 |
| 3.2 Running meeting and ready card | Sources (Video: Off or Meeting window until Stage 4), banner, notification defaults | 6-8 |
| 3.3 Captions | Independent transcript and overlay toggles, menu bar | 3-4 |
| 3.4 Naming and routing | SCR-023, title field, Live title, open transcript and back | 2-3 |
| 3.5 Test support | Scripted capture, detection and video states under `-UseMocks`; update UI tests | 3-4 |
| 3.6 Verify and release | | 3-5 |

`ScreensReviewTests` checks `MeetingsView.swift` for the strings `ForEach(MeetingApp.allCases` and `DetectMeetingsButton(model: model)`; change that guard deliberately, not by accident. Mind the toolbar traps in `CLAUDE.md`.

**Gate G3:** UI tests pass; every control has an identifier; screenshots of every state, light and dark, at 960 and 1440 wide, approved by the owner; keyboard and VoiceOver pass; at most three glass layers; title survives checkpoint, stop, finalization and re-run (tests).

### Stage 4: video controls (22-29 days)

| Task | Content | Days |
|---|---|---|
| 4.1 Spikes | S1-S4, S6-S8 | 3-4 |
| 4.2 Recorder and picker | Picker coordinator, source filters, canvas, events | 7-9 |
| 4.3 Mid-meeting | Pause, change source, window lost, segments and stitching | 4-5 |
| 4.4 Presets and disk | Presets, estimates, limits, permission copy, old-recording attach (decision 13) | 2-3 |
| 4.5 Interface | Video control and states, consent notice covers video | 2-3 |
| 4.6 Verify and release | | 4-5 |

**Gate GV (entry):**

| Spike | Pass | If it fails |
|---|---|---|
| S1 picker with no grant | Window, app and display picks record 60 s on fresh permissions with no Screen Recording grant | Reshape: one grant-based flow, stated before first use |
| S2 crash safety | After `kill -9` at 7 s, 65 s and 30 min the file opens and loses at most 10 s | Part files every 30 s |
| S3 window behaviour | Share start/stop, minimise, full screen, other Space and close are each detected and shown | Offer only the sources that behave |

**Gate G4 (exit):** A/V drift under 100 ms over 60 minutes including a pause and a route change (S7); 11 pt shared text legible on Standard (S8); 60 minutes per preset within the stated size (S6); a video fault never interrupts audio.

### Stage 5: in-meeting workspace (19-25 days)

| Task | Content | Days |
|---|---|---|
| 5.1 Inspector | Chat and slides inside the meeting screen, reusing the workspace; answers survive leaving the page | 4-6 |
| 5.2 Chat | Time-window route, quick actions, accuracy cases added to the evaluation | 4-5 |
| 5.3 Slides | Drag in during the meeting; "Capture slide" from the running video stream | 3-4 |
| 5.4 Companion panel | Decision 9 | 3-4 |
| 5.5 Contention | Spike S5, S9 and tuning | 2 |
| 5.6 Verify and release | | 3-4 |

Depends on the shared timeline (Stage 1) and fan-out (Stage 2) for correct timestamps. Stages 4 and 5 are independent and may swap; capture slide needs Stage 4's stream.

**Gate G5:** on an 8 GB machine, two-lane transcription with diarization and video while asking 10 questions drops no audio chunks and adds at most 3 s to caption latency; the [accuracy gate](../../releases/1.2.0/plan.md) thresholds hold, with no invented answers. S4: if notes or the companion appear in the user's own screen share, the companion is off by default with a warning.

## 6. Spikes

A small separate signed harness app (to be created) with **its own bundle ID, never Earmark's**, launched with `open`, on macOS 26.x and 27 and one 8 GB machine. It logs numbers only (callbacks, buffers, peaks, energy at 440 Hz and 1 kHz, rates, errors, process list) and keeps no audio except video spike files, deleted afterwards. Reset permissions only with `tccutil reset <service> <harness bundle ID>`; without an ID it resets every app. Restarting the audio service needs administrator rights and cuts all sound. Bluetooth spikes switch headphones into call mode.

**Owner** means the owner runs or approves it (records audio or screen, or prompts).

| ID | Owner | Question and steps | Decides | If it fails |
|---|---|---|---|---|
| E16 | No | Do `bundleIDs`, `isProcessRestoreEnabled` and mono initialisers compile on the hosted Xcode 26 job (read the log; the job is not required) | Use directly or fence | Fence or use Objective-C properties |
| E14 | No | List processes with each browser and meeting app playing | Resolver table | Show as shared or omit |
| E8 | Owner | Does creating a tap without starting it prompt or fail? What blocks and arrives when starting; preflight; grant without relaunch. Does today's fallback prompt for Screen Recording | Permission fix, state machine | Skip the new request flow |
| E5 | Owner | USB headset as output, no app audio, speak; also whether starting capture switches Bluetooth to call mode | Mic bleed | Tap buffers only or tap-only |
| E6 | Owner | Bluetooth output; open and close its mic | Rate handling | Rebuild on rate change |
| E4 | Owner | Tap-only versus output sub-device across outputs and switches | Aggregate layout | Keep sub-device |
| E1 | Owner | Add an app to a running tap; measure gap; exclusive and bundle-ID taps; before audio; permission revoked | In place or rebuild | Always rebuild |
| E2 | Owner | Process objects plus `bundleIDs`, include and exclude | All except | Cut All except |
| E3 | Owner | Arm before launch; relaunch with restore on and off; WebKit helpers | Coverage | Reconciler does it |
| E11 | Owner | Empty or silent sets with auto-start off: are callbacks delivered | Stall timeout | Gaps from host time on resume |
| E10 | Owner | Paused, muted, low volume | Silence thresholds | Weaker wording |
| E7 | Owner | Test calls in each app, FaceTime, phone, non-default output | Call processes | G0 forks |
| E9 | Owner | Level with microphone voice processing on and off | Ducking | Settings note |
| E12 | Owner | 90 minutes, sleep/wake, service restart | Watchdog | Rebuild policy |
| S1-S3 | Owner | Gate GV | | |
| S4 | Owner | Share your own display in Zoom and Teams with notes, captions and companion open, with and without window sharing excluded | Privacy wording, companion default | Warn; companion off |
| S5 | Owner | 8 GB contention with live transcription, video and chat | Limits | No chat while recording video on 8 GB |
| S6 | Owner | 60 minutes per preset: size, heat, CPU | Presets, estimates | Lower defaults |
| S7 | Owner | Clap and flash test over 60 minutes | Sync | Re-anchor periodically |
| S8 | Owner | Text legibility and resize per preset | Canvas | Raise bitrate or size |
| S9 | No | Live-meeting chat cases in the accuracy evaluation, 4096 and 8192 | Quick actions | Drop weak actions |

## 7. Migration

| Data | Change | Downgrade to 1.2.3 |
|---|---|---|
| `liveCaptions.source` | Still read; written as today when exact, otherwise `apps` | Unknown value, so default (mic). Never widens |
| `liveCaptions.selection`, `capture.recentApps` (new) | Absent means derived or empty | Ignored |
| `meetings.sources.<app>` (new) | Absent means automatic app, video from the existing policy | Ignored |
| `meetings.policy.<app>` | Unchanged | Safe |
| Meeting payload | Optional `capturedAudio`, `title` | Ignored; lost if 1.2.3 saves that meeting |
| `meeting.json` | Optional transcript ID, host-time anchors, video segments | Ignored |
| Recorded video | New recordings produce a movie with audio registered as `.video` | Plays in 1.2.3's editor |
| Existing `video.mov` files | Offer "Attach video"; sync is approximate because no anchor was stored (decision 13) | Safe |
| Database schema | **No migration** | Safe |

Existing users keep their Live choice and meeting policies. Visible changes: detected meetings now stop by themselves (say so in the notes), and from Stage 2 a meeting transcript hears the meeting app only.

## 8. Test plan

**Unit tests (no hardware).** A fake `AudioHardware`; the scripted capture backend with host times and rates; a scripted video recorder and stream; resolver fixtures; reconciler and state machine with an injected clock; discontiguous chunks through every engine and the diarizer; recorder padding for late or absent lanes; fan-out where one branch pauses; auto-stop through the path production uses (today's test exercises an unused one); stop ownership; crash recovery with notes; title and organisation preservation; mux offsets on generated files; permanent deletion removes the combined movie and every track; decoding with and without new fields; replace the test that re-implements bundle-ID matching.

**Hardware tests** skip themselves (`.enabled(if:)`, `EARMARK_HW_SMOKE=1`).

**UI tests (`-UseMocks`).** New launch arguments for audio apps, capture states, meeting states and video states. Picker, each state's words and buttons, detection selection, source controls, naming, captions toggles, transcript and back, menu bar agreement. Run with the installed Earmark closed.

**Manual checklist** (macOS 26.x and 27): permissions grant, deny, grant later; two chosen apps with a third excluded; relaunch and output switches; sleep/wake; 60 minute meeting; auto-stop and Keep recording, including a listen-only call; each meeting app, detected, automatic and manual; video sources and window changes; crash recovery; captions running when a meeting starts; accessibility settings.

**Every release:** package tests with `--no-parallel`, UI tests, docs and website, self-signed recipe from `CLAUDE.md`, and the **update-path test** (the previous release, pointed at a local HTTPS feed with a temporary trusted certificate, finds, installs and relaunches the new one; remove the certificate; permissions and settings survive). Publishing needs the owner's confirmation.

## 9. Risks and rollback

| Risk | Mitigation |
|---|---|
| Size: about six months | Releases per stage; each is usable alone; Stage 5 companion and capture slide are the first cuts |
| Auto-stop cuts a quiet call | Countdown with Keep recording; manual test |
| Tap behaviour differs from reports or changes | G0; object-ID targeting; All apps stays |
| Taps go silent in long sessions (reported) | Watchdog and rebuild; cannot be certain |
| Private responsibility call disappears | Public tiers still work |
| Video behaviour is hardware-only; CI cannot test it | GV, manual checklist, audio independent of video |
| Disk filling, finalize doubling space | Estimates, limits, verify before delete |
| Recording others' screens and voices | Consent notice covers video |
| Own screen share shows notes | S4, wording, never "invisible" |
| Memory pressure on 8 GB | S5 limits |
| Swift 6.3 and 6.4 differences, macOS 26 and 27 picker differences | CI on 26, spikes on both |
| Hosted macOS job is not required | Read it before merging |

**Rollback.** No database migration, so reinstalling 1.2.3 is safe. Sparkle does not downgrade: fix forward. If a release is badly broken, the owner may mark the previous one latest.

## 10. Out of scope

Dictation changes; a lane or track per app; per-app volume or mute; single browser tab capture; virtual audio drivers; level preview before Start; region or webcam capture; bots joining calls; PowerPoint or Keynote import; automatic slide detection (decision 12); rolling live summaries; cloud transcription or translation (cloud summaries and chat are [Choice of AI](ai-providers.md)); multitalker (1.3.0).

## 11. Decisions for the owner

1. **Release scope:** (a) 1.2.4 is Stages 1 and 2, with per-app audio, as requested (54-73 days); (b) 1.2.4 is Stage 1 only, fixes without per-app audio (30-41 days); (c) everything as one 1.2.4 (117-157 days). Separately: whether to ship the auto-stop and Detection menu fixes ahead of it. Later version numbers need your OK.
2. **Stage order** as above, N7 moved to Stage 2; 4 and 5 may swap.
3. **Source picker:** popover (recommended), inline card or sheet.
4. **All apps except:** keep if E2 passes (recommended), or cut now.
5. **Chosen app quits:** keep waiting with Stop and Switch source (recommended), or stop. And auto-stop countdown with Keep recording (recommended).
6. **Private macOS call** for Safari and web views: accept (recommended).
7. **Live transcript source label:** in the default title (recommended), none, or a database migration.
8. **Menu bar Stop during a meeting:** stops the meeting (recommended), or only hides captions.
9. **Companion panel:** include, accepting the HIG deviation (recommended), or cut.
10. **Automatic video:** keep, off by default, with the grant and periodic re-confirmation stated (recommended), or cut.
11. **Default video preset:** Standard (recommended; Small on 8 GB).
12. **Automatic slide detection:** cut from this plan (recommended).
13. **Existing silent video files:** offer to attach with approximate sync (recommended), or leave.
14. **Separate audio tracks after the combined video is made:** keep (recommended; about 230 MB per hour) or delete.
15. **Test machines:** is there a macOS 26.x Mac and an 8 GB Mac?
16. **Approve the spikes** marked Owner, including test calls.
17. **Meetings home:** M1 timeline (recommended by design), M2 list and detail, or M3 hero and grid.
18. **Transcript view while the meeting runs:** no Speakers, Translate, Export or Summarise until it ends (proposed).
19. **Tab name:** "Slides" in the meeting screen; the transcript view keeps "Files" (proposed).

## Release defaults

One switch point, `CaptureFeatures` ([SCR-025](../../changes/SCR-025-capture-feature-flags.md)), read from the hidden defaults key `capture.features`. Default builds ship with the "Default" column. **No spike below has run.** Not flagged, because they hold whatever the spikes say: listening to the process list instead of polling, rebuilding tap and aggregate when the chosen apps' processes change (this is E1's and E3's "if it fails"), waiting for an app that is not open, and the capture states of 3.3.

| Flag | What it switches | Deciding spike | Default | If the spike fails |
|---|---|---|---|---|
| `severalApps` | An interface may offer more than one app. Read by no code yet: there is no picker | E7, E14 (G0) | on | off: one app at a time |
| `liveRetargeting` | Change a running tap's process list in place, rebuild if that fails | E1 | on | off: always rebuild |
| `meetingTranscriptUsesMeetingApp` | One capture per source for recorder and captions; the transcript hears the meeting's choice (N7) | E7, E14 (G0) | on | off: two captures, transcript hears all computer audio |
| `allExcept` | "All apps except chosen" | E2 | on | off: cut |
| `faceTimeEntry` | "FaceTime and Phone" entry. Read by no code yet | E7 | **off** | stays off |
| `systemContentPicker` | Video chosen with the system picker | S1 | on | off: one grant-based flow |
| `b06TapBuffersOnly` | Read only the tap's buffers; if its stream cannot be identified, leave the output device out of the aggregate | E5 (and E4) | on | off: average every buffer |
| `b07AggregateRate` | Take the aggregate's own rate, and rebuild when its rate or stream layout changes | E6 | on | off: the tap's rate; rebuild on output switch only |
| `b10NoAutoStart` | Aggregate auto-start off | E11 | on | off: wait for the first sound |
| `b11StartIOForPermission` | The permission request starts IO | E8 | on | off: create and destroy a tap |

## Choice of AI

Approved 2026-12-06 and part of 1.2.4: see [ai-providers.md](ai-providers.md) and [SCR-026](../../changes/SCR-026-ai-providers.md). It replaced the "cloud anything" exclusion in section 10 for summaries and chat only. Progress is in section 11 of ai-providers.md.

## Progress

Status on `feature/1.2.4`, 2026-12-05. "Done" means code and unit tests; nothing here has been checked on a real meeting or on screen yet.

| Done | Register items |
|---|---|
| Auto-stop with countdown; stop only what the meeting started | B-29, B-30 |
| Detection menu uses a native selection | B-43 (screenshot check pending) |
| Transcript linked at start; titles kept; language and translation settings used | B-33, B-34, B-60, B-62, B-63 |
| Video joined to audio and attached; Retina size | B-44, B-46, B-51, B-52 |
| Capture problems shown on the meeting card | B-35, B-36, B-45 |
| Quiet sources are no longer reported as a permission problem; Live names permission only when macOS says denied and says when sound returns | B-04 |
| Live and menu bar stop the whole meeting | B-31, B-38 |
| Live transcript follows, with a listening state | B-71, B-72, B-73 |
| A failed computer-audio restart says "interrupted" and is retried until it is back or stopped (SCR-022 `interrupted` only; no Retry button yet; not tried on hardware) | B-12 |
| Low disk stops video with audio; a video stream that stops on its own is shown (the ScreenCaptureKit delegate itself needs hardware) | B-58, B-48 |
| A meeting deleted while live stays in Recently Deleted | B-64 |
| Meeting records beside the user's own captions, says so, and offers "Stop captions and transcribe this meeting" | B-32 |
| The three missing global shortcuts are registered | B-42 |
| Real computer audio is reported to the permission service (partial: silence is still not read as a denial, so the status does not reflect it) | B-05 |
| No screen-capture fallback for one app; All apps falls back only when Screen Recording is already granted | B-08 |
| Headphone hint (also for menu bar captions), Home card copy, worded capture errors | B-40, B-41, B-17 |
| Speaker names, You, bookmarks, highlights, slide times and notes time links carried to the final transcript on the recording's clock (B-77: see [the later gaps](#gaps-that-needed-no-hardware); bookmarks added on a draft after the move came [with the video batch](#video-chooser-and-states-and-the-leftovers)) | B-65, B-66, B-77, B-80 |
| One clock on the live page for Insert time, slide marks and bookmarks | B-78, B-79 |
| A replaced draft hands over to the final transcript, with late notes; a failed move keeps the draft listed | B-67, B-68, B-69 |
| Speakers, Translate, Export and Re-transcribe wait for the session to end; names and title refresh; a stale page no longer overwrites finished values | B-70, B-74, B-75 |
| Indicator for live and transcribe-only meetings; running row says "In progress"; chosen browser not kept; microphone changes on the card; menu bar row only when there is a transcript | B-39, B-61, B-27, B-37, B-81 |
| Video starts in the background; browser calls record the chosen browser; missing window is said; recovery keeps an unplayable video on disk, listed on the meeting; finalization uses the audio (the warning is shown since [the later gaps](#gaps-that-needed-no-hardware)) | B-57, B-49, B-55 |
| A computer-audio track of only zeros is not claimed after a normal stop or crash recovery (the captured-app label is Stage 2) | B-83 (silent track) |
| The tap is rebuilt after an audio service restart (not tried on hardware) | B-13 |
| Lane times jump forward by what a restart lost; live engines and the diarizer follow the jump (not tried on hardware; a stall with no restart is still compressed, which needs spike E11) | B-09, B-19, B-20 |
| Two live lanes, the recorder and a meeting's captions count from one host time; a slow computer-audio start keeps the microphone; a recorded meeting's draft starts when the recording does (not tried on hardware) | B-15, B-18 |

Not done in Stage 1: items waiting for hardware (B-06, B-07, B-10, B-11, the rest of B-05, B-53 with spike S7, the B-43 screenshot); B-76 (fixed later, [video batch](#video-chooser-and-states-and-the-leftovers)). B-82 belongs to Stage 5. SCR-022 is applied only as marked in its file; SCR-023 was applied in Stage 3.

Package unit tests for AppCore, AudioCapture, Transcription, Diarization, QwenASR, LiveCaptions, Meetings, Dictation and Features pass locally (Xcode 27), and the app builds. Exception: the Features suites `SeekLatencyTests` and `EditorRenderTests` are skipped while the screen is locked; rerun them at the Mac. Not yet compiled with Xcode 26: that needs the branch pushed.

To check on hardware for the timeline items: after output switches the tracks stay within 100 ms (G1); a meeting's live times match the recording; Apple Speech and Parakeet times across a pause.

Waiting for the owner at the Mac: the UI test run (UI automation prompt), real-meeting checks, and the spikes that record audio or prompt for permission.

### Stage 2, parts that do not depend on gate G0

On `feature/1.2.4-audio`, 2026-12-05. **Gate G0 has not run**, so Stage 2 is not entered: these parts hold whatever it says, except that a "stop" fork removes the per-app contract cases again (SCR-022). No tap was created, nothing was recorded and the app was not launched.

| Task | State |
|---|---|
| 2.1 Spikes | E14 only, as a [listing of idle processes](../../research/1.2.4/e14-process-attribution.md) on macOS 27.2. Which processes carry audio, macOS 26.x, Teams and FaceTime still need the owner. E1-E4, E7, E9-E12 not run |
| 2.2 Contracts and resolver | SCR-022 types in `AppCore` (behaviour only as its file says). Resolver and app directory in `AudioCapture`, used by the tap, the quiet check, the ScreenCaptureKit filter and meeting detection of shared web content; Safari's target is `com.apple.Safari`. The directory polls once a second instead of listening; nothing shows it yet. ADR-010 and the two feature specs were [written later](#gaps-that-needed-no-hardware) |
| 2.3 Engine | Not started (no reconciler, health monitor or retargeting). A tap still takes the processes present when it starts, so of several chosen apps one opened later is not heard |
| Source model | Microphone plus computer audio (Off, All apps, Chosen apps, All apps except) stored as in section 7; the three old choices behave as before. Chosen apps reach a tap; excluding apps is refused until E2 and the reconciler. No interface offers a per-app choice, so the Live control shows no segment for a stored one |
| 2.4 Fan-out | `SharedAudioSource` built and tested with a hand-driven source, **not wired**: the App still captures a meeting twice, and the meeting transcript still hears the global tap (N7 waits for the resolver to be proven) |
| 2.5 Interface, 2.6 Verify | Not started |

Register items: B-02, B-03 and B-21 have code and unit tests; B-02 and B-03 are not proven on audio. B-01, B-16, B-22, B-23, B-24, B-25, B-26 and B-28 are open.

Package tests for AppCore, AudioCapture, LiveCaptions, Meetings, Persistence and Features pass locally and the app builds (Xcode 27; `SeekLatencyTests` and `EditorRenderTests` skipped). Not compiled with Xcode 26; no UI test run.

### Stage 3: Meetings redesign

On `feature/1.2.4-meetings`, 2026-12-05. Entry: the owner chose M3 and popover A. Nothing here has been seen in the running app, used on a real meeting or checked with VoiceOver.

**M3 adaptation of the states** (the empty, detected, banner and dark boards were drawn on the M1 layout; no new HTML was drawn):

| State | In M3 |
|---|---|
| Detected, banner, listed call | The hero card is the most urgent call: a capture, then a banner, then a detected call, then a listed call. Other calls are rows under it |
| Empty | Hero says "No meeting running"; "No meetings yet" where the grid would be |
| Starting, stopping, failed | In the hero card |
| Capturing | The meeting's own screen replaces the home. Back returns to the home, where the hero offers "Back to meeting", "Transcript view" and Stop |
| Consent, errors | Above the hero (and on the meeting screen) |
| Permission, loading, error | Banner above the page; skeletons and error where the grid is |
| Processing | A progress bar on the meeting's card |
| Narrow window | Detection choices move under the hero, in two columns |
| Dark | Tokens only; no separate layout |

| Task | State |
|---|---|
| 3.1 Home | Done: hero, per-app detection choices, other calls, grid. A card with saved video shows a still from the file; others show a symbol, not a waveform |
| 3.2 Running meeting and ready card | Done as far as no gate is needed. Microphone (Off or device), Computer audio (meeting app, All apps or Off), Video (Off or Meeting window, the same switch as Settings) and Caption language chosen before the start and remembered per app; Start disabled with both audio parts off; video size beside free space; "Records: …" with Change on listed and detected calls (Change picks between the three choices, not a browser); notes in the centre, Transcript inspector, level meters while recording, bookmark, countdown, notices, Stop. A transcribe-only meeting has no meters. **Not done:** changing sources while running (G0, Stage 4), choosing which browser |
| 3.3 Captions | In-app transcript and floating overlay shown or hidden independently, and Pause transcription, on the meeting screen and menu bar. Pausing does not pause recording, so the final transcript of a recorded meeting includes the paused stretch (said in the interface) |
| 3.4 Naming and routing | SCR-023 applied; name on the ready card and the meeting screen; transcript view has Back to meeting and Stop; a saved Live captions session can be named on the Live screen |
| 3.5 Test support | `-EarmarkTestMeetingState` and `-EarmarkTestMeetings`; three UI tests written and compiled, **not run** |
| 3.6 Verify and release | AppCore, Meetings, LiveCaptions, Persistence and Features tests pass (`SeekLatencyTests` and `EditorRenderTests` skipped); the app and UI test bundle build (Xcode 27). Title is tested across checkpoint, transcribe-only stop, finalization, re-run and recovery. Gate G3 is open |

Until the fan-out is wired (N7), choosing the meeting app or All apps changes the recording only: the live transcript still hears all computer audio, and the interface says so. Off leaves computer audio out of both. B-56 has code: the Video control is on the page, including for browser calls.

Layouts were checked with offscreen renders of the views (home wide, narrow, dark and empty; meeting screen; return bar), not window screenshots. Not seen: the popover, menus, the toolbar, hover and focus, the transcript view with the return bar, the menu bar switches, Reduce Motion, Reduce Transparency and Increase Contrast. Not compiled with Xcode 26.

### Stages 5 and 4 (the parts that need no hardware)

On `feature/1.2.4-workspace`, 2026-12-05. Everything here was proven with unit tests, fakes and generated files. Nothing was recorded, the app was not launched, and none of it has been seen on screen.

| Task | State |
|---|---|
| 5.1 Inspector | Transcript, Chat and Slides tabs beside the notes, on the transcript view's own models (one `WorkspaceModel` held for the running meeting; the conversation is one object per transcript). Answers are finished and saved after the page is left (B-82), and go to the final transcript if the meeting was finalized meanwhile. "Show transcript" now hides the lines, not the inspector |
| 5.2 Chat | "Last N minutes" and "Catch me up" (last five minutes) read the end of the transcript; "Decisions so far" and "Action items so far" read all of it, or the latest part and the passages that sound like one when it is too long. Recognised in English only. One answer is written at a time. On this Mac the new real-model case passes; its prompts were tuned on that one fixture, one run each. The existing question case answered 7 of 8 once (below the 90% gate; "How much budget is left unspent?", unchanged search path) and 8 of 8 in three reruns. The lecture case and S9 at a 4096-token window were not run. Transcription priority came [later](#gaps-that-needed-no-hardware), the 8 GB rule for automatic summaries [with the video batch](#video-chooser-and-states-and-the-leftovers) |
| 5.3 Slides | Drop on the meeting screen or choose files; "Slide changes here" on the live clock. "Capture slide" came [later](#gaps-that-needed-no-hardware); its frame can only be checked on hardware |
| 5.4 Companion panel | Built: timer, two levels, captions switches, video state, bookmark, quick note, Stop, Open, countdown and notices. **Off until chosen** on the meeting screen ("Floating controls"), with "May appear if you share your screen", because S4 has not run. Window behaviour (focus, typing, Spaces, position) is unchecked |
| 5.5 Contention, 5.6 | Chat waits for transcription ([later](#gaps-that-needed-no-hardware)). S5 and G5 not run; 5.6 not started |
| 4.2 Recorder | Video events (starting, recording, paused, resumed, window closed, failed, disk low) through the recorder. **No picker, no region.** The ScreenCaptureKit recorder reports only failures: paused and window closed are driven by fakes until S3 |
| 4.3 Mid-meeting | Off or Meeting window while recording, for that meeting only; each stretch is its own file, joined onto the audio timeline after the meeting; an unreadable piece is kept and listed. **Not done:** changing to another window or screen |
| 4.4 Presets and disk | Small, Standard, Sharp in Settings and the ready card, Small suggested on 8 GB, sizes labelled as estimates; video does not start, or stops before audio, when space is low. Free space is shown beside the estimate. Attaching old silent videos came [later](#video-chooser-and-states-and-the-leftovers) |
| 4.5 Interface | Video control and its states on the meeting screen, with retry. The menu bar has no video control |
| 4.1, 4.6 | Not started (spikes, G4). Gate GV is open |

Intelligence, Meetings and Features tests pass (`SeekLatencyTests` and `EditorRenderTests` skipped, screen locked); the app and the UI test bundle build (Xcode 27). UI tests were updated and added, **not run**. Not compiled with Xcode 26.

To check on screen and hardware: the inspector at both widths (chat is narrow at 270 points), drop and file picker, the companion over another app, video off and on during a real meeting, and the joined movie's sync.

### Where each stage stands

On `feature/1.2.4-finish`, 2026-12-05. "Built" means code with unit tests, fakes or generated files. **No stage has passed its gate, and nothing has been used on a real meeting or seen in the running app.** What is left for the owner is in [1.2.4 owner checks](../../qa/1.2.4-owner-checks.md).

| Stage | Built | Not built | Gate |
|---|---|---|---|
| 1. Fix what is broken | The register items marked above, B-76 | Items that need hardware (rest of B-05, B-53, the B-43 screenshot). B-06, B-07, B-10 and B-11 are built behind flags, unproven | G1 open |
| 2. Per-app audio | SCR-022 types, resolver and app directory, source model, engine and fan-out (see below, unproven on hardware), ADR-010, feature specs | Source picker and the rest of task 2.5 | G0 not run |
| 3. Meetings redesign | Tasks 3.1 to 3.4 as in the table above; test support | Changing audio sources while running, choosing a browser; UI tests not run | G3 open |
| 4. Video controls | Video events, presets, low-disk handling, joining; later the system picker, window or screen choice and old silent videos (see the video batch) | Region (not planned); nothing of it tried on hardware | GV and G4 not run |
| 5. In-meeting workspace | Inspector with chat and slides, quick actions, capture slide, chat waiting for transcription, companion panel (off until chosen), no automatic summary on 8 GB | Pausing an answer being written | S4, S5, S9 and G5 not run |

`AppCore` changes are SCR-022 to SCR-025, and SCR-027 (session save). The `feature/1.2.4-gaps` work has not been compiled with Xcode 26.

### Engine, fan-out and flagged capture fixes

On `feature/1.2.4-engine`, 2026-12-05. The owner authorised building what had been gated on spikes; each such part has a flag ([release defaults](#release-defaults)). **No spike has run, so gate G0 is still open.** Everything was proven with a fake audio hardware layer, scripted sources and an injected clock. No tap or aggregate was created, nothing was recorded, no prompt was raised, the app was not launched and no UI test was run.

| Task | State |
|---|---|
| 2.3 Engine | Built. A chosen app that is not open is waited for with no tap at all; the process set is followed by a listener, debounced (0.3 s, at most 2 s) with rebuilds at least 2 s apart and at most 10 a minute; tap and aggregate are rebuilt through the session, so the timeline jumps forward. In-place update (`liveRetargeting`) only for a process-list tap that has delivered audio, read back, with a 2 s limit, rebuild otherwise. States of 3.3 are emitted and worded in Live and on the meeting card (no Retry or Switch source buttons). All apps except (`allExcept`) is an exclusive tap with bundle IDs and process objects; an excluded app that starts later may be heard until the tap is rebuilt. `retarget` exists on the source; no session or interface calls it |
| 2.4 Fan-out | Wired behind `meetingTranscriptUsesMeetingApp`: one capture per source for recorder and captions, transcript hears the meeting's choice (N7). If the recording's computer audio fails, the transcript is microphone only. A browser call whose browser is unknown is not followed: that meeting behaves as with the flag off, because the recording still guesses Chrome (B-24 open) |
| B-06, B-07, B-10 | Code and tests behind their flags. B-06 identifies the tap's stream by the streams' channels and terminal types, and otherwise builds the aggregate from the tap alone, so the device's input is never averaged in (that the HAL reports terminal types this way is unproven, E5). Reading the aggregate's rate belongs to `b07AggregateRate`; off, the rate is the tap's |
| B-11 | Code and tests behind its flag: the request starts IO, waits at most 90 s and takes only macOS's answer |
| Directory | Listens for process, output and app launch or quit changes instead of polling |

Differences from 4.3: the tap is still a stereo mixdown; there are no rate or format listeners with `b07AggregateRate` off; there is no ScreenCaptureKit audio for All apps beyond what existed. Quiet is not said for All apps unless it follows a warning; for a chosen app every quiet stretch is followed by "Sound is arriving again" in Live. Thresholds (quiet 3 s at start and 10 s after audio, stall 5 s, zeros 10 s, 30 s between rebuilds) are guesses until E10 and E11. B-01, B-14 and B-22 have code and are not proven on audio. B-16 is only partly addressed: a chosen app that is not open no longer aborts a live session, but a tap that cannot be built still does. B-23 to B-26 and B-28 are open. Not compiled with Xcode 26 (`bundleIDs` and `isProcessRestoreEnabled` are used in one place, `TapHardware.swift`).

Package tests for AppCore, AudioCapture, Permissions, LiveCaptions, Meetings, Transcription, Diarization, QwenASR, Jobs, Dictation and Features pass (`SeekLatencyTests` and `EditorRenderTests` skipped) and the app builds, all on Xcode 27 only.

### Picker and surfaces (task 2.5)

On `feature/1.2.4-picker`, 2026-12-06. Proven with unit tests, fakes and offscreen renders. No tap was created, nothing was recorded, the app was not launched and **no UI test was run** (they compile). Not compiled with Xcode 26.

| Item | State |
|---|---|
| Picker A | One view for Live, Meetings, Settings and the menu bar: Playing audio, Open, Recently used (`capture.recentApps`), search, "All tabs", Done disabled with nothing chosen; `severalApps` and `allExcept` honoured. Unattributed web content is hidden. No "FaceTime and Phone" (flag off, E7) |
| Live and menu bar | "Mic + Zoom" control replaces the segments; Sources card with a meter per track and per-app rows; menu bar Source row, in-panel picker, start choices and running status; one stored choice (B-26); computer audio changes while running; "Hide captions" while a meeting owns the session |
| Capture states | Words and actions of 3.3 with Retry, Switch source and Open System Settings on Live, the meeting screen and (Retry and Settings) the menu bar. The floating controls and the meeting hero show them too; Stop while "Starting…" came [with the video batch](#video-chooser-and-states-and-the-leftovers) |
| Engine limits | Quiet or waiting is no longer followed by "Sound is arriving again". With the microphone on, a tap that cannot be built starts Interrupted and is retried (B-16); with it off the start fails and names the app |
| Meetings | Several or excluded apps per app, in the ready card and Settings; change mid-meeting; a browser call with an unknown browser records the microphone, waits and asks (B-24), and records no video; every running app of a native product is captured (B-25) |
| Labels | Cards and the transcript's "Captured" row say what was asked; a saved Live session's default title ends with its source (decision 7) |

Open: changing the source was never tried on a real tap; the popovers, menus and toolbar have not been seen on screen; VoiceOver and keyboard passes. The menu bar's pre-start controls and the automatic video after choosing a browser came [with the video batch](#video-chooser-and-states-and-the-leftovers).

### Video chooser and states, and the leftovers

On `feature/1.2.4-video`, 2026-12-06. Proven with unit tests, fakes and generated files. Nothing was recorded or captured, the app was not launched, **no UI test was run** (new ones were written; the app builds) and no permission was asked for. Not compiled with Xcode 26.

| Item | State |
|---|---|
| System content picker (13, 14) | `SCContentSharingPicker` behind `systemContentPicker`: ready card, running screen, floating problem row and menu bar. The picked path neither lists windows through ScreenCaptureKit nor asks for Screen Recording. **Compile-checked only** (S1). Not in Settings: a pick cannot be saved. Whether a whole-screen pick leaves Earmark out is unknown |
| Window states (15, 16) | "Window closed: choose again". The recorder now emits paused, resumed and closed, from frame statuses and the window list; the rules are unit-tested, **the stream itself is untried** (S3). A window on another Space may read as paused. App and screen picks have no window to watch |
| Canvas and encoding (17, 18) | Fixed 16:9 canvas per preset with aspect fit, `420v`, BT.709, keyframe every 4 s, 8/15/30 frames a second. Settings are tested, the picture is not (S8). B-47, B-54 |
| Change mid-meeting (4.3) | A new source starts a new file, joined afterwards; the control names what is recorded; the source never changes without a choice |
| Automatic video (19) | Separate from the choice for one meeting (`meetings.sources.<app>.video`); the Screen Recording cost is beside the switch |
| Old silent videos (20) | "Attach video" on the meeting card, after a confirmation that sync is approximate. Tested on generated files |
| Size, menu bar (21, 22, 28, 29) | Video size beside the state; detected-call controls and running header in the menu bar, starting through the consent notice |
| Browser chosen later | Video that was asked for starts once the browser is chosen |
| Stop while starting (31), "Show transcript" on the return bar (34) | Done |
| No computer audio (30) | Said on the finished transcript of a recorded meeting. A transcribe-only meeting has no finalization pass and says nothing |
| 8 GB and priority (35, 36) | No automatic summary on 8 GB (Settings says so), and it waits while anything is captured. A chat answer already being written is still not paused |
| Fixes | B-23; B-76 under [SCR-027](../../changes/SCR-027-session-progress-save.md); B-77's late bookmarks |
| Closed without a change | B-28: no caller asks for unlabelled lanes any more. Items 32 and 37: the "Captured" row and the words after fan-out were already there |
| Not done | Bookmarks as chapters (33): neither mock-up draws chapters, so the owner has to say what is meant. The rest of B-05 (E8) and of B-09 (E11) wait for hardware. The floating controls already carry the state actions; their "Switch source" popover is unchecked |

Spikes S1 to S3 and S6 to S8, and gate GV, are still open.

### Gaps that needed no hardware

On `feature/1.2.4-gaps`, 2026-12-05. Proven with unit tests, fakes and generated files, plus offscreen renders. Nothing was recorded, the app was not launched and no UI test was run.

| Item | State |
|---|---|
| B-69 | The finished transcript says that notes, files and chat stayed on the live draft, with Open live draft and Dismiss. It also says when video could not be added (that warning was produced and never shown, so the earlier B-55 row overstated it) |
| B-83 | Crash recovery drops a computer track of only zeros, as a normal stop does; a single non-zero sample keeps it, and the microphone is never dropped. The captured-app label is still Stage 2 |
| B-77 | Chat source times move with the chat; notes and answers that arrive on the draft after the move are put on the recording's clock. Late bookmarks came [with the video batch](#video-chooser-and-states-and-the-leftovers) |
| Capture slide (5.3) | Built under [SCR-024](../../changes/SCR-024-captured-slides.md), offered only while video is recording. **Taking the picture from ScreenCaptureKit is compile-checked only** |
| Transcription priority (5.5) | A chat answer does not start while 2 s or more of audio wait for an engine, and says so. An answer already being written is not paused and an engine that buffers audio itself (Apple Speech may) looks caught up. Thresholds are not tuned on hardware (S5). Automatic summaries are deferred and skipped on 8 GB [since the video batch](#video-chooser-and-states-and-the-leftovers) |
| Docs | [ADR-010](../../adr/ADR-010-per-app-attribution.md); audio and meetings feature specs say what is built |
| Visual review | Offscreen renders of the home, meeting screen and its tabs, floating controls and return bar, light and dark, 760 and 1240 points. Fixed: unreadable prominent buttons in a window that is not active, a cut caption-language value, a wrapping header and slide number, a cut retry button, video state said twice in the floating controls. The renders do not show glass, popovers, menus or the toolbar |

### Owner additions N1 and N3 (feature/1.2.4-ui1)

Built, unit-tested and compiled with Xcode 27; **not seen in the running app and the UI test was not run.** Rules and numbers: `MeetingPanelWidth` and `FloatingPlacement` in `FeatureSupport`, tests `MeetingPanelWidthTests` and `FloatingPlacementTests`.

- **N1 divider** (`MeetingPanelDivider`): drag, 300 pt panel minimum, notes keep 420 pt while the window allows, default 370 pt, snap within 12 pt with one haptic tick on arriving at the default or a limit, double-click or Home resets, arrow keys 16 pt (Shift 64), VoiceOver adjustable with a value, width stored under `meetings.panelWidth` (shared by all windows and launches), column-resize cursor, glide cut under Reduce Motion, Increase Contrast line. The old fixed widths (270 or 340) are gone; in a narrow window the panel stops at 300 and the notes shrink. Not done: the readout is simpler than the mock-up's dark tooltip with faint ticks; the Reduce Motion "glide" is a plain cut.
- **N3 movable controls** (`CompanionMover`, `CompanionGrip`): cause found by reading, not by running: the panel set `isMovableByWindowBackground`, which a borderless panel honours only when the view under the pointer allows it, and the SwiftUI hosting view does not. Replaced by a drag on the panel background and a grip (buttons and switches keep their clicks). Clamped to the visible display, eight snap places 16 pt in, snap within 14 pt with one haptic tick, position stored per display (by display UUID, as an offset), main display fallback after hot-unplug or a layout change, Option-arrows, VoiceOver actions and Return Home. Control-drag is left alone by the new drag. Not done: the lifted shadow, ring markers and guide lines of the mock-up; the existing Control-drag resize was not found in this code and was not exercised. Unproven: a real drag across two displays, the snap haptic and the focus on the grip (the panel is key only when needed).
- UI test: `testRunningMeetingScreenAndTheWayBack` gained a divider step (cannot run here). No UI test for the companion, which needs the app inactive.

### Owner addition N2: a screen or slide in a chat message (feature/1.2.4-attach)

Built, unit-tested, compiled with Xcode 27 and rendered offscreen (the chip for Claude API, Apple Intelligence and Claude Code, the disabled state with its reason, the consent sheet, light and dark); **not seen in the running app, no UI test was written or run, and nothing was sent to any provider.** Contract: [SCR-028](../../changes/SCR-028-chat-pictures.md).

- **Control**: an icon left of Send (`chat.attach`) opens a picker: "Current screen" first, then the deck's slides as thumbnails ("Choose from the deck…" shows all). The preview chip (`chat.picture.chip`) shows the picture, its label, where it goes and a remove button. With nothing to attach the icon is dashed and disabled and the reason is written beside the composer. Running meeting: the newest frame of the recorded window (`MeetingCapturing.videoFrame()`, only while video records). Transcript view: the frame at the playhead from the recording's own video (`AVPlayerEngine.frame(at:)`), only when the recording has video. Never the display.
- **Providers**: Claude API and OpenAI API are sent the picture (`canReadImages` true; base64 image block, or `input_image` data URL), downscaled to 1568 px and under 3.5 MB (`PicturePreparation`). Apple Intelligence, Claude Code, Codex and Sign in with ChatGPT get text read with Vision on this Mac, fenced and labelled "Text read from the screen", and the chip says so before sending. No readable text, an unreadable or oversized picture, too many pictures or missing picture consent each fail visibly before anything is sent.
- **Consent**: separate per provider (`AIImageConsent`), asked at the first send of a picture ("Send this picture to Anthropic?": Cancel, Send Text Only, Allow Pictures and Send), not at the first tap on the icon; the picture is on the Mac until then. The text consent is untouched and `AIConsent.currentVersion` was not raised; the consent sheet says "Earlier approval covered text only" and lists the picture line. Withdrawing a provider's consent withdraws its picture consent too. The service enforces consent itself, so a stale page cannot send.
- **Storage**: the sent JPEG and a note under `Attachments/<transcript>/chat/<message>`, so storage accounting and library move cover them. Removed on Clear chat, Clear all chats and purge (live drafts included); handed from a meeting draft to its final transcript (`WorkspaceModel.supersede` and `MeetingRuntime`). Nothing is logged. A conversation that is not saved keeps the picture in memory only. Under a sent question: "Claude API · Sonnet 5.5 · picture sent to Anthropic", "Text read from the screen · on this Mac · picture not sent", or "Text read from the screen sent to Anthropic. The picture stayed here."; "Picture removed" when the file is gone; "not sent" when the question failed first.
- **Tests**: 24 new in Intelligence (limits, compression, OCR of a generated image, request bodies through the fake transport for both APIs, consent refusal with zero requests, every other provider's text path including a fake Claude Code), 23 new in Features (store, purge, storage and move, model, consent flow, retry keeps the picture, wording). Vision tests skip when `CI` is set.
- **Not done or unproven**: the picker popover was not rendered and the real frame sources were not run (ScreenCaptureKit frame, AVAssetImageGenerator on a real recording). The Claude image limits come from the API reference and memory; the OpenAI `input_image` shape is unverified (marked in `OpenAIBackend`). Claude Code and Codex stay text-only: their image input was not tried. History sent with a question holds text only; an earlier picture is not sent again. No keyboard shortcut for the icon, and the mock-up's "Send Text Only" on the sheet drops the picture rather than sending the OCR text. Nothing yet withdraws picture consent separately from the text consent.

### Owner addition N4: automatic slide capture (feature/1.2.4-autoslides)

Built, unit-tested, compiled with Xcode 27 (`scripts/check.sh build` passes) and rendered offscreen (empty, running with a selected capture, delete with Undo, video off; light and dark); **not seen in the running app, never run against a real ScreenCaptureKit stream, no UI test written or run, and the thresholds were tuned on synthetic pictures only.** Contract: [SCR-030](../../changes/SCR-030-remove-slide-page.md) (remove one page of an image deck).

- **Frames**: `FrameWriter` already keeps the newest complete pixel buffer. `latestFrameGrid()` (new on `MeetingVideoRecording`, the recorder, the session controller, `MeetingCapturing.videoGrid()` and the `MeetingRuntime` adapter) samples its brightness plane to 64 by 36 cells (16 points per cell, video range stretched to full range) on the caller's thread, once per half second. No new capture, no extra permission, no copy and no file unless a slide is captured. A save that is still running means the next ticks wait (frames are dropped, not queued).
- **Detector** (`SlideChangeDetector`, pure, explicit times): a view counts as new when more than 6 / 15 / 30 % (High / Balanced / Low) of the watched cells differ from the last capture, and it must hold still 1.5 / 2 / 3 s with at least 4 / 6 / 10 s between captures. Ignored: the cursor and small changes (below the share), the top-right and bottom-right corners, any cell that keeps changing anywhere in the picture (per-cell change rate, so gallery tiles and a video tile are dropped from the comparison), a picture that is still changing (fade, scroll, a video over most of the window), anything within 6 % of one of the last 12 captures or of a slide already in the deck, and bursts (five in a minute slow the pace to one per 30 s). Limit default 200 per meeting, then it pauses and says so; deleting one resumes. Vision text check: skipped on purpose, it is not cheap enough per frame; `appendImage` reads the text of each saved page anyway.
- **Storage**: one deck per meeting titled "Captured automatically" (the manual deck stays "Captured slides"), one `SlideLink` per page, so playback follows it like a manual capture. It is an ordinary attachment: saved with the draft, kept by crash recovery (a restarted page reads the deck again, shows the captures, counts them against the limit and seeds the duplicate check from them and from the manual deck), moved to the final transcript with its times shifted, removed with the transcript. Appends, removals and manual captures are serialised. A capture does not move the stage or the selected deck; the newest is followed only by someone already on the last slide.
- **UI** (Slides tab, `AutoSlidesPanel`): switch (this meeting only, seeded from Settings; disabled with the mock-up's reason while video is off), Sensitivity menu with the three plain-word levels and the "always ignored" line, status line, strip of thumbnails with their times (fade and 8 pt glide, none under Reduce Motion; ember ring for the newest for 2 s), "Captured at 12:44, automatically" with Delete, "Removed" tile and an Undo bar for 10 seconds (also Command-Z), empty and limit states, a VoiceOver announcement. Header chip "Capturing slides: 3" (`meetings.autoSlides.chip`). Settings, Meetings: switch, Sensitivity, Most captures (25 to 500), default on, Balanced, 200.
- **Tests**: 19 detector cases (settle, second slide, brief view, minimum interval, cursor, blinking animation, corner highlights, gallery tile mid-picture, full-window noise, video over the window, return to an earlier slide, near-duplicate, fade, scroll by level, limit, resume, burst, seeded deck); 12 for the capture model (time link, separate decks, off, video off asks for nothing, delete and Undo, committed removal renumbers links, limit and resume, recovery without a duplicate, flush before hand-over, settings, wording, render); grid sampling; `removePage`. Everything runs on synthetic frames; no sleeps decide a result.
- **Differences from the mock-up**: the Slides tab keeps the existing stage and its own thumbnail strip, so the strip of automatic captures sits above them and the mock-up's single "THIS MEETING: 6 slides: 3 added, 3 captured" strip was not built; the sensitivity menu shows titles only, the detail of the chosen level is written under it; "Resume After Deleting" is not a button (deleting resumes by itself); the removed tile is a hidden page that stays on disk until the 10 seconds end.
- **Not done or unproven**: use of the real stream (the thresholds may need tuning on real Zoom, Meet and Keynote windows; a slow fade over 9 s or more can be captured mid-way); duplicate checks against PDF slides (window framing differs); export of the captures and their "captured automatically at HH:MM" label (the deck title and links identify them; no export code was changed); a crash during the 10 seconds brings a deleted capture back; settings changed in the Settings window during a meeting apply from the next meeting; the companion panel has no chip; the picker menu and keyboard flow were not exercised.

### Owner addition N5: connection loss is not the end of a meeting (feature/1.2.4-resume)

Built, unit-tested with fakes, compiled with Xcode 27 (`scripts/check.sh build` passes) and the banner rendered offscreen (waiting, expired, resumed; light and dark; wide layout only). **Never run in the real app: no real network drop, sleep, app crash or output change was tried, no UI test was written or run, and the system signals (`App/ConnectionSignals.swift`) are untested code.** No frozen AppCore type changed, so there is no SCR-031 (`MeetingCaptureState`, `MeetingCapturing` and the prompter live in `FeatureSupport`; the manifest in `Meetings`).

- **Decision code** (`FeatureSupport/ConnectionResume.swift`, pure, explicit times, no tasks): `ConnectionResumeMachine` takes network up or down, app process present, app audio, call helper present (Zoom `CptHost`), detector ended and started, sleep and wake, output device change, Keep waiting, Stop and Save and a tick. An ended call is a lost connection when the Mac sleeps, the network is down, the app is still running with its call helper (reconnecting), or the output device just changed; otherwise it is a real end and the usual 30 s countdown starts. A process that vanishes while sound was flowing is treated as a crash at once. The call returning (detector started, or the app's audio while its process is alive) resumes the same meeting. The wait (default 10 minutes, setting 2 to 60, `meetings.resumeMinutes`) does not run while the Mac sleeps; when it runs out the usual countdown starts and "Wait 10 more minutes" can still re-enter the wait.
- **Meeting** (`MeetingsModel`): routes a detector end through the machine; state `connection` (waiting), `waitExpired`, `resumeNotice`; signals come from `ConnectionSignaling` (`AppServices.connectionSignals`, nil means every end is real). Resume starts no prompt and asks no consent: it is the same capture.
- **Capture** (`MeetingSessionController.connectionLost/connectionResumed`): everything stays open; the microphone keeps recording; video is turned off while waiting and on again after (a new video segment, joined after the meeting as before); a bookmark "Connection lost, 3:04 not recorded" is added at the start of the gap. Stopping while waiting closes the gap at the stop.
- **Recorder** (`MeetingRecorder`): `meeting.json` gains `connectionGaps` (start, end, reason; optional, older files still read). On resume every track is padded with silence to the time the call returned and the next computer-audio chunk is re-anchored there, so a rebuilt source that counts from zero and one that carries on both stay aligned. A gap still open at stop (quit while waiting) or at crash recovery is closed at the recorded length; finalization adds a gap bookmark when the user's own bookmark is not there.
- **Signals** (`App/ConnectionSignals.swift`): `NWPathMonitor`, `NSWorkspace` sleep and wake, the detector's probe for process, audio and call helper, and a listener on the default output device.
- **UI**: amber banner in the meeting screen and the floating controls (title, words per reason, time left with a bar, Stop and Save, Keep Waiting); the expired state (Stop Now, Wait 10 More Minutes with the countdown); the green resumed state with the time not recorded; the menu bar line; a notification with Keep waiting; the Settings row. Gap bookmarks show with a Wi-Fi glyph in the bookmarks list and as a flag on the timeline.
- **Tests**: 24 machine cases (every transition above, flap against real end, expiry, window clamp, sleep, crash, device change); 12 model cases with scripted signals (waiting, real end, resume by start and by audio, expiry and Wait more, setting, Stop and Save, crash, sleep, quit while waiting, Keep waiting from the notification); 5 recorder cases (padding and alignment with a reset and a continuous source, stop while waiting, recovery of an open gap, old manifests); finalization with gaps; 5 controller cases.
- **Differences from the mock-up and not done**: superseded for the divider, hatched span, "Show the Gap", "Change Wait Time..." and the "Mac woke up" banner by the next item; "Earmark reopened" was not built (recovery finalizes a waiting meeting as an ordinary interrupted one with the gap closed, it does not reopen it, so resuming after a crash of Earmark itself is not offered); the output-device-changed notice without a gap was not built (a device change only explains silence for 20 s); the live transcript and its captions were not changed, so how they behave while the computer audio is away is whatever the live engine already does; "audio/video stay aligned" for video rests on the existing video segment offsets and was not run against a real stream. Quitting Earmark while waiting uses the normal stop (nothing is lost) and was only tested with fakes.
- **Review fixes after the first build (feature/1.2.4-fixes, unit tests only, nothing run in the app)**: the transcript shows a dashed "Connection lost at 12:48" divider with "3:04 not recorded, 12:48 to 15:52, Times stay aligned" (`ConnectionGapDividers`); the timeline draws a hatched dashed span (`WaveformGap`) and a click inside it lands where the call returned; both read the gaps from the gap bookmarks (the note carries the length; `AppCore` was not changed, so a user who edits the note text loses the span, the bookmark stays). The resumed banner has "Show the Gap" (opens the live transcript and scrolls to the newest gap, through `GapRevealCenter`); the waiting banner has "Change Wait Time..." (5, 10, 15, 30, 60 minutes, counted from when the call was lost, never less than a minute left); a "Your Mac woke up. Checking the call." banner shows after wake. The padding after a gap now uses the recorder's own timeline (a late-starting track or a start-up offset no longer shifts it). **Not built**: "Earmark reopened" (no path reopens a waiting meeting after Earmark itself restarts, so the banner would never show) and the output-device-changed notice. The gap times in `meeting.json` are still the caller's clock; the divider and span use the bookmark times. Not seen on screen.

### UI and UX review fixes (feature/1.2.4-fixes, unit tests and offscreen renders only, nothing run in the app)

- **Done**: privacy wording (Info.plist usage strings say "Your audio never leaves your Mac", set in project.yml and the tracked App/Info.plist in the second review round, the first round had not changed them; onboarding no longer says "no cloud" and has a "Your choice of AI" line with Apple Intelligence as the default; the Files text no longer says slide images are never sent; Home says "Transcribes on this Mac"); naming (the export warning points at the Files tab, "pictures" for what is attached, title case buttons); connection banner (bordered secondary buttons, one prominent Stop Now, icon on the countdown, three layouts so it wraps at 760, rendered); Library (header columns line up with the rows, New Folder tile has the card width, small filter chips, transitions through `dsTransition`, Add Files action in the empty Library, plain Delete Permanently text, Command-Option-T bound once); divider motion through `DSMotion`; switch labels share one width; meeting inspector tabs get the DS height; meeting cards reserve two detail lines; Earlier uses the section caption; unavailable provider rows say why; literal fonts replaced; Rejoined after N min in the transcript gap; captured slide thumbnail in the chip; Summarise tooltip names the provider.
- **Checked and not changed (not real in code)**: export primary button, tabs control and Folder/Zip use DS components already (the grey look is an inactive-window render); the chat composer already grows from one line; the New Folder tile and cards already have hover and pressed states through `dsCard`; the divider first-run hint and always-visible grip exist; the 320 pt picker popover and 260 pt detection column only apply in a popover and at 860 pt and wider.
- **Not done**: cost on the Summarise button itself (the sheet shows it; the toolbar button only names the provider in its tooltip), the wide-window gap between list title and metadata, the speaker dot colour, a visible keyboard-focus treatment beyond the system one, and a before and after render of every view at 960 and 1440 (only the connection banner was rendered at 760).

- **Second review round (unit tests only, nothing run in the app)**: Library "Show Thumbnails" off now clears saved pictures like Settings does; a thumbnail flight dropped by clearAll or remove no longer remembers its result; Keep recording now closes a gap opened by a later lost connection; app audio after the call was reported over no longer resumes unless a call helper still runs (tests that expected the old resume now send appInCall first); a call returning while the loss is being noted keeps video on; automatic slide capture pauses after 3 failed saves with a "Try Again" notice; a reaped child starts the stderr patience clock; OutputSanitizer only rewrites real definitions and reference links (a[i][j] and "[Ana]: hello" stay). Each has a test that fails without the fix. All eight findings were real. Not seen on screen (the new failure notice in the Slides panel is unrendered).

### Owner addition N6: better export (feature/1.2.4-export)

Built, unit-tested (Export 56+ cases, Features 872 with `--skip 'SeekLatency|EditorRender'`), compiled with Xcode 27 (`scripts/check.sh build` passes) and the sheet rendered offscreen in light and dark (choose, items unavailable, several meetings) and compared with the mock-ups (layout A). **Never run in the real app: no UI test was run (the existing editor UI test was edited to the new sheet and is unrun), the folder picker, Show in Finder and the system share item were not exercised, and only fake and generated fixtures were exported.** Contract: [SCR-029](../../changes/SCR-029-export-pack.md); `ExportOptions` and presets are unchanged (a separate `ExportPackChoices` with tolerant decoding).

- **Engine** (`Packages/Export/Pack`): `ExportPackPlanner` (availability with reasons, file plan with measured text sizes and estimated slide sizes, naming `Title yyyy-MM-dd`, collisions ` (2)`, a lone file written without a folder, merge for Markdown and text only, combine by time, large deck and missing file issues), `PackText` (notes and chat as Markdown, text, PDF, Word, JSON; PDF and Word reuse the transcript exporters), `PackSlides` (PDF decks streamed page by page, reduce to 1600 wide as JPEG, PDF pages rendered to PNG), `ExportPackRunner` (hidden staging folder then move, zip with the folder inside, free-space check, progress, cancellation, partial results, nothing left behind on failure).
- **App**: new Export sheet (`FeatureEditor/ExportPackSheet.swift`, `ExportPackModel`, `ExportPackSource` gathers notes, summary and chat provenance, chat pictures, decks; "Captured automatically" is captured, every other live deck is added). Opens from the editor toolbar (with the editor's speakers, timestamps and language), the Library selection toolbar and context menu, and a finished meeting on the Meetings page. Settings, Export: "Remember my last export choices" (default on), what is remembered, Reset to Defaults. Large deck, missing files, running (cancel), finished, partial and failed states are in the sheet. Presets menu keeps the transcript presets and the copy and share actions.
- **Tests**: choices decode (empty, partial, future fields, stored `ExportOptions`), availability and disabled reasons, naming and collisions, merge, combine order, picture names, large deck choices (reduce, keep, split, pictures only), missing files, generated PDF/DOCX/zip validated by opening them, cancel from the progress callback (no sleeps), low disk, no-room leaves nothing, remembered choices (never names), model flows, loader classification and provenance.
- **Differences from the mock-up and not done**: no "Hide" button while exporting (the sheet stays until done or cancelled); "Relink Missing Files" is a note to use the Slides tab, not a button; layout B (live text preview) and the narrow variants were not built (layout A is one column at every width, only rendered at 640 wide); Settings shows what is remembered as three lines, not the mock-up's table; Presets in the sheet apply to the transcript only; the old single-file `ExportSheet` is no longer opened but stays compiled for the existing render test; merge of Word and PDF transcripts is not offered; chat pictures are exported as the stored downscaled files, not re-encoded; sizes of PDF decks are estimates (a reduced deck may differ a lot). Meeting thumbnails (N7) are not part of this branch.

### Owner addition N7: Library thumbnails (feature/1.2.4-thumbs)
- **Done in code** (engine in `FeatureSupport/Thumbnails`, views in `FeatureLibrary`): thumbnails for grid (Comfortable and Compact) and list: video frame (several looks, black or flat frames skipped), first slide (PDF page or first image of a deck; "Captured n" for automatic captures, "1 / n" otherwise), waveform bars coloured by speaker, text preview, live-captions and dictation glyphs, folder 2 by 2 collage with count, type glyph when media is unreadable. Made off the main thread through a gate of 3, shared per transcript, cancelled when the card leaves the screen; memory cache (100) read synchronously so cached cards appear without fade; disk cache one file per transcript in `Caches/<app>/Thumbnails`, 200 MB bound, oldest used out first, fingerprint (file time and size, deck, page count, Settings choice) decides rebuild; missing media keeps the old picture dimmed. Removed on permanent delete (both `MediaPurger` paths and both construction sites), cleared on a library move and by Clear thumbnails. "Show thumbnails" (View menu, Option-Command-T, Settings > Storage) is honoured by the Library, folder collages and the Meetings home; grid size and "Recordings with slides" are saved too. Cards name the thumbnail kind for VoiceOver. No AppCore change, so no SCR-032.
- **Tests**: generators on generated fixtures (video with black start, all-black video, PDF, PNG, tone, silence), cache round trip and eviction bound, gate limit and cancellation (no sleeps), service sharing, cancellation, purge, setting, move; an offscreen render writes PNGs when `EARMARK_RENDER_DIR` is set. The Meetings still test now uses a non-black fixture because black frames are skipped.
- **Differences from the mock-up and not done**: Settings has no Library tab, so the thumbnail controls are a section of Storage; the hover "More" button on cards is not built (the context menu stays); the keyboard-focus ring is the system one; the Library toolbar keeps its List/Grid control, Sort and Group, and adds one View menu; a transcript from live captions that has text shows the text preview (the mock-up shows the glyph); waveforms sample 64 short windows of the file, not the whole file; the offscreen render had no folders, so the collage and Recently Deleted cards were not compared visually; the mock-up HTML needs `support.js` (absent), so the committed PNGs were used for comparison, not a Chrome render. Not run: the real app, UI tests, scrolling on a large real library.

## Appendix: bug register

Status: **code** from the audits; **code\*** also re-read while planning; **reported** or **inferred** need the named spike; **owner** reported by the owner. Paths are shortened; full lines are in the audits. "Ref" points to audit capture bug (A), meetings audit section (M), research finding (N, V) or planning (P).

### Capture and per-app audio

| ID | Bug | Evidence | Status | Stage | Ref |
|---|---|---|---|---|---|
| B-01 | Tap process list fixed at start; late apps and new helpers missed; 5 s then fail | SystemAudioSource.swift:155-194 | code* | 2 | suspect 1 |
| B-02 | Prefix matching misses helpers | CoreAudioHAL.swift:124-131 | code* | 2 | suspect 2 |
| B-03 | Safari target matches every app's WebKit process, not Safari; detection shows Safari active wrongly | BrowserCalls.swift:36-38; CoreAudioMeetingProbe.swift:69-75,133-142 | code* | 2 | suspect 2 |
| B-04 | Quiet source reported as permission failure; notice never cleared | CaptureSession.swift:205-230; LiveSessionOrchestrator.swift:244-257 | code* | 1 | suspect 3 |
| B-05 | Permission status never reflects silence (no callers) | PermissionsService.swift:131-141 | code | 1 | suspect 3 |
| B-06 | Mic may bleed into the computer lane | SystemAudioSource.swift:196-225; CaptureTypes.swift deliver | inferred, E5 | 1 | N1 |
| B-07 | Wrong sample rate in Bluetooth call mode | SystemAudioSource.swift:197,222-224 | reported, E6 | 1 | N2 |
| B-08 | Missing app becomes a Screen Recording error and may prompt | SystemAudioSource.swift:83-101,258-265 | code*; prompt E8 | 1 | N3, A4 |
| B-09 | Restarts and waits compress a lane's timeline | CaptureSession.swift:276-285 | code* | 1 | N4, A3 |
| B-10 | Tap auto-start delays all callbacks until first sound | SystemAudioSource.swift:203 | code*; effect reported | 1 | N5 |
| B-11 | Permission request may never prompt and may report granted | SystemPermissionProbe.swift:67-76 | reported, E8 | 1 | N6 |
| B-12 | Tap restart failure silent and permanent | SystemAudioSource.swift:120-126 | code* | 1 | A2 |
| B-13 | Audio service restart not handled | no listener | code | 1 | research 2.7 |
| B-14 | Earmark's own exclusion fixed at tap creation, skipped if it has no audio process yet, so its playback can be transcribed | SystemAudioSource.swift:183-184; ShellModel.swift:143-156 | code*; effect needs hardware | 2 | A1.1, M6.5 |
| B-15 | Live lanes not time-aligned | LiveSessionOrchestrator.swift:97-101 | code* | 1 | A6 |
| B-16 | One lane failing aborts the whole session | LiveSessionOrchestrator.swift:98-125 | code* | 2 | A7 |
| B-17 | Raw or wrong error text ("No microphone") for app capture | LiveModel.swift:372-375; MenuBarModel.swift:264-265 | code* | 1 | A8 |
| B-18 | Slow remote start drops the beginning of mic audio | MeetingSessionController.swift:235-258 | code | 1 | A15 |
| B-19 | Live engines and diarizer ignore time jumps | StreamSegmenter.swift:51-56; AppleSpeechEngine.swift; FluidStreaming.swift; UtteranceSegmenter.swift | code* | 1 | P |
| B-20 | Parakeet EOU ignores the start time altogether | ParakeetEOUEngine.swift:104-137 | code* | 1 | P |
| B-21 | Matching test re-implements the rule; real code untested | SystemAudioSourceTests.swift:84 | code* | 2 | A1.2 |
| B-22 | Meeting transcript hears the whole system; two mics and two taps | MeetingSessionController.swift:196-199 | code* | 2 | N7 |
| B-23 | Fallback meeting path ignores the meetings mic choice | MeetingsModel.swift:482 | code* | 2 | A0 |
| B-24 | Browser fallback can capture the wrong app, defaults to Chrome | MeetingRuntime.swift:136-148 | code* | 2 | A10 |
| B-25 | Native app choice picks the first matching process | MeetingRuntime.swift:141-154 | code* | 2 | A11 |
| B-26 | Live picker and menu bar session can disagree | MenuBarModel.swift:221-248 | code | 2 | A14 |
| B-27 | Stale pending target | MeetingsModel.swift:290-294,376 | code | 1 | A13 |
| B-28 | "Mixed" lanes option still makes two lanes | LiveSupport.swift:40-45 | code* | 2 | suspect 4 |

### Meetings, detection and shell

| ID | Bug | Evidence | Status | Stage | Ref |
|---|---|---|---|---|---|
| B-29 | **Auto-stop never runs**; its setting does nothing; tests cover an unused path | MeetingRuntime.swift:17-21; MeetingsModel.swift:348-353 | code* | 1 | M0 |
| B-30 | Meeting stop ends captions it did not start and adopts their transcript | MeetingSessionController.swift:278-298 | code* | 1 | A1 |
| B-31 | "Stop captions" or Live Stop ends meeting transcription and loses its transcript ID | LiveView.swift:113; MenuBarContentView.swift:179-181; LiveSessionOrchestrator.swift:133-154 | code* | 1 | M1 |
| B-32 | Captions already running: meeting has no transcript, no error; button opens the wrong one | MeetingSessionController.swift:200-204 | code* | 1 | M1 |
| B-33 | Meetings always transcribe as English | MeetingSessionController.swift:196-199; Foundation.swift:121 | code* | 1 | M1 |
| B-34 | Meetings ignore translation settings | MeetingSessionController.swift:196-199 | code* | 1 | M1 |
| B-35 | Computer audio silent or unavailable is never shown | MeetingRuntime.swift:238-256 | code* | 1 | A5 |
| B-36 | Low disk and write failures never shown | MeetingRuntime.swift:254 | code* | 1 | V2 |
| B-37 | Device changes and capture notices missing in Meetings | MeetingsView.swift | code | 1 | M1 |
| B-38 | Menu bar cannot stop a meeting | MenuBarContentView.swift | code | 1 | M4 |
| B-39 | Recording indicator missing or stale for transcribe-only | LiveView.swift:54; ShellModel.swift:73 | code | 1 | M4 |
| B-40 | Headphone hint never shown | CaptureHints has no caller | code | 1 | M4 |
| B-41 | Home card text out of date | HomeView.swift:105 | code | 1 | M4 |
| B-42 | Three global shortcuts do nothing | ShortcutsModel.swift:8-23,146-149 | code | 1 | A9 |
| B-43 | Detection menu does not show the selected behaviour (keep or deliberately update `testMeetingPolicyMenusChangeSelection` and the `meetings.policy.<app>.<behavior>` identifiers) | MeetingsView.swift:135-167 | owner; code* (checkmark drawn as a button image) | 1 | owner |
| B-83 | Meeting rows say "system audio" even for an app tap, and a track of only zeros counts as captured | MeetingsModel.swift:28-44 | code | 1 (silent track), 2 (label) | audit capture 5 |

### Video

| ID | Bug | Evidence | Status | Stage | Ref |
|---|---|---|---|---|---|
| B-44 | **Video is never attached or shown** | MeetingFinalizer.swift:361-371 | code* | 1 | V1 |
| B-45 | Video failures silent; session still claims video | MeetingRuntime.swift:238-256; MeetingSessionController.swift:190-191 | code* | 1 | V2 |
| B-46 | Retina windows recorded at half resolution | ScreenCaptureVideoRecorder.swift:55-56 | code*; visual check | 1 | V3 |
| B-47 | Size fixed at start; resizes scaled into old frame | same, writer | code; S8 | 4 | V4 |
| B-48 | Stream stopping is never noticed | ScreenCaptureVideoRecorder.swift:66 | code* | 1 | V5 |
| B-49 | Window picked once, largest; ignores chosen browser; silent when none | ScreenCaptureVideoRecorder.swift:32-54 | code* | 1 (browser, message), 4 (choice) | V6, A12 |
| B-50 | Closed window gives no frames, unnoticed | | reported, S3 | 4 | V7 |
| B-51 | Movie has no audio | ScreenCaptureVideoRecorder.swift:65 | code* | 1 | V8 |
| B-52 | No time anchors, so sync cannot be rebuilt | RecordingSupport.swift manifest | code* | 1 | V8 |
| B-53 | Static ending may shorten the movie | writer | inferred, S7 | 1 | V9 |
| B-54 | Heavy pixel format; fixed bitrate; no keyframe or colour settings | ScreenCaptureVideoRecorder.swift:26,95-110 | code* | 4 | V10 |
| B-55 | Recovery keeps unplayable video | MeetingRecorder.swift:300-302 | code | 1 | V11 |
| B-56 | No video control where you record; browser calls cannot record video | PreferenceViews.swift:233-280 | code | 3 | V12 |
| B-57 | Permission prompt mid-call, which also delays captions | ScreenCaptureVideoRecorder.swift:43; MeetingRecorder.swift:111-118 | code | 1 | M2 |
| B-58 | Low disk stops audio but video keeps writing | MeetingRecorder.swift:233-249 | code | 1 | M2 |
| B-59 | Disk limits too small for video, size never shown | MeetingRecorder.swift:23-26 | code | 4 | M2 |

The current video recorder is, by its own comment, compile-checked only.

### Live transcript, notes and finalization

| ID | Bug | Evidence | Status | Stage | Ref |
|---|---|---|---|---|---|
| B-60 | **Crash strands notes, chat and slides** | MeetingSessionController.swift:182,308; MeetingRuntime.swift:87 | code* | 1 | M3 |
| B-61 | Running meeting listed as unopenable "Transcript only" | MeetingsModel.swift:28-30 | code | 1 | M6.4 |
| B-62 | Meeting draft shows as "Live captions" with no meeting link | LiveSessionOrchestrator.swift:86-92 | code* | 1 | M3 |
| B-63 | User title overwritten at stop or finalization | MeetingSessionController.swift:290-297; MeetingFinalizer.swift:374 | code* | 1 | M6.3 |
| B-64 | Meeting deleted while live reappears | MeetingFinalizer.swift:378-385 | code* | 1 | M6.3 |
| B-65 | Speaker renames ignored while live and not carried | TranscriptEditorModel.swift:524-525; MeetingFinalizer.swift:181 | code | 1 | M3 |
| B-66 | Bookmarks and highlights lost; can be added at time 0 while read-only | TranscriptEditorModel+Collections.swift:105-110 | code | 1 | M3 |
| B-67 | Typing during finalization can be stranded | WorkspaceModel.swift:117-136 | inferred race | 1 | M3 |
| B-68 | Draft can be reopened after finalization without redirect | MeetingsModel.swift:432 | code | 1 | M3 |
| B-69 | Errors moving notes are swallowed | MeetingFinalizer.swift:388-389 | code* | 1 | M3 |
| B-70 | Translate, re-transcribe and export enabled on an unfinished draft | TranscriptEditorView.swift:292-320 | code | 1 | M3 |
| B-71 | "No speech detected" shown as a meeting starts | TranscriptEditorView.swift:430-455 | code | 1 | M3 |
| B-72 | Live transcript does not follow new text | TranscriptListView.swift:60-63,90-100 | code* | 1 | M6.5 |
| B-73 | No final refresh after rapid lines | TranscriptEditorView.swift:409-427 | code | 1 | M3 |
| B-74 | Speaker names and title stale while open | TranscriptEditorModel+Transcribing.swift:134-185 | code | 1 | M6.5 |
| B-75 | Stale page can overwrite finished values | TranscriptEditorModel.swift:673-690 | code, not reproduced | 1 | M6.6 |
| B-76 | Checkpoint can overwrite a change made between read and save | LiveSessionOrchestrator.swift:630-642 | theoretical | 1 | M6.3 |
| B-77 | Notes, slides and bookmarks run on a later clock than the recording | MeetingSessionController.swift:187-211 | code* | 1 | M3 |
| B-78 | "Insert time" lags, can be empty while enabled | TranscriptEditorView.swift:64-72 | code | 1 | M3 |
| B-79 | "Slide changes here" silently does nothing early on | WorkspaceModel.swift:213-220 | code | 1 | M3 |
| B-80 | "You" is lost in live transcript, chat and transcribe-only meetings | LiveSessionOrchestrator.swift:413-416 | code* | 1 | M3 |
| B-81 | "Notes and chat" buttons silently do nothing without a transcript | MeetingsView.swift:299-304; EarmarkApp.swift:169-176 | code | 1 | M3 |
| B-82 | Leaving the page cancels a chat answer | WorkspaceModel.swift:86-91 | code | 5 | M3 |

Behaviour that is unknown rather than known to be wrong (overlay over full-screen calls, windows in your own screen share, file playability after a crash, model contention) is covered by spikes S2, S4 and S5.
