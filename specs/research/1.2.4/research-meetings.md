# Earmark 1.2.4: meetings (video, live companion, redesign)

Research date 2026-12-05. For the [1.2.4 plan](../../releases/1.2.4/plan.md). Nothing was recorded and no prompts were triggered. Companion to the [per-app audio research](research-per-app-audio.md). Where its proposals differ from the plan, the plan governs (for example, contract changes and phasing).

Tags: **[H]** SDK header/interface or Apple page · **[C]** read in Earmark code · **[R]** third-party report, not reproduced (page fetches are AI-summarised; re-read before quoting) · **[I]** my inference.

---

## 0. Headlines

1. **Meeting video today is recorded but never used.** No `.video` media asset is created, and video failures are silent. This is a repair, not a polish.
2. **Much of the "during the meeting" request already exists:** live notes, chat over the live transcript, file/slide attachments, caption overlay. The work is mainly surfacing it in one meeting screen, plus show/hide controls.
3. **Recommended video path:** `SCStream` + `AVAssetWriter`, video only, fragmented MOV; audio stays in CAF; mux after stop. Source chosen with the system picker, which reportedly needs **no Screen Recording grant**.
4. **Meeting live captions currently transcribe the whole system, not the meeting app** (cross-link to per-app audio).

---

## 1. Current code: what is wrong

### 1.1 `ScreenCaptureVideoRecorder.swift` and its plumbing [C]

