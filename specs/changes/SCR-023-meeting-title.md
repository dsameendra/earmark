# SCR-023: a meeting has its own title

Status: Applied in 1.2.4 Stage 3 (the plan, approved by the owner on 2026-12-05). A rename made on the finished transcript wins over `Meeting.title` when finalization runs again, so a re-run never overwrites it.
Reason: the owner wants to name or rename a meeting while it runs ([plan](../releases/1.2.4/plan.md)). Today `Meeting` has no title, so there is nowhere to keep a name before a transcript exists (detected, starting, or live transcription failed), and a recorded meeting's title is generated again at finalization.

## Change

`AppCore/MeetingsJobsExport.swift`:

```swift
public struct Meeting: Codable, Sendable, Hashable, Identifiable {
    // existing members unchanged (SCR-022 adds `capturedAudio`), plus:
    /// The name the user gave this meeting; nil means Earmark names it.
    public var title: String?
    // initialiser gains `title: String? = nil` as the last parameter, after SCR-022's `capturedAudio`
}
```

The title shown and saved is, in order: `Meeting.title`; a draft transcript title the user changed; the generated name. Renaming a running meeting writes both `Meeting.title` and the draft transcript.

## Not needing a contract change

| Need | How |
|---|---|
| Bookmarks to the final transcript | Existing `TranscriptRepository.bookmarks(for:)` and `save(_:)` |
| Notes, versions, slides, chat | Existing `NotesRepository.moveWorkspace(from:to:)` |
| Speaker names | The finalizer reads the draft `Transcript.speakers` |
| Highlights | Stored by the editor outside `AppCore`; the App remaps them by time after finalization |
| Video playback | `MediaAsset.Kind.video` exists; one combined movie fits the single `Transcript.mediaAssetID` |
| Deleting video | The combined movie is also listed as the meeting's `RecordingTrack.Role.video` (existing role), which today's purge removes |
| Video source, preset, captions choices | A `FeatureSupport` struct stored under `meetings.sources.<app>`; `MeetingPolicy` unchanged |
| One capture shared by recorder and transcript | `AudioCapture` and App wiring |
| Recorder events, manifest anchors and segments | `Meetings` types, new manifest fields Optional |

## Source compatibility

Additive with a default argument; existing call sites compile. No protocol requirement changes, so no conformer or mock changes.

## Persistence

`Meeting` is stored as a JSON payload with synthesized `Codable` and has no hand-written decoder: **no database migration**. Missing `title` decodes as nil. 1.2.3 ignores the key and drops it if it saves that meeting again.

## Tests

Decode with and without `title`; title survives checkpoint, transcribe-only stop, finalization, a finalization re-run and crash recovery; a user-renamed draft is kept when `Meeting.title` is nil.
