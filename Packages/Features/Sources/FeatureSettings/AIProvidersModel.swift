import AppCore
import FeatureSupport
import Foundation
import Observation

/// The state behind Settings > Intelligence > providers: a provider for summaries and one for chat, what each needs, and the
/// consent and key steps. Create it once and keep it in `@State` (the Settings scene rebuilds its views).
///
/// Choosing a provider does nothing until its consent is given, and nothing here ever substitutes one provider for another.
/// Setters change the model synchronously (CLAUDE.md, 1.2.2) and write to the store behind them, in order.
@MainActor @Observable
public final class AIProvidersModel {
    /// A provider the user picked that must be consented to first. `purpose` is nil when the sheet was opened from the list.
    public struct PendingConsent: Equatable, Sendable {
        public var provider: AIProviderID
        public var purpose: IntelligencePurpose?
        public init(provider: AIProviderID, purpose: IntelligencePurpose?) {
            self.provider = provider
            self.purpose = purpose
        }
    }

    /// The result of the last key test in a provider's sheet.
    public enum KeyTest: Equatable, Sendable {
        case testing
        case accepted(models: Int)
        case rejected(AIProviderIssue)
    }

    /// One line of the provider list.
    public enum Row: Hashable, Sendable, Identifiable {
        case provider(AIProviderID)
        public var id: String {
            switch self {
            case .provider(let provider): provider.rawValue
            }
        }
    }

    public enum Tone: Sendable, Equatable { case good, caution, neutral }

    public struct RowStatus: Equatable, Sendable {
        public var text: String
        public var tone: Tone
    }

    /// The one sheet Settings shows. Consent, then the key, replace each other in place.
    public enum ActiveSheet: Identifiable, Equatable, Sendable {
        case consent(PendingConsent)
        case automatic(AIProviderID)
        case setup(AIProviderID)
        public var id: String {
            switch self {
            case .consent(let pending): "consent.\(pending.provider.rawValue)"
            case .automatic(let provider): "automatic.\(provider.rawValue)"
            case .setup(let provider): "setup.\(provider.rawValue)"
            }
        }
    }

    public private(set) var providers: [AIProviderID] = [.apple]
    public private(set) var statuses: [AIProviderID: AIProviderStatus] = [:]
    public private(set) var routes: [IntelligencePurpose: AIRoute] = [.summaries: .apple, .chat: .apple]
    /// The list a key can use, once it has been fetched on the user's request.
    public private(set) var models: [AIProviderID: [AIModelInfo]] = [:]
    /// The model chosen per provider and purpose; nil means the suggested one.
    public private(set) var chosenModels: [String: String] = [:]
    public private(set) var pendingConsent: PendingConsent?
    /// The separate permission for summaries Earmark starts itself is being asked for.
    public private(set) var pendingAutomatic: AIProviderID?
    /// The provider whose set-up sheet is open (key, models, consent).
    public var setup: AIProviderID?
    public private(set) var keyTests: [AIProviderID: KeyTest] = [:]
    /// The provider whose browser sign-in is open, if any.
    public private(set) var signingIn: AIProviderID?
    /// Why the last sign-in did not work, other than the user closing it.
    public private(set) var signInProblems: [AIProviderID: AIProviderIssue] = [:]
    /// In Earmark's words; never text from a provider.
    public private(set) var notice: String?
    public private(set) var isWorking = false
    /// Whether Apple Intelligence itself can run, whichever provider is chosen.
    public private(set) var appleAvailability: IntelligenceAvailability = .available

    public let autoSummarize: Pref<Bool>

    @ObservationIgnored private let store: any SettingsStore
    @ObservationIgnored private let manager: (any AIProviderManaging)?
    @ObservationIgnored private let intelligence: (any IntelligenceServicing)?
    /// A route to apply when the key being added is accepted (the provider was picked before it had one).
    @ObservationIgnored private var routeAfterKey: PendingConsent?
    @ObservationIgnored private var writes: Task<Void, Never>?

