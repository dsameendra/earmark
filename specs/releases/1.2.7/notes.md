# Earmark 1.2.7


Earmark 1.2.7 adds Save to Obsidian: your notes, summaries, transcripts and chat answers can go straight into your Obsidian vault as ordinary Markdown files.

### Save to Obsidian
- **Notes and summaries.** The Notes page has a Save to Obsidian button. The sheet shows the vault and folder, lets you edit the note name, and saves the note under `Summary/`. Tick "Also save the transcript" to add it under `Transcript/`, linked from the note. You can pick any existing folder in the vault or create a new one from the sheet.
- **Chat answers.** Each chat answer has a Save to Obsidian button (and a menu item), and the Chat header saves the whole conversation. Choose "This answer" or "Whole conversation"; the note goes under `Chat/` with each question as a heading, the answer, who answered and where it came from. A general-knowledge paragraph keeps its "not from this transcript" label, so it is never mistaken for what was said.
- **No sign-in, nothing online.** Earmark finds the open vault through Obsidian's own command line interface (turn on Command line interface in Obsidian, Settings, General, and keep the vault open). If that is not available, choose a vault folder yourself in Settings, Export Defaults, Obsidian. It only writes Markdown files on your Mac: no account, no plugin, no network request.
- **Safe to repeat.** Earmark never overwrites silently: if a file with that name exists you choose Replace, Save as a New Copy or Cancel. Files are prepared first and put in place together, and a failure puts back what was there. Earmark's own notes, transcript and chat are never changed. Each save is a snapshot; later edits in Earmark do not sync.
- **Open it where you want it.** After a save, Open in Obsidian jumps to the note and Show in Finder reveals the files. If Obsidian is busy, Earmark stops waiting after five seconds and says so instead of hanging.
- **Thanks** to Sithum Wickramanayaka for the first version of this feature (#59).
