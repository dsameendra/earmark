# SCR-026: AI providers for summaries and chat

Status: **approved with the plan, 2026-12-06; contracts applied in code on `feature/1.2.4-ai` (phase A0)**
Reason: [1.2.4 AI providers plan](../releases/1.2.4/ai-providers.md), [ADR-011](../adr/ADR-011-ai-providers.md). Amends [SCR-021](SCR-021-intelligence-and-chat.md) and PROD-AC-01.

## Change

### New file `AppCore/AIProviders.swift` (Foundation only)

```swift
import Foundation

public enum AIProviderID: String, Codable, Sendable, CaseIterable, Hashable {
    case apple
    case claudeAPI = "claude-api"
    case openAIAPI = "openai-api"
    case claudeCode = "claude-code"
    case codex

    public var isOnDevice: Bool { self == .apple }
    public var usesAPIKey: Bool { self == .claudeAPI || self == .openAIAPI }
    public var usesCommandLine: Bool { self == .claudeCode || self == .codex }
}

/// What the AI is used for. The user chooses a provider for each.
public enum IntelligencePurpose: String, Codable, Sendable, CaseIterable, Hashable {
    case summaries, chat
}

/// A provider and model. `model` is nil for Apple Intelligence and for a command-line tool's own default.
public struct AIRoute: Codable, Sendable, Hashable {
    public var provider: AIProviderID
    public var model: String?
    public init(provider: AIProviderID = .apple, model: String? = nil) {
        self.provider = provider
        self.model = model
    }
    public static let apple = AIRoute()
}

public enum AIProviderIssue: Sendable, Equatable {
    case disabledInBuild
    case consentNeeded
    case automaticConsentNeeded
    case missingKey
    case keyRejected
    case keychainUnreadable
    case notInstalled
    case unsupportedVersion(found: String)
    case signedOut
    /// The CLI offered a tool or did something Earmark does not allow. The run was stopped.
    case unsafe
    case offline
    case outOfCredit
    case rateLimited(retryAfter: TimeInterval?)
    case modelUnavailable(String)
    /// The service failed. Carries a status code or request ID only, never response text.
    case serviceError(code: String)
}

public struct AIConsent: Codable, Sendable, Hashable {
    /// Raised when what is disclosed changes materially.
    public static let currentVersion = 1
    public var provider: AIProviderID
    public var version: Int
    public var grantedAt: Date
    public var allowsAutomaticSummaries: Bool
    public init(
        provider: AIProviderID, version: Int = AIConsent.currentVersion, grantedAt: Date = Date(),
        allowsAutomaticSummaries: Bool = false
    ) {
        self.provider = provider
        self.version = version
        self.grantedAt = grantedAt
        self.allowsAutomaticSummaries = allowsAutomaticSummaries
    }
}

public struct AIModelInfo: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var contextTokens: Int?
    /// US dollars per million tokens at the base tier; nil when unknown or covered by a plan.
    public var inputPrice: Double?
    public var outputPrice: Double?
    public init(id: String, name: String, contextTokens: Int? = nil, inputPrice: Double? = nil, outputPrice: Double? = nil) {
        self.id = id
        self.name = name
        self.contextTokens = contextTokens
        self.inputPrice = inputPrice
        self.outputPrice = outputPrice
    }
}

public struct AIProviderStatus: Sendable, Equatable {
    public enum Account: String, Sendable, Equatable { case apiKey, subscription, unknown }
    public var provider: AIProviderID
    /// nil when ready.
    public var issue: AIProviderIssue?
    /// Last four characters of the stored key.
    public var keyHint: String?
    public var executable: URL?
    public var version: String?
    public var account: Account?
    public var consent: AIConsent?
    public init(
        provider: AIProviderID, issue: AIProviderIssue? = nil, keyHint: String? = nil, executable: URL? = nil,
        version: String? = nil, account: Account? = nil, consent: AIConsent? = nil
    ) {
        self.provider = provider
        self.issue = issue
        self.keyHint = keyHint
        self.executable = executable
        self.version = version
        self.account = account
        self.consent = consent
    }
}

public struct AIUsage: Codable, Sendable, Hashable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var requestID: String?
    public init(inputTokens: Int, outputTokens: Int, requestID: String? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.requestID = requestID
    }
}

public struct AIEstimate: Sendable, Equatable {
    public var route: AIRoute
    public var inputTokens: Int
    /// nil for on-device, plan-covered or unknown-price models.
    public var dollars: Double?
    public init(route: AIRoute, inputTokens: Int, dollars: Double? = nil) {
        self.route = route
        self.inputTokens = inputTokens
        self.dollars = dollars
    }
}

/// What Settings needs. Implemented in `Intelligence`, composed in `App`; `Features` never reads a key or starts a process.
public protocol AIProviderManaging: Sendable {
    /// Providers this build offers, Apple first.
    func providers() async -> [AIProviderID]
    /// Local facts only: no network request.
    func status(of provider: AIProviderID) async -> AIProviderStatus
    /// Checks the key or the CLI sign-in. May use the network; runs no model.
    func verify(_ provider: AIProviderID) async -> AIProviderStatus
    func models(for provider: AIProviderID) async throws -> [AIModelInfo]
    /// Tests the key with the provider and stores it in the Keychain only if accepted. Sends no text.
    /// The returned status says why a key was not stored. Throws if the Keychain write fails.
    func setKey(_ key: String, for provider: AIProviderID) async throws -> AIProviderStatus
    func removeKey(for provider: AIProviderID) async throws
    /// A command-line tool the user chose; nil returns to automatic detection.
    func setExecutable(_ url: URL?, for provider: AIProviderID) async
    func grant(_ consent: AIConsent) async
    /// Also withdraws consent for automatic summaries.
    func revokeConsent(for provider: AIProviderID) async
}

/// Setting keys for the AI choice. They live here because `Intelligence` reads and writes them and may depend only on
/// `AppCore`; `FeatureSupport.SettingsKey` aliases the ones the interface binds to.
public enum AISettingsKey {
    public static func route(_ purpose: IntelligencePurpose) -> String { "intelligence.route.\(purpose.rawValue)" }
    public static func model(_ provider: AIProviderID, _ purpose: IntelligencePurpose) -> String {
        "intelligence.model.\(provider.rawValue).\(purpose.rawValue)"
    }
    public static func consent(_ provider: AIProviderID) -> String { "intelligence.consent.\(provider.rawValue)" }
    public static func executable(_ provider: AIProviderID) -> String { "intelligence.executable.\(provider.rawValue)" }
    public static func summaryMadeBy(_ transcript: TranscriptID) -> String { "intelligence.madeBy.summary.\(transcript.description)" }
    public static func chatMadeBy(_ transcript: TranscriptID) -> String { "intelligence.madeBy.chat.\(transcript.description)" }
    /// `[String: AIRoute]` by notes version ID, for History.
    public static func versionsMadeBy(_ transcript: TranscriptID) -> String { "intelligence.madeBy.versions.\(transcript.description)" }
    /// `String`: why the automatic summary did not run, in Earmark's words. Removed when dismissed or summarised.
    public static func autoSummarySkipped(_ transcript: TranscriptID) -> String { "intelligence.autoSkipped.\(transcript.description)" }
    public static func attachmentMadeBy(_ attachment: AttachmentID) -> String { "intelligence.madeBy.attachment.\(attachment.description)" }
}

/// Switch point for providers whose release gates may not pass (like `CaptureFeatures`, SCR-025).
public struct AIFeatures: Sendable, Equatable {
    public static let defaultsKey = "ai.features"
    public enum Flag: String, CaseIterable, Sendable { case claudeCode, codex }
    public var enabled: Set<Flag>
    public init(enabled: Set<Flag> = []) { self.enabled = enabled }
    public static let off = AIFeatures()
    /// A flag is added here only when its gate has passed.
    public static let releaseDefaults = AIFeatures()
    public func allows(_ provider: AIProviderID) -> Bool {
        switch provider {
        case .apple, .claudeAPI, .openAIAPI: true
        case .claudeCode: enabled.contains(.claudeCode)
        case .codex: enabled.contains(.codex)
        }
    }
}
```

