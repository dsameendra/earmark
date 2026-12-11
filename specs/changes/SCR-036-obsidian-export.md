# SCR-036: save Notes pages to Obsidian

Status: implemented (PR #59), pending owner acceptance.
Reason: users need a direct, local Markdown destination for summaries and notes, with an optional separate transcript file.

## Change

- Add an Obsidian section to Settings, Export Defaults. Its fallback destination is stored as a security-scoped bookmark. It is independent of Earmark's library location.
- Add Save to Obsidian to the Notes toolbar and a review sheet for the note name and optional transcript.
- Preserve the note body and add YAML metadata. Export an optional transcript with the existing Markdown transcript exporter, into a separate file linked from the note.
- Require an explicit choice when output filenames collide. Stage output before installing it and restore replaced files if installation fails.
- Offer to open the saved note through Obsidian's URI scheme and to reveal the saved files in Finder.

## Contracts

No AppCore protocol changes. The destination bookmark uses the existing `SettingsStore`. Transcript content uses the existing `TranscriptRepository` and `ExportService`.

## Data and permissions

Earmark first asks Obsidian's official local CLI for the active vault path. Users enable **Command line interface** in Obsidian Settings → General. A manually selected folder bookmark remains available as a fallback if CLI access is unavailable. Saving creates ordinary Markdown files locally. No Obsidian account credentials, plugin, API key, or network request is involved.

## Collision and failure behavior

The user chooses Replace, Save as a New Copy, or Cancel when an output already exists. Writes are prepared in a temporary directory under the destination. Replaced files are backed up there until all selected files are installed. Failure rolls back installed outputs and restores backups where possible; the Earmark notes and transcript records are never modified by export.
