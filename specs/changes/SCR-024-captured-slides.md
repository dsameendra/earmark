# SCR-024: append a captured image to a slide deck

Status: Applied in 1.2.4. The owner approved "Capture slide" with the [1.2.4 plan](../releases/1.2.4/plan.md) on 2026-12-05 and gave autonomy for the contract change it needs.
Reason: plan task 5.3. `AttachmentFileManaging` can only attach whole files, so each capture from the meeting video would become a deck of its own.

## Change

`AppCore/Workspace.swift`:

```swift
public protocol AttachmentFileManaging: Sendable {
    // existing members unchanged, plus:
    /// Adds a PNG as the last page of the image deck `deck`, or starts a new slide deck titled `title` when `deck` is nil
    /// or is not an image deck of this transcript. Returns the deck as saved.
    func appendImage(_ png: Data, to deck: AttachmentID?, title: String, transcript: TranscriptID) async throws -> Attachment
}
```

A protocol extension gives it a default that throws, so existing conformers (test fakes) compile unchanged. `EarmarkIntelligence.AttachmentFiles` implements it: the page is the next numbered file in the deck's folder, its text is recognised like any attached image, and the attachment and its pages are saved through `AttachmentRepository`.

## Not needing a contract change

| Need | How |
|---|---|
| The picture | `MeetingVideoRecording.latestFrame()` (`Meetings`), PNG data, default nil |
| "Slide up from now" | Existing `SlideLink` on the live clock; the finalizer already shifts links |
| Reaching the page | `FeatureSupport.MeetingCapturing.videoFrame()`, default nil |

## Persistence

No new tables and no migration: `Attachment` (kind `images`, role `slides`) and `AttachmentPage` already exist. 1.2.3 reads a captured deck as any image deck.

## Limits

Calls must not overlap for one deck; the meeting screen takes one capture at a time. Taking the picture from the ScreenCaptureKit stream is compile-checked only until it is tried on hardware.

## Tests

A first capture makes the deck and later ones append in order; a missing or non-image deck starts a new one; frames are offered only while video is recording; the slide is linked at the moment of the capture.
