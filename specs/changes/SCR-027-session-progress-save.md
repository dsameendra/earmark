# SCR-027: saving a running session without overwriting other changes

Status: **applied on `feature/1.2.4-video`**, for the owner to confirm. Fixes register item B-76.

## Problem

A live session's checkpoint read the transcript, copied the fields others own onto its own header and saved the whole
row. A rename, a pin or a move to Recently Deleted made between the read and the save was undone.

## Change

Additive. `TranscriptRepository` gains `saveSessionProgress(_:)`: insert the header when there is none, otherwise change
only `duration`, `languages`, `speakers` and `modifiedAt`. Everything else stays as stored. SQLite does it in one
statement. A default implementation (read, then save) keeps other conformers compiling; it is not atomic and is meant for
fakes.

The checkpoint no longer clears `mediaAssetID` or `revisionOf` either.

## Tests

`PersistenceTests` (stored fields are kept, session fields move) and the live-session tests.
