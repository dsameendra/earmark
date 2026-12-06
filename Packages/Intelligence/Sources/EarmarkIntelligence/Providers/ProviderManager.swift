import AppCore
import Foundation

/// What Settings needs. Nothing here reaches the network before the provider's consent has been given, and nothing here sends
/// transcript text.
public struct ProviderManager: AIProviderManaging {
    private let environment: ProviderEnvironment
    public init(environment: ProviderEnvironment) { self.environment = environment }

    public func providers() async -> [AIProviderID] {
        ProviderEnvironment.implemented.filter { environment.features.allows($0) }
    }

    public func status(of provider: AIProviderID) async -> AIProviderStatus {
        var status = AIProviderStatus(provider: provider)
        if provider == .apple { return status }
        guard environment.features.allows(provider), ProviderEnvironment.implemented.contains(provider) else {
            status.issue = .disabledInBuild
            return status
        }
        status.consent = await environment.consent(provider)
        if provider.usesCommandLine { return await commandLineStatus(status) }
        if provider.usesSignIn { return await signInStatus(status) }
        status.account = .apiKey
        do {
            let key = try environment.secrets?.key(for: provider)
            status.keyHint = key?.hint
            if key == nil { status.issue = .missingKey }
        } catch {
            status.issue = .keychainUnreadable
        }
        // Consent comes first: nothing can be checked or used without it.
        if status.consent == nil { status.issue = .consentNeeded }
        return status
    }

    /// Nothing is run before consent: until then the installation is only looked for. After it, `--version` and `auth status`
    /// are run (no prompt, no model).
    private func commandLineStatus(_ start: AIProviderStatus) async -> AIProviderStatus {
        var status = start
        let chosen = await environment.settings?.value(for: AISettingsKey.executable(status.provider), as: String.self)
        if status.provider == .codex { return await codexStatus(status, chosen: chosen) }
        guard status.provider == .claudeCode else { return status }
        if status.consent == nil {
            status.executable = await ClaudeCodeProbe.locate(chosen: chosen, runtime: environment.claudeCode)
            status.issue = .consentNeeded
            return status
        }
        switch await ClaudeCodeProbe.inspect(chosen: chosen, runtime: environment.claudeCode) {
        case .found(let facts):
            status.executable = facts.url
            status.version = facts.version
            status.account = facts.account
        case .failed(let issue):
            status.issue = issue
            status.executable = await ClaudeCodeProbe.locate(chosen: chosen, runtime: environment.claudeCode)
        }
        return status
    }

    /// Sign in with ChatGPT. Without OpenAI's approval nothing else can be checked; then consent; then whether a sign-in is stored.
    private func signInStatus(_ start: AIProviderStatus) async -> AIProviderStatus {
        var status = start
        guard let auth = environment.chatGPT, auth.isConfigured else {
            status.issue = .needsApproval
            return status
        }
        if status.consent == nil {
            status.issue = .consentNeeded
            return status
        }
        do {
            if try await auth.hasTokens() { status.account = .subscription } else { status.issue = .signedOut }
        } catch {
            status.issue = .keychainUnreadable
        }
        return status
    }

    public func signIn(_ provider: AIProviderID) async -> AIProviderStatus {
        var status = await self.status(of: provider)
        // Consent comes first, and nothing opens while there is an issue other than being signed out.
        guard provider.usesSignIn, let auth = environment.chatGPT, status.issue == .signedOut else { return status }
        do {
            try await auth.signIn()
        } catch {
            // A denied or abandoned sign-in leaves the user signed out; a failure says why.
            if case IntelligenceError.unavailable(.provider(_, let issue)) = error { status.issue = issue }
            return status
        }
        return await self.status(of: provider)
    }

    public func signOut(_ provider: AIProviderID) async {
        guard provider.usesSignIn else { return }
        await environment.chatGPT?.signOut()
    }

    private func codexStatus(_ start: AIProviderStatus, chosen: String?) async -> AIProviderStatus {
        var status = start
        if status.consent == nil {
            status.executable = await CodexProbe.locate(chosen: chosen, runtime: environment.codex)
            status.issue = .consentNeeded
            return status
        }
        switch await CodexProbe.inspect(chosen: chosen, runtime: environment.codex) {
        case .found(let facts):
            status.executable = facts.url
            status.version = facts.version
            status.account = facts.account
        case .failed(let issue):
            status.issue = issue
            status.executable = await CodexProbe.locate(chosen: chosen, runtime: environment.codex)
        }
        return status
    }

    public func verify(_ provider: AIProviderID) async -> AIProviderStatus {
        var status = await status(of: provider)
        guard provider != .apple, status.issue == nil else { return status }
        do {
            _ = try await models(for: provider)
        } catch {
            status.issue = Self.issue(error)
        }
        return status
    }

    public func models(for provider: AIProviderID) async throws -> [AIModelInfo] {
        guard provider != .apple, !provider.usesCommandLine, !provider.usesSignIn else { return [] }
        let status = await status(of: provider)
        if let issue = status.issue { throw IntelligenceError.unavailable(.provider(provider, issue)) }
        guard let key = try environment.secrets?.key(for: provider), let exchange = environment.exchange(provider) else {
            throw IntelligenceError.unavailable(.provider(provider, .missingKey))
        }
        return try await ModelCatalog.fetch(provider, key: key, exchange: exchange)
    }

    public func suggestedModels(for provider: AIProviderID) -> [AIModelInfo] { ModelCatalog.known(provider) }

    public func setKey(_ key: String, for provider: AIProviderID) async throws -> AIProviderStatus {
        var status = await status(of: provider)
        guard provider.usesAPIKey, status.issue != .disabledInBuild, status.issue != .consentNeeded else { return status }
        guard let secret = Secret(key), let secrets = environment.secrets, let exchange = environment.exchange(provider) else {
            status.issue = .keyRejected
            return status
        }
        do {
            _ = try await ModelCatalog.fetch(provider, key: secret, exchange: exchange)
        } catch {
            status.issue = Self.issue(error)
            return status
        }
        try secrets.set(secret, for: provider)
        return await self.status(of: provider)
    }

    public func removeKey(for provider: AIProviderID) async throws {
        try environment.secrets?.remove(for: provider)
    }

    public func setExecutable(_ url: URL?, for provider: AIProviderID) async {
        guard provider.usesCommandLine else { return }
        await environment.settings?.set(url?.path, for: AISettingsKey.executable(provider))
    }

    public func grant(_ consent: AIConsent) async {
        guard consent.provider != .apple else { return }
        await environment.settings?.set(consent, for: AISettingsKey.consent(consent.provider))
    }

    public func revokeConsent(for provider: AIProviderID) async {
        await environment.settings?.set(AIConsent?.none, for: AISettingsKey.consent(provider))
        // Pictures were allowed on top of the text consent (SCR-028): withdrawing it withdraws both.
        await environment.settings?.set(AIImageConsent?.none, for: AISettingsKey.imageConsent(provider))
    }

    private static func issue(_ error: any Error) -> AIProviderIssue {
        if case IntelligenceError.unavailable(.provider(_, let issue)) = error { return issue }
        return .serviceError(code: "unexpected reply")
    }
}