    public init(
        store: any SettingsStore, manager: (any AIProviderManaging)?, intelligence: (any IntelligenceServicing)? = nil,
        autoSummarize: Pref<Bool>? = nil
    ) {
        self.store = store
        self.manager = manager
        self.intelligence = intelligence
        self.autoSummarize = autoSummarize ?? Pref(SettingsKey.intelligenceAutoSummarize, default: false, store: store)
    }

    public var isAvailable: Bool { manager != nil }

    public var activeSheet: ActiveSheet? {
        if let pendingConsent { return .consent(pendingConsent) }
        if let pendingAutomatic { return .automatic(pendingAutomatic) }
        if let setup { return .setup(setup) }
        return nil
    }

    /// The sheet was closed without its main button (Cancel, Escape).
    public func dismissSheet() {
        switch activeSheet {
        case .consent: cancelConsent()
        case .automatic: cancelAutomatic()
        case .setup: closeSetup()
        case nil: break
        }
    }

    public func load() async {
        if let manager { providers = await manager.providers() }
        if let intelligence { appleAvailability = await intelligence.appleAvailability() }
        for purpose in IntelligencePurpose.allCases {
            routes[purpose] = await store.value(for: AISettingsKey.route(purpose), as: AIRoute.self) ?? .apple
            for provider in providers where provider != .apple {
                if let model = await store.value(for: AISettingsKey.model(provider, purpose), as: String.self) {
                    chosenModels[Self.slot(provider, purpose)] = model
                }
            }
        }
        await autoSummarize.load()
        await refreshStatuses()
        // The switch must show what will happen: an automatic summary with a provider that was not allowed to start them would
        // only leave a notice behind.
        if autoSummarize.value, !automaticAllowed(for: route(for: .summaries).provider) { autoSummarize.update(false) }
    }

    public func refreshStatuses() async {
        guard let manager else { return }
        for provider in providers { statuses[provider] = await manager.status(of: provider) }
    }

    /// Waits for every write queued by a setter. Tests and teardown use it.
    public func settle() async { await writes?.value }

    private func persist(_ work: @escaping @Sendable () async -> Void) {
        let previous = writes
        writes = Task {
            await previous?.value
            await work()
        }
    }

    private static func slot(_ provider: AIProviderID, _ purpose: IntelligencePurpose) -> String { "\(provider.rawValue).\(purpose.rawValue)" }

    // MARK: Reading

    public func route(for purpose: IntelligencePurpose) -> AIRoute { routes[purpose] ?? .apple }

    public func status(of provider: AIProviderID) -> AIProviderStatus { statuses[provider] ?? AIProviderStatus(provider: provider) }

    /// The provider can be picked now: Apple always; the others once consent and a key are in place.
    public func canChoose(_ provider: AIProviderID) -> Bool { provider == .apple || status(of: provider).issue == nil }

    /// What the pickers show beside a provider that is not set up, or nil when it is ready.
    public func needs(_ provider: AIProviderID) -> String? {
        guard provider != .apple, let issue = status(of: provider).issue else { return nil }
        switch issue {
        case .consentNeeded: return "Review what is sent"
        case .missingKey: return "Add your key"
        case .keyRejected: return "Key not accepted"
        case .keychainUnreadable: return "Enter the key again"
        case .notInstalled: return "Install it first"
        case .signedOut: return "Sign in to it"
        case .unsupportedVersion: return "Update it"
        case .unsafe: return "Stopped for safety"
        default: return "Needs attention"
        }
    }

    /// The models to offer for a provider: the account's list once fetched, else Earmark's suggestions.
    public func choices(for provider: AIProviderID) -> [AIModelInfo] {
        if let fetched = models[provider], !fetched.isEmpty { return fetched }
        return manager?.suggestedModels(for: provider) ?? []
    }

    /// The model in use for a provider and purpose: the chosen one, else the suggested one.
    public func model(of provider: AIProviderID, for purpose: IntelligencePurpose) -> String? {
        chosenModels[Self.slot(provider, purpose)] ?? choices(for: provider).first?.id
    }

    /// One line saying where text goes, for the picker.
    public func destination(of provider: AIProviderID) -> String { IntelligenceCopy.destination(provider) }

