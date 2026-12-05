# Earmark 1.2.4: per-app audio capture, research and recommendation

Date of research: 2026-12-05. For the [1.2.4 plan](../../releases/1.2.4/plan.md); code references are to 1.2.3 (see the [capture audit](audit-capture.md)). No tap was created, nothing was recorded and no permission prompt was triggered.

This is the evidence record. Where its proposals differ from the plan or [SCR-022](../../changes/SCR-022-per-app-audio-sources.md), those govern.

Evidence tags used throughout:
- **[H]** verified in an SDK header or Apple doc page
- **[C]** verified by reading Earmark code
- **[L]** observed on a development Mac (macOS 27.2.1; read-only process listing or `swiftc -typecheck`)
- **[R]** reported by a third party (GitHub, forum, blog). Not reproduced here. Most are AI-summarised page fetches; re-read before quoting
- **[I]** my inference

Almost everything about runtime tap behaviour is [R] or [I]. Apple documents `bundleIDs` and `processRestoreEnabled` with one sentence each. Section 6 lists the spikes that settle them.

---

## 0. Headline findings

1. **The recommended base is a Core Audio process tap per capture lane**, aimed by process object IDs that Earmark resolves and keeps current itself. `bundleIDs` is a helper for exclusion and restart, not the targeting mechanism.
2. **Five suspected weak points** (section 1.1): 1 mostly confirmed (relaunch part uncertain), 2 confirmed and worse than stated, 3 confirmed in substance, 4 confirmed, 5 confirmed for Live and menu bar (Meetings has a source choice only through Detect meetings).
3. **New problems found in existing code**, beyond those five (section 1.2, N1-N7). The most urgent besides audio: the permission request may never prompt and may report "granted" when denied (N6). Two can corrupt audio: possible mic bleed into the app/system lane, and a wrong sample rate on Bluetooth call mode. One can desynchronise meeting tracks.
4. **Nothing tap-related needs macOS 27.** `CATapDescription.h` is identical in the 26.5 and 27.2 SDKs [L].

---

## 1. Gap analysis of the current code

### 1.1 The five suspects

