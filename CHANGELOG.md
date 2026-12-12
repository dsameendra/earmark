# Changelog

Releases are listed newest first. The website carries the same history: https://dsameendra.github.io/earmark/changelog.html

## 1.2.7

Earmark 1.2.7 adds Save to Obsidian: your notes, summaries, transcripts and chat answers can go straight into your Obsidian vault as ordinary Markdown files.

### Save to Obsidian
- **Notes and summaries.** The Notes page has a Save to Obsidian button. The sheet shows the vault and folder, lets you edit the note name, and saves the note under `Summary/`. Tick "Also save the transcript" to add it under `Transcript/`, linked from the note. You can pick any existing folder in the vault or create a new one from the sheet.
- **Chat answers.** Each chat answer has a Save to Obsidian button (and a menu item), and the Chat header saves the whole conversation. Choose "This answer" or "Whole conversation"; the note goes under `Chat/` with each question as a heading, the answer, who answered and where it came from. A general-knowledge paragraph keeps its "not from this transcript" label, so it is never mistaken for what was said.
- **No sign-in, nothing online.** Earmark finds the open vault through Obsidian's own command line interface (turn on Command line interface in Obsidian, Settings, General, and keep the vault open). If that is not available, choose a vault folder yourself in Settings, Export Defaults, Obsidian. It only writes Markdown files on your Mac: no account, no plugin, no network request.
- **Safe to repeat.** Earmark never overwrites silently: if a file with that name exists you choose Replace, Save as a New Copy or Cancel. Files are prepared first and put in place together, and a failure puts back what was there. Earmark's own notes, transcript and chat are never changed. Each save is a snapshot; later edits in Earmark do not sync.
- **Open it where you want it.** After a save, Open in Obsidian jumps to the note and Show in Finder reveals the files. If Obsidian is busy, Earmark stops waiting after five seconds and says so instead of hanging.
- **Thanks** to Sithum Wickramanayaka for the first version of this feature (#59).

## 1.2.6

Earmark 1.2.6 adds video export, a place of your choice for meeting videos, optional cleanup of old recordings, formatted chat answers, and a round of speed and tidiness fixes.

### Tidier and faster
- **Every tile in a row is the same height.** The Library grid, the folder cards and New Folder tile, Recently Deleted, the Meetings cards and the Home cards no longer stagger when their contents differ. The New Folder tile is centred with a plus.
- **Meetings has one Detect meetings button** and one place, on the page, to choose what happens when a Zoom, Teams, Meet or Discord call starts; the duplicate Detection menu in the toolbar is gone.
- **Faster to open and to scroll.** A database upgrade at launch no longer freezes the window (it shows "Opening library…"), slides and chat pictures render off the main thread, Library filters stop refetching on every keystroke, and opening a long one-speaker transcript is much quicker (a 10,000-segment recording went from 1.8 s to 5 ms to lay out in a Debug build).
- **More reliable.** Several timing-sensitive tests were made deterministic. FluidAudio is updated to 0.18.5 and GRDB to 7.12.1.


### Meeting videos: where they are, and clearing out old ones
- **Choose where meeting videos are saved.** Settings, Meetings, Meeting videos shows the full folder path (select and copy it), a Show in Finder button and a Choose Folder button. Only videos go to the folder you pick; the transcript database, audio, notes and the rest of the library stay where they are. A change affects new recordings, and Earmark offers (never forces) to move the earlier ones, with progress and Cancel. Earmark still records into its own folder first and moves the video once the meeting is saved, so a missing, unplugged, read-only or full folder can never lose a recording: the video stays put and Settings shows a warning. Earmark checks that the folder can be written to and has room before it accepts it.
- **Show the video in Finder** from a meeting card (right-click) and from the transcript's More menu, with the file size.
- **Automatic cleanup of old recordings, off by default.** Pick an age (7, 14, 30, 60, 90 or 180 days, or your own number) and what goes: only the video (the default; the meeting's audio stays and keeps playing), or all media for the meeting. Transcripts, notes, slides, chat and summaries are never removed. Switching it on first shows what it will do, with a dry run of how many files and how much space it would affect right now and the oldest few meetings; nothing happens until you confirm. Pinned meetings are kept (meetings in folders are cleaned like any other), and so is anything being recorded, processed, exported or open in the player. It also applies to recordings made before you turned it on.
- **Honest about space.** Removed files go to the Trash, so the space comes back when you empty it; the log says "moved to the Trash", not "freed". On a disk with no Trash, cleanup skips the files and offers to delete them for good only if you agree. Cleanup runs when Earmark opens and then once a day, quietly in the background and never during a meeting. Clean Up Now runs it at once. Settings shows the last run.
- **Checked for data safety.** An adversarial review of the new delete and move code led to 15 fixes: a video move to another disk is flushed and verified before the original is removed, permanent delete is offered only when the disk really has no Trash and only for the files you were shown, a video attached late is not removed at once, meetings whose processing failed are protected, and moving, cleanup and export never touch the same file at the same time.
- **A removed video says so.** The transcript shows "Video removed to save space" (or "Recording removed to save space") instead of "Media file not found", with no Relink button.

### Better chat answers
- **Answers are formatted.** Chat answers (in the editor and in a meeting) and file summaries now show paragraphs, bullet and numbered lists, bold and italic, code and headings instead of raw dashes and asterisks. Text stays selectable, Copy on an answer copies clean text (Copy as Markdown is in its menu), and half-written answers do not jump while they stream. Links are shown only if they are `https` and ask before opening.
- **A question the transcript does not answer is no longer a dead end.** The transcript still comes first and is the only source of anything quoted or timestamped. If it does not say (for example, who proposed an idea), the answer says so in one sentence and then adds a short paragraph labelled "General knowledge, not from this transcript", written to be honest about uncertainty and to name sources, papers or authors only when the model is confident. Source chips (timestamps) appear only for what the transcript says, never for the general-knowledge part. This applies to Apple Intelligence, Claude API, OpenAI API, Claude Code and Codex. Apple Intelligence's small model is held to a stricter rule: it states a general fact only when it passes its own certainty checks, otherwise it says "I'm not sure" and suggests choosing another provider in Settings; its label adds "May be wrong, check it". It also no longer talks about itself.
- **Summaries are unchanged**: they still use only the transcript, your notes and your files.
- **Privacy is unchanged.** Nothing new is sent to a provider: still only transcript text, notes and your question, and only to the provider you chose and agreed to.

### Export
- **Video can now be exported.** The Export sheet has a Video item that saves the recording itself (the file as it was recorded or imported, not re-encoded) into the folder or zip. It is off unless you choose it, the Meeting pack preset leaves it unchecked, and the new Video only preset selects just the video. The size is shown before you export, a zip over 1 GB of video is warned about, free space is checked first, and a folder on the same disk is copied instantly. You can also save the captions as a .srt file beside it (never burned in). It is greyed out with the reason when there is no video: no recording, audio only, or media missing. Cancelling or a failure leaves nothing behind.

## 1.2.5

### Claude Code and Codex are available
- **Claude Code can now be switched on** as an AI provider for summaries and chat, in Settings, Intelligence. Earmark runs the copy of Claude Code you installed and signed in to, once per request, with its tools, plugins, hooks, skills, slash commands and your Claude Code settings switched off, in an empty temporary folder. Your transcript text, notes and questions go to Anthropic, counted against your Claude plan; audio and video never leave your Mac. It is off until you choose it and agree to the consent screen, and Earmark never switches provider by itself.
- **How it was checked.** A real run on one Mac (Claude Code 2.1.337, a claude.ai subscription) showed the request has no tools, that three hostile transcripts (asking it to read files, run commands, fetch a link and write a file) caused no action, that your global CLAUDE.md file is not read this way, that streaming, cancelling and signed-out all behave, and that no process is left behind. This is a small check, not a guarantee for every Mac or Claude Code version.
- **Anthropic's terms for apps that run Claude Code on a subscription are unclear**; the consent screen says so. 
- **Codex can now be switched on too**, with the same consent and the same rule that nothing is sent until you agree. Codex has a command tool that no setting can switch off, so Earmark runs it inside a restricted macOS sandbox (`sandbox-exec` with a generated profile): it can start no other program, cannot read anything in your home folder except its own sign-in file (not `~/.ssh`, Documents, Desktop, Library or your global `AGENTS.md`), and can write only to a private temporary folder. The sandbox cannot limit which internet hosts Codex reaches, and Earmark checks that it holds on every status check; if it does not, nothing is sent. Text goes to OpenAI and counts against your ChatGPT plan or API account. OpenAI's terms for apps that run Codex are not addressed; the consent screen says so. Checked on one Mac with Codex 0.171.0 (a ChatGPT plan): the sandbox refused every read and write outside its folder in independent tests, hostile transcripts caused no action, cancelling left no process behind, and a signed-out Codex is reported as signed out. Two limits: a token refresh cannot be saved from inside the sandbox, so if Codex says you are signed out run `codex` once in Terminal; and installs that are a script rather than a program (for example some npm installs) are refused.
- **Sign in with ChatGPT is removed.** It was never available; the option and its code are gone. A saved choice of it falls back to Apple Intelligence with a notice, and any stored sign-in is deleted.
- **Fixes found by that check.** Claude Code 2.1.337 lists four plugins built into itself, which Earmark wrongly treated as unsafe; only those are now accepted. A reply stopped by Anthropic's safety filter now shows as declined instead of unsafe.

## 1.2.4

### Meetings, your choice of AI, and a lot more
Earmark 1.2.4 redesigns Meetings, adds per-app computer audio and a video chooser, and lets you choose which AI writes summaries and answers chat. Earmark still works on your Mac by default: Apple Intelligence stays the default, and nothing is sent anywhere unless you set up another provider and agree.

**How well it has been checked.** The code is covered by automated tests, and the hosted macOS 26 build passes. The new screens were rendered and reviewed, and the owner's hardware checks (real meetings, per-app audio, video, live AI requests) are listed in `specs/qa/1.2.4-owner-checks.md`. Not every feature has been checked on every Mac, app or call service, so if something behaves oddly, please [open an issue](https://github.com/dsameendra/earmark/issues).

### Choose your AI
- **Apple Intelligence is still the default** and sends nothing off your Mac. Summaries and chat can instead use **Claude API** or **OpenAI API** with your own key, chosen separately for summaries and for chat.
- **Nothing is sent until you agree.** Each provider has its own consent screen saying what is sent (transcript text and speaker names, notes and attached-file text if those switches are on, your questions, and a screen or slide picture only if you include one), to whom, who pays, and a link to its data policy. Audio and video are never sent. Meetings contain other people's words, and the screen says so. Automatic summaries with a cloud provider need a second, separate consent and are off by default.
- **You always see which AI is in use.** A cloud symbol and the provider's name sit beside Summarise and the chat box, and each summary and answer records the provider and model that wrote it. Earmark never switches provider by itself: if a request fails it shows why and offers Retry or "Use Apple Intelligence for this one".
- **Your keys stay in your Keychain**, are shown only by their last four characters, and can be removed in Settings. A cost estimate is shown before a large cloud request.
- **Claude Code, Codex and Sign in with ChatGPT are present in this release but switched off.** The code is there and is covered by tests against fake programs, but they stay off until their safety checks have been run on a real Mac. They are not offered in 1.2.4 and will be switched on in a later release only if those checks pass.

### Meetings
- **A new Meetings page** with the call that is ready, what each app does when a meeting starts, and past meetings as cards, with a still from the video where there is one.
- **A screen for the running meeting:** name, timer, level meters while recording, notes, and transcript, chat and slides beside them, with one Stop. Optional floating controls (off until you turn them on; they may appear if you share your screen). The floating controls can be moved, and remember where you put them.
- **Choose before you start:** microphone (or off), computer audio (the meeting app, chosen apps, all apps, or off), video (off, the meeting window, or a window or screen you pick) and the caption language. Listed calls say what they would record. Video sizes are estimates and are shown beside your free space.
- **Per-app computer audio** with a picker for choosing the apps to record, and a meeting's live transcript that hears the same audio as its recording.
- **Video chooser:** use the system picker to share a window, an app or a screen. Video is joined to the audio and attached to the transcript, and can be turned off, on or moved to another window or screen during a meeting. Older meetings with a silent video offer to attach it, with approximate sync.
- **Pause transcription** without pausing the recording. A recorded meeting is transcribed in full afterwards, including what was said while paused.
- **Resume after connection loss.** Losing the connection no longer ends the meeting. Earmark shows "Connection lost, waiting to resume", keeps recording, and when the call returns carries on in the same meeting. A real end still stops after a countdown with **Keep recording**. The gap is marked in the transcript and on the timeline.
- **A divider you can drag** between the notes and the transcript, chat and slides, which remembers its width, snaps to its default (with a haptic on a Force Touch trackpad) and resets on double-click.
- **Automatic slides.** While video records, Earmark can save a slide when the shared view changes to something new and stays still, ignoring the cursor, small animations and gallery tiles. Sensitivity is yours to set, and it can be turned off for a meeting. You can also capture a slide by hand.
- **Chat attachments.** Attach the current screen or a slide to a chat question. A picture leaves your Mac only for a cloud provider you agreed to send pictures to; otherwise only the text read from it on your Mac is used, and the message says so.
- **The menu bar** offers a detected call with its choices, and shows the running meeting's name, time, sources and video.
- **Chat during a meeting**, including "Catch me up", recognised in English only.

### Library and export
- **Thumbnails in the Library**, in grid and list: a frame from a video, the first slide, a small waveform, or a text preview. They are made in the background, kept on this Mac, and can be turned off in Settings, Storage, which removes them.
- **Better export.** Choose what to export and in which format: the transcript, notes and summary, chat (with sources and which AI answered), and slides (attached, captured automatically, or both), alone or together as a meeting pack. Available from the editor, the Library selection and a finished meeting.

### Fixes
- Capture problems are shown instead of failing silently; a quiet source is no longer reported as a missing permission.
- Notes, names, bookmarks, highlights and speaker names are carried to the finished transcript, and a crash no longer strands them.
- Times in chat answers and in late notes match the recording. If notes or video could not be moved to the finished transcript, it says so.
- A recovered recording no longer claims computer audio that was only silence.
- Buttons such as Stop stay readable when the Earmark window is not in front.
- Meetings use your language and translation settings, and the Detection menu shows its choice.
- Stop works while a meeting is still starting. A finished meeting says when no computer audio arrived. Automatic summaries wait for captures to end and are not made on 8 GB Macs.
- Stopping captions from Live or the menu bar during a meeting stops the meeting rather than silently ending only its transcript.
- A live captions session saved as a transcript can be named.
- A failed merge while summarising now stops the summary instead of leaving part of it out.
- The microphone and audio usage descriptions now say audio never leaves your Mac.

### Privacy
Earmark works on your Mac by default. If you set up another AI provider for summaries or chat, transcript text, and any notes or file text you include, are sent to that provider. Audio and video never leave your Mac. There is still no Earmark account, no analytics and no cloud transcription.

## 1.2.3

### Safer data and a more polished feel
- **Delete Permanently removes everything.** Notes, note history, chat and attached files now go with the transcript. Anything left behind by earlier versions is cleared the next time something is permanently deleted.
- **Notes are safer.** A page that fails to load can no longer be saved over your notes, edits made just before quitting are saved, a summary that finishes late keeps the newer text in History, Undo after a summary behaves, and save errors are shown.
- **Pins, folders and names stay put.** Renaming, tagging, pinning or moving a transcript is no longer reverted when a job, live session or meeting saves it.
- **Moving the library takes attachments with it.** Attached files are now moved and counted in the library size. If you moved your library after attaching files in 1.2.0 to 1.2.2, move the Attachments folder to the new location yourself.
- **Better summaries and chat.** Earmark no longer summarises a file it could not read, one unreadable attachment no longer fails the whole summary, chat ranks passages consistently, a stopped answer stays stopped, and password-protected PDFs are explained.
- **Haptics while you drag.** On a Force Touch trackpad you feel the slide divider snap to its default width, the waveform snap to bookmarks, and a folder accept what you drag onto it.
- **Smoother and more responsive.** Cards and rows answer hover and press, banners and attached files arrive and leave with a short motion (Reduce Motion is respected), and typing in long notes is much faster.
- **Tidier layout.** Slides get more room in short windows by hiding the thumbnail strip, and the language switches in onboarding line up.

## 1.2.2

### Settings fixes
- **Settings switches work again.** In Settings, Meetings (Record video, Quiet hours, the policy picker and the stop timer) could not be turned on: the screen rebuilt its settings every time the app updated and showed the defaults. Settings now keeps its state for as long as the window is open, so every control shows what you chose and keeps it.
- **Per-app meeting settings.** Zoom, Teams, Google Meet and Discord each keep their own Record video, behaviour, quiet hours and excluded words, and each control now has a clear name for VoiceOver.
- **Cleaner permission rows.** Allow and Open System Settings sit side by side instead of stacked, and the microphone and accessibility notices in Audio and Dictation fill the width without a card inside a card.
- **Translation target as a list.** Default target language is now a menu of languages instead of a box that wanted a language code.
- **Keyboard Shortcuts line up.** Every shortcut field is aligned, whether or not the row offers the Fn key.

## 1.2.1

### Performance and fluidity
- **Fixes a freeze on the transcript page.** The whole page (toolbar, menus, transcript) was being redrawn many times a second while a recording played, and switching to Notes, Chat or Files with slides showing rebuilt the slide stage each time. Both are fixed, so opening Chat or Files after leaving a transcript no longer hangs the app.
- **Smoother playback and editing.** The waveform ribbon, the slide thumbnails and the playhead no longer redo their work on every tick. The playhead redraws at 30 frames a second, and long transcripts, Notes and the Live screen stay responsive.
- **Faster Notes.** Typing and moving the cursor no longer restyle the whole page or recompile the formatting rules.
- **Faster Library.** Grouping by date no longer repeats the calendar work for every transcript.
- **Live and Chat.** The input meter on the Live screen and the streaming answer in Chat now redraw only themselves.
- **Tidier layout.** Chat's footnote is no longer cut off, the Library toolbar keeps Select visible in narrow windows, the filter row keeps Clear Filters in view, the sidebar model chip shows its name, and the Files card, folder cards and Files header have consistent spacing.
- **Safer actions.** Clearing a chat, removing an attached file and clearing slide timings now ask first. Reduce Motion is respected when the chat and thumbnails scroll.

## 1.2.0

### Workspace: notes, summaries, slides, chat and folders
- **Folders and pinned items.** Folders are now real: create, rename, give them a named colour (Ember, Teal, Indigo, Amber, Plum, Slate, Blue, Crimson), drag transcripts onto them, and pin a folder or a transcript to keep it under Library in the sidebar. Drag a transcript or a folder onto the sidebar to pin it, drag pinned rows to reorder them, drop a transcript on Library to take it out of its folder or on Recently Deleted to remove it.
- **A new transcript page.** Every transcript now has Transcript, Notes, Chat and Files tabs on the right, with the video or the slides on the left (drag the divider to resize it). Summarise is the one orange button; Export is an ordinary button. The side panel is gone: speakers are in Speakers, and bookmarks, view options, ignored segments and Re-transcribe are in the More menu, so the transcript has the full width.
- **Notes.** Write notes by hand next to the transcript in Markdown: type # for a title, ** for bold, - for a list, - [ ] for a checklist. Lines show formatted as soon as you move off them, Return continues a list, and timestamps jump the recording. Summaries are formatted the same way. Notes autosave and keep a version history.
- **Library.** One click opens a transcript. Select turns on checkmarks (list or grid): pick items, then Delete, Move to folder or Pin, with Undo after a delete. Grouping now works in the grid too, and Date groups read Today, Yesterday, This week, Last week, This month, Last month, then by month and year.
- **Summaries on your Mac.** Summarise writes a structured summary into the notes with Apple Intelligence: for meetings, discussion points, decisions, action items and risks; for lectures, key concepts, definitions, deadlines and review questions. Your own notes are read as part of it, the page as it was is kept in History, and Undo is one click. Nothing leaves your Mac.
- **Slides and files.** Attach a PDF or images, view the slides instead of the video, page with the arrow keys, link slides to moments in the recording, and summarise each file. For PowerPoint or Keynote, export to PDF first.
- **Chat.** Ask questions about a recording, its notes, summary and attached files. Answers say where they came from, with sources you can click, and say so when something is not stated. Choose Everything or Summary and notes only.
- **During a meeting.** While a meeting is being transcribed or recorded you can open Notes and chat from the Meetings page or the menu bar, write notes, add slides and ask about what was said so far. Summarise unlocks when the meeting ends. Everything you add moves to the final transcript.
- **Menu bar and Settings.** Detect meetings is in the menu bar. A new Intelligence pane in Settings shows whether Apple Intelligence is ready and sets summary style, language, automatic summaries and chat history.
- Note: after this update an older version of Earmark cannot open your library, so do not downgrade. Summaries and chat need a Mac with Apple Intelligence turned on and a language it supports (Sinhala and some others are not supported yet); everything else works without it.

## 1.1.3

### Fixes
- A call is now listed once on the Meetings page. A Google Meet call used to appear three times: as a detected-meeting banner, as a current-meeting card and under Available now. Names read "Google Meet call detected" and "Discord meeting detected" instead of "Meet meeting detected".
- Each meeting now appears once. Recording or transcribing a call used to leave two entries in the Library, a "Live captions" draft and the meeting itself. The draft is no longer listed or searched once the meeting transcript exists, including for meetings you already have.
- The menu bar says "Discord meeting detected", "Google Meet call detected" and so on instead of calling everything Zoom or Teams.

## 1.1.2

### Google Meet, Discord and Detect meetings
- Google Meet calls in Chrome, Edge, Brave, Arc, Vivaldi, Opera and Firefox are recognised and can be transcribed or recorded, with no Google account, sign-in or browser extension. Earmark only reads whether the browser is using your microphone and the title of its windows, which needs the Accessibility permission Dictation already asks for.
- Discord voice and video calls are supported like Zoom and Teams.
- A new Detect meetings button on the Meetings page looks again right now and lists every call that can be transcribed, including a browser call Earmark could not tie to a service (Safari included). Each row has Transcribe and Transcribe and record. If nothing is found it says what it looked at.
- One Detection menu on the Meetings page sets what Earmark does for each of Zoom, Teams, Meet and Discord.
- Meetings and recordings are named after the service: "Discord meeting", "Google Meet", "Browser call" and so on, in the transcript title and in the recording's folder name. Discord calls were wrongly called Teams.
- A call that is only transcribed (not recorded) is now saved as a meeting under the same name, not as an anonymous live-captions session.
- The final transcript of a meeting keeps the language that live captions already heard. With language detection on, a short English call could come out in the wrong script.
- Detect meetings is also in the menu bar.
- In Meetings, clicking anywhere on a past meeting opens its transcript.
- Note: after recording a Meet or Discord meeting, older versions of Earmark cannot open that meeting, so do not downgrade.

## 1.1.1

### Fixes and polish
- The last lines of a transcript can now be scrolled into view. In the video layout they used to sit behind the player bar.
- Speakers, Translate, Re-transcribe, Bookmarks, View options and the inspector cards open their panel right next to the button you used, inside the window. They no longer open somewhere else in the app.
- Re-transcribe keeps its Start button in view while the options scroll.
- Home now has the same margins as Queue, Meetings, Live and Library.
- Buttons on the orange accent are readable in dark mode.
- Links use Earmark's accent colour instead of system blue.
- Speaker colours match between the inspector, the transcript and the Library.
- Replacements has visible text fields and clear option checkboxes.
- The Export sheet opens on its main action, not inside the preset field.
- Smaller touches: the Dictation card explains how to set it up, colour swatches are easier to hit, Storage shows 0 KB instead of Zero KB, the Settings window no longer shows a bar at the top, and About Earmark moved to the Help menu.

## 1.1.0

### New speech models
- **Qwen3-ASR 0.6B and 1.7B** for 30 languages, alongside the unchanged Sinhala specialist.
- **Parakeet** v3, Ultra and Redux (25 European languages, word timing). Redux compiles on first use, which can take several minutes once.
- **Parakeet EOU**: a small English streaming model that ends each utterance when you pause.
- **Nemotron 3.5 Streaming**: native live captions in 28 languages.
- **Voxtral Mini Realtime**: streaming captions and files in 13 languages (needs a larger Mac).
- **Cohere Transcribe**: file transcription in 14 languages.
- **Canary 1B v2**: file transcription in 25 European languages. Recognition only.

### New translation models
- **NLLB-200** now covers about 200 languages and scripts instead of six (experimental, non-commercial).
- **MADLAD-400** runs natively, for 27 languages including Sinhala.
- **OPUS direction packs** for English with German, French and Spanish, both ways.
- **Hy-MT2** (1.8B, 7B) and **TranslateGemma** (4B, 12B), offering only the directions that passed Earmark's quality checks: English with German, French and Spanish, and Japanese and Chinese into English (Hy-MT2 7B also English to Japanese). TranslateGemma requires accepting the Gemma terms.

### Live translation and routing
- Live has an independent **Translate captions** switch with source and target pickers and a readiness message.
- Your chosen translation engine is honored everywhere. Translation lag is bounded: stale partials are dropped, finals kept, and the original caption stays if translation fails.
- Apple Speech readiness is checked for the language you selected; Apple Translation packs are shown separately from speech assets.

### Models page
- A compact page with recommendations and installed models, plus a searchable **Add models** browser grouped by family showing languages, streaming mode, size, memory and licence.
- **Add from Hugging Face** accepts links to the exact reviewed checkpoints only, pinned to a fixed revision.
- Custom licences (Gemma, OpenMDW, NVIDIA Open Model) are named plainly and need your acknowledgement before download.
- Large models load one at a time; starting one releases idle ones.

### Known limits
- Most new models are experimental. Accuracy was checked on real recordings, mostly English, so quality in other languages varies.
- **Not included:** Seamless M4T v2 and overlapping-speech recognition (Multitalker). Neither has a reliable native Mac runtime or passed its quality bar; both are planned for a later release.
- Hy-MT2 and TranslateGemma do not offer English into Chinese (and only Hy-MT2 7B offers English into Japanese) because those directions did not pass the quality checks.
- Cohere and Canary have no live mode or word timing; Canary never translates speech.
- Physical 8 GB and 32 GB Macs have not been measured, and microphone, system-audio and meeting capture were not re-tested on the signed app for this release.

### Install
Requires macOS 26 or later on Apple silicon. Earmark is self-signed and **not notarized**: open the DMG, drag Earmark to Applications, then approve the first launch with **Open Anyway** in System Settings, Privacy and Security (or `xattr -dr com.apple.quarantine /Applications/Earmark.app`). Existing installations can update through Settings, General, Check for Updates.

## 1.0.1 (23 November 2026)

- Zoom and Teams policy menus update their labels and selected options immediately.
- Transcripts saved without audio or video show "No recording"; Relink is reserved for recordings that went missing.
- Removed the unwanted sidebar toggle and its empty background from the main window and Settings, including after reopening.
- Compatibility fixes for building with the macOS 26 SDK.

## 1.0.0 (23 November 2026)

Private, on-device transcription for Mac: files, live captions, dictation and meetings. Batches with language, model and speaker choices; live captions overlay; dictation; Zoom and Teams capture (ask first by default); a waveform editor with original, translated and bilingual views; speaker identification; Sinhala (experimental); export to TXT, Markdown, DOCX, PDF, JSON, CSV, SRT and VTT.