    /// What a picker shows for the route: "Claude API · Sonnet 5.5" or "Apple Intelligence".
    public func title(of purpose: IntelligencePurpose) -> String {
        let route = route(for: purpose)
        guard route.provider != .apple, let model = model(of: route.provider, for: purpose) else { return IntelligenceCopy.name(route.provider) }
        return IntelligenceCopy.routeName(AIRoute(provider: route.provider, model: model))
    }

    // MARK: The list

    /// Every provider Earmark knows, in the order of the list. Those this build cannot offer are marked as not available yet.
    public var rows: [Row] {
        AIProviderID.allCases.map { .provider($0) }
    }

    public func isOffered(_ row: Row) -> Bool {
        guard case .provider(let provider) = row else { return false }
        return providers.contains(provider)
    }

    public func rowStatus(_ row: Row) -> RowStatus {
        guard case .provider(let provider) = row, providers.contains(provider) else {
            return RowStatus(text: "Not available yet", tone: .neutral)
        }
        if provider == .apple {
            return appleAvailability.isAvailable
                ? RowStatus(text: "Ready", tone: .good) : RowStatus(text: Self.appleProblem(appleAvailability), tone: .caution)
        }
        let status = status(of: provider)
        switch status.issue {
        case nil:
            var ready = "Ready"
            if provider.usesSignIn { ready = "Signed in" }
            return RowStatus(text: status.keyHint.map { "Key ends \($0)" } ?? ready, tone: .good)
        case .consentNeeded?: return RowStatus(text: "Review what is sent", tone: .caution)
        case .missingKey?: return RowStatus(text: "Add your key", tone: .neutral)
        case .keyRejected?: return RowStatus(text: "Key not accepted", tone: .caution)
        case .keychainUnreadable?: return RowStatus(text: "Key unreadable", tone: .caution)
        case .signedOut?: return RowStatus(text: "Signed out", tone: .caution)
        case .notInstalled?: return RowStatus(text: "Not installed", tone: .neutral)
        case .unsupportedVersion?: return RowStatus(text: "Update needed", tone: .caution)
        case .unsafe?: return RowStatus(text: "Stopped for safety", tone: .caution)
        case .needsApproval?: return RowStatus(text: "Not available in this version", tone: .neutral)
        default: return RowStatus(text: "Needs attention", tone: .caution)
        }
    }

    /// "Set Up…" until the provider has its key and consent; then "Manage…".
    public func actionTitle(_ row: Row) -> String? {
        guard case .provider(let provider) = row, provider != .apple, providers.contains(provider) else { return nil }
        let status = status(of: provider)
        // Nothing can be set up until OpenAI has approved Earmark.
        if status.issue == .needsApproval { return nil }
        if provider.usesCommandLine || provider.usesSignIn { return status.consent != nil ? "Manage…" : "Set Up…" }
        return status.issue == nil || (status.keyHint != nil && status.issue != .keychainUnreadable) ? "Manage…" : "Set Up…"
    }

    static func appleProblem(_ availability: IntelligenceAvailability) -> String {
        guard case .unavailable(let reason) = availability else { return "Ready" }
        switch reason {
        case .deviceNotEligible: return "Not supported"
        case .notEnabled: return "Turned off"
        case .modelNotReady: return "Getting ready"
        case .osTooOld: return "Needs a newer macOS"
        case .other, .provider: return "Not available"
        }
    }

    // MARK: Choosing

