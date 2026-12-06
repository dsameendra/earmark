# 05 — Meetings (MTG)

Status: updated to what is built in 1.2.4 (2026-12-05). Nothing of the 1.2.4 changes has been used on a real meeting or seen in the running app. Owner: Meetings package. Sources: `specs/research/capture-meetings.md`, ADR-005, brief §5.7, user sign-off 2026-11-21; [1.2.4 plan](../releases/1.2.4/plan.md), [SCR-017](../changes/SCR-017-meet-discord-browser-calls.md), [SCR-023](../changes/SCR-023-meeting-title.md), [SCR-024](../changes/SCR-024-captured-slides.md).

## Scope
Meeting detection (Zoom, Teams, Google Meet in a browser, Discord; other browser calls by manual choice), behaviour policy per app, Meetings home and live meeting screen, dual-track capture, recording (separate tracks + mix, optional video), bookmarks, notes, chat and slides during the meeting, floating controls, finalization pass, consent notice.

## AppCore dependencies
`MeetingDetector`, `MeetingEvent`, `MeetingApp`, `MeetingPolicy`, `MeetingBehavior`, `Meeting`, `Recorder`, `RecordingConfig`, `Recording`, `LiveSessionControlling`, `CaptureSource`, `AudioSource`, `StreamingDiarizer`, `Diarizer`, `TranscriptionEngine`, `JobQueue` (`.finalizeMeeting`), `MeetingRepository`, `HotkeyServicing` (`.bookmarkMoment`), `PermissionsServicing`, `SettingsStore`.

## Detection design (research)
Primary signal: the app's own audio process has input **and** output running at once, debounced; device `IsRunningSomewhere` is corroborating only; Accessibility window titles excluded in v1. Zoom bundle `us.zoom.xos` (7.1.9 inspected); Teams `com.microsoft.teams2`.