| # | Problem | Evidence |
|---|---|---|
| V1 | **Video is never attached to the meeting.** `MeetingFinalizer.persist` builds only an `.audio` `MediaAsset` from mix, remote or mic. A grep of App, Features, Export and Persistence finds no consumer of the video track (the meetings list only labels the row "video") | `MeetingFinalizer.swift` ~363-370 |
| V2 | **Failures are silent.** `MeetingCaptureAdapter.handle` drops all `.recorder(...)` events through `default: break`. That includes `videoFailed` and a recorder halt (low disk, write error). The adapter is the only subscriber of `controller.events()` in the app, so neither reaches the user | `App/MeetingRuntime.swift` |
| V3 | **Wrong size.** Width/height come from `window.frame`, which is in points; `SCContentFilter.pointPixelScale` [H] is ignored, so Retina displays record at half linear resolution and shared text is soft | `start()` |
| V4 | Encoder size fixed at start; a resized window is scaled into the old frame (letterbox or distortion, spike) | `FrameWriter` |
| V5 | Stream created with `delegate: nil`: user stop (`-3817`), system stop (`-3821`, [H] `SCError.h`) or errors go unnoticed | |
| V6 | Window chosen once, largest on-screen one: may pick the wrong Zoom window; fails if minimised or on another Space; new share windows are not followed | |
| V7 | Closed window: stream keeps running with no frames [R] ([Cap #4240](https://github.com/CapSoftware/Cap/pull/4240)); nothing watches for it | |
| V8 | No audio in the movie, and no host-time anchor for video or audio in the manifest, so A/V sync cannot be reconstructed | |
| V9 | Only complete frames are appended. A static tail leaves the movie shorter than the meeting [I] | |
| V10 | BGRA capture (more memory and conversion than `420v`) [I]; fixed 1.5 Mbps regardless of size; no keyframe interval, colour properties or expected frame rate | |
| V11 | Recovery keeps any `video.mov` with size > 0, playable or not (`MeetingRecorder.finish`) | |
| V12 | Video is only a per-app policy switch (`MeetingPolicy.recordVideo`), set in Settings: no source, quality or mid-meeting control. The first-use Screen Recording prompt appears as the meeting starts | |
| V13 | The class comment itself says it is compile-checked only | |

### 1.2 Other meeting findings [C]
- `MeetingSessionController` starts the live transcript with `.micAndSystem` (whole system, diarize on), while the recorder taps the meeting app. So there are **two mic captures and two taps**, and music and notification sounds land in live captions and transcribe-only meetings. Fix with per-app capture and one capture fanned out to recorder and transcriber.
- Audio tracks are Int16 CAF (about 115 MB per hour per track at 16 kHz mono) [I from format].
- See `research-per-app-audio.md` N4: capture gaps shorten a lane's timeline. Video sync depends on fixing this first.

---

## 2. (1) Recording meeting video

### 2.1 Pipeline choice

| Option | For | Against | Verdict |
|---|---|---|---|
| **`SCStream` + `AVAssetWriter`** | Full control of fragments, size, bitrate, host timestamps, pause/restart, filter changes; audio can come from Earmark's taps | More code | **Choose** |
| `SCRecordingOutput` (macOS 15+) [H] | Little code; reports duration and size | H.264/MP4 by default; no fragment-interval setting in the header [H]; `mixesAudioWithMicrophone` is **macOS 27 only** [H]; audio must come from SCK (silent without the grant, below); a report of a malformed audio timescale that plays in QuickTime but is silent elsewhere ([macshot #448](https://github.com/sw33tLie/macshot/issues/448), it names the symptom, not this class) | Reject |
| `SCClipBufferingOutput`, `SCStream.isCapturing`, `microphoneEnabled` | | macOS 27 only [H] | Do not use |
| `AVCaptureScreenInput` / `CGWindowList` | | Legacy | Reject |

### 2.2 Permission and the system picker
- `SCContentSharingPicker` is macOS 14+ [H]; modes: single window, multiple windows, single application, multiple applications, single display; `excludedWindowIDs`, `excludedBundleIDs` [H]. No region mode.
- Apple DTS: since macOS 15 the "bypass the system private window picker" alert is avoided by using the picker, or by the `persistent-content-capture` entitlement ([forum 765103](https://developer.apple.com/forums/thread/765103)). The entitlement is Apple-granted, so not available to a self-signed app [I]. The thread does not say whether the picker removes the need for the TCC grant.
- [R] On macOS 26.5, picker-based **video recording worked with no Screen Recording grant** and no relaunch; **SCK system audio from the picked filter was all zeros** without it; a Core Audio process tap gave real audio ([OpenScreen #737](https://github.com/getopenscreen/openscreen/pull/737)). `SCScreenshotManager` on the picker filter did prompt. A pick did not survive app relaunch.
- Periodic re-authorisation for apps that capture without the picker: monthly since 15.0/15.1 ([TidBITS](https://tidbits.com/2024/08/19/apple-reduces-excessive-sequoia-permission-requests-shifts-to-monthly/)). Current 26/27 cadence not verified.

**This fits Earmark unusually well [I]:** audio already comes from taps, so a manually started video needs only the picker.
**Trade-off to state:** automatic recording (no user click) cannot use a saved pick, so "record video automatically" needs the Screen Recording grant, window selection via `SCShareableContent`, and the periodic alert. Recommend: manual video = picker, no grant; automatic video = off by default, with that cost stated next to the switch.

Existing `CGPreflightScreenCaptureAccess` gating must not block the picker path [I].

### 2.3 What to record

| Source | How | Offer? |
|---|---|---|
| Meeting window / chosen window | picker single window (`desktopIndependentWindow`) | Yes, default |
| Whole app (follows new share windows) | picker single application (display filter including the app) | Yes: "All of Zoom's windows". Whether new windows join automatically, and behaviour across displays, is a spike. Output is display-shaped |
| Whole display | picker single display, Earmark excluded | Yes, with a privacy warning |
| Region | needs own selection overlay + `sourceRect` [H], and a display filter (needs the grant) [I] | Reject for 1.2.4 |
| Camera / webcam overlay | new capture pipeline and permission | Out of scope |

### 2.4 Following the window
- Minimised: stream pauses and resumes on restore ([WWDC22 10155](https://developer.apple.com/videos/play/wwdc2022/10155/); [videorc #1211](https://github.com/TheOrcDev/videorc/pull/1211) [R]). Show "Video paused: window minimised".
- Off screen reports the same for minimised and other Space ([oh-my-openagent #10038](https://github.com/code-yeongyu/oh-my-openagent/pull/10038) [R]); other-Space and full-screen behaviour must be tested.
- Resize: ScreenCaptureKit scales into the configured output (WWDC22). Use a **fixed canvas** with `scalesToFit` and `preservesAspectRatio` [H], so the writer never changes size. `SCStreamFrameInfo` contentRect/contentScale [H] describe the live content.
- Closed window or new share window: poll window existence; offer "Choose window again" using `presentPickerForStream` [H] / `updateContentFilter` [H] without ending the file. Zoom rearranges its windows when sharing starts ([Zoom community](https://community.zoom.com/t5/Zoom-Meetings/Zoom-Windows-Behaviors/m-p/198226) [R], weak). Teams behaviour: not found.
- Never auto-switch to a different window without telling the user.
- `includeChildWindows` (14.2+) [H] for popovers and sheets; effect to test.

### 2.5 Container, audio, sync, crash safety
**Recommended [I]:**
1. During the meeting: `video-001.mov` (HEVC, video only, `movieFragmentInterval` 5-10 s). Audio keeps going to mic/remote CAF as now. A video fault can never cost audio.
2. Manifest records, per video segment, the host time of its first frame, and per audio track the host time of sample 0. SCK sample timestamps and tap host times share the host clock [I, spike].
3. At finalize: passthrough the video, add an AAC mix aligned by those offsets, write the playable movie, register a **`.video` `MediaAsset`** so the editor's player shows it. Keep separate audio tracks as a setting. Delete the intermediate only after the output verifies.
4. Set the audio writer timescale to the sample rate (the macshot lesson).
5. Mid-meeting video off/on = new segment; stitched with gaps at finalize (a black or held frame so timeline equals audio).
6. Recovery: open the file with `AVURLAsset` and check duration, not just size.

Rejected: live muxing of audio and video into one writer (inputs stall each other, one failure loses both); audio only inside the movie.

Fragment caveat: most developers recommend `movieFragmentInterval`; one recorder dropped it after real `-11800` failures and moved to 30 s part files ([easycut #8](https://github.com/contenjoo/easycut/pull/8) [R]). `kill -9` spike decides; segment files are the fallback.

### 2.6 Codec, presets, size
HEVC hardware encode (Apple silicon only app), `420v`. Size: **Mbps x 450 = MB per hour**. Presets are estimates [I]; screen content that is mostly static usually lands below the target.

| Preset | Canvas | fps | Video target | Video MB/h (ceiling) |
|---|---|---|---|---|
| Small | 1280x720 | 8 | 0.8 Mbps | ~360 |
| Standard (default) | 1920x1080 | 15 | 1.8 Mbps | ~810 |
| Sharp | native up to 2560x1440 | 30 | 4 Mbps | ~1800 |

Add about 45-70 MB/h for AAC in the final movie, plus the CAF tracks until finalized. Show "about N GB per hour, M GB free" in the setup card; reuse the existing free-space thresholds (1 GB to start, 200 MB to halt [C]), which are small for video: scale by preset.

### 2.7 Thermal and memory [I]
Encoding runs on the media engine, so CPU cost should be low; the memory cost is the `queueDepth` surface pool (about 3 MB per 1080p `420v` frame). The real load is ASR for two lanes plus diarization plus any language model. On 8 GB: default to Small/Standard, cap `queueDepth` around 5, degrade video fps before touching audio, and react to `ProcessInfo.thermalState`. No measurements found; spike.

### 2.8 Keeping Earmark out of the video and out of screen shares
- Window/app capture of the meeting app does not include Earmark's windows by construction [I]. Display capture: exclude via `excludingApplications` / `exceptingWindows` or picker `excludedWindowIDs` [H].
- The user's **own screen share** in Zoom is a separate capture Earmark does not control. Reports on `NSWindow.sharingType = .none` conflict: ignored by ScreenCaptureKit on 15+ ([tauri #14200](https://github.com/tauri-apps/tauri/issues/14200)) versus still effective for one's own panel on 26.6/27 ([warble #133](https://github.com/LorcanChinnock/warble/issues/133)). **Notes and chat visible to participants is a real privacy risk.** Spike; never promise "invisible".

---

## 3. (2) Notes, slides and chat during a meeting

### 3.1 What exists [C]
| Feature | State |
|---|---|
| Notes during a meeting | Exists (workspace on the live draft; Markdown; `moveWorkspace` hands over to the final transcript) |
| Chat during a meeting | Exists ("Ask about the meeting so far"), reached via "Notes and chat" |
| Attach PDF/images as slides, page them, "Slide changes here" | Exists (SCR-020); no `isLive` gating seen in Files |
| Summarise | **Blocked while live by design** |
| Captions overlay | Meetings use the same `LiveSessionOrchestrator` the overlay follows (`App/AppEnvironment.swift`), and overlay-enabled defaults to true, so captions should already appear. Missing: an obvious per-meeting show/hide (confirm by running) |
| Bookmarks | Exists |

### 3.2 Foundation Models
- Window 8192 (26.4+) or 4096; no Sinhala (CLAUDE.md). `contextTokens` returns 4096 when built with Swift 6.3 [C]. Releases are built locally per the CLAUDE.md recipe, normally with Xcode 27 / Swift 6.4, so shipped chat gets the real `contextSize`; only CI's Swift 6.3 build and test runs fall back to 4096 [I]. `release.sh` was not checked for an Xcode version pin, so confirm which toolchain builds the release.
- APIs: `prewarm(promptPrefix:)` 26.0; `isResponding` 26.0; `GenerationError.rateLimited` and `.concurrentRequests` exist in the 26.5 interface; `tokenCount(for:)` 26.4 [H]. `LanguageModelSession.Error` is 27 [H].
- **`PrivateCloudComputeLanguageModel` (macOS 27) is cloud. The guardrail forbids it.**
- Apple's context-window note: [TN3193](https://developer.apple.com/documentation/technotes/tn3193-managing-the-on-device-foundation-model-s-context-window) (body not fetched).

### 3.3 Indexing, retrieval, latency
Current [C]: each question reloads saved segments (checkpoint every 3 s), cuts ~260-token windows, ranks with BM25 on stems plus `NLEmbedding` re-rank (up to 60, or 600 when nothing matches), packs to budget, computes sources itself.

Assessment [I]:
- No persistent index is needed: an hour is tens of chunks. Cache sealed chunks' embeddings in memory, since only the tail changes.
- Live answers lag by up to the checkpoint and omit partial lines. Acceptable; keep "answered up to 12:34".
- **Gap:** "what did I miss?", "last five minutes", "decisions so far" share no words with the transcript. Add (a) a time-window route that takes the most recent chunks verbatim and (b) optionally a rolling digest every few minutes using the existing bounded digest schema. (b) is new work and costs inference during ASR, so run it only on demand or on 16 GB+.
- Quick actions: "Catch me up", "Decisions so far", "Action items so far", "Define that term".
- 4096 budget leaves about 2,000 tokens of excerpts (reserve 1,600 plus history and question): roughly 7-9 chunks.
- Call `prewarm` when the chat panel opens; allow one generation at a time and queue.

### 3.4 Contention on 8 GB
No measurement of Foundation Models running with live ASR was found. Rules [I]: ASR has priority; no background generation on 8 GB; cancel chat generation if the caption pipeline falls behind (drop metrics exist [C]); never start finalization or auto-summary during a new capture. Spike S5.

### 3.5 Slides
| Option | Scope | Recommendation |
|---|---|---|
| Attach PDF/images during the meeting | exists | Surface it: drag onto the meeting screen |
| "Capture slide" button: save the current frame of the running video stream | small, new | **Include**; works only while video (or a preview stream) runs; no extra permission [I] (do not use `SCScreenshotManager`, which reportedly prompts with picker filters) |
| Automatic slide detection from the shared screen: frame-change gating, Vision feature-print distance, OCR, images folder + `SlideLink` | **new scope** | Best done **after** the meeting from the recorded video; droppable |
| Slides without video | needs its own capture and source pick | Defer |
| PowerPoint/Keynote import | beyond SCR-020 (PDF and images only) | Out; tell users to export PDF |

---

## 4. (3) Products and HIG

### 4.1 Products
| Product | In-meeting pattern | Source |
|---|---|---|
| Granola | Notepad is the main surface; transcript hidden behind a waveform button by the "Ask anything" bar; user vs others colour-coded; no bot | [docs](https://docs.granola.ai/help-center/taking-notes/transcription), [teardown](https://aiuxplayground.com/teardowns/granola/meeting-notes) [R] |
| Zoom | Side panel for asking about the meeting in progress; late joiners catch up | [USC guide](https://itservices.usc.edu/2026/03/31/zoom-ai-companion-2-0-new-features-to-enhance-your-meetings-classes/) [R] |
| Otter | Bot joins; captures shared slides into notes (paid) | [otter.ai](https://otter.ai/zoom) [R] |
| Apple Notes | Record inside a note; live transcript viewable, searchable, copyable while editing | [Apple support](https://support.apple.com/guide/notes/record-and-transcribe-audio-apdb5106e334/4.12/mac/26) |
| Teams Copilot pane, MacWhisper meeting window, Voice Memos, Freeform | **not found / not researched** | |

Lesson [I]: notes first, transcript and chat on demand, one-click "catch me up", no bot.

### 4.2 Apple guidance (quoted from the HIG data feed)
- [Materials](https://developer.apple.com/design/human-interface-guidelines/materials): "Don't use Liquid Glass in the content layer." "Use Liquid Glass effects sparingly." Clear variant only over visually rich backgrounds.
- [Toolbars](https://developer.apple.com/design/human-interface-guidelines/toolbars): trailing edge holds inspector buttons and the primary action; "Only specify one primary action"; reduce toolbar backgrounds and tinting.
- [Panels](https://developer.apple.com/design/human-interface-guidelines/panels): "Prefer standard panels" over HUD; "avoid including controls that require typing text"; "When your app is inactive, hide all of its panels." **A companion floating over Zoom contradicts the last point** (and a quick-note field contradicts the second). Justify it as `CaptionPanel` already does (non-activating, floating, all Spaces) and record the deviation.
- [Privacy](https://developer.apple.com/design/human-interface-guidelines/privacy): ask only when the feature is used; one-button pre-alert screens.
- Recording indicators and consent: no specific HIG page found. macOS shows its own capture indicator; Earmark must still show its own state. Apple's call-recording consent behaviour: not researched.

### 4.3 Redesign recommendation [I]
Reuse the workspace (notes, chat, files, slide stage); do not build a second one.

1. **Meetings home:** "Available now" cards with the detected app icon; past meetings as a timeline with duration, speakers, and thumbnail when there is video.
2. **Ready card (before start, same controls in the menu bar):** four equal pickers: **Meeting audio** (app), **Microphone**, **Video** (Off / Meeting window / Choose...), **Captions** (on/off, language). Quality and size estimate under Video; live level meters; consent line that mentions video when it is on.
3. **In meeting (one screen):** notes in the centre; trailing inspector with Transcript / Chat / Slides; toolbar with timer and recording state, Captions toggle, Video menu (pause, change source), Bookmark, and **Stop** as the single prominent action.
4. **Companion panel** (when the main window is not front): timer, two levels, captions toggle, video state, bookmark, quick note, stop, "open". Standard small panel, draggable, remembers position.
5. **Menu bar:** same state and Stop.
6. **After:** processing progress, then video + transcript + notes + slide filmstrip with chapters from bookmarks.

Visual impact without breaking rules A1-A8: a calm two-lane "You / Them" waveform header, speaker colour identity carried into the transcript, video and slide filmstrip, large monospaced timer, restrained spring motion with Reduce Motion fallback, at most three glass layers (toolbar, sidebar/inspector chrome, companion), content on solid surfaces. Haptics only for drag/snap (owner preference). Every control gets an accessibility identifier; Reduce Transparency and Increase Contrast must work on the panel.

State must be unmistakable: **audio recording**, **video recording**, **transcribing only**, **video paused/failed** are four different visible states, never colour alone.

---

## 5. Recommended architecture

- `MeetingVideoRecording` grows into: start(source filter, preset), pause, changeSource, stop, **event stream** (started, paused, windowLost, failed, bytesWritten).
- A picker coordinator (main actor) owns `SCContentSharingPicker` and the live `SCContentFilter` (not persistable).
- Manifest: video segments with host-time offsets; audio anchors. Finalizer: mux step + `.video` asset. Recovery: same step after a crash.
- Surface every recorder event in the UI (fix V2 first).
- One capture per source, fanned out to recorder and transcriber.
- Contract changes: see the [plan](../../releases/1.2.4/plan.md), SCR-022 and SCR-023, which supersede the proposals made during research.

### Rejected
| Alternative | Why |
|---|---|
| `SCRecordingOutput` as the writer | 2.1 |
| SCK for audio too | needs the grant; two audio paths |
| Grant-based window list as the only picker | worse permission story; periodic alert |
| Record whole display by default | privacy; captures Earmark and notifications |
| Region capture, webcam, bot participant | out of scope |
| A new separate meeting workspace | duplicates notes/chat/slides |
| Chat with a bundled larger local model | memory next to ASR; new model download and licence work |
| Always-on rolling summary | contention |

### Phasing and effort risk [I]
| Phase | Content | Size | Risk |
|---|---|---|---|
| 0 | Spikes S1-S4 | S | gates the design |
| 1 | Surface events (V2), single capture fan-out, per-app live lanes | M | touches live orchestrator |
| 2 | Video rewrite, mux, playback asset, picker | L | highest: hardware-only behaviour, CI cannot test |
| 3 | Meetings redesign, companion panel, captions/video controls | L | visual review loops, UI tests, SwiftUI toolbar traps in CLAUDE.md |
| 4 | Chat time-window route and quick actions | S-M | answer quality; eval gate |
| 5 | Capture-slide button; post-meeting auto slides | S + M (droppable) | detection quality |

**Overall: this is a minor-release sized scope inside a patch number.** With per-app audio it is the largest change since 1.2.0; suggest the owner accepts staged internal milestones, with phase 5 and automatic video as the first cuts. (1.3.0 is already reserved.)

Other risks: picker behaviour differs between 26 and 27; Swift 6.3 and 6.4 differences (picker configuration is `NS_REFINED_FOR_SWIFT` and Sendable diagnostics vary); disk filling; consent law for video of other people (MTG-AC-11 notice must cover video); finalize time and disk doubling during mux; UI tests need a scripted video recorder.

---

## 6. Spikes (owner-approved; signed test app; macOS 26.x and 27, one 8 GB machine)

| ID | Question | Experiment / pass |
|---|---|---|
| S1 | Picker with no grant | Fresh TCC; window, app and display picks; record 60 s; note prompts, purple indicator, whether the filter survives stream restart, filter change mid-stream |
| S2 | Crash safety | `kill -9` at 7 s, 65 s, 30 min on fragmented HEVC MOV; open in QuickTime, AVFoundation and ffmpeg; compare segment files; same for `SCRecordingOutput` MP4 to confirm the rejection |
| S3 | Window behaviour | Zoom, Teams, Chrome/Safari Meet: start/stop screen share, minimise, full screen, other Space, move display, close. Which filter mode keeps content? |
| S4 | Own screen share | Companion and caption panels with and without `sharingType = .none`, while the user shares their display in Zoom/Teams and in an SCK capture |
| S5 | Contention | 8 GB: two-lane live ASR + diarization + video, then ask chat repeatedly; caption latency, dropped chunks, answer time, memory pressure |
| S6 | Thermal and size | 60 min per preset with static slides and with video playback; MB/h, thermal state, CPU, battery |
| S7 | A/V sync | Clap/flash test over 60 min through mux; drift under 100 ms; includes a mid-meeting video pause and an audio route change |
| S8 | Retina and canvas | Legibility of 11 pt shared text per preset; resize and aspect handling |
| S9 | Chat quality | Add live-meeting cases ("what did I miss", "decisions so far") to the AccuracyEval gate, 4096 and 8192 |

## 7. Not established
Official statement that picker capture needs no TCC grant; 26/27 re-prompt cadence; Teams window behaviour; whether application filters adopt new windows; Foundation Models latency or contention figures; background rate limiting on macOS; Teams Copilot, MacWhisper, Voice Memos UX; HIG text on recording indicators.
