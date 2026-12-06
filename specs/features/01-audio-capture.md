# 01 — Audio Capture (AUD)

Status: updated to what is built in 1.2.4 (2026-12-05). Nothing of the 1.2.4 changes has been tried on hardware. Owner: AudioCapture package. Sources: `specs/research/capture-meetings.md`, brief §5.10, [1.2.4 plan](../releases/1.2.4/plan.md), [SCR-022](../changes/SCR-022-per-app-audio-sources.md), [ADR-010](../adr/ADR-010-per-app-attribution.md).

## Scope
Mic capture, device enumeration/selection, system and per-app audio (Core Audio process taps, ScreenCaptureKit fallback), file decoding to 16 kHz mono Float32, level meters, echo handling, voice-processing toggle, silent-denial detection.

## AppCore dependencies
`AudioSource`, `AudioChunk` (16 kHz mono Float32), `AudioSourceTag`, `AudioSourceHealth`, `AudioDevice`, `AudioDeviceProviding`, `AudioFileDecoder`, `VoiceActivityDetector`, `PermissionsServicing`, `PermissionKind`, `CaptureSource`, `ComputerAudio`, `AudioAppListing`, `AudioProcessAttributing`, `AppError`, `SettingsStore`.

## Design constraints
- Real-time callbacks never allocate or lock; hand off through a lock-free SPSC ring buffer to a consumer task that resamples/mixes and yields `AudioChunk`.
- Live streams are bounded (`bufferingNewest`); overflow drops oldest and logs a metric; capture never blocks.
- Global default input device plus per-feature overrides (Live, Meetings, Dictation) stored in `SettingsStore`.

## Acceptance criteria
| ID | Criterion | Test |
|---|---|---|
| AUD-AC-01 | WHEN the user starts mic capture THE SYSTEM SHALL deliver `AudioChunk`s at 16 kHz mono Float32 with monotonically increasing `startSeconds`. | integration |
| AUD-AC-02 | WHEN the selected input device is unplugged THE SYSTEM SHALL fall back to the system default input, emit `.deviceChanged`, and post a notification, without ending the session. | manual |
| AUD-AC-03 | WHEN the default input changes (hot-plug / route change) AND capture follows the default THE SYSTEM SHALL restart the engine within 1 s and resume chunks. | manual |
| AUD-AC-04 | WHEN the microphone delivers only all-zero buffers for 3 s THE SYSTEM SHALL emit `.silent` and surface a recovery action. A computer-audio source that is quiet is not reported as a permission problem; permission is named only when macOS says it is denied, and the notice clears when sound arrives | integration (mock) / manual |
| AUD-AC-05 | WHEN microphone permission is not determined THE SYSTEM SHALL request it only at first use of a mic feature, after an explanation. | UI / manual |
| AUD-AC-06 | WHEN microphone permission is denied THE SYSTEM SHALL throw `AppError.permissionDenied(.microphone)` and show a deep link to System Settings. | unit (mock) / UI |
| AUD-AC-07 | WHEN computer audio is requested THE SYSTEM SHALL use a Core Audio process tap of everything but Earmark, or of the processes attributed to the chosen apps (ADR-010). Only for all computer audio, and only when Screen Recording is already granted, SHALL it fall back to ScreenCaptureKit audio; one app never widens and never prompts | unit / manual |
| AUD-AC-08 | WHEN an input level meter is shown THE SYSTEM SHALL update it at ≥ 15 Hz from `AudioSource.levels` without blocking the main actor. | integration / perf |
| AUD-AC-09 | WHEN a file is decoded THE SYSTEM SHALL stream chunks of the requested length with bounded memory (≤ 2 chunks buffered) for any AVFoundation-readable format. | integration |
| AUD-AC-10 | WHEN a file has no audio track THE SYSTEM SHALL throw `AppError.unsupportedFormat`. | unit |
| AUD-AC-11 | WHEN voice processing is enabled THE SYSTEM SHALL enable noise suppression/echo cancellation on the mic path only and persist the choice per feature. | manual |
| AUD-AC-12 | WHEN the mic and system audio are captured together AND the output device is not headphones THE SYSTEM SHALL show a one-time headphone hint. | UI |
| AUD-AC-13 | Not built: suggest the built-in mic when the default mic is a Bluetooth device in call (HFP) mode. | manual |
| AUD-AC-14 | WHEN capture is stopped THE SYSTEM SHALL release all audio resources and finish all streams within 500 ms. | integration |
| AUD-AC-15 | WHEN a mic and a remote chunk are mixed THE SYSTEM SHALL align them by host time within 20 ms. | unit |

## Built in 1.2.4

| ID | Behaviour | Test |
|---|---|---|
| AUD-AC-16 | `AudioChunk.startSeconds` is monotonic and may jump forward by what a restart lost; live engines and the diarizer rebase on it | unit |
| AUD-AC-17 | Two live lanes, the recorder and a meeting's captions count from one host time; a slow computer-audio start keeps the microphone | unit (fakes) |
| AUD-AC-18 | A failed computer-audio restart is `.interrupted` and retried with backoff until it returns or the source stops; the tap is rebuilt after an audio service restart | unit (fakes) / manual |
| AUD-AC-19 | The stored source is microphone plus computer audio (off, all apps, chosen apps, all except); excluding apps needs the `allExcept` flag | unit |
| AUD-AC-20 | A chosen app that is not open is waited for; the tap follows its processes and never widens to other audio | unit (fake audio layer) / manual |
| AUD-AC-21 | Computer audio reports waiting, quiet, receiving, reconnecting, permission suspected and interrupted, and is never `.silent` | unit / manual |
| AUD-AC-22 | With `meetingTranscriptUsesMeetingApp` on, a meeting captures each source once and its transcript hears the meeting's choice | unit (fakes) / manual |

**Built but not used:** `AudioAppDirectory` lists apps and no interface shows it.

**Not built:** the per-app picker, and changing a running session's source. Hardware behaviour is unverified; each unverified part has a flag ([release defaults](../releases/1.2.4/plan.md#release-defaults)).

## Edge cases
Sample-rate changes mid-session; aggregate-device creation failure; app not running when a tap targets it (the source waits for it); multiple Zoom helper processes; sleep/wake; mono vs stereo devices; output device switching while tapping.

## Non-functional
Capture overhead < 3 % CPU on M1; idle (not capturing) zero audio threads; no unbounded buffers.

## Unverified pending user run
Process-tap capture, per-app isolation and attribution of audio-carrying processes, microphone bleed and Bluetooth sample rates (register B-06, B-07), permission request behaviour (B-11), TCC silent denial, hot-plug fallback, voice-processing quality, Bluetooth HFP behaviour, ScreenCaptureKit fallback (spike PoC only compile-checked). Teams capture cannot be tested (Teams not installed).
