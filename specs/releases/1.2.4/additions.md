# 1.2.4 additions (owner, 2026-12-06): all ship in 1.2.4

Owner's words, condensed. Everything must work seamlessly, have good UI and UX, and "wow" a first-time user.

## N1. Resizable divider in the meeting screen
While a meeting runs, the divider between the notes and the right panel (Transcript, Chat, Slides) can be dragged to resize. Min widths, remembered, double-click resets, keyboard accessible, snap to the default with a haptic (haptics only on drag/snap).

## N2. Attach the screen or a slide to a chat message
- In the chat box, an icon to the left of Send. When video is recording during a meeting, it turns on "attach the current screen": the message goes with the current frame of the recorded window, so the AI has what is on screen as context. A slide can be attached too (from the deck). Works in the running meeting and in the transcript view (frame at the playhead, or a slide).
- Must be handled correctly for every AI: Apple Intelligence (text model: use text read from the image on this Mac and say so), Claude API and OpenAI API (image input), Claude Code and Codex (image input only if the CLI supports it with tools locked down, otherwise the text read from the image, said plainly).
- Privacy: an image leaves the Mac only for a cloud provider the user consented to, with an explicit "includes screen images" line in its consent; a preview chip with remove before sending; only the recorded meeting window, never the whole display; stored with the message and removed with the transcript; sizes limited; an indicator on the message shows an image was sent and to whom.

## N3. Floating controls can be moved
The floating panel can be resized with Control-drag but cannot be moved. Make it draggable (by its background or a handle), remember position per display, keep on screen, snap to edges with a haptic.

## N4. Automatic slide capture
While a meeting records video, Earmark watches the recorded window. When the content changes to a new stable view (a new slide, a new shared document or screen), it saves a slide capture to the meeting's deck with the time, automatically. Must avoid noise: ignore cursor, small animations, active-speaker highlights and gallery-view video tiles; wait for the picture to settle; skip duplicates; limits and sensitivity setting; on/off in the meeting screen and Settings; the user can delete or undo captures; shows count and thumbnails. Works for any app or window being recorded.

## N5. Connection loss is not the end of a meeting
Losing the connection during a call (Zoom and others) must not be treated as the meeting ending. Earmark keeps the meeting, shows "Connection lost, waiting to resume", pads the gap, and when the connection and call return it resumes the same meeting (same transcript, notes, files, video joined) instead of starting a new one or counting down to stop. A real end still stops after the countdown. A resume window (default 10 minutes, adjustable) after which it is treated as ended. Handles: network down, the app reconnecting, the app crashing and relaunching, Mac sleep/wake, output device changes. Live captions and recording continue or pause sensibly meanwhile.

## N6. Better export
Export must let the user choose what to export and in which format: the transcript, the notes (and summary), any or all chat messages (with sources and the AI that answered), and the slides: the files attached, the slides captured automatically during the meeting, or both (as a PDF deck, as images, and as a combined pack). A "meeting pack" exports several of these together in one folder or archive with sensible names. Works from the transcript view and from a finished meeting, for a single transcript and for several selected ones; honours speaker names, timestamps and language; previews what will be included; remembers the last choices; handles large decks and missing items gracefully; nothing leaves the Mac. Slides that are only available if present: the options are shown disabled with the reason when the meeting has none.

## N7. Thumbnails in the Library
Like the Meetings screen, the Library shows a meaningful thumbnail for every transcript, in grid and list: for a recording with video, a representative frame; for a transcript with slides or captured slides, the first slide; for audio, a small waveform; for a transcript with none of these, a short text preview (title plus first lines) or a type glyph. Generated lazily off the main thread, cached on disk (small, bounded, invalidated when media or slides change, rebuilt when missing), no stutter while scrolling, works for imported files, meetings, live captions and folders (a folder shows a small collage or count), Recently Deleted, and search results. Respects privacy: thumbnails stay on the Mac, are removed with the transcript and with a library move, and a "hide thumbnails" setting exists for screen sharing. Dark/light, Reduce Motion, accessibility labels describing the thumbnail kind.
