# E14: which processes belong to which app (listing only)

Date: 2026-12-05. For the [1.2.4 plan](../../releases/1.2.4/plan.md), spike E14. Tool: `scripts/research/list-audio-processes.swift` (rerun with `swift scripts/research/list-audio-processes.swift`). It only reads properties: no tap, no recording, no permission prompt. No app was started for it. It prints meeting apps and browsers only; every other process was filtered out inside the tool.

**Limits.** One Mac, macOS 27.2.1 (26B131). The apps were open but **idle**: every process reported running 0, input 0, output 0. So this shows how the processes that are connected to Core Audio can be attributed, **not** which of them carry call or playback audio. That, macOS 26.x, Teams and FaceTime still need the owner: run the tool again while each app is in a test call or playing (E7, E14), and add the rows here.

## Observed

| Audio process bundle ID | Parent | Responsible process (private call) | `NSRunningApplication` | Where the executable is |
|---|---|---|---|---|
| `com.google.Chrome` | launchd | itself | regular, "Google Chrome" | `Google Chrome.app` |
| `com.google.Chrome.helper` (two) | Chrome | Chrome | one accessory, one none | nested `.app` under `Google Chrome.app/Contents/Frameworks/…/Helpers` |
| `com.hnc.Discord` | launchd | itself | regular | `Discord.app` |
| `com.hnc.Discord.helper` (two) | Discord | Discord | one accessory, one none | nested `.app` under `Discord.app/Contents/Frameworks` |
| `com.hnc.Discord.helper.Renderer` | Discord | Discord | accessory | the same |
| `us.zoom.xos` | launchd | itself | regular, "Zoom" | `zoom.us.app` |
| `us.zoom.caphost` | Zoom | Zoom | accessory | `zoom.us.app/Contents/Frameworks/caphost.app` |
| `com.apple.WebKit.GPU` | launchd | **Zoom** | accessory, "Zoom Graphics and Media" | system cryptex |
| `com.apple.WebKit.GPU` | launchd | **Safari** | accessory, "Safari Graphics and Media" | system cryptex |
| `com.apple.avconferenced` | launchd | itself | none | `/usr/libexec` |
| `com.apple.TelephonyUtilities` | launchd | itself | prohibited, "callservicesd" | system framework |

Two further `com.apple.WebKit.GPU` processes belonged to apps outside the list (hosts withheld). Safari itself (`com.apple.Safari`) was running but had **no audio process of its own**. Teams and FaceTime were not running.

## What it supports

1. **The outermost `.app` in the executable path** attributes every Chrome, Discord and Zoom helper, whatever its bundle ID. The innermost one would name the helper.
2. **WebKit web content cannot be attributed by path, parent or bundle ID.** Its parent is launchd and its path is in the system. Only the responsible process told Safari's from Zoom's and from other apps'.
3. So a `com.apple.WebKit` prefix, as used for Safari up to 1.2.3, captured **every** app's web audio and not `com.apple.Safari` itself. Safari must be matched through attribution.
4. The helper's localized name ("Safari Graphics and Media") is a usable fallback if the private call disappears. It is localized (the suffix differs by system language) and its stem need not be the app's name, so it is only accepted when it names exactly one running app.
5. The two call daemons are their own responsible process: nothing ties them to FaceTime or Phone. They stay unattributed until E7.