`App` applies the `ai.features` override in Debug builds only. Library initialisers default to `off`.

### Changes in `AppCore/Workspace.swift`

```swift
public enum IntelligenceAvailability: Sendable, Equatable {
    case available
    case unavailable(Reason)
    public enum Reason: Sendable, Equatable {
        case deviceNotEligible, notEnabled, modelNotReady, osTooOld, other(String)  // Apple, unchanged
        case provider(AIProviderID, AIProviderIssue)                               // new
    }
    public var isAvailable: Bool { self == .available }
}

public enum IntelligenceError: Error, Sendable, Equatable {
    case unavailable(IntelligenceAvailability.Reason)
    case languageNotSupported(String)
    case cancelled
    case declined(part: Int)
    /// The model stopped before finishing; nothing is saved. (new)
    case incomplete
    case failed(String)
}

public struct SummaryRequest: Sendable, Hashable {
    public var transcriptID: TranscriptID
    public var style: SummaryStyle
    public var notesMarkdown: String
    public var includeNotes: Bool
    public var includeFiles: Bool
    /// Started by Earmark, not the user: needs automatic consent. (new)
    public var isAutomatic: Bool
    /// For this request only, e.g. "Use Apple Intelligence for this one". (new)
    public var providerOverride: AIProviderID?
    public init(
        transcriptID: TranscriptID, style: SummaryStyle, notesMarkdown: String = "", includeNotes: Bool = true,
        includeFiles: Bool = true, isAutomatic: Bool = false, providerOverride: AIProviderID? = nil
    ) {
        self.transcriptID = transcriptID
        self.style = style
        self.notesMarkdown = notesMarkdown
        self.includeNotes = includeNotes
        self.includeFiles = includeFiles
        self.isAutomatic = isAutomatic
        self.providerOverride = providerOverride
    }
}

public struct ChatRequest: Sendable, Hashable {
    public var transcriptID: TranscriptID
    public var question: String
    public var scope: ChatScope
    public var history: [ChatMessage]
    public var notesMarkdown: String
    /// For this request only. (new)
    public var providerOverride: AIProviderID?
    public init(
        transcriptID: TranscriptID, question: String, scope: ChatScope, history: [ChatMessage] = [], notesMarkdown: String = "",
        providerOverride: AIProviderID? = nil
    ) {
        self.transcriptID = transcriptID
        self.question = question
        self.scope = scope
        self.history = history
        self.notesMarkdown = notesMarkdown
        self.providerOverride = providerOverride
    }
}

public enum SummaryEvent: Sendable, Equatable {
    /// First event: who is doing this request. (new)
    case started(AIRoute)
    case progress(fraction: Double, detail: String)
    case skipped(part: Int)
    case usage(AIUsage)  // new; not sent by Apple or when unknown
    case finished(markdown: String)
}

public enum ChatEvent: Sendable, Equatable {
    case started(AIRoute)  // new
    case partial(String)
    case usage(AIUsage)    // new
    case finished(text: String, sources: [ChatSource], upTo: TimeInterval?)
}

/// Summaries and chat, by the provider chosen for each purpose.
public protocol IntelligenceServicing: Sendable {
    func route(for purpose: IntelligencePurpose) async -> AIRoute
    func availability(for purpose: IntelligencePurpose) async -> IntelligenceAvailability
    func supports(language: LanguageCode?, for purpose: IntelligencePurpose) async -> Bool
    /// nil when there is nothing to estimate (on device). Sends nothing.
    func estimate(_ request: SummaryRequest) async -> AIEstimate?
    func summarize(_ request: SummaryRequest) -> AsyncThrowingStream<SummaryEvent, any Error>
    /// Uses the summaries provider.
    func summarize(attachment: Attachment) -> AsyncThrowingStream<SummaryEvent, any Error>
    func answer(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, any Error>
}
```

