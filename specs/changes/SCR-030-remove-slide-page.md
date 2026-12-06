# SCR-030: remove one page from an image slide deck

Status: **applied in 1.2.4 on `feature/1.2.4-autoslides`** (owner addition N4, `specs/releases/1.2.4/additions.md`)
Reason: automatic slide capture must let the user delete one capture and take it back (Undo for 10 seconds). `AttachmentFileManaging` can add a page to an image deck (SCR-024) and remove a whole deck, but not remove one page.

## Change

`AppCore/Workspace.swift`:

```swift
public protocol AttachmentFileManaging: Sendable {
    // existing members unchanged, plus:
    /// Removes page `index` (zero-based) of the image deck `deck`: the later pages move up one place, in the folder and in
    /// the saved page texts, and the deck's page count, recognised count and summary follow. Returns the deck as saved, or
    /// nil when the deck has no such page. Links are the caller's: this does not touch them.
    func removePage(_ index: Int, of deck: AttachmentID, transcript: TranscriptID) async throws -> Attachment?
}
```

A protocol extension gives it a default that throws, so existing conformers (test fakes) compile unchanged. `EarmarkIntelligence.AttachmentFiles` implements it.

## Not needing a contract change

| Need | How |
|---|---|
| Telling automatic captures from the rest | A deck of their own, titled "Captured automatically" (the manual deck is "Captured slides") |
| Time of each capture | `SlideLink` per page, as for a manual capture |
| Moving links after a removal | Caller reads `AttachmentRepository.links`, drops the page's link, lowers later pages, writes with `replaceLinks` |
| The small grid of the video | `MeetingVideoRecording.latestFrameGrid()` (`Meetings`), `MeetingCapturing.videoGrid()` (`FeatureSupport`) |
| Settings | New `SettingsKey`s |
| Undo | Held in the meeting screen: the page is hidden at once and removed when the 10 seconds end or the meeting stops; Undo shows it again. Nothing is removed twice. |

## Persistence

No new tables and no migration. A captured page is a page of an image deck; it is saved with the meeting draft's other attachments, follows the draft to the final transcript and is removed with it like any attachment.

## Limits

Calls must not overlap for one deck: the meeting screen serialises appends, removals and manual captures.

## Tests

Removing the first, a middle and the last page renumbers files and texts; the page count follows; an unknown page or deck returns nil; the default throws.
