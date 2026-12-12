<div align="center">

<img src="Brand/preview/icon-Dark-128.png" width="112" height="112" alt="Earmark app icon (dark variant)">

# Earmark

### Listen once. Keep what matters.

Local transcription, live captions and an editor for the moments worth keeping.

**macOS 26+ · Apple silicon · Works on your Mac by default · Version 1.2.7**

[Website](https://dsameendra.github.io/earmark/) · [Features](#features) · [Screenshots](#screenshots) · [Privacy](#privacy-and-permissions) · [Getting started](#getting-started) · [Changelog](CHANGELOG.md) · [Build](#building-from-source)

</div>

https://github.com/user-attachments/assets/679c9f24-2838-49c6-81ed-cfa70a24f63c

Earmark turns audio and video into searchable, editable transcripts on your Mac. Transcribe a recording, follow a live conversation, capture a meeting or dictate into another app, then refine, ask questions of and export the result.

> Earmark works on your Mac by default. If you set up another AI provider for summaries or chat, transcript text, and any notes or file text you include, are sent to that provider. Audio and video never leave your Mac. There is no Earmark account, no analytics and no cloud transcription.

**Install note:** Earmark is distributed without a paid Apple Developer account. Releases are signed with a self-signed certificate and are **not notarized**, so macOS asks you to approve the first launch (see [Getting started](#getting-started)). Remaining device acceptance checks are tracked in the [release checklist](specs/qa/release.md).

## Features

- **Files and batches.** Drop audio, video or folders into a persistent queue. A short Transcribe sheet lets you pick the language (one, several or auto-detect), the model and whether to identify speakers before anything starts. Pause, resume, reorder, retry or clear jobs while keeping saved transcripts.
- **Meeting capture.** Zoom, Teams, Google Meet (in Chrome, Edge, Brave, Arc, Firefox and similar, no Google account involved) and Discord calls are found automatically, with an ask-first default per app. Choose the microphone, per-app computer audio and video (through the system picker) before you start; write notes, read the transcript, ask questions and capture slides automatically while the call runs; resume after a lost connection; recover a recording after a crash.
- **Live captions and dictation.** Caption microphone audio, system audio or both in a floating overlay you can place on any display. Use a global shortcut to dictate into the focused app, with quick controls in the menu bar.
- **An editor tied to playback.** A waveform scrubber with speaker and bookmark markers, zoom and pan, and one shared player that keeps playing in a mini-player when you leave the transcript. Click words to seek, edit text, rename and reassign speakers, add earmarks, and find or replace text.
- **Speakers and languages.** Identify speakers with an optional expected count and re-run them later without losing your edits. Re-transcribe a whole transcript or a selection in one or several languages, and view original, translated or bilingual text in segments or paragraphs.
- **Models that explain themselves.** Pick a model per use (files, live, dictation) from the sidebar. Each model lists what it supports, unsupported choices are greyed out with a reason, and the best option for your Mac is marked Recommended. Downloads check disk space and licences first.
- **A useful library.** Search titles and transcript text, organize with folders and tags, restore recently deleted items and relink missing media. Ignore rules and replacements preserve the source.
- **Flexible export.** TXT, Markdown, DOCX, PDF, JSON, CSV, SRT and VTT, or a whole meeting pack (transcript, notes and summary, chat with sources, slides and, since 1.2.6, the video), as a folder or zip, with reusable presets such as Meeting pack and Video only. Notes, and chat answers, can also be saved as Markdown into the active Obsidian vault, with the transcript as a separate linked file.
- **Save to Obsidian (1.2.7).** Save notes, summaries and chat answers as Markdown into the open Obsidian vault through Obsidian's official local CLI (or a folder you choose in Settings, Export Defaults). Browse existing folders or create one from the save sheet. Earmark keeps summaries in `Summary/`, optional transcripts in `Transcript/` (linked from the summary note) and chat answers in `Chat/`, never overwrites silently, and leaves its own notes, transcript and chat unchanged. No Obsidian account, plugin or upload is involved.
- **Smooth on long recordings (1.2.1).** The transcript page, playback, Notes, Chat, the Library and Live captions do less work on every frame, so hour-long recordings stay responsive.
- **Notes, summaries, slides, chat and folders (1.2).** Write notes beside any transcript, attach PDF slides, summarise a meeting or lecture with Apple Intelligence on your Mac (the default), and ask questions with sources. Pin folders and transcripts in the sidebar. Works during a live meeting too. In 1.2.4 you can choose another AI for summaries and chat; see below.
- **More models, honestly labelled (1.1).** Speech: Apple Speech, Whisper, Qwen3-ASR, Parakeet (v3, Ultra, Redux, EOU), Nemotron 3.5, Voxtral Realtime, Cohere Transcribe and Canary. Translation: Apple Translation, NLLB-200, MADLAD-400, OPUS packs, Hy-MT2 and TranslateGemma. Live captions translate with their own switch. Most new models are experimental and list only the languages and directions that were verified. See the [changelog](CHANGELOG.md).
- **Choose your AI (1.2.4, 1.2.5).** Apple Intelligence on your Mac stays the default. You can add Claude API or OpenAI API with your own key, or your own Claude Code or Codex installation (Codex runs inside a restricted macOS sandbox), chosen separately for summaries and chat, only after you agree to what is sent. Each answer says which AI wrote it.
- **Meeting videos, cleanup and better answers (1.2.6).** Choose where meeting videos are saved and show them in Finder; optionally remove old videos automatically (off by default, moved to the Trash, transcripts, notes, slides, chat and summaries are never removed); export the video itself; chat answers are formatted, and when the transcript does not answer, a labelled general-knowledge paragraph follows. Launching, slides and the Library are faster.
- **Private by default.** Audio and video never leave your Mac, and there is no Earmark account, no analytics and no cloud transcription. If you add another AI for summaries or chat, text goes to that provider, only after you agree. Models download when you choose; automatic update checks require opt-in.

## Screenshots

<table>
  <tr>
    <td width="50%" align="center"><img src="docs/assets/screens/workspace-dark.webp" width="480" alt="Transcript page with slides on the left and Transcript, Notes, Chat and Files tabs on the right"><br><b>A workspace for every recording</b><br><sub>Slides or video beside the transcript, notes, chat and files.</sub></td>
    <td width="50%" align="center"><img src="docs/assets/screens/meetings-dark.webp" width="480" alt="The Meetings screen during a recording with audio meters, notes, and Transcript, Chat and Slides tabs"><br><b>Meetings built for the call</b><br><sub>Per-app audio, video, notes, chat and automatic slides.</sub></td>
  </tr>
  <tr>
    <td width="50%" align="center"><img src="docs/assets/screens/editor-dark.webp" width="480" alt="Transcript editor with speaker labels and audio playback"><br><b>Listen and edit</b><br><sub>Transcript, speakers and playback stay together.</sub></td>
    <td width="50%" align="center"><img src="docs/assets/screens/library-dark.webp" width="480" alt="Library with folder cards, filters and transcripts"><br><b>Keep it organised</b><br><sub>Folders, pins, Select mode and filters.</sub></td>
  </tr>
  <tr>
    <td width="50%" align="center"><img src="docs/assets/screens/export-dark.webp" width="480" alt="Export sheet with transcript, notes, chat, slides and video choices"><br><b>Export what you need</b><br><sub>Eight formats, a meeting pack and a Video only preset.</sub></td>
    <td width="50%" align="center"><img src="docs/assets/screens/chat-dark.webp" width="480" alt="Chat tab showing Apple Intelligence answering on this Mac"><br><b>Ask your recording</b><br><sub>Answers with sources, from the AI you chose.</sub></td>
  </tr>
</table>

Screenshots use demo content. The website has every screen in light and dark: https://dsameendra.github.io/earmark/.

## Privacy and permissions

Earmark asks for permissions only when a feature needs them: microphone, system audio recording, Accessibility (dictation insertion), notifications (meeting prompts). If one is denied, the feature shows an inline **Request access** button; for a stale entry run `tccutil reset <Service> lk.dumindu.earmark.Earmark` and relaunch. Nothing leaves your Mac except model downloads you start, update checks you opt into and, only if you choose and agree, text sent to the AI provider you set up (Claude API, OpenAI API, Claude Code or Codex). Apple Intelligence on your Mac stays the default.

## Getting started

1. Download `Earmark-1.2.7.dmg` (the latest DMG) from the [Releases page](https://github.com/dsameendra/earmark/releases/latest), open it, drag **Earmark** into **Applications**, then launch it. Because the app is self-signed and not notarized, macOS blocks the first launch. Either:
   - open **System Settings → Privacy & Security**, scroll to the Earmark message and click **Open Anyway** (then confirm); or
   - run `xattr -dr com.apple.quarantine /Applications/Earmark.app` in Terminal, then open it normally.

   You only need to do this once per download; updates delivered inside Earmark are verified with an EdDSA signature and do not repeat the prompt. Check the published SHA-256 against the DMG if you want to confirm the download.
2. Follow the welcome flow and choose a speech model in **Settings → Models**. Model weights are downloaded separately from the app.
3. Allow microphone or system-audio access when using capture. Dictation also needs Accessibility access; **Settings → Privacy & Permissions** explains each permission.
4. Drop a recording onto Home, or start Live captions or meeting capture. Reopen the welcome from **Settings → General** or **Help**.

Language support depends on the selected engine and installed language packs. Translation runs locally using Apple's translation packs or the bundled native runtime; no user-installed Python is required.

## Building from source

Install Xcode with macOS 26 SDK support, its command-line tools and [XcodeGen](https://github.com/yonaskolb/XcodeGen), then:

```sh
project="$(scripts/project.sh)"
open "$project"
```

Choose the **Earmark** scheme and **Debug**, then Run. The project is generated in the local build cache to avoid cloud-synced Documents file-coordination stalls. Normal launches use real services; use a consistent signing identity when testing permission persistence.

```sh
scripts/check.sh unit   # serial package suites and dependency boundaries
scripts/check.sh build  # Debug app build
scripts/check.sh ui     # isolated UI flows with mock services
scripts/release.sh local  # local review DMG and verification reports
scripts/release.sh selfsigned  # self-signed, un-notarized release DMG (see packaging guide)
```

See [packaging and release](specs/qa/release.md), [manual acceptance](specs/qa/manual.md) and the [project specifications](specs/product/product.md) for details.

## Repository map

| Path | What it holds |
|---|---|
| `App/` | The thin app target, composition root and system integrations |
| `Packages/` | 18 local Swift packages (AppCore contracts, engines, capture, UI features, DesignSystem) |
| `NativeRuntime/` | Source and build notes for the bundled translation helper |
| `Brand/`, `App/Earmark.icon` | App icon, menu bar glyphs and brand sources |
| `scripts/` | Build checks, release packaging, signing, appcast and DMG tooling |
| `specs/` | Product spec, architecture, decisions (ADRs), change requests, design, research, release plans and QA records ([index](specs/README.md)) |
| `docs/` | The GitHub Pages website, deployed from `main` |
| `UITests/`, `fixtures/` | UI tests and small test fixtures |
| `archive/` | Retired proof-of-concept spikes, kept for reference |

## Support

Earmark is free and open source. If it saves you time, you can [support its development on Ko-fi](https://ko-fi.com/dsameendra) ☕.

## License

Earmark's source is [MIT licensed](LICENSE). Downloaded models and bundled dependencies have their own licences, shown in Model Manager and the app's notices. In particular, NLLB model weights are **CC-BY-NC-4.0**; the app's licence does not override that restriction. Native translation build details are in [NativeRuntime](NativeRuntime/README.md).
