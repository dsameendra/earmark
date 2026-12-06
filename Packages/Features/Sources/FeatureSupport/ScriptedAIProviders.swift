import AppCore
import Foundation
import os

/// A stand-in provider manager for previews, unit tests and UI tests (`-UseMocks`): no keys, no Keychain, no network.
public final class ScriptedAIProviders: AIProviderManaging {
    private struct State {
        var consents: [AIProviderID: AIConsent] = [:]
        var keys: [AIProviderID: String] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let offered: [AIProviderID]
    private let acceptedKeyPrefix: String

    public init(offered: [AIProviderID] = [.apple, .claudeAPI, .openAIAPI], acceptedKeyPrefix: String = "test-key") {
        self.offered = offered
        self.acceptedKeyPrefix = acceptedKeyPrefix
    }

    public func providers() async -> [AIProviderID] { offered }

    public func status(of provider: AIProviderID) async -> AIProviderStatus {
        var status = AIProviderStatus(provider: provider)
        guard provider != .apple else { return status }
        let (consent, key) = state.withLock { ($0.consents[provider], $0.keys[provider]) }
        status.consent = consent
        status.keyHint = key.map { String($0.suffix(4)) }
        if key == nil { status.issue = .missingKey }
        if consent == nil { status.issue = .consentNeeded }
        return status
    }

    public func verify(_ provider: AIProviderID) async -> AIProviderStatus { await status(of: provider) }

    public func models(for provider: AIProviderID) async throws -> [AIModelInfo] {
        switch provider {
        case .claudeAPI:
            [AIModelInfo(id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", contextTokens: 1_000_000, inputPrice: 2, outputPrice: 10)]
        case .openAIAPI: [AIModelInfo(id: "gpt-6.2-sol", name: "gpt-6.2-sol", contextTokens: 1_050_000, inputPrice: 2, outputPrice: 10)]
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

    public func removeKey(for provider: AIProviderID) async throws { state.withLock { $0.keys[provider] = nil } }
    public func setExecutable(_ url: URL?, for provider: AIProviderID) async {}
    public func grant(_ consent: AIConsent) async { state.withLock { $0.consents[consent.provider] = consent } }
    public func revokeConsent(for provider: AIProviderID) async { state.withLock { $0.consents[provider] = nil } }
}
