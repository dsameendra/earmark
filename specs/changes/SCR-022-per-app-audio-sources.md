# SCR-022: per-app audio sources

Status: **Accepted** (the owner approved the plan on 2026-12-05). **Applied to `AppCore`:** every type and case below, with `MockAudioAppListing`. **Applied in behaviour:** `interrupted`, the chunk-time rule on `AudioChunk` and `CaptureConfiguration.originHostTime` (1.2.4 Stage 1). Since `feature/1.2.4-engine`: the tap emits `waitingForApp`, `quiet`, `reconnecting` and `permissionSuspected` and no longer `.silent`; `SystemAudioSource` conforms to `RetargetableAudioSource`; the App lends a meeting's `SharedAudioSource` branches to its captions (behind a flag, SCR-025); `LiveSessionEvent` gained `captureState`. **Not applied yet:** no session implements `changeComputerAudio`; `Meeting.capturedAudio` is written at capture start (1.2.4: the meeting app or all apps) and read by the past-meeting description; `AudioCapture.SystemAudioTarget` is not replaced (it gained `apps` and `allExcept`); the other changes listed under "outside AppCore" are applied only where the plan's Progress says so. Gate G0 has not run: if it cancels per-app capture, `computer`, `apps` and the listing protocols are removed again (see "Order of application").  
Reason: Earmark 1.2.4 per-app audio capture ([plan](../releases/1.2.4/plan.md)). `CaptureSource` can express one app only, no mic plus app and no exclusion, and a running source cannot say that it is waiting, quiet or reconnecting.

## Change

All changes are additive. No existing case, property or initialiser is removed or renamed. `.app` and `.micAndSystem` stay, undeprecated, because warnings are errors and they are still used.

### New file `AppCore/CaptureSources.swift` (Foundation only)

```swift
/// An app the user chose. Identified by the app's bundle ID, never by a process or object ID.
public struct CapturedApp: Hashable, Codable, Sendable, Identifiable {
    public var bundleID: String
    /// Kept so the app can be named while it is not running.
    public var name: String
    public var id: String { bundleID }
    public init(bundleID: String, name: String) {
        self.bundleID = bundleID
        self.name = name
    }
}

/// What a computer-audio lane hears. A struct (not an enum with payloads) so the stored JSON stays stable.
public struct ComputerAudio: Hashable, Codable, Sendable {
    public enum Mode: String, Codable, Sendable { case allApps, chosenApps, allExcept }
    public var mode: Mode
    /// The chosen or excluded apps; empty for `.allApps`. Unique by bundle ID, in the order chosen.
    public var apps: [CapturedApp]

    public init(mode: Mode, apps: [CapturedApp] = []) {
        self.mode = mode
        var seen = Set<String>()
        self.apps = mode == .allApps ? [] : apps.filter { seen.insert($0.bundleID).inserted }
    }

    public static let allApps = ComputerAudio(mode: .allApps)
    public static func chosen(_ apps: [CapturedApp]) -> ComputerAudio { ComputerAudio(mode: .chosenApps, apps: apps) }
    public static func allExcept(_ apps: [CapturedApp]) -> ComputerAudio { ComputerAudio(mode: .allExcept, apps: apps) }

    /// False for chosen apps with nothing chosen. `allExcept` with nothing excluded is valid and means all apps.
    public var isValid: Bool { mode != .chosenApps || !apps.isEmpty }
}

public struct MicrophoneChoice: Hashable, Codable, Sendable {
    /// `nil` follows the system default input.
    public var deviceUID: String?
    public init(deviceUID: String? = nil) { self.deviceUID = deviceUID }
}

/// What was actually asked of a meeting capture, stored for labels and recovery.
public struct CapturedAudioInfo: Hashable, Codable, Sendable {
    public var microphone: Bool
    public var computerAudio: ComputerAudio?
    public init(microphone: Bool, computerAudio: ComputerAudio?) {
        self.microphone = microphone
        self.computerAudio = computerAudio
    }
}

/// One user-facing app that is running or producing audio, helpers folded in.
public struct AudioApp: Hashable, Sendable, Identifiable {
    public var bundleID: String
    public var name: String
    public var bundleURL: URL?  // for the icon
    public var isRunning: Bool
    public var isPlaying: Bool
    public var id: String { bundleID }
    public init(bundleID: String, name: String, bundleURL: URL? = nil, isRunning: Bool, isPlaying: Bool) {
        self.bundleID = bundleID
        self.name = name
        self.bundleURL = bundleURL
        self.isRunning = isRunning
        self.isPlaying = isPlaying
    }
}

/// Lists apps for the picker. Needs no permission. Earmark itself is never listed.
public protocol AudioAppListing: Sendable {
    func apps() async -> [AudioApp]
    /// The current list, then every change.
    func updates() -> AsyncStream<[AudioApp]>
}

/// Maps an audio process to the app a user would name, or nil when it cannot be told.
public protocol AudioProcessAttributing: Sendable {
    func appBundleID(forProcess pid: Int32, bundleID: String) -> String?
}

/// A running source whose computer-audio choice can be changed without ending its stream or timeline.
public protocol RetargetableAudioSource: AudioSource {
    func retarget(to audio: ComputerAudio) async throws
}
```

