# SCR-037: save chat answers to Obsidian

Status: implemented, pending owner acceptance.
Reason: chat answers are worth keeping next to the notes. Users can already send Notes to Obsidian (SCR-036); chat has only Copy.

## Change

- Add **Save to Obsidian** to each chat answer (a button beside Copy, and an item in the answer's context menu) and to the Chat header (the whole conversation).
- Reuse the Obsidian save sheet, vault lookup, folder picker, collision choice and staged writer from SCR-036. The sheet offers **This answer** or **Whole conversation** when it is opened from an answer, shows how many answers it includes, and has no transcript option.
- Write one Markdown note under a `Chat/` folder next to `Summary/` and `Transcript/` in the chosen destination folder.

## Note format

YAML frontmatter (title, date, source `Earmark`, tag `earmark-chat`, the recording's title, and the AI providers that answered), a heading naming the recording, and for each answer: the question as a heading (the full text as a quote when it is long or has several lines), the answer, and an italic line with the provider and the sources (for example `12:52`, `Slide 12`, `Notes`). Headings inside an answer move down two levels. A general-knowledge paragraph keeps the label the app shows ("General knowledge, not from this transcript", plus "May be wrong, check it." for Apple Intelligence) so what the recording said is never mixed up with what was added.

## Contracts

No `AppCore` changes. Chat messages, sources and routes are read from the existing `ChatModel`. Settings keys are those of SCR-036.

## Data and privacy

Local files only; no network request. The note names the provider that answered. Pictures attached to a question are not exported. Earmark's chat history is never modified.
