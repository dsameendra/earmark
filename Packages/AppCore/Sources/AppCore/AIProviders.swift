import Foundation

// Choice of AI for summaries and chat (SCR-026).

public enum AIProviderID: String, Codable, Sendable, CaseIterable, Hashable {
    case apple
    case claudeAPI = "claude-api"
    case openAIAPI = "openai-api"
    case claudeCode = "claude-code"
    case codex
    /// OpenAI's "Sign in with ChatGPT" for open-source local apps: the user's ChatGPT plan through a browser sign-in. Added by the
    /// amendment "Sign in with ChatGPT" to SCR-026. Earmark holds the tokens (Keychain); it is off until OpenAI approves the app.
    case chatGPTPlan = "chatgpt-plan"

    public var isOnDevice: Bool { self == .apple }
    public var usesAPIKey: Bool { self == .claudeAPI || self == .openAIAPI }
    public var usesCommandLine: Bool { self == .claudeCode || self == .codex }
    /// The user signs in with a browser and Earmark keeps the tokens.
    public var usesSignIn: Bool { self == .chatGPTPlan }
    /// Whether the backend sends the picture itself with a chat question (SCR-028): the Claude API and the OpenAI API. For every
    /// other provider (Apple Intelligence, Claude Code, Codex, Sign in with ChatGPT) Earmark reads the text in the picture on
    /// this Mac and sends that text, labelled; the picture stays here.
    public var canReadImages: Bool { self == .claudeAPI || self == .openAIAPI }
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
    /// Sign in with ChatGPT needs a client ID that OpenAI has not given Earmark. Nothing can be tried until it is set.
    case needsApproval
    /// The CLI offered a tool or did something Earmark does not allow. The run was stopped.
    case unsafe
    case offline
    case outOfCredit
    case rateLimited(retryAfter: TimeInterval?)
    case modelUnavailable(String)
    /// The request carries an image (a screen or a slide) and this provider cannot take one. Nothing was sent.
    case imagesNotSupported
    /// The provider sends pictures and the user has not allowed that for it yet (SCR-028). Nothing was sent.
    case imageConsentNeeded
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

/// The user's separate approval to send pictures (a screen or a slide) to one provider that reads them (SCR-028). It does not
/// change `AIConsent`, so text consent given before pictures existed stays valid.
public struct AIImageConsent: Codable, Sendable, Hashable {
    /// Raised when what is disclosed about pictures changes materially.
    public static let currentVersion = 1
    public var provider: AIProviderID
    public var version: Int
    public var grantedAt: Date
    public init(provider: AIProviderID, version: Int = AIImageConsent.currentVersion, grantedAt: Date = Date()) {
        self.provider = provider
        self.version = version
        self.grantedAt = grantedAt
    }
}

public struct AIModelInfo: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var contextTokens: Int?
    /// US dollars per million tokens at the base tier; nil when unknown or covered by a plan.
    public var inputPrice: Double?
    public var outputPrice: Double?
    public init(
        id: String, name: String, contextTokens: Int? = nil, inputPrice: Double? = nil, outputPrice: Double? = nil
    ) {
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
    /// The models Earmark suggests, with the prices it knows, from its own table: no network request. Shown until the list from
    /// the account has been fetched. Defaults to none.
    func suggestedModels(for provider: AIProviderID) -> [AIModelInfo]
    /// Tests the key with the provider and stores it in the Keychain only if accepted. Sends no text.
    /// The returned status says why a key was not stored. Throws if the Keychain write fails.
    func setKey(_ key: String, for provider: AIProviderID) async throws -> AIProviderStatus
    func removeKey(for provider: AIProviderID) async throws
    /// A command-line tool the user chose; nil returns to automatic detection.
    func setExecutable(_ url: URL?, for provider: AIProviderID) async
    /// Opens the browser sign-in of a provider that has one and waits for it to finish. The returned status says what happened.
    func signIn(_ provider: AIProviderID) async -> AIProviderStatus
    /// Forgets the stored tokens of a provider that has a browser sign-in.
    func signOut(_ provider: AIProviderID) async
    func grant(_ consent: AIConsent) async
    /// Also withdraws consent for automatic summaries.
    func revokeConsent(for provider: AIProviderID) async
}

extension AIProviderManaging {
    public func suggestedModels(for provider: AIProviderID) -> [AIModelInfo] { [] }
    public func signIn(_ provider: AIProviderID) async -> AIProviderStatus { await status(of: provider) }
    public func signOut(_ provider: AIProviderID) async {}
}

/// Setting keys for the AI choice. They live here because `Intelligence` reads and writes them and may depend only on
/// `AppCore`; `FeatureSupport.SettingsKey` aliases the ones the interface binds to.
public enum AISettingsKey {
    public static func route(_ purpose: IntelligencePurpose) -> String { "intelligence.route.\(purpose.rawValue)" }
    public static func model(_ provider: AIProviderID, _ purpose: IntelligencePurpose) -> String {
        "intelligence.model.\(provider.rawValue).\(purpose.rawValue)"
    }
    public static func consent(_ provider: AIProviderID) -> String { "intelligence.consent.\(provider.rawValue)" }
    /// `AIImageConsent`: the separate approval to send pictures to a provider that reads them (SCR-028).
    public static func imageConsent(_ provider: AIProviderID) -> String { "intelligence.imageConsent.\(provider.rawValue)" }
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
    public enum Flag: String, CaseIterable, Sendable { case claudeCode, codex, chatGPTPlan }
    public var enabled: Set<Flag>
    public init(enabled: Set<Flag> = []) { self.enabled = enabled }
    public static let off = AIFeatures()
    /// A flag is added here only when its gate has passed. Claude Code passed its live gate (GA4) on 2026-12-07 with `claude` 2.1.337;
    /// Codex passed GA5 on 2026-12-07 with `codex` 0.171.0 running inside a sandbox profile (`CodexSandbox`). Sign in with ChatGPT
    /// has not (it needs OpenAI's approval and a client ID).
    public static let releaseDefaults = AIFeatures(enabled: [.claudeCode, .codex])
    public func allows(_ provider: AIProviderID) -> Bool {
        switch provider {
        case .apple, .claudeAPI, .openAIAPI: true
        case .claudeCode: enabled.contains(.claudeCode)
        case .codex: enabled.contains(.codex)
        case .chatGPTPlan: enabled.contains(.chatGPTPlan)
        }
    }
}

/// A picture a chat question carries (a screen capture or a slide), so the question can be about what is shown (SCR-028). It is
/// sent as a picture only to a provider with `canReadImages` and the user's picture consent; for every other provider the text
/// read from it on this Mac is sent instead and the picture stays here.
public struct AIImageAttachment: Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case screen, slide }
    public var kind: Kind
    /// The encoded picture. The name is from SCR-026; it holds JPEG bytes when `mediaType` says so.
    public var png: Data
    /// `image/png` or `image/jpeg`.
    public var mediaType: String
    /// Words for the user ("Slide 3"), never sent to the provider as instructions.
    public var label: String
    public init(kind: Kind, png: Data, label: String, mediaType: String = "image/png") {
        self.kind = kind
        self.png = png
        self.label = label
        self.mediaType = mediaType
    }
}