### `AppCore/Services.swift`

```swift
public enum CaptureSource: Hashable, Codable, Sendable {
    case mic(deviceUID: String?)
    case system
    case app(bundleID: String)
    case micAndSystem(deviceUID: String?, lanes: Bool)
    /// SCR-022: computer audio, with the microphone as a second lane when given.
    case computer(ComputerAudio, microphone: MicrophoneChoice?)
}

extension CaptureSource {
    /// The two independent parts every case describes, so consumers switch in one place.
    public var microphone: MicrophoneChoice? {
        switch self {
        case .mic(let uid), .micAndSystem(let uid, _): MicrophoneChoice(deviceUID: uid)
        case .system, .app: nil
        case .computer(_, let microphone): microphone
        }
    }
    public var computerAudio: ComputerAudio? {
        switch self {
        case .mic: nil
        case .system, .micAndSystem: .allApps
        case .app(let id): .chosen([CapturedApp(bundleID: id, name: id)])
        case .computer(let audio, _): audio
        }
    }
}

public protocol LiveSessionControlling: Sendable {
    // existing requirements unchanged, plus:
    /// Changes what the running session's computer lane hears. Throws if there is no such lane.
    func changeComputerAudio(to audio: ComputerAudio) async throws
}

extension LiveSessionControlling {
    public func changeComputerAudio(to audio: ComputerAudio) async throws {
        throw AppError.other("The audio source cannot be changed in this session.")
    }
}
```

`CaptureSource.computer` with both parts present always makes two labelled lanes ("You", "Them"). A computer lane is not optional in this case; mic only stays `.mic`.

### `AppCore/Audio.swift`

```swift
public enum AudioSourceTag: Hashable, Codable, Sendable {
    case mic(deviceUID: String?)
    case system              // also used for "all apps except"
    case app(bundleID: String)
    case apps(bundleIDs: [String])  // SCR-022: several apps mixed into one lane
    case mixed
    case file
}

/// A block of 16 kHz mono Float32 audio.
/// SCR-022: `startSeconds` is monotonic but **may jump forward** (the source was waiting, reconnecting or stalled).
/// A consumer that derives time must rebase on a jump rather than count samples from the first chunk.
public struct AudioChunk: Sendable { /* members unchanged */ }

public enum AudioSourceHealth: Sendable, Equatable {
    case running             // audio is arriving
    case silent              // microphone: all-zero buffers (unchanged meaning)
    case deviceChanged(to: String?)
    case stopped
    // SCR-022, tap sources only:
    case waitingForApp       // no chosen app is running
    case quiet               // running, nothing audible: not a warning
    case reconnecting
    case permissionSuspected // macOS says denied, or audio should be arriving and never has
    case interrupted         // the tap could not be rebuilt; retrying
}
```

A tap source no longer emits `.silent` or `AppError.captureSilent` for a quiet app. Its tag is fixed at start and is not changed by `retarget`; nothing in production branches on the tag.

### `AppCore/MeetingsJobsExport.swift`

```swift
public struct Meeting: Codable, Sendable, Hashable, Identifiable {
    // existing members unchanged, plus:
    public var capturedAudio: CapturedAudioInfo?   // nil for meetings made before 1.2.4
    // initialiser gains `capturedAudio: CapturedAudioInfo? = nil` as the last parameter
}
```

`MeetingPolicy`, `MeetingApp`, `Recorder`, `RecordingTrack.Role`, `Transcript` and `AppError` do not change.

## Changes outside AppCore that go with it

Not frozen contracts, listed so the effect is visible:

