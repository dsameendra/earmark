# 19 — Obsidian export (OBS)

Status: Implemented (PR #59). Owners: Workspace and Settings.

## Purpose

Save the current Notes page as ordinary Markdown in the active Obsidian vault. Earmark connects through Obsidian's official local CLI, so users do not have to find a vault path or sign in to an Obsidian account. A folder picker remains available when CLI access cannot be used. This is an additional destination and does not change Earmark's notes, transcript, library, or regular export flow.

## Requirements

- OBS-AC-01 (UI) When Notes is loaded and contains non-whitespace Markdown, the Notes toolbar SHALL show an enabled **Save to Obsidian** action. Otherwise the action SHALL be hidden or disabled.
- OBS-AC-02 (UI) The save sheet SHALL include **Save notes or summary**, selected by default, and an optional **Also save the transcript** choice. The transcript choice SHALL be unavailable while a recording is live, finalizing, or has no transcript segments.
- OBS-AC-02a (destination) The save sheet SHALL show the selected destination folder and allow the user to browse existing folders in the active vault or manually selected destination. It SHALL offer **New Folder** and use the newly created folder as the selected destination.
- OBS-AC-03 (connection) When Obsidian CLI is enabled and Obsidian is running, Earmark SHALL use the active vault reported by the CLI without prompting for a path. To use another vault, the user SHALL switch to it in Obsidian. If CLI access is unavailable, the user SHALL be able to choose a vault folder manually.
- OBS-AC-04 (settings) Settings, Export Defaults, SHALL have an Obsidian section that shows the active vault path and connection status, and provide a refresh action. When the manual folder fallback is in use, Settings SHALL provide Choose, Change, and Forget Location controls and show the selected location in shortened form.
- OBS-AC-05 (storage) A manually selected fallback destination SHALL be stored as a security-scoped bookmark, separate from the Earmark library location. Access SHALL be held only while reading or writing there. A missing or stale destination SHALL be recoverable by choosing it again.
- OBS-AC-06 (format) The notes file SHALL be UTF-8 Markdown with a readable heading and YAML frontmatter containing the title, local date, source `Earmark`, and `meeting-notes` tag. The user's Markdown body SHALL be preserved. The provider and summary date MAY be included only when available.
- OBS-AC-07 (format) Notes SHALL be written under a `Summary/` subfolder of the destination folder selected in the save sheet. When selected, the transcript SHALL be written under a sibling `Transcript/` subfolder by the existing transcript exporter. The summary SHALL link to it using an Obsidian-compatible relative link that names the transcript file as saved, including after Save as a New Copy.
- OBS-AC-08 (naming) Titles SHALL be sanitized for filesystem use while preserving Unicode, and the characters `# ^ [ ]` (which Obsidian cannot link to) SHALL be replaced. A proposed note name SHALL be editable in the save sheet. The transcript filename SHALL follow the note filename with ` - Transcript` before `.md`.
- OBS-AC-09 (collision) If any proposed output already exists, the user SHALL choose Replace existing note, Save as a new copy, or Cancel. No file SHALL be silently overwritten. Replace SHALL replace only the selected output files and preserve unrelated files.
- OBS-AC-10 (atomicity) All selected files SHALL be prepared in a temporary staging folder inside the destination and installed only when complete. A failure SHALL not claim success or leave partial final files. Earmark's notes and transcript SHALL remain unchanged.
- OBS-AC-11 (completion) Success SHALL provide Open in Obsidian and Show in Finder actions, keep the destination, filename, and transcript choice editable, and provide Save Again and Done actions. Saving again to an existing name SHALL use the explicit Replace, Save as a New Copy, or Cancel choice.
- OBS-AC-12 (refresh) Refreshing the active vault SHALL query Obsidian CLI again and show visible progress or a result, including when the active vault path has not changed.
- OBS-AC-12a (robustness) Earmark SHALL stop waiting for the Obsidian CLI after 5 seconds and report that Obsidian did not respond. Settings and the sheet SHALL tell the user when a manually chosen folder is not used because the CLI reports a vault. A save SHALL go to the vault shown in the sheet; if Obsidian has since switched vaults, Earmark SHALL refresh the destination and not write until the user saves again. A remembered destination subfolder SHALL apply only to the vault it was chosen in.
- OBS-AC-13 (errors) Unavailable, read-only, or unwritable destinations SHALL show a useful recoverable message with a way to choose another location or retry. CLI setup failures SHALL explain that Obsidian must be running and CLI access enabled, and SHALL retain the manual folder fallback.

## Non-goals

- No Obsidian account sign-in or OAuth flow. Obsidian does not offer an account authorization API for this use. The CLI connection is local and does not transmit notes or transcripts online.
- No companion Obsidian plugin or network connection.
- No automatic synchronization when Earmark notes later change. Each save is a snapshot.
- No modification to the current Notes editor, summary flow, transcript records, or ordinary export behavior.
