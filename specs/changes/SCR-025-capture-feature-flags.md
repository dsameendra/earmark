# SCR-025: capture feature flags

Status: **applied on `feature/1.2.4-engine`**, for the owner to confirm. The owner authorised building the parts of 1.2.4 that were gated on hardware spikes; this keeps each of them switchable.

## Change

Additive. New file `AppCore/CaptureFeatures.swift` (Foundation only): `CaptureFeatures`, a set of named booleans with `off`, `releaseDefaults`, `resolved(overrides:)` and `current(_:)`, which reads the hidden defaults key `capture.features`. No existing type changes.

It lives in `AppCore` because `AudioCapture`, `Permissions`, `Meetings`, `Features` and `App` all read it and no new package edge is allowed.

## Rules

- A flag that is off gives the behaviour without that flag.
- `App` reads the key once at launch and passes the value down. Library initialisers default to `off`.
- Each flag, its deciding spike and its default if the spike fails are in the plan's "release defaults" table.

## Tests

`CaptureFeaturesTests`, and per flag in the package that reads it.