- `Meetings.RecordingManifest` gains Optional `capturedAudio`.
- `Meetings.MeetingAudioSourceProviding.remoteSource(for:)` takes the resolved `ComputerAudio`.
- `FeatureSupport.MeetingCapturing` gains a change-source method and a status stream; `LiveMeetingCandidate.targetBundleID` stays and is turned into a one-app choice.
- Per-app meeting choices are a `FeatureSupport` struct stored under `meetings.sources.<app>`.
- `AudioCapture` gains a shared source with one branch per consumer, so a meeting captures once. The App registers it and `LiveAudioProvider` returns its branches; no contract change.
- `FeatureSupport.AppServices` gains `audioApps: (any AudioAppListing)?`.
- `LiveCaptions.LiveSessionEvent` gains a per-lane status event.
- `AudioCapture.SystemAudioTarget` is replaced by `ComputerAudio`; `CaptureConfiguration` gains an optional shared origin host time.

## Source compatibility

- Adding enum cases breaks exhaustive switches. Every one found must be updated in the same pull request:
  - `CaptureSource`: `App/LiveSupport.swift` (`lanes(for:)`).
  - `AudioSourceHealth`: `LiveSessionOrchestrator` (health loop), `FeatureSettings` microphone test (`AudioMeetingsModels.swift`). `MeetingSessionController` filters with `where` and must be extended to forward the new states.
  - `AudioSourceTag`: no exhaustive switch was found.
- New protocol requirement `changeComputerAudio` has a default, so existing conformers compile.

## Affected conformers and mocks

| Protocol or type | Conformers |
|---|---|
| `AudioSource` | `MicrophoneSource`, `SystemAudioSource` (also `RetargetableAudioSource`), `AppCoreTesting.MockAudioSource`, the LiveCaptions test fake (`TestSupport.swift`), the Features test fakes (`MicrophonePermissionTests`, `CompletionIntegrationTests`), `StubSource` in Meetings `ControllerTests` |
| `LiveSessionControlling` | `LiveSessionOrchestrator` (implements it), `PlaceholderLiveSession` (records the call for UI tests), test fakes in `LiveViewTests`, `LiveTranslationTests`, `SettingsMenuPolishTests`, `WorkspaceModelTests`, Features `TestSupport`, Meetings `ControllerTests` |
| `LiveAudioProviding` | `LiveAudioProvider` (App), `StubAudio` (LiveCaptions tests) |
| `MeetingCapturing` | `MeetingCaptureAdapter`, `FakeCapture` |
| `MeetingAudioSourceProviding` | `SystemMeetingSources`, the Meetings test stub |
| New `AudioAppListing`, `AudioProcessAttributing` | implementations in `AudioCapture`; `MockAudioAppListing` in `AppCoreTesting` |

`CoreAudioMeetingProbe` receives an `AudioProcessAttributing`. No new package dependency edge: `AudioCapture` and `Meetings` already depend on `AppCore`, and the App injects the implementation.

## Persistence and Codable

- `CaptureSource` and `AudioSourceTag` are `Codable` but no stored value of either was found, so adding cases breaks no stored data.
- `ComputerAudio` **is** stored (settings keys below). An unknown `mode` fails to decode, which the settings store treats as absent. It then falls back to the default, never to all apps for a per-app key.
- `Meeting` is stored as a JSON payload with synthesized Codable: **no database migration**. A missing `capturedAudio` decodes as nil. 1.2.3 ignores the extra key and drops it if it saves that meeting again.
- `meeting.json`: the same, through the Optional manifest field.
- `MeetingPolicy` is deliberately unchanged: it uses synthesized Codable, so a required field would make every stored policy unreadable.
- Settings keys: `liveCaptions.source` keeps its three values and gains `apps` (unknown to 1.2.3, which then uses its default); new `liveCaptions.selection`, `meetings.sources.<app>`, `capture.recentApps`.

## Tests required with this change

- Round trips and fixed JSON samples for `ComputerAudio`, `CapturedAudioInfo`, `Meeting` with and without the field, and the manifest.
- `ComputerAudio` removes duplicates and empties the list for all apps.
- `CaptureSource.microphone` and `computerAudio` for every case.
- Each consumer of chunk time handles a forward jump.

## Order of application

Stage numbers are those of the plan. The health cases and the chunk-time rule are needed by the Stage 1 fixes and land first. The rest lands in Stage 2. If gate G0 cancels per-app capture, `computer`, `apps` and the listing protocols are not applied.

See also [SCR-023](SCR-023-meeting-title.md), which adds `Meeting.title`.
