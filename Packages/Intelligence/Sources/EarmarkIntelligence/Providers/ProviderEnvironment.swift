import AppCore
import Foundation

/// Everything the choice of AI needs, composed by `App`. Stateless: each request reads the settings and the key afresh.
public struct ProviderEnvironment: Sendable {
    let settings: (any SettingsStore)?
    let secrets: (any SecretStore)?
    let features: AIFeatures
    let apple: any GenerativeModel
    let transport: @Sendable (String) -> any HTTPTransport
    let sleep: @Sendable (Duration) async throws -> Void
    let claudeCode: ClaudeCodeRuntime
    let codex: CodexRuntime
    let chatGPT: ChatGPTAuth?

    /// Providers this version has an implementation for.
    static let implemented: [AIProviderID] = [.apple, .claudeAPI, .openAIAPI, .claudeCode, .codex, .chatGPTPlan]

    public init(
        settings: any SettingsStore, secrets: any SecretStore, features: AIFeatures = .off,
        apple: any GenerativeModel = FoundationModelsGenerator(),
        transport: (@Sendable (String) -> any HTTPTransport)? = nil,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        claudeCode: ClaudeCodeRuntime = .standard, codex: CodexRuntime = .standard, chatGPT: ChatGPTAuth? = nil
    ) {
        self.settings = settings
        self.secrets = secrets
        self.features = features
        self.apple = apple
        self.transport = transport ?? { PinnedHostTransport.shared(host: $0) }
        self.sleep = sleep
        self.claudeCode = claudeCode
        self.codex = codex
        self.chatGPT = chatGPT
    }

    /// Apple Intelligence only: nothing can be chosen and nothing reaches the network.
    init(appleOnly apple: any GenerativeModel) {
        settings = nil
        secrets = nil
        features = .off
        self.apple = apple
        transport = { PinnedHostTransport.shared(host: $0) }
        sleep = { try await Task.sleep(for: $0) }
        claudeCode = .standard
        codex = .standard
        chatGPT = nil
    }

    func exchange(_ provider: AIProviderID) -> HTTPExchange? {
        guard let host = ModelCatalog.host(provider) else { return nil }
        return HTTPExchange(provider: provider, transport: transport(host), sleep: sleep)
    }

    func consent(_ provider: AIProviderID) async -> AIConsent? {
        let stored = await settings?.value(for: AISettingsKey.consent(provider), as: AIConsent.self)
        guard let stored, stored.provider == provider, stored.version == AIConsent.currentVersion else { return nil }
        return stored
    }

    /// The user's approval to send pictures to `provider`, given separately from the text consent (SCR-028).
    func imageConsent(_ provider: AIProviderID) async -> AIImageConsent? {
        let stored = await settings?.value(for: AISettingsKey.imageConsent(provider), as: AIImageConsent.self)
        guard let stored, stored.provider == provider, stored.version == AIImageConsent.currentVersion else { return nil }
        return stored
    }

    private func model(_ provider: AIProviderID, _ purpose: IntelligencePurpose) async -> String? {
        let stored = await settings?.value(for: AISettingsKey.model(provider, purpose), as: String.self)
        return stored ?? ModelCatalog.suggested(provider)
    }

    private func completed(_ route: AIRoute, _ purpose: IntelligencePurpose) async -> AIRoute {
        guard route.provider != .apple else { return .apple }
        if route.model != nil { return route }
        return AIRoute(provider: route.provider, model: await model(route.provider, purpose))
    }

    /// What the user chose, or for one request only what `override` asks for. Never anything else.
    func route(_ purpose: IntelligencePurpose, override: AIProviderID? = nil) async -> AIRoute {
        if let override { return await completed(AIRoute(provider: override), purpose) }
        let stored = await settings?.value(for: AISettingsKey.route(purpose), as: AIRoute.self)
        return await completed(stored ?? .apple, purpose)
    }

    struct Resolved: Sendable {
        var route: AIRoute
        var model: any GenerativeModel
        var meter: UsageMeter
    }

