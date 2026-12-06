# SCR-029: export choices for notes, chat and slides (owner addition N6)

Status: **applied in 1.2.4 on `feature/1.2.4-export`** (`specs/releases/1.2.4/additions.md`, N6)
Reason: Export must let the user pick what goes out (transcript, notes and summary, chat, slides added, slides captured automatically), in which format, as a folder or a zip, for one or several transcripts. `ExportOptions` only describes one transcript file.

## Change

New file `AppCore/ExportPack.swift`; additive only.

```swift
public enum ExportPackItem { transcript, notes, chat, slidesAdded, slidesCaptured }
public enum ExportDocumentFormat { markdown, txt, pdf, docx, json }   // notes (no json) and chat
public enum ExportSlideFormat { pdfDeck, images }
public enum ExportContainer { folder, zip }
public enum ExportLargeDeckChoice { reduce, keepFull, split, imagesOnly }
public struct ExportPackChoices: Codable, Sendable, Hashable { ... every field defaulted ... }
```

`ExportPackChoices.transcript` is an ordinary `ExportOptions`, so speaker names, timestamps, language and the 13 transcript formats are unchanged.

## Decisions

- **`ExportOptions`, `ExportFormat`, `ExportPreset` and `Exporter` are not changed.** The trap was that `ExportOptions` is synthesised `Codable` and stored in presets, `export.defaultOptions` and auto-export: a new stored property would fail to decode every saved value. The new struct is separate and its decoder uses `decodeIfPresent` with defaults, so a value written by a later build that adds a field still reads here, and an older one reads with defaults. Test: `ExportPackChoicesTests`.
- **What counts as "slides you added":** every attachment with role `slides` (PDF decks and picture decks, including the manual "Captured slides" deck from Capture slide) and role `reference`, except the deck named "Captured automatically". That deck is "slides captured automatically". Deleted attachments are never exported. The Export package cannot see `FeatureWorkspace`, so `Features` classifies decks and hands the engine plain values.
- **Notes and summary are one page** (a summary replaces the page; the earlier page is kept as a version). The export writes the current page and, in a header line, which AI wrote the summary and when.
- **Chat provenance** (which provider and model answered) is read from `AIProvenance` by `Features` and passed as a text label. Chat pictures are exported only when `chatIncludePictures` is on (default off); they are the downscaled files already stored on the Mac, written beside the chat.
- **Merging several transcripts** into one file is offered for Markdown and plain text only; other formats (subtitles, JSON, CSV, PDF, Word) stay one file per meeting because a merged timeline would be wrong.
- **Remembered choices** live in settings (`export.pack.choices`), switched by `export.pack.remember` (default on). Names, places and the chat message selection are never remembered.
- **Output layout:** `<Title yyyy-MM-dd>/Transcript.md`, `Notes and summary.md`, `Chat.md`, `Slides/Slides added.pdf`, `Slides/Slides captured.pdf` (images in `Slides/Slides captured/001 00-04-12.png`). No manifest. Several meetings: one folder per meeting named by title. Name clashes get ` (2)`, ` (3)`; nothing is overwritten. Work happens in a hidden staging folder beside the destination and is moved into place at the end, so a cancel or failure leaves nothing behind.
- **Large decks:** a deck whose PDF would pass 500 MB asks first (reduce pictures to 1600 pt wide, keep full size, split into PDFs of 100 slides, or pictures only).
- Everything is produced on this Mac; no network.

## Compatibility

Source and binary compatible for the contract: only new symbols. No migration.
