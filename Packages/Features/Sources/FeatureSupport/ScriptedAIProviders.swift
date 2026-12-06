import AppCore
import Foundation
import os

/// A stand-in provider manager for previews, unit tests and UI tests (`-UseMocks`): no keys, no Keychain, no network.
public final class ScriptedAIProviders: AIProviderManaging {
    private struct State {
        var consents: [AIProviderID: AIConsent] = [:]
        var keys: [AIProviderID: String] = [:]
        var signedIn: Set<AIProviderID> = []
    }
    private let state: OSAllocatedUnfairLock<State>
    private let offered: [AIProviderID]
    private let acceptedKeyPrefix: String
    /// What a scripted command-line tool reports once consent is given: nil is a working installation.
    private let commandLineIssue: AIProviderIssue?

    /// `ready` providers start with consent (including automatic summaries) and a key ending in `0000`.
    public init(
        offered: [AIProviderID] = [.apple, .claudeAPI, .openAIAPI], acceptedKeyPrefix: String = "test-key",
        ready: Set<AIProviderID> = [], commandLineIssue: AIProviderIssue? = nil
    ) {
        self.commandLineIssue = commandLineIssue
        self.offered = offered
        self.acceptedKeyPrefix = acceptedKeyPrefix
        var start = State()
        for provider in ready where provider != .apple {
            start.consents[provider] = AIConsent(provider: provider, allowsAutomaticSummaries: true)
            if provider.usesAPIKey { start.keys[provider] = "test-key-\(provider.rawValue)-0000" }
            if provider.usesSignIn { start.signedIn.insert(provider) }
        }
        state = OSAllocatedUnfairLock(initialState: start)
    }

    public func providers() async -> [AIProviderID] { offered }

    public func status(of provider: AIProviderID) async -> AIProviderStatus {
        var status = AIProviderStatus(provider: provider)
        guard provider != .apple else { return status }
        let (consent, key) = state.withLock { ($0.consents[provider], $0.keys[provider]) }
        status.consent = consent
        if provider.usesSignIn {
            if commandLineIssue == .needsApproval {
                status.issue = .needsApproval
            } else if consent == nil {
                status.issue = .consentNeeded
            } else if state.withLock({ $0.signedIn.contains(provider) }) {
                status.account = .subscription
            } else {
                status.issue = .signedOut
            }
            return status
        }
        if provider.usesCommandLine {
            status.issue = consent == nil ? .consentNeeded : commandLineIssue
            if consent != nil, commandLineIssue != .notInstalled {
                status.executable = URL(filePath: provider == .codex ? "/usr/local/bin/codex" : "/usr/local/bin/claude")
                status.version = provider == .codex ? "0.171.0" : "2.1.336"
                status.account = .subscription
            }
            return status
        }
        status.keyHint = key.map { String($0.suffix(4)) }
        if key == nil { status.issue = .missingKey }
        if consent == nil { status.issue = .consentNeeded }
        return status
    }

    public func verify(_ provider: AIProviderID) async -> AIProviderStatus { await status(of: provider) }

    public func models(for provider: AIProviderID) async throws -> [AIModelInfo] { suggestedModels(for: provider) }

    public func suggestedModels(for provider: AIProviderID) -> [AIModelInfo] {
        switch provider {
        case .claudeAPI:
            [
                AIModelInfo(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", contextTokens: 1_000_000, inputPrice: 2, outputPrice: 10),
                AIModelInfo(id: "claude-haiku-5-5", name: "Claude Haiku 5.5", contextTokens: 1_000_000, inputPrice: 0.10, outputPrice: 0.50),
                AIModelInfo(id: "claude-opus-5-5", name: "Claude Opus 5.5", contextTokens: 1_000_000, inputPrice: 4, outputPrice: 20),
                AIModelInfo(id: "claude-fable-5-2", name: "Claude Fable 5.2", contextTokens: 1_000_000, inputPrice: 8, outputPrice: 40),
            ]
        case .openAIAPI:
            [
                AIModelInfo(id: "gpt-6.2-sol", name: "gpt-6.2-sol", contextTokens: 1_050_000, inputPrice: 2, outputPrice: 10),
                AIModelInfo(id: "gpt-6-luna", name: "gpt-6-luna", contextTokens: 1_050_000, inputPrice: 0.10, outputPrice: 0.50),
                AIModelInfo(id: "gpt-6.1-terra", name: "gpt-6.1-terra", contextTokens: 1_050_000, inputPrice: 1, outputPrice: 5),
                AIModelInfo(id: "gpt-6.2-astra", name: "gpt-6.2-astra", contextTokens: 1_050_000, inputPrice: 8, outputPrice: 40),
            ]
        case .chatGPTPlan:
            [AIModelInfo(id: "gpt-6.2-sol", name: "gpt-6.2-sol", contextTokens: 1_050_000)]
        default: []
        }
    }

    public func setKey(_ key: String, for provider: AIProviderID) async throws -> AIProviderStatus {
        var status = await self.status(of: provider)
        guard status.issue != .consentNeeded else { return status }
        guard key.hasPrefix(acceptedKeyPrefix) else {
            status.issue = .keyRejected
            return status
        }
        state.withLock { $0.keys[provider] = key }
        return await self.status(of: provider)
    }

    /// A scripted browser sign-in that always works once consent is given.
    public func signIn(_ provider: AIProviderID) async -> AIProviderStatus {
        let status = await self.status(of: provider)
        guard provider.usesSignIn, status.issue == .signedOut else { return status }
        _ = state.withLock { $0.signedIn.insert(provider) }
        return await self.status(of: provider)
    }

    public func signOut(_ provider: AIProviderID) async { _ = state.withLock { $0.signedIn.remove(provider) } }

    public func removeKey(for provider: AIProviderID) async throws { state.withLock { $0.keys[provider] = nil } }
    public func setExecutable(_ url: URL?, for provider: AIProviderID) async {}
    public func grant(_ consent: AIConsent) async { state.withLock { $0.consents[consent.provider] = consent } }
    public func revokeConsent(for provider: AIProviderID) async { state.withLock { $0.consents[provider] = nil } }
}
