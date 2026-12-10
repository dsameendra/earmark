# SCR-035: mark media removed by automatic cleanup

Status: applied in 1.2.6 on `work/cleanup` (GitHub issue #44)
Reason: automatic cleanup of old meeting recordings must leave the transcript honest. A removed video is not "Media missing" and must not offer Relink; the editor says "Video removed to save space".

## Change

`AppCore/Domain.swift`:

```swift
public struct MediaRemoval: Hashable, Codable, Sendable {
    public enum Scope: String, Codable, Sendable { case videoOnly, allMedia }
    public var scope: Scope
    public var date: Date
}
// MediaAsset gains, as the last (defaulted) initializer parameter:
public var removal: MediaRemoval?
```

No protocol changes: `MediaRepository.save` already writes a whole asset. `MediaAsset` is `Codable`; the new key is optional, so older encoded values decode unchanged.

## Persistence

Migration `v5-media-removal` (append-only): `ALTER TABLE mediaAsset ADD COLUMN removalScope TEXT; ADD COLUMN removedAt DOUBLE`. Existing rows keep both NULL (no removal). Test: migrate a v4-shaped file, assets unchanged, marker round-trips. If another branch also adds a `v5`, rename the later one to `v6`.

## What cleanup does to a meeting

- **Video only:** the movie goes to the Trash. If the meeting has audio files (it does: muxing never deletes them), the transcript's asset is repointed to the best audio track (`mix`, else `remote`, else `mic`), kind `.audio`, `removal = .videoOnly`; the video track is dropped from `Meeting.recording` and `meeting.json`. Audio still plays; the editor adds "Video removed to save space". A meeting with no audio file is skipped (never stripped to nothing).
- **All media:** every track file goes to the Trash; the asset keeps its path with `removal = .allMedia`; the editor shows "Recording removed to save space", no Relink.
- Transcripts, notes, slides, chat and summaries are never touched.

## Not needing a contract change

| Need | How |
|---|---|
| A separate folder for meeting video | New `SettingsKey`s `meetings.videoFolder` and `meetings.videoFolderHistory`. The stored relative path does not change; the video folder and every earlier one are added to the media roots. |
| Security-scoped bookmark for that folder | None: the app is not sandboxed (`project.yml`), so a plain path is enough. |
| Cleanup settings and last-run log | New `SettingsKey`s `meetings.cleanup.*`. |