## Acceptance criteria
| ID | Criterion | Test |
|---|---|---|
| MTG-AC-01 | WHEN a Zoom, Teams, Google Meet or Discord meeting becomes active (debounced) THE SYSTEM SHALL emit `MeetingEvent.started` once per meeting. | unit (mock) / manual |
| MTG-AC-02 | WHEN a detected meeting ends (no audio activity for the app's grace period) THE SYSTEM SHALL emit `.ended`. Browser calls and meetings Earmark never detected get no end signal | unit / manual |
| MTG-AC-03 | WHEN no policy has been customised THE SYSTEM SHALL use `MeetingBehavior.askFirst` for every app. | unit |
| MTG-AC-04 | WHEN behaviour is `askFirst` and a meeting starts THE SYSTEM SHALL show a notification "Zoom meeting detected — Transcribe? Record?" with actions. | UI / manual |
| MTG-AC-05 | WHEN behaviour is `autoTranscribe` or `autoTranscribeAndRecord` THE SYSTEM SHALL start without prompting, subject to exclusions, and still show the recording indicator and consent reminder (once). | integration |
| MTG-AC-06 | WHEN the current time is inside quiet hours or a title/keyword exclusion matches THE SYSTEM SHALL NOT auto-start and SHALL fall back to `askFirst`. | unit |
| MTG-AC-07 | WHEN auto-stop is enabled and a detected meeting ends THE SYSTEM SHALL show "Meeting ended, stopping in 30 s" with Keep recording, then stop only what the meeting started. Keep recording turns auto-stop off for that capture | unit / manual |
| MTG-AC-08 | WHEN capture starts THE SYSTEM SHALL record the mic and remote tracks separately and produce a mixed m4a/AAC track in the library. | integration |
| MTG-AC-09 | WHEN video is on THE SYSTEM SHALL record the meeting app's window (HEVC, quality preset) with ScreenCaptureKit, say each video state apart from audio, allow off and on during the meeting, and never let a video fault cost audio. After the meeting the video is joined to the audio and attached; a piece that cannot be read is kept and reported | unit (fakes, generated files) / manual |
| MTG-AC-10 | WHEN recording is active THE SYSTEM SHALL show a persistent indicator in the menu bar and live view (animated icon respects Reduce Motion). | UI |
| MTG-AC-11 | WHEN recording is first enabled THE SYSTEM SHALL show a one-time legal/consent notice that the user must inform participants. | UI |
| MTG-AC-12 | WHEN the app crashes or is killed during recording THE SYSTEM SHALL leave playable audio from fragmented writes and the meeting SHALL be recoverable on next launch. | integration / manual |
| MTG-AC-13 | WHEN a meeting runs THE SYSTEM SHALL show its screen: name, timer, Stop, level meters while recording, notes, and transcript, chat and slides beside them. The in-app transcript and floating captions are shown or hidden independently, and pausing transcription never pauses recording | unit / UI (not run) |
| MTG-AC-14 | WHEN the bookmark hotkey is pressed during a meeting THE SYSTEM SHALL add a bookmark at the current time with an optional note. | integration |
| MTG-AC-15 | WHEN the meeting ends and finalization is enabled THE SYSTEM SHALL enqueue a higher-accuracy re-transcription (larger model), then offline diarization, then save under Meetings; the user can edit before and after. | integration |
| MTG-AC-16 | WHEN System Audio Recording permission is denied or silently blocked THE SYSTEM SHALL show recovery steps and continue mic-only capture. | integration / manual |
| MTG-AC-17 | WHEN the user selects "Toggle auto-record" in the menu bar THE SYSTEM SHALL flip the policy for the detected app and show state. | UI |
| MTG-AC-18 | WHEN the Meetings home is shown THE SYSTEM SHALL show the current or detected call, what each app does when a meeting starts, and past meetings as cards with duration, speakers, what was captured and a still where there is video | unit / UI (not run) |
| MTG-AC-19 | WHEN the mic and speakers are used together THE SYSTEM SHALL de-duplicate cross-track text (echo) after transcription and show the headphone hint. | integration |
| MTG-AC-20 | WHEN idle with no meeting THE SYSTEM SHALL use no polling timers for detection (event-driven, coalesced). | perf |

## Added in 1.2.4

| ID | Behaviour | Test |
|---|---|---|
| MTG-AC-21 | Before a start the user chooses microphone (device or off), computer audio (the meeting app, chosen apps, all apps or off), video (off, meeting window, or a window or screen from the system picker) and caption language, remembered per app; both audio parts off disables Start | unit |
| MTG-AC-22 | A meeting's name can be set from detection onward and is never overwritten by checkpoints, stop, finalization or a re-run (SCR-023) | unit |
| MTG-AC-23 | Notes, bookmarks, highlights, speaker names, slide times, note time links and chat source times are carried to the final transcript on the recording's clock. If notes cannot be moved, the draft stays listed and the final transcript says so | unit |
| MTG-AC-24 | Crash recovery finishes the recording, keeps the user's own data, drops a computer track of only zeros as a normal stop does, and keeps an unplayable video on disk | unit |
| MTG-AC-25 | Live and the menu bar stop the whole meeting; captions that were already running are not ended, and the meeting offers to take over | unit |
| MTG-AC-26 | During a meeting: chat with quick actions (recognised in English only), slides added by drop or file choice, and, only while video is recording, "Capture slide" from the window (SCR-024) | unit (fakes) / manual |
| MTG-AC-27 | A chat answer waits to start while live transcription is falling behind, says so, and can be stopped; one answer is written at a time | unit (fakes) |
| MTG-AC-29 | Video chosen for one meeting never changes the automatic setting; the source changes only on the user's word, is named, and a closed window says "Window closed: choose again" | unit (fakes) / manual |
| MTG-AC-28 | Optional floating controls, off until chosen, with a warning that they may appear when the screen is shared | unit / manual |

**Limits.** The live transcript hears the meeting's computer-audio choice through the recording's own captures; with the `meetingTranscriptUsesMeetingApp` flag off it hears all computer audio. Computer audio and video can change during a meeting; turning an audio part on or off cannot. A pick from the system picker is used once and not saved. The backlog behind MTG-AC-27 counts audio an engine has not taken yet, so an engine that buffers audio itself can look caught up.

**Not built:** region or webcam capture, bookmarks as video chapters, pausing a chat answer already being written. The system picker and the window states are untried on hardware.

## Edge cases
Two meetings in different apps; muted mic with remote audio only; Zoom helper processes; waiting rooms (no audio); app updates changing helper names; user joins by phone; Bluetooth HFP mic; sleep during meeting.

## Non-functional
Detection latency ≤ 5 s after audio starts; recording continues if transcription engine fails; disk space check before recording; recordings stored in library location.

## Unverified pending user run
All Zoom detection signals during a real call (Zoom not in a call during research); process-tap capture and TCC behaviour; ScreenCaptureKit video; `kill -9` crash safety and whether `.m4a` fragments; **Teams cannot be verified (not installed on dev Mac; install the free client)**.
