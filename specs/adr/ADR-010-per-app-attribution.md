# ADR-010: attributing audio processes to apps

Status: **Accepted** (decision 6 of the [1.2.4 plan](../releases/1.2.4/plan.md), approved by the owner on 2026-12-05). Implemented in `AudioCapture`. Gate G0, which proves on hardware that audio can be isolated and followed per app, **has not run**.

## Context

A Core Audio process tap names processes, and a user names apps. Chromium, Electron and Zoom play sound from helper processes, and WebKit web content plays from system XPC services shared by every app that shows a web view. Up to 1.2.3 a bundle-ID prefix decided: it missed helpers, and the `com.apple.WebKit` prefix used for Safari captured every app's web audio and not Safari itself (register B-02, B-03). The [idle process listing](../research/1.2.4/e14-process-attribution.md) (spike E14) showed which public facts identify each kind of process.

## Decision

`AudioAppResolver` takes the first rule that answers:

1. the process is itself an ordinary app;
2. the outermost `.app` containing its executable;
3. an ordinary ancestor, only if the executable is inside its bundle or both bundle IDs share a vendor (Apple's prefix proves nothing);
4. for an XPC service only, the responsible process, read with `responsibility_get_pid_responsible_for_pid`;
5. for WebKit only, the helper's localized name, when it begins with exactly one running app's name.

Otherwise the process is unattributed: it is not offered, and it matches a chosen app only if its own bundle ID is exactly that app's (never for WebKit). There is no bundle-ID prefix guess. Apps are stored by bundle ID, never by process or object ID. Safari's target is `com.apple.Safari`, and the value older versions stored is read as it.

**The private call.** Rule 4 uses a function Apple does not document. It is looked up with `dlsym` and never linked. If it disappears, web content of other apps goes unattributed except where rule 5 answers, and nothing else changes. Earmark is not distributed through the Mac App Store ([ADR-005](ADR-005-distribution.md)). The owner accepted the call; the alternative was to offer no Safari or web-view audio at all.

## Used by

The process tap and the quiet check, the ScreenCaptureKit filter, meeting detection of shared web content, and `AudioAppDirectory` (the list a future picker would show; it polls once a second while observed, and nothing shows it yet).

## Not proven or not built

- Which processes actually carry call and playback audio, macOS 26.x, Teams, FaceTime and Phone (spikes E7, E14).
- A tap takes the processes present when it starts. A helper or a second chosen app that starts later is not heard until the reconciler (plan task 2.3) exists.
- No interface offers a per-app choice beyond a meeting's own app.

## Consequences

A macOS update can change any of this without notice. The rules are tested with fixtures, so a new observation is a new fixture. If gate G0 fails for native or Chromium apps, per-app capture is cut and this resolver remains only for detection (plan section 5).