| # | Suspect | Verdict | Evidence |
|---|---|---|---|
| 1 | Fixed process list misses late apps, new helpers, relaunch | **Confirmed** for new helpers and late apps. Relaunch: **uncertain** | [C] `ProcessTapBackend.makeDescription` snapshots object IDs once; nothing listens to the process list during capture; only the default-output listener rebuilds. [R] `processRestoreEnabled` reportedly defaults to on, which may already recover a relaunch on macOS 26+ ([SamWongML #12](https://github.com/SamWongML/macos-audio-recording/issues/12)) |
| 2 | Prefix matching misses helpers | **Confirmed, and it also over-captures** | [C] `HAL.processObjects` matches `id` or `id.` prefix. [L] Zoom: `us.zoom.xos` does not match `us.zoom.caphost` or Zoom's `com.apple.WebKit.GPU`. Safari: `BrowserSignature` targets `com.apple.WebKit` by prefix, which matches **every app's** WebKit.GPU (observed: separate ones for Zoom and for Mail) and does not match `com.apple.Safari` itself |
| 3 | Quiet per-app tap reported as permission failure | **Confirmed in substance** (it is a notice, not a recorded denial) | [C] `CaptureSession.trackSilence` raises `.silent` and `captureSilent("... check the audio recording permission")` after 3 s of exact zeros for any source. `LiveExtrasService.notice` shows "Check the microphone and System Audio Recording permissions". **In Meetings the user is told nothing:** the controller emits `.remoteAudioSilent`, but `MeetingCaptureAdapter.handle` (the app's only subscriber to `controller.events()`) drops it through `default: break`, and only logs `remoteAudioUnavailable` while the screen keeps showing the capture as running. A dead or denied app tap therefore goes unreported today. I found no caller of `PermissionsService.reportSilentDenial` outside Permissions |
| 4 | Contract allows only one app | **Confirmed** | [C] `CaptureSource` = `.mic / .system / .app(bundleID:) / .micAndSystem`. No several apps, mic+app or exclude |
| 5 | No per-app choice in Live or menu bar; Meetings picks automatically | **Confirmed** (per `SystemMeetingSources.bundleID`) | [C] A chosen target exists only from Detect meetings (`MeetingCaptureTargets`) |

### 1.2 New problems (beyond the five)

**N1. Possible mic bleed into the app/system lane. [C] + [R], inferred bug, spike E5.**
`createAggregateAndStart` adds the default output device as a sub-device. `AudioRenderSink.deliver` averages **every** buffer in the IOProc input list. If the default output device also has input streams (USB headset or interface, some virtual devices, possibly AirPods in call mode), the aggregate's input includes the physical input as well as the tap. The "app" or "Them" lane would then contain the user's own mic, with the app audio attenuated. A third-party recorder hit this and fixed it by reading only the tap's buffer, the last one in the aggregate ([pasrom #712](https://github.com/pasrom/meeting-transcriber/issues/712)).
Second consequence [I]: if the output is AirPods and the aggregate's sub-device brings input streams with it, starting capture may open them and switch the headset to call mode (HFP), so music drops to call quality with no call at all. If E5/E6 show this, it argues for a tap-only aggregate (E4) or a clock-only arrangement.

**N2. Sample rate read from the tap, not the aggregate. [C] + [R].**
The code uses `kAudioTapPropertyFormat`. Reports: that stays at 48 kHz while the aggregate follows an output device in HFP at 16 or 24 kHz, giving sped-up audio or no audio ([minutes #1268](https://github.com/silverstein/minutes/pull/1268), [wngmn #2](https://github.com/F-kItShipIt/wngmn/pull/2)). The A2DP to HFP switch does not change the default output device, so the existing listener never fires ([Biscotti #109](https://github.com/scosman/Biscotti/pull/109)).

**N3. A missing app turns into a Screen Recording permission error. [C].**
No matching process within 5 s throws `deviceUnavailable`; `SystemAudioController` then tries `ScreenCaptureKitBackend`; without Screen Recording permission that throws `permissionDenied(.screenRecording)`, which is what the user sees. Worse, the fallback calls `SCShareableContent`, which probably raises a Screen Recording prompt the user never asked for [I] (E8).

**N4. Gaps compress a lane's timeline. [C], effect [I].**
`startSeconds` is derived from the sample count. If the IOProc does not run (auto-start waiting, restart, rebuild) no time passes in that lane. `MeetingRecorder` pads from `startSeconds`, and aligns a late-starting track by host time only up to `maxStartAlignmentSeconds = 2`. A meeting app that starts producing audio later than that would be misaligned with the mic.

**N5. `kAudioAggregateDeviceTapAutoStartKey: true`. [C] + [H] + [R].**
Header: with it, `AudioDeviceStart` waits until a tapped process produces its first audio [H]. Reports: IOProc never called until then; other projects removed it ([FlyOnTheWall #294](https://github.com/nolanmak/FlyOnTheWall/pull/294), [rbs #121](https://github.com/salihcantekin/rbs/pull/121)). Together with N4 and the TCC prompt blocking start (up to 90 s reported, [SamWongML #1/#14](https://github.com/SamWongML/macos-audio-recording/issues/1)), start can appear hung.

---

**N6. The permission request may do nothing. [C] + [R], spike E8.**
`SystemPermissionProbe.probeAudioTap` creates and destroys a tap; it never builds an aggregate or starts IO, and returns `.granted` on `noErr` [C]. A report says permission is enforced at `AudioDeviceStart`, not at tap creation: creating a tap and reading its format both succeed without a grant ([SamWongML #1](https://github.com/SamWongML/macos-audio-recording/issues/1)) [R]. If so, Earmark's "grant System Audio Recording" action never shows the prompt and can report granted while denied [I]. Fix: the request must start a tap-backed aggregate, off the main thread, cancellable, allowing for the reported block of up to 90 s while the prompt is up.

---

**N7. The meeting live transcript is not per-app. [C].**
`MeetingSessionController` starts live transcription with `.micAndSystem` (a global tap plus a second mic capture) alongside the recorder's per-app tap. Music and notification sounds reach live captions and transcribe-only meetings. This is the main place where per-app capture is missing today. See `research-meetings.md` section 1.2.

---

## 2. (1) Core Audio process taps in depth

### 2.1 API surface and SDKs
- Tap create/destroy: macOS 14.2+ [H] `AudioHardwareTapping.h`.
- `CATapDescription.bundleIDs`, `processRestoreEnabled`: `API_AVAILABLE(macos(26.0))` in **both** the 26.5 SDK (Command Line Tools, `MacOSX26.5.sdk`) and the 27.2 SDK [H][L].
- Oldest 26.x toolchain: a header diff for Xcode 26.0 beta 1 lists `bundleIDs` as new in macOS 26.0 ([dotnet/macios wiki](https://github.com/dotnet/macios/wiki/CoreAudio-macOS-xcode26.0-b1)) [R], covering SDKs older than the 26.5 one checked here.
- A test file using `bundleIDs`, `isProcessRestoreEnabled`, `isExclusive`, `isMixdown`, `isMono`, `processes`, `muteBehavior`, `deviceUID` and the device-stream initialiser typechecks in Swift 6 mode against both SDKs at `-target arm64-apple-macos26.0` [L]. Swift names: `bundleIDs: [String]`, `isProcessRestoreEnabled: Bool`. Caveat: checked with the local Swift 6.4.2 compiler; Swift 6.3 on CI was not run.
- Apple doc pages add nothing beyond the header line ([bundleIDs](https://developer.apple.com/documentation/coreaudio/catapdescription/bundleids), [isProcessRestoreEnabled](https://developer.apple.com/documentation/coreaudio/catapdescription/isprocessrestoreenabled)).

### 2.2 Can a live tap's process list be changed?
Conflicting evidence. Do not rely on either answer.
- [H] `kAudioTapPropertyDescription`: "can be used to modify and set the description of an existing tap."
- [R] [catap](https://github.com/sbetko/catap) (MIT): `set_processes` works mid-capture, **only** on inclusive process-list taps; it rejects bundle-ID and exclusion taps. Changing mono/mixdown/device mid-capture fails.
- [R] [Biscotti #126](https://github.com/scosman/Biscotti/pull/126): "a running tap rejects a changed description ('!hog')". `'!hog'` is `kAudioDevicePermissionsError` [H], so this may be a permission or signing effect, or specific to exclusion taps [I].
- [R] [ttaccessible #50](https://github.com/math65/ttaccessible/pull/50): the write makes coreaudiod run a TCC check synchronously; if a prompt is needed, **audio stops for all clients** until answered. Their guard: rewrite only after non-zero audio has arrived, otherwise rebuild.
- [R] Others advise reading the description back, since a set can return `noErr` and do nothing.

**Design consequence:** try an in-place update only for inclusive object-ID taps and only after non-zero audio has been seen; read back; on any failure or mismatch rebuild tap + aggregate. Make-before-break (new tap and aggregate running before the old one stops) hides the gap [I]. Spike E1.

### 2.3 `bundleIDs` and `processRestoreEnabled`
Header [H]: bundle IDs of processes "to tap or exclude"; restore "should save tapped processes by bundle ID when they exit, and restore them to the tap when they start up again".

Reported behaviour:
- **Exact match, no prefix, no helpers.** `["com.google.Chrome"]` gave zero callbacks while Chrome played; `["com.google.Chrome.helper"]` captured ([SamWongML #12](https://github.com/SamWongML/macos-audio-recording/issues/12)). So helpers with different IDs must each be listed.
- **WebKit not reachable.** `["com.apple.Safari"]` and `["com.apple.WebKit.GPU"]` captured nothing; aiming at the process object ID worked (same source). [core-eq #47](https://github.com/andreypudov/core-eq/pull/47): excluding Safari's or the helper's bundle ID left Safari audible in the tap (tested on macOS 27), while excluding other apps by bundle ID worked, running or not.
- **Exclusion works for ordinary apps and daemons** on 26.6.2, including processes that start later ([Biscotti #126](https://github.com/scosman/Biscotti/pull/126)).
- **Apps not yet running:** a tap can be built before the target exists and picked up Chrome from cold ([SamWongML #12](https://github.com/SamWongML/macos-audio-recording/issues/12)).
- **Restore:** reportedly defaults to **true**, picks up a relaunch within about 1 s, also for object-ID taps; with it off, the tap stays at zeros after relaunch (same source). Whether "save by bundle ID" restores a WebKit XPC helper correctly (and not another app's) is unknown; spike E3.
- Unknown: whether `processes` and `bundleIDs` combine in one description (union, override or error). Spike E2.

### 2.4 Exclude mode
[H] `initStereoGlobalTapButExcludeProcesses`, `initMonoGlobalTapButExcludeProcesses`, property `exclusive`. With `bundleIDs`, exclusion is the best use of the new API: set `exclusive` and list IDs. Always exclude Earmark itself (as today). It cannot exclude one browser built on WebKit [R]. A global tap also hears VoiceOver, Siri, alerts ([minutes #1268](https://github.com/silverstein/minutes/pull/1268); alert sounds come from `systemsoundserverd`, so excluding `systemsoundserverd` drops them, [Biscotti #126](https://github.com/scosman/Biscotti/pull/126)).

### 2.5 Mono versus stereo
[H] `initMonoMixdownOfProcesses` / stereo equivalents. Earmark averages to mono anyway, so use **mono mixdown**: half the data, one known layout [I]. Format is Float32 and can exceed 1.0 ([SamWongML #12](https://github.com/SamWongML/macos-audio-recording/issues/12)); make sure the 16-bit writer clips safely.

### 2.6 Several taps in one aggregate versus one mixdown
- The aggregate takes an **array** of sub-taps [H] `kAudioAggregateDeviceTapListKey`; no documented limit.
- [R] catap `record_multitrack` records each app to its own sample-synchronised track through one aggregate; all-or-nothing on failure.
- Trade-off [I]: per-app lanes multiply ASR work, add lane UI and change the meeting recorder's two-track assumption. **Ship one mixdown of the selected apps** (one "Them" lane, speakers separated by diarization). Keep the resolver able to emit several groups so per-app lanes can come later.

### 2.7 Aggregate composition, drift, output-device changes
- Drift: `kAudioSubTapDriftCompensationKey` per sub-tap [H] (already set).
- Tap-only private aggregate (no sub-device) versus output device as main sub-device: **reports conflict**. Tap-only is used successfully by some ([minutes #1268](https://github.com/silverstein/minutes/pull/1268)); others say it gives silent zeros. Tap-only would remove N1 and the coupling to the output device. Spike E4. If a sub-device is required, read **only the tap's buffers**, never average all.
- Output change: [R] callbacks continue but every sample is exactly zero until the tap is rebuilt ([hex #2642](https://github.com/anomalyco/hex/pull/2642)).
- Sample rate: take `kAudioDevicePropertyNominalSampleRate` of the **aggregate** after start; listen for rate and stream-format changes on the aggregate and the output device (N2).
- Long-session failure: taps can go all-zero after minutes; only destroying **both** tap and aggregate recovers ([Apple forum 825780](https://developer.apple.com/forums/thread/825780), no Apple reply). Also callbacks stopping on Bluetooth with no device change ([Vinutes #51](https://github.com/miou1107/Vinutes/pull/51)).
- [R] An app may render to a non-default device (Teams did) while the aggregate is anchored to the default ([pasrom #712](https://github.com/pasrom/meeting-transcriber/issues/712), root cause there was N1-like). `kAudioProcessPropertyDevices` (output scope) [H] tells which device each process uses; log it.
- Also handle `kAudioHardwarePropertyServiceRestarted` [H]: coreaudiod restart invalidates tap, aggregate and listeners. Not handled today [C].
- macOS 26.0 bugs fixed by Apple (FaceTime/Phone capture failing, secondary-device rate mismatch in 26.1; others in 26.x) ([Rogue Amoeba](https://weblog.rogueamoeba.com/2025/11/04/macos-26-tahoe-includes-important-audio-related-bug-fixes/)). Rogue Amoeba also notes a 26 sample-rate-change corruption bug they work around ([release notes](https://rogueamoeba.com/audiohijack/releasenotes.php)). **Consider recommending 26.1+ in troubleshooting text.**

### 2.8 Silence versus TCC denial
- [R] Permission is "System Audio Recording Only" (`kTCCServiceAudioCapture`), key `NSAudioCaptureUsageDescription` (Earmark has it [C]). No public status API. Denied: calls return `noErr`, IOProc gets zeros at normal rate. Enforced at `AudioDeviceStart`, not at tap creation (creating a tap and reading its format succeed without a grant). A running tap does not pick up a later change; after a grant, rebuild the tap, no relaunch needed ([SamWongML #1](https://github.com/SamWongML/macos-audio-recording/issues/1), [AudioCap](https://github.com/insidegui/AudioCap)). This contradicts the assumption in `SystemPermissionProbe` that creation prompts and "fails once denied" [C]: see N6.
- Earmark already calls private `TCCAccessPreflight` with graceful fallback [C].
- A running app can legitimately deliver exact zeros: paused, muted in-app, call with nobody speaking, tab muted [I].

**Proposed state model [I]:**

| State | Condition | What the UI says |
|---|---|---|
| Waiting for app | no matching process object | "Waiting for Zoom to open" |
| App quiet | processes exist, none `isRunningOutput` | "Zoom is quiet" (neutral, no warning) |
| Receiving | non-zero samples | meter |
| Suspect | a tapped process has `isRunningOutput=1` and the tap is exact zero for about 10 s | rebuild tap + aggregate once (cooldown 30 s) |
| Permission | `TCCAccessPreflight` says denied; or Suspect persists after rebuild and no audio was ever received | permission recovery action; word it as "may be" in the second case |
| Stalled | no IOProc callbacks for N s while running | rebuild |

`isRunningOutput` only means IO is running, not that it is audible, so it can never prove denial on its own. The 3 s rule stays for the microphone.

### 2.9 Mute, volume, Bluetooth, voice processing
- `muteBehavior` [H]: keep `.unmuted`. Never `.muted` (a crash or bug would leave the app silent).
- [H] `kAudioHardwarePropertyProcessIsAudible` is about the **calling** process, not others.
- [R] The tap reads before output mute: audio was captured with output muted ([minutes #1268](https://github.com/silverstein/minutes/pull/1268)). Effect of system volume level and per-app volume utilities (SoundSource) on tap level: untested, E10.
- In-app mute of remote audio or a muted tab: the app renders silence, so nothing to capture [I].
- Bluetooth HFP: see N2. Using the built-in mic keeps AirPods in A2DP (Granola recommends this, [help](https://docs.granola.ai/help-center/troubleshooting/transcription-issues)); a useful hint in the UI.
- Voice processing: Apple documents that VPIO ducks "other audio" ([WWDC23 10235](https://developer.apple.com/videos/play/wwdc2023/10235/)). Earmark has an optional mic `voiceProcessing` setting [C]. Whether that lowers what a tap records, or how a meeting app's own VPIO output appears in a tap, **was not found**. Spike E9.
- Rogue Amoeba fixed "VoIP apps recording no audio when routed to a non-default output" in Audio Hijack 4.6.0 ([release notes](https://rogueamoeba.com/audiohijack/releasenotes.php)); test that case.

### 2.10 macOS 27-only items (do not use unfenced)
[L] Not present in the 26.5 SDK's `SCStream.h`: `SCStream` `microphoneEnabled` and `isCapturing`; `SCClipBufferingOutput` add/remove. None is needed. No 27-only CoreAudio tap symbol was found (the unrelated, unused `kAudioDevicePropertySuggestedReferenceDevice` was also not found in 26.5). Behaviour fixes may differ between 26 and 27, so spikes must run on a real macOS 26 machine as well as 27.

---

## 3. (2) Mapping processes to the user-facing app

### 3.1 Process shapes observed [L]

| Audio process bundle ID | ppid | `NSRunningApplication` | Executable location | Responsible process (SPI) |
|---|---|---|---|---|
| `com.google.Chrome.helper` | Chrome | some PIDs yes, some none | inside `Google Chrome.app` | Google Chrome |
| `com.hnc.Discord.helper[.Renderer]` | Discord | some yes, some none | inside `Discord.app` | Discord |
| `us.zoom.caphost` | zoom.us | yes | inside `zoom.us.app` | zoom.us |
| `com.apple.WebKit.GPU` (one per host app) | 1 | "Zoom Graphics and Media", "Mail Graphics and Media"; not every instance has one | system cryptex | the host app (zoom.us, Mail) |
| `com.apple.avconferenced` | 1 | none | `/usr/libexec` | self |
| `com.apple.TelephonyUtilities` (callservicesd) | 1 | yes, prohibited policy, name "callservicesd" | system | self |

### 3.2 Per app

| App | Where audio likely comes from | How to map | Confidence |
|---|---|---|---|
| Safari (and Mail, any WKWebView) | `com.apple.WebKit.GPU`, one per host app | responsibility SPI; or localized name | process shape [L]; Safari itself not observed |
| Chrome | one audio service helper for all tabs ([SamWongML #12](https://github.com/SamWongML/macos-audio-recording/issues/12) [R]) | bundle path / ppid | high |
| Edge, Brave, Vivaldi, Opera, Arc | Chromium helpers, IDs not found in research | bundle path / ppid (no ID list needed) | [I] |
| Firefox | unknown | bundle path / ppid | [I] |
| Electron (Discord, Slack) | `<id>.helper*` | bundle path / ppid | Discord [L] |
| Teams (new) | main plus helpers, a "ModuleHost" process reported ([pasrom #712](https://github.com/pasrom/meeting-transcriber/issues/712)) | bundle path / ppid; log in spike | low |
| Zoom | `us.zoom.xos` main process [L]; webviews in WebKit.GPU | include whole group | medium |
| FaceTime and Phone calls | `avconferenced`; `callservicesd` for iPhone calls ([minutes #1268](https://github.com/silverstein/minutes/pull/1268) [R], not yet verified by them on real calls) | a built-in virtual entry "FaceTime and Phone" with both daemons | spike E7 |

### 3.3 Resolver order (recommended)
1. PID is a regular `NSRunningApplication` (activation policy regular): it is its own group.
2. **Bundle containment** (public): `proc_pidpath`, take the **outermost** `.app` in the path. Covers Chromium, Electron, Zoom helpers regardless of ID.
3. **ppid chain** (public) up to a regular app, stopping at launchd. Beware: command-line players launched from a terminal would map to the terminal; apply only when the path is inside the same bundle or the ID shares the vendor prefix.
4. **XPC services** (ppid 1): `responsibility_get_pid_responsible_for_pid` via `dlsym`, nil-checked.
5. Fallback if the symbol is missing: `NSRunningApplication.localizedName` of the helper ("<App> Graphics and Media"). Fragile: localized, and the stem is not always the app's `localizedName` ("Zoom" vs "zoom.us") [L]. 
6. Otherwise show as "Web content (shared)" or hide; never attribute by bundle-ID prefix.

Persist the choice as the **app's** bundle ID (stable), never PIDs or object IDs.

Listeners: `kAudioHardwarePropertyProcessObjectList` plus per-process `IsRunningOutput` [H] (`CoreAudioMeetingProbe.AudioListenerHub` already does this [C]; reuse the idea). Listing needs no permission ([L]). A process appears only once it connects to Core Audio, so the picker should merge **running regular apps** with **audio processes**, with "playing now" marked.

### 3.4 Private SPI risk
- Apple DTS: responsibility is tracked but has no public API; the only public surface is Endpoint Security's `responsible_audit_token` ([forum 731504](https://developer.apple.com/forums/thread/731504), [126816](https://developer.apple.com/forums/thread/126816)). ES needs a restricted entitlement and a system extension or root, so it is not usable for a self-signed app [I].
- Chromium declares and calls the symbol ([source](https://chromium.googlesource.com/chromium/src/+/cff8ad5/base/process/process_info_mac.cc)), which makes sudden removal less likely [I].
- Risk for Earmark [I]: no App Review (self-signed, not sandboxed, not notarized), so no policy rejection; the risk is only breakage in a future macOS. Resolve with `dlsym`, never link it, keep tiers 1-3 working without it, log when missing. Earmark already accepts the same pattern for TCC [C]. Worth stating in an ADR.
- No private API is needed for Chrome, Edge, Electron or Zoom; only WebKit-hosted audio (Safari and web views) depends on it.

---

## 4. (3) ScreenCaptureKit per-app audio as fallback

- Audio flags: `capturesAudio`, `excludesCurrentProcessAudio`, 48 kHz config; filtering by `SCRunningApplication` [H]. Apple: audio filtering is application-level, not per window ([WWDC22 10155](https://developer.apple.com/videos/play/wwdc2022/10155/)).
- **Permission cost:** Screen Recording, a much broader grant than System Audio Recording Only, with Sequoia-era periodic re-authorisation (monthly since 15.0/15.1: [MacRumors](https://www.macrumors.com/2024/10/07/apple-screen-recording-popup-update)). Current behaviour on 26 was not verified.
- **Helper coverage:** whether including Safari includes its WebKit.GPU audio, or a browser includes its audio service, **was not found**. Reports: Brave not captured by OBS app capture ([OBS forum](https://obsproject.com/forum/threads/obs-not-capturing-brave-browser-audio.194377/), a user's explanation); daemon-rendered calls (FaceTime) missed ([minutes #1268](https://github.com/silverstein/minutes/pull/1268)).
- **Lifecycle:** app capture reported to stop after the app restarts or after hours ([OBS forum](https://obsproject.com/forum/threads/capture-audio-from-a-single-application-stops-working-after-application-restart.165723/), [OBS forum](https://obsproject.com/forum/threads/mac-os-15-1-1-application-captures-stop-capturing-after-a-few-hours.182536)).
- Other limits [C]: needs a display; needs a video stream (2x2 workaround); host time taken at delivery, so alignment is worse than with taps; Earmark matches by the same prefix rule, so `com.apple.WebKit` would likely match no `SCRunningApplication` [I].

**Recommendation:** no automatic per-app fallback. Offer SCK only for whole-system audio, or per app only if tap **creation** fails with the app present and Screen Recording is **already** granted (`CGPreflightScreenCaptureAccess`). Never let "app not running" fall through to it (N3). Never silently widen app capture to system capture.

---

## 5. (4) How others do it

| Product | Presentation and method | Complaints / notes | Source quality |
|---|---|---|---|
| Audio Hijack | Block-based: Application, Input Device, System Audio sources; selector of apps. Own ARK engine on macOS 14.4+ (installer-free) | Fixes for VoIP apps recording nothing, OS bugs with FaceTime/Phone and Safari ([weblog](https://weblog.rogueamoeba.com/2025/11/04/macos-26-tahoe-includes-important-audio-related-bug-fixes/), [ARK](https://weblog.rogueamoeba.com/2024/04/05/our-new-installer-free-setup-comes-to-audio-hijack/)). Exact current picker UI **not found** | medium |
| Loopback | Virtual device with application sources added | User complaints **not found** | low |
| Piezo | Simple recorder with an app or device source (general knowledge, **not verified**) | not found | low |
| SoundSource | Per-app list, add app, "Special Sources" ([release notes](https://rogueamoeba.com/soundsource/releasenotes.php)): precedent for a "FaceTime and Phone" special entry | | medium |
| MacWhisper | Reviews say it records app/system audio and has beta call detection | Details **not found** | low |
| Granola | No per-app picker on Mac described: "microphone and system audio" ([help](https://docs.granola.ai/help-center/troubleshooting/transcription-issues)). Windows hears apps individually with exceptions | Permission confusion, missing side of conversation, Bluetooth quality | medium |
| OBS | "macOS Audio Capture" source with an application choice, ScreenCaptureKit-based | Stops after app restart; Brave silent; stops after hours (links above) | medium |
| AudioCap, audiotee, catap | Samples: PID to process object, tap, aggregate. audiotee: include/exclude PIDs; exits if a PID is not an audio process | audiotee: default output device only | high for API shape |

**Recurring user complaints to design against:** silent recording discovered afterwards; capture stops when the app restarts or the output changes; browsers record all tabs or nothing; FaceTime/phone silent; confusing permission names; music and notifications ending up in system-wide recordings.

**UI implications [I]:** a source menu with "Everything on this Mac", "Choose apps…" (icons, "playing now" first, running apps, remembered apps shown greyed when not running), optional "Include my microphone", and "Everything except…" as an advanced choice. Show a live level per lane **before and during** capture. Say plainly that a browser means all its tabs. Meetings: show the auto-picked app as an editable chip.

### Licences
Earmark is **MIT** (`LICENSE`) [C].
- audiotee: MIT, (c) 2025 Nick Payne ([repo](https://github.com/makeusabrew/audiotee)). Borrowable with notice.
- catap: MIT per its page ([repo](https://github.com/sbetko/catap)). Python; ideas only.
- AudioCap: reported BSD-2-Clause ([repo](https://github.com/insidegui/AudioCap)); open the LICENSE file before copying; keep the notice.
- OBS: GPL-2.0-or-later. **Do not copy** into an MIT app; it would impose GPL on the combined work.
- All other repos cited: licence not checked; use as bug reports only.
No code needs borrowing for this design.

---

## 6. (5) Recommended architecture

### 6.1 Shape
In `AudioCapture` (contracts in `AppCore` via **SCR-022**):

1. **AudioAppDirectory**: observes process objects and running apps; resolves helpers to apps (section 3.3); publishes `[AudioApp {bundleID, name, isRunning, isPlaying, processObjectIDs}]`. Pure resolver logic is unit-testable with fixtures.
2. **Selection model**: `.apps(Set<bundleID>)`, `.allExcept(Set<bundleID>)`, with the mic as a separate, optional lane. Keep decoding old `.app(bundleID:)` values. `AudioSourceTag` needs a matching change.
3. **TapSession** (one per lane): mono mixdown tap, private, unmuted, `processRestoreEnabled = true` explicitly; private aggregate (tap-only if E4 passes, else output sub-device and tap buffers only); **auto-start off**; rate from the aggregate.
4. **Membership reconciler**: on process-list change, debounce about 200-500 ms, recompute the set; if changed, in-place update when safe (2.2), else make-before-break rebuild. Empty set: stay in "waiting", do not fail.
5. **Exclude mode**: global exclusive tap with `bundleIDs` for ordinary apps plus object IDs for what bundle IDs miss (pending E2), Earmark always excluded.
6. **Health monitor**: state table in 2.8; watchdog on callbacks; listeners for default output, nominal rate, stream format, coreaudiod restart; rebuild both objects, rate-limited.
7. **Timeline**: fill gaps from IOProc host time so each lane stays on wall-clock time across waiting, rebuilds and stalls (fixes N4). This is required, not polish.
8. **Start behaviour**: non-blocking and cancellable; handle the first-run TCC prompt; ask permission from the picker before a meeting if possible.

Applies identically to Live, menu bar and Meetings because all go through `SystemAudioSource`.

Suggested order: (a) fix N1-N7, surface remote-audio events in Meetings, and fix silence wording (including a permission request that starts a tap-backed aggregate, N6), (b) directory and resolver, (c) reconciler, (d) SCR-022 and UI, (e) exclude mode and FaceTime entry (droppable).

### 6.2 Alternatives rejected

| Alternative | Why not |
|---|---|
| Rely on `bundleIDs` alone | Exact match only; misses WebKit; helper ID list would need maintenance [R] |
| Keep prefix matching | Misses helpers and over-captures other apps' web views [C][L] |
| ScreenCaptureKit as primary | Screen Recording permission, unclear helper coverage, misses call daemons, lifecycle reports |
| One lane/tap per app in 1.2.4 | ASR cost, UI and recorder changes; no request for it |
| Always rebuild on change | Simpler, but audible gaps in the transcript each time a browser spawns a helper; keep as the fallback |
| Always in-place update | Conflicting reports, possible coreaudiod stall |
| Virtual audio driver (BlackHole style) | Installer, admin rights, changes the user's audio routing, no per-app without more routing |
| Global tap then separate apps afterwards | Not possible from a mixdown |
| Endpoint Security for responsibility | Restricted entitlement, disproportionate |

### 6.3 Hardware spikes (needed before committing)

**Harness:** a small separate signed app bundle (stable self-signed identity, own bundle ID, `NSAudioCaptureUsageDescription`), launched with `open` (a terminal-launched tool inherits the terminal's permission and can read zeros [R]). Per 1 s log: callback count, input buffer count and channels, peak per buffer, tap format rate, aggregate nominal rate, every OSStatus, process list with bundle ID and running flags. Use known test tones where possible. Run on **macOS 26.x and 27**. These record audio, so the owner runs or approves them.

| ID | Question | Experiment | Pass / decision |
|---|---|---|---|
| E1 | In-place update vs rebuild | Tone app A playing into an object-ID tap; set description adding B; read back; measure gap. Repeat for exclusive tap, `bundleIDs` tap, before any non-zero audio, and with permission revoked | which tap types update, gap in ms, any `'!hog'` or stall |
| E2 | `processes` + `bundleIDs` together | Description with A as object and B as bundle ID; play each alone, include and exclude modes | union, override or error |
| E3 | `bundleIDs` and restore | (a) `["com.google.Chrome.helper"]` with Chrome closed, then cold launch. (b) `["com.google.Chrome"]`. (c) quit and relaunch with restore on/off, object-ID tap. (d) kill a WebKit.GPU of Safari while Mail's runs, see which gets restored | coverage rules; whether restore needs help |
| E4 | Tap-only aggregate | No sub-device vs output sub-device: speakers, USB headset, AirPods, HDMI; switch default output mid-capture | whether tap-only works and survives switches |
| E5 | Mic bleed and route (N1) | Current layout with a USB headset (in+out) as default output; no app audio; speak | buffer count; whether the mic appears in the tap lane. Also: does starting the current aggregate with AirPods as output switch the route to HFP? |
| E6 | Bluetooth call mode (N2) | AirPods output, capturing; open AirPods mic (A2DP to HFP) and back | tap rate vs aggregate rate, pitch, zeros, which listener fires; whether merely starting capture triggers HFP |
| E7 | Daemon calls and meeting apps | FaceTime audio, iPhone call on Mac, Zoom, Teams, Safari Meet, Chrome Meet; also a non-default output device chosen inside the app | which process objects carry audio |
| E8 | Permission behaviour | **Pass/fail first (N6):** does create-and-destroy of a tap, with no start, prompt or fail when ungranted or denied? Does the ScreenCaptureKit fallback prompt for Screen Recording when the target app is closed (N3)? Fresh TCC state: which call prompts, does it block, what is delivered while denied, preflight values, grant without relaunch | state table in 2.8 |
| E9 | Voice processing | Tap level for a tone with Earmark's mic VPIO on and off, and while a call app uses VPIO | level change or none |
| E10 | Quiet cases and volume | Paused app, muted tab, output muted, volume 10 percent: callbacks, exact zeros, `isRunningOutput` | silence thresholds |
| E11 | Waiting and timeline | Auto-start off, empty or silent process set: is the IOProc called? | whether gap filling is needed continuously |
| E12 | Long run | 90 min with app silences, sleep/wake, `killall coreaudiod` | stalls, zero periods, recovery |
| E13 | Several sub-taps (future) | Two taps in one aggregate | buffer order, sync, CPU |
| E14 | Resolver | List processes with Safari, Edge, Arc, Brave, Firefox, Teams, Slack each playing (listing only, no recording) | mapping table complete |

E14 needs no permission and can be done first.

### 6.4 Risks

| Risk | Impact | Mitigation |
|---|---|---|
| Silent recording not noticed | worst case for users | live per-lane meter, health states, post-capture "no audio from X" warning |
| Undocumented 26 behaviour changes in point releases | breakage | keep object-ID targeting as core; spikes on 26 and 27 |
| Taps go zero after long sessions (Apple bug) | lost audio | watchdog and rebuild; detection can never be certain |
| In-place update stalls system audio | severe | guard (2.2), off-main with timeout, rebuild fallback |
| Responsibility SPI removed | Safari/webview attribution lost | public tiers, localized-name fallback, "shared web content" entry |
| User thinks one tab is recorded, gets all | privacy surprise | explicit wording |
| FaceTime path never verifiable | feature claim wrong | ship the special entry only if E7 passes |
| `SystemAudioRecording` re-prompt on re-signing | friction | stable signing identity already used |
| Frozen contract change ripples (persisted presets, meeting policies) | regressions | SCR-022 with decoding tests |
| CI has no audio hardware | untested paths | pure logic for resolver, reconciler, health machine; scripted backend |
| Consent: recording call audio | legal | existing meeting consent notice applies to per-app too |

### 6.5 Not established by this research
Exact Audio Hijack / Loopback / Piezo / MacWhisper picker behaviour; Edge and Arc helper bundle IDs; Teams process layout; SCK coverage of XPC helpers; voice-processing effect on taps; any documented limit on sub-taps; Screen Recording re-prompt cadence on 26; any Apple statement on the zero-buffer bugs.