    /// The provider for one request, resolved once. Throws, and never substitutes another, when it cannot be used.
    func resolve(
        _ purpose: IntelligencePurpose, override: AIProviderID? = nil, isAutomatic: Bool = false
    ) async throws -> Resolved {
        let route = await route(purpose, override: override)
        let provider = route.provider
        let meter = UsageMeter()
        if provider == .apple {
            if case .unavailable(let reason) = await apple.availability() { throw IntelligenceError.unavailable(reason) }
            return Resolved(route: route, model: apple, meter: meter)
        }
        func refuse(_ issue: AIProviderIssue) -> IntelligenceError { .unavailable(.provider(provider, issue)) }
        guard features.allows(provider), Self.implemented.contains(provider) else { throw refuse(.disabledInBuild) }
        guard let consent = await consent(provider) else { throw refuse(.consentNeeded) }
        if isAutomatic, !consent.allowsAutomaticSummaries { throw refuse(.automaticConsentNeeded) }
        if provider == .claudeCode { return try await resolveClaudeCode(route: route, meter: meter) }
        if provider == .codex { return try await resolveCodex(route: route, meter: meter) }
        if provider == .chatGPTPlan { return try await resolveChatGPTPlan(route: route, meter: meter) }
        guard let name = route.model, let exchange = exchange(provider) else { throw refuse(.disabledInBuild) }
        let key: Secret?
        do { key = try secrets?.key(for: provider) } catch { throw refuse(.keychainUnreadable) }
        guard let key else { throw refuse(.missingKey) }
        let backend: any TextBackend =
            provider == .claudeAPI
            ? AnthropicBackend(model: name, key: key, exchange: exchange, meter: meter)
            : OpenAIBackend(model: name, key: key, exchange: exchange, meter: meter)
        let context = ModelCatalog.info(name, of: provider)?.contextTokens ?? 200_000
        let model = PromptedModel(
            backend: backend, contextTokens: context, summaryInputLimit: ModelCatalog.summaryInputLimit(name, of: provider),
            chatInputLimit: ModelCatalog.chatInputLimit)
        return Resolved(route: route, model: model, meter: meter)
    }

    /// The user's own Claude Code. It must be found, recent enough and signed in; otherwise the request fails and nothing else is
    /// used instead. Resolved from scratch each time: the installation can change between requests.
    private func resolveClaudeCode(route: AIRoute, meter: UsageMeter) async throws -> Resolved {
        let chosen = await settings?.value(for: AISettingsKey.executable(.claudeCode), as: String.self)
        switch await ClaudeCodeProbe.inspect(chosen: chosen, runtime: claudeCode) {
        case .failed(let issue): throw IntelligenceError.unavailable(.provider(.claudeCode, issue))
        case .found(let facts):
            let backend = ClaudeCodeBackend(executable: facts.url, model: route.model, runtime: claudeCode, meter: meter)
            // Its own plan decides the real window; stay well inside it.
            let model = PromptedModel(
                backend: backend, contextTokens: 200_000, summaryInputLimit: ModelCatalog.cliSummaryInputLimit,
                chatInputLimit: ModelCatalog.chatInputLimit)
            return Resolved(route: route, model: model, meter: meter)
        }
    }

    /// The user's own Codex, with the same rules: found, recent enough, signed in and with the lockdown holding on this
    /// installation; otherwise the request fails and nothing else is used instead.
    private func resolveCodex(route: AIRoute, meter: UsageMeter) async throws -> Resolved {
        let chosen = await settings?.value(for: AISettingsKey.executable(.codex), as: String.self)
        switch await CodexProbe.inspect(chosen: chosen, runtime: codex) {
        case .failed(let issue): throw IntelligenceError.unavailable(.provider(.codex, issue))
        case .found(let facts):
            let backend = CodexBackend(executable: facts.url, model: route.model, runtime: codex, meter: meter)
            let model = PromptedModel(
                backend: backend, contextTokens: 200_000, summaryInputLimit: ModelCatalog.cliSummaryInputLimit,
                chatInputLimit: ModelCatalog.chatInputLimit)
            return Resolved(route: route, model: model, meter: meter)
        }
    }

    /// The ChatGPT plan: needs OpenAI's approval to be configured, then a stored sign-in. Nothing else is used instead.
    private func resolveChatGPTPlan(route: AIRoute, meter: UsageMeter) async throws -> Resolved {
        func refuse(_ issue: AIProviderIssue) -> IntelligenceError { .unavailable(.provider(.chatGPTPlan, issue)) }
        guard let chatGPT, chatGPT.isConfigured, let host = chatGPT.inferenceHost else { throw refuse(.needsApproval) }
        do {
            guard try await chatGPT.hasTokens() else { throw refuse(.signedOut) }
        } catch let error as IntelligenceError {
            throw error
        } catch {
            throw refuse(.keychainUnreadable)
        }
        guard let name = route.model else { throw refuse(.modelUnavailable("")) }
        let exchange = HTTPExchange(provider: .chatGPTPlan, transport: transport(host), sleep: sleep)
        let backend = ChatGPTPlanBackend(model: name, auth: chatGPT, host: host, exchange: exchange, meter: meter)
        let context = ModelCatalog.info(name, of: .chatGPTPlan)?.contextTokens ?? 200_000
        let model = PromptedModel(
            backend: backend, contextTokens: context, summaryInputLimit: ModelCatalog.cliSummaryInputLimit,
            chatInputLimit: ModelCatalog.chatInputLimit)
        return Resolved(route: route, model: model, meter: meter)
    }
}