`availability()` and `supports(language:)` are removed, not defaulted, so every caller states a purpose. Comments saying "on-device" are corrected. The estimate is made from local character counts, never a provider's counting endpoint.

### What this breaks, and must be updated with it

| Change | Code to update |
|---|---|
| `availability()`, `supports(language:)` replaced; `route`, `estimate` added | `IntelligenceService`, `ScriptedIntelligence` (`FeatureSupport/WorkspaceServices.swift`), `WorkspaceModel`, `NotesModel`, `IntelligenceSettingsModel`, `MeetingRuntime.autoSummarize` |
| `.started`, `.usage` break exhaustive switches over `SummaryEvent` and `ChatEvent` | `ChatModel.ask`, `NotesModel`, the attachment summary caller (`FeatureWorkspace`), `MeetingRuntime`, `ScriptedIntelligence` |
| New `Reason.provider` and `IntelligenceError.incomplete` | `IntelligenceCopy.explain`, `NotesModel.describe`, `IntelligenceSettingsModel.statusTitle`, `IntelligenceService.normalize` |
| Mocks and tests | `App/MockWorkspace.swift`, `Packages/Intelligence/Tests/IntelligenceTests` (`Fakes.swift` and existing suites), `Features` and `AppCore` tests |

Let the compiler confirm the list; it is from a search, not a build.