    /// Picks the provider for a purpose. Another provider's consent comes first; then its key. The route changes only once both
    /// are in place; until then the earlier choice stays.
    public func choose(_ provider: AIProviderID, for purpose: IntelligencePurpose) {
        notice = nil
        if provider == .apple {
            write(.apple, for: purpose)
            return
        }
        let pending = PendingConsent(provider: provider, purpose: purpose)
        if let issue = status(of: provider).issue {
            switch issue {
            case .consentNeeded:
                pendingConsent = pending
            case .missingKey, .keyRejected, .keychainUnreadable:
                routeAfterKey = pending
                setup = provider
            case .notInstalled, .signedOut, .unsupportedVersion, .unsafe:
                // A command-line tool: its sheet says what to do. Earmark never signs in for the user. Sign in with ChatGPT: its
                // sheet has the button, and the route is chosen once the sign-in has worked.
                if provider.usesSignIn { routeAfterKey = pending }
                if provider.usesCommandLine || provider.usesSignIn { setup = provider } else { notice = IntelligenceCopy.explain(issue, of: provider) }
            default:
                notice = IntelligenceCopy.explain(issue, of: provider)
            }
            return
        }
        write(AIRoute(provider: provider), for: purpose)
    }

    private func write(_ route: AIRoute, for purpose: IntelligencePurpose) {
        routes[purpose] = route
        let store = store
        persist { await store.set(route, for: AISettingsKey.route(purpose)) }
        // Automatic summaries need the new summaries provider's own permission. Without it the switch goes off, so what it shows
        // is what will happen.
        guard purpose == .summaries, autoSummarize.value, !automaticAllowed(for: route.provider) else { return }
        autoSummarize.update(false)
        notice = "Automatic summaries are off until you allow them for \(IntelligenceCopy.name(route.provider))."
    }

    public func setModel(_ id: String, of provider: AIProviderID, for purpose: IntelligencePurpose) {
        chosenModels[Self.slot(provider, purpose)] = id
        let store = store
        persist { await store.set(id, for: AISettingsKey.model(provider, purpose)) }
    }

    // MARK: Consent

    /// Opens the consent sheet from the provider list.
    public func review(_ provider: AIProviderID) {
        guard provider != .apple else { return }
        if status(of: provider).issue == .consentNeeded {
            pendingConsent = PendingConsent(provider: provider, purpose: nil)
        } else {
            setup = provider
        }
    }

    public func cancelConsent() {
        pendingConsent = nil
        routeAfterKey = nil
    }

    /// The user accepted the sheet. A provider picked for a purpose is then chosen (or asks for its key); one opened from the list
    /// goes on to its key.
    public func acceptConsent() async {
        guard let pending = pendingConsent, let manager else { return }
        pendingConsent = nil
        await manager.grant(AIConsent(provider: pending.provider))
        await refreshStatuses()
        if let purpose = pending.purpose {
            choose(pending.provider, for: purpose)
        } else if status(of: pending.provider).issue != nil {
            setup = pending.provider
        }
    }

    /// Whether Earmark may start summaries by itself with this provider. Apple Intelligence always may.
    public func automaticAllowed(for provider: AIProviderID) -> Bool {
        provider == .apple || status(of: provider).consent?.allowsAutomaticSummaries == true
    }

    /// The switch "Summarise automatically when a meeting finishes". Turning it on with a provider that was not allowed to
    /// start summaries asks first.
    public func setAutomatic(_ on: Bool) {
        let provider = route(for: .summaries).provider
        guard on, !automaticAllowed(for: provider) else {
            autoSummarize.update(on)
            return
        }
        pendingAutomatic = provider
    }

    public func cancelAutomatic() { pendingAutomatic = nil }

    public func acceptAutomatic() async {
        guard let provider = pendingAutomatic else { return }
        pendingAutomatic = nil
        guard let consent = status(of: provider).consent else { return }
        var allowed = consent
        allowed.allowsAutomaticSummaries = true
        await manager?.grant(allowed)
        await refreshStatuses()
        autoSummarize.update(true)
    }

    /// Withdraws permission for automatic summaries only.
    public func revokeAutomatic(for provider: AIProviderID) async {
        guard let manager, var consent = status(of: provider).consent else { return }
        consent.allowsAutomaticSummaries = false
        await manager.grant(consent)
        await refreshStatuses()
        if route(for: .summaries).provider == provider { autoSummarize.update(false) }
    }

    /// Withdraws consent. A purpose that used the provider keeps it chosen and stops working until consent is given again;
    /// nothing else takes over.
    public func revokeConsent(for provider: AIProviderID) async {
        await manager?.revokeConsent(for: provider)
        await refreshStatuses()
        if route(for: .summaries).provider == provider { autoSummarize.update(false) }
    }

