# SCR-034: video in the export pack

Status: **applied on `work/export`** (owner request, 2026-12-10)
Reason: the Export sheet (SCR-029) saved the transcript, notes, chat and slides but not the recording. People want the recording in the same folder or zip.

## Change

`AppCore/ExportPack.swift`:

- `ExportPackItem.video` (raw value `video`), last in `allCases`. Old stored values decode unchanged (they never name it).
- `ExportPackItem.defaults`: every item except `.video`. `ExportPackChoices.init` uses it for `included`, so a fresh choice never includes the video, which can be many gigabytes.
- `ExportPackChoices.videoCaptions: Bool` (default `false`, tolerated when missing): with the video, also write `Recording.srt` beside it. Captions are never burned into the video.

`Export` package (not a frozen contract, listed for the record): `PackMedia`, `PackMediaStatus` (`file`, `missing`, `none`) on `PackMeeting.media`; `PackFileKind.video` and `.videoCaptions`; `PackPolicy.largeVideoBytes` (1 GB); `PackPlan.videoBytes` and `warnsLargeVideoZip`; `PackError.cannotReadVideo`.

## Behaviour

- **Source.** The transcript's media asset, or the video track of its meeting recording. Library files resolve against the media roots; referenced files through their security-scoped bookmark (access is started around the copy only).
- **Availability.** Available only for a video file. Disabled with a reason otherwise: "No recording" (never had media), "Audio only" (the file has no video), "Media missing" (linked but gone: relink in the Library). With several meetings it counts how many have a video.
- **Name.** `Recording.<original extension>` in the meeting's folder, `Recording.srt` for captions; a lone video is written as `<Title> - Recording.mov` without a folder. Names are unique (` (2)`).
- **Writing.** Never loaded into memory. Folder: `clonefile` when the destination is on the same APFS volume (instant, no space), otherwise 4 MB chunks with progress and cancellation. Zip: the video is added from its original file in chunks (stored, not deflated), so there is no staged copy. Everything is built in the hidden staging folder (or temp zip) beside the destination and moved into place at the end; cancel or failure removes it.
- **Space.** Checked before writing: folder needs the full size unless a clone is possible; zip needs the small files twice plus the video once. Failure is `notEnoughRoom`, "Nothing was written".
- **Presets.** The Presets menu gains Meeting pack (all items except the video, video unchecked) and Video only (just the video, Folder, no captions; disabled with the reason when there is no video). A saved choice never turns the video on: it is removed when loading and not stored.
- **UI.** A Video row with its size, a captions checkbox when a video exists, a warning under the preview for a zip of more than 1 GB of video, progress text "Copying the video, 1.2 GB of 3.4 GB" with the existing Cancel.

## Not done

- Audio-only recordings are not offered as a "Video only" fallback; the preset is disabled with "Audio only".
- No re-encoding, trimming or burned-in captions.