## Persistence

**No database migration.** `ChatMessage`, `TranscriptNotes` and `Attachment` are unchanged. New settings keys, defined by `AISettingsKey` in `AppCore`. `Intelligence` reads and writes them through the `SettingsStore` protocol (`AppCore`), which `App` passes to it. No new package edge:

| Key | Value |
|---|---|
| `route(purpose)`: `intelligence.route.<purpose>` | `AIRoute`; absent means Apple |
| `model(provider, purpose)`: `intelligence.model.<provider>.<purpose>` | `String`, remembered per provider |
| `consent(provider)`: `intelligence.consent.<provider>` | `AIConsent` |
| `executable(provider)`: `intelligence.executable.<provider>` | path chosen by the user |
| `summaryMadeBy`: `intelligence.madeBy.summary.<transcriptID>` | `AIRoute` |
| `chatMadeBy`: `intelligence.madeBy.chat.<transcriptID>` | `[String: AIRoute]` by message ID |
| `versionsMadeBy`: `intelligence.madeBy.versions.<transcriptID>` | `[String: AIRoute]` by version ID |
| `autoSummarySkipped`: `intelligence.autoSkipped.<transcriptID>` | `String` |
| `attachmentMadeBy`: `intelligence.madeBy.attachment.<attachmentID>` | `AIRoute` |

Provenance moves with a meeting draft's chat and notes and is removed when they are. API keys are in the Keychain only. 1.2.3 ignores all of this.

## Rules

- No automatic change of provider or model.
- No request leaves the Mac without current consent; automatic ones need automatic consent.
- The route is resolved once per request.
- No `AIProviderIssue` or `IntelligenceError` carries transcript, prompt, response or key text.
- Link targets and images are removed from model output before it is shown or saved.

## PROD-AC-01 (replacement)

WHEN the app runs THE SYSTEM SHALL make no network request except model downloads and update checks/downloads initiated by the user, automatic update checks after explicit opt-in, and requests to an AI provider the user set up and consented to (including key and sign-in checks the user starts). Audio, video and voice embeddings SHALL stay on device. Transcript, note and file text SHALL leave the device only for that provider.

## Tests

`AIProvidersTests` (coding, `AIFeatures`), service tests for routing, consent and errors in `Intelligence`, updated mocks and UI tests. Built with Xcode 26 and 27.