    // MARK: Keys and models

    /// Tests the key with the provider and keeps it only if it is accepted.
    public func saveKey(_ key: String, for provider: AIProviderID) async {
        guard let manager else { return }
        notice = nil
        keyTests[provider] = .testing
        isWorking = true
        defer { isWorking = false }
        do {
            let status = try await manager.setKey(key, for: provider)
            statuses[provider] = status
            // Accepted means a key is stored; consent may still be missing, which this sheet never allows to happen.
            if let issue = status.issue, issue != .consentNeeded || status.keyHint == nil {
                keyTests[provider] = .rejected(issue)
                return
            }
            await refreshModels(for: provider)
            keyTests[provider] = .accepted(models: choices(for: provider).count)
            if let pending = routeAfterKey, pending.provider == provider, let purpose = pending.purpose {
                routeAfterKey = nil
                choose(provider, for: purpose)
            }
        } catch {
            keyTests[provider] = .rejected(.keychainUnreadable)
        }
    }

    /// Checks the stored key again (Test Again). Sends no text.
    public func verify(_ provider: AIProviderID) async {
        guard let manager else { return }
        keyTests[provider] = .testing
        isWorking = true
        defer { isWorking = false }
        let status = await manager.verify(provider)
        statuses[provider] = status
        if let issue = status.issue {
            keyTests[provider] = .rejected(issue)
            return
        }
        await refreshModels(for: provider)
        keyTests[provider] = .accepted(models: choices(for: provider).count)
    }

    public func removeKey(for provider: AIProviderID) async {
        guard let manager else { return }
        do { try await manager.removeKey(for: provider) } catch { notice = IntelligenceCopy.explain(.keychainUnreadable, of: provider) }
        keyTests[provider] = nil
        models[provider] = nil
        await refreshStatuses()
    }

    /// The account's own model list. Called after a key is accepted, never when a page opens.
    public func refreshModels(for provider: AIProviderID) async {
        guard let manager, status(of: provider).issue == nil else { return }
        do {
            models[provider] = try await manager.models(for: provider)
        } catch IntelligenceError.unavailable(.provider(_, let issue)) {
            notice = IntelligenceCopy.explain(issue, of: provider)
        } catch {
            notice = IntelligenceCopy.explain(.serviceError(code: "models"), of: provider)
        }
    }

    /// Closing a provider's sheet forgets what it was in the middle of.
    public func closeSetup() {
        if let provider = setup { keyTests[provider] = nil }
        setup = nil
        routeAfterKey = nil
    }

    public func dismissNotice() { notice = nil }

    // MARK: Sign in with ChatGPT

    /// Opens the browser sign-in and waits for it. Only for a provider with a browser sign-in.
    public func signIn(_ provider: AIProviderID) async {
        guard provider.usesSignIn, let manager, signingIn == nil else { return }
        notice = nil
        signInProblems[provider] = nil
        signingIn = provider
        let status = await manager.signIn(provider)
        signingIn = nil
        statuses[provider] = status
        if let issue = status.issue {
            // Still signed out with no other issue: the user closed or denied the sign-in. Nothing is wrong.
            if issue != .signedOut { signInProblems[provider] = issue }
            return
        }
        if let pending = routeAfterKey, pending.provider == provider, let purpose = pending.purpose {
            routeAfterKey = nil
            choose(provider, for: purpose)
        }
    }

    public func signOut(_ provider: AIProviderID) async {
        guard provider.usesSignIn, let manager else { return }
        await manager.signOut(provider)
        signInProblems[provider] = nil
        await refreshStatuses()
        // A route that used it stays: the next request says "signed out" and offers Apple once. Nothing switches by itself.
    }

    /// Sets a command-line tool the user chose (nil returns to automatic detection).
    public func setExecutable(_ url: URL?, for provider: AIProviderID) async {
        await manager?.setExecutable(url, for: provider)
        await refreshStatuses()
    }
}
