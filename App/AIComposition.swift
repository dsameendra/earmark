import AppCore
import AppKit
import EarmarkIntelligence
import FeatureSupport
import Foundation
import Persistence

/// Composes the AI providers once, so the app and the background automatic summary use the same choice, keys and consent.
enum AIComposition {
    /// Providers whose release gate has passed. A Debug build may turn others on with the hidden `ai.features` default (an array
    /// of flag names); a shipped build cannot, so a blocked provider stays blocked.
    static func features(_ defaults: UserDefaults = .standard) -> AIFeatures {
        #if DEBUG
        if let names = defaults.stringArray(forKey: AIFeatures.defaultsKey) {
            return AIFeatures(enabled: Set(names.compactMap(AIFeatures.Flag.init(rawValue:))))
        }
        #endif
        return .releaseDefaults
    }

    /// Keys are generic passwords with the service "<bundle id>.ai".
    static func keychainService() -> String { (Bundle.main.bundleIdentifier ?? "lk.dumindu.earmark") + ".ai" }

    /// One Sign in with ChatGPT for the whole app, so its token refresh is single-flight. `ChatGPTSignInConfig.approved` is nil until
    /// OpenAI has approved Earmark (plan, owner actions); until then the provider reports "Needs OpenAI approval". The browser sign-in
    /// opens in the user's default browser, and the tokens go in the Keychain beside the API keys.
    static let chatGPT = ChatGPTAuth(
        config: .approved, store: KeychainTokenStore(service: keychainService()),
        openBrowser: { url in await MainActor.run { NSWorkspace.shared.open(url) } })

    static func environment(settings: any SettingsStore) -> ProviderEnvironment {
        ProviderEnvironment(
            settings: settings, secrets: KeychainSecretStore(service: keychainService()), features: features(), chatGPT: chatGPT)
    }

    /// "transcript" (default) writes in the material's language; "app" writes in the app's language.
    static func outputLanguage(settings: any SettingsStore) -> @Sendable () async -> String? {
        {
            guard await settings.value(for: SettingsKey.intelligenceSummaryLanguage, as: String.self) == "app" else { return nil }
            return Locale(identifier: "en").localizedString(forLanguageCode: Locale.current.language.languageCode?.identifier ?? "en")
        }
    }

    static func service(database: AppDatabase, settings: any SettingsStore) -> IntelligenceService {
        IntelligenceService(
            providers: environment(settings: settings), transcripts: database.transcripts, attachments: database.attachments,
            outputLanguage: outputLanguage(settings: settings))
    }
}