## Applied (feature/1.2.4-ai)

`AIProviders.swift` is as written above (only an `init` re-wrapped). The `Workspace.swift` changes are as written. Every caller in the breakage table was updated, and the compiler found no others. Decisions made while applying:

- **Consent comes before every request**, including `verify`, `models` and `setKey`: without current consent they return the `consentNeeded` status or throw it, and send nothing. This is stricter than the PROD-AC-01 wording allows (it permits user-started key checks) and follows "no request leaves the Mac without current consent". The interface asks for consent first, then the key.
- `AIRoute.model` is stored as nil by the pickers; the model is read from `AISettingsKey.model(provider, purpose)` (else the suggested one) when a request starts, and the route recorded with the answer holds the model that was used.
- `AIProviderManaging.providers()` lists only providers that are allowed by `AIFeatures` **and** implemented; the command-line providers are not implemented yet.
- `WorkspaceModel` keeps `availability`/`languageSupported` for summaries and adds `chatAvailability`/`chatLanguageSupported`, because the two purposes can use different providers.
- Provider failures are always `IntelligenceError.unavailable(.provider(…))`, never `.failed`, so the files path in `Summarizer` (which tolerates `.failed`) cannot drop attached files because of one.

## Added in phase A3 (interface)

- `IntelligenceServicing.appleAvailability()` and `appleSupports(language:)`: whether Apple Intelligence itself can run, whichever provider is chosen. The Apple row in Settings and "Use Apple Intelligence for This One" need it (`availability(for:)` describes the chosen provider). Defaults describe the chosen provider.
- `IntelligenceServicing.summarize(attachment:providerOverride:)` (default forwards), so a failed file summary can be retried with Apple once.
- `AIProviderManaging.suggestedModels(for:)`: Earmark's own model table, no network, shown until the account's list has been fetched (the list is fetched only after Test Key or Test Again, never when a page opens).
- **Image seam (for a later batch that attaches a screen or slide to a chat message):** `AIImageAttachment`, `ChatRequest.images` (always empty today), `AIProviderID.canReadImages` (false for every provider until a backend sends images) and `AIProviderIssue.imagesNotSupported`. `IntelligenceService.answer` refuses a request with images for a provider that cannot read them, before anything is sent. The consent sheet lists images under "Leaves this Mac" only for a provider with `canReadImages`; raise `AIConsent.currentVersion` when the first backend turns it on, so users are asked again.

## Added in phase A5 (Codex and Sign in with ChatGPT)

**Superseded by SCR-031 (1.2.5): Sign in with ChatGPT was removed; its additions below (`chatGPTPlan`, `usesSignIn`, `needsApproval`, `signIn`, `signOut`, the flag and the loopback listener) no longer exist.**

The amendment this document foresaw for D4:

- `AIProviderID.chatGPTPlan` (raw value `chatgpt-plan`, the Settings row identifier it already had) and `usesSignIn`.
- `AIProviderIssue.needsApproval`: Sign in with ChatGPT needs a client ID and addresses that OpenAI has not given Earmark. They are one value in `Intelligence`, `ChatGPTSignInConfig.approved`, which is nil; while nil nothing can be started and nothing contacts OpenAI.
- `AIProviderManaging.signIn(_:)` and `signOut(_:)` (defaults: `status(of:)` and nothing).
- `AIFeatures.Flag.chatGPTPlan`, off in `releaseDefaults`, like the two command-line flags.
- The Settings list now has one row per `AIProviderID`; the placeholder `Row.chatGPTPlan` is gone.
- Codex uses no further contract change. `AIProviderIssue.unsafe` is also what Codex reports when a feature that must be off still reads on (see the plan, section 11).
- Network guard: a listener bound to 127.0.0.1 (`LoopbackCallbackReceiver.swift`) is allowed to use `NWListener`, nothing else new.

## Not included

OpenAI's approval, the real client ID and addresses, and a token revocation call at sign-out (sign-out forgets the tokens locally only).
