import AppCore
import FeatureSupport
import Foundation
import Observation

/// The state behind Settings > Intelligence > providers: a provider for summaries and one for chat, what each needs, and the
/// consent and key steps. It has no view yet. Create it once and keep it in `@State` (the Settings scene rebuilds its views).
///
/// Choosing a provider does nothing until its consent is given, and nothing here ever substitutes one provider for another.
@MainActor @Observable
public final class AIProvidersModel {
    /// A provider the user picked that must be consented to first.
    public struct PendingConsent: Equatable, Sendable {
        public var provider: AIProviderID
        public var purpose: IntelligencePurpose
        public init(provider: AIProviderID, purpose: IntelligencePurpose) {
            self.provider = provider
            self.purpose = purpose
        }
    }

    public private(set) var providers: [AIProviderID] = [.apple]
    public private(set) var statuses: [AIProviderID: AIProviderStatus] = [:]
    public private(set) var routes: [IntelligencePurpose: AIRoute] = [.summaries: .apple, .chat: .apple]
    public private(set) var models: [AIProviderID: [AIModelInfo]] = [:]
    /// The model chosen per provider and purpose; nil means the suggested one.
    public private(set) var chosenModels: [String: String] = [:]
    public private(set) var pendingConsent: PendingConsent?
    /// In Earmark's words; never text from a provider.
    public private(set) var notice: String?
    public private(set) var isWorking = false

    @ObservationIgnored private let store: any SettingsStore
    @ObservationIgnored private let manager: (any AIProviderManaging)?

    public init(store: any SettingsStore, manager: (any AIProviderManaging)?) {
        self.store = store
        self.manager = manager
    }

    public var isAvailable: Bool { manager != nil }

    public func load() async {
        if let manager { providers = await manager.providers() }
        for purpose in IntelligencePurpose.allCases {
            routes[purpose] = await store.value(for: AISettingsKey.route(purpose), as: AIRoute.self) ?? .apple
            for provider in providers where provider != .apple {
                if let model = await store.value(for: AISettingsKey.model(provider, purpose), as: String.self) {
                    chosenModels[Self.slot(provider, purpose)] = model
                }
            }
        }
        await refreshStatuses()
    }

    public func refreshStatuses() async {
        guard let manager else { return }
        for provider in providers { statuses[provider] = await manager.status(of: provider) }
    }

    private static func slot(_ provider: AIProviderID, _ purpose: IntelligencePurpose) -> String { "\(provider.rawValue).\(purpose.rawValue)" }

    // MARK: Reading

    public func route(for purpose: IntelligencePurpose) -> AIRoute { routes[purpose] ?? .apple }

    public func status(of provider: AIProviderID) -> AIProviderStatus { statuses[provider] ?? AIProviderStatus(provider: provider) }

    /// The provider can be picked now: Apple always; the others once consent and a key are in place.
    public func canChoose(_ provider: AIProviderID) -> Bool { provider == .apple || status(of: provider).issue == nil }

    public func model(of provider: AIProviderID, for purpose: IntelligencePurpose) -> String? {
        chosenModels[Self.slot(provider, purpose)] ?? models[provider]?.first?.id
    }

    /// One line saying where text goes, for the picker.
    public func destination(of provider: AIProviderID) -> String {
        switch provider {
        case .apple: "Stays on this Mac"
        case .claudeAPI: "Text is sent to Anthropic (api.anthropic.com)"
        case .openAIAPI: "Text is sent to OpenAI (api.openai.com)"
        case .claudeCode: "Text is sent to Anthropic through your Claude Code"
        case .codex: "Text is sent to OpenAI through your Codex"
        }
    }

    // MARK: Choosing

    /// Picks the provider for a purpose. Another provider's consent comes first; then its key.
    public func choose(_ provider: AIProviderID, for purpose: IntelligencePurpose) async {
        notice = nil
        if provider == .apple {
            await write(.apple, for: purpose)
            return
        }
        await refreshStatuses()
        let status = status(of: provider)
        if let issue = status.issue {
            switch issue {
            case .consentNeeded: pendingConsent = PendingConsent(provider: provider, purpose: purpose)
            default: notice = IntelligenceCopy.explain(issue, of: provider)
            }
            return
        }
        await write(AIRoute(provider: provider), for: purpose)
    }

    private func write(_ route: AIRoute, for purpose: IntelligencePurpose) async {
        routes[purpose] = route
        await store.set(route, for: AISettingsKey.route(purpose))
    }

    public func setModel(_ id: String, of provider: AIProviderID, for purpose: IntelligencePurpose) async {
        chosenModels[Self.slot(provider, purpose)] = id
        await store.set(id, for: AISettingsKey.model(provider, purpose))
    }

    // MARK: Consent

    public func cancelConsent() { pendingConsent = nil }

    /// The user accepted the sheet. `automaticSummaries` is the separate permission for summaries Earmark starts itself.
    public func acceptConsent(automaticSummaries: Bool = false) async {
        guard let pending = pendingConsent, let manager else { return }
        pendingConsent = nil
        await manager.grant(AIConsent(provider: pending.provider, allowsAutomaticSummaries: automaticSummaries))
        await choose(pending.provider, for: pending.purpose)
    }

    public func setAutomaticSummaries(_ allowed: Bool, for provider: AIProviderID) async {
        guard let manager, var consent = status(of: provider).consent else { return }
        consent.allowsAutomaticSummaries = allowed
        await manager.grant(consent)
        await refreshStatuses()
    }

    /// Withdraws consent. A purpose that used the provider keeps it chosen and stops working until consent is given again;
    /// nothing else takes over.
    public func revokeConsent(for provider: AIProviderID) async {
        await manager?.revokeConsent(for: provider)
        await refreshStatuses()
    }

    // MARK: Keys and models

    /// Tests the key with the provider and keeps it only if it is accepted.
    public func saveKey(_ key: String, for provider: AIProviderID) async {
        guard let manager else { return }
        notice = nil
        isWorking = true
        defer { isWorking = false }
        do {
            let status = try await manager.setKey(key, for: provider)
            statuses[provider] = status
            if let issue = status.issue, issue != .consentNeeded || status.keyHint == nil {
                notice = IntelligenceCopy.explain(issue, of: provider)
            }
            await refreshModels(for: provider)
        } catch {
            notice = IntelligenceCopy.explain(.keychainUnreadable, of: provider)
        }
    }

    public func removeKey(for provider: AIProviderID) async {
        guard let manager else { return }
        do { try await manager.removeKey(for: provider) } catch { notice = IntelligenceCopy.explain(.keychainUnreadable, of: provider) }
        await refreshStatuses()
    }

    public func refreshModels(for provider: AIProviderID) async {
        guard let manager, status(of: provider).issue == nil else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            models[provider] = try await manager.models(for: provider)
        } catch IntelligenceError.unavailable(.provider(_, let issue)) {
            notice = IntelligenceCopy.explain(issue, of: provider)
        } catch {
            notice = IntelligenceCopy.explain(.serviceError(code: "models"), of: provider)
        }
    }

    public func dismissNotice() { notice = nil }
}
