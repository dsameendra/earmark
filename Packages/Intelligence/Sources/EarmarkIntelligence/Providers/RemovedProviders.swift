import AppCore
import Foundation
import Security

/// Sign in with ChatGPT was removed in 1.2.5 (SCR-031). A saved choice of it no longer decodes (so a request reads it as Apple
/// Intelligence and never as a cloud provider), but the Settings must say so once, and the stored sign-in (it was never possible
/// to create one in a shipped release, but a test build may have) is deleted.
public enum RemovedProviders {
    static let chatGPTRaw = "chatgpt-plan"
    private struct SavedName: Codable, Sendable { var provider: String }

    /// Run once at launch. Rewrites a saved route that names a removed provider to Apple Intelligence, leaves one notice for
    /// Settings, and deletes the stored tokens from the Keychain.
    public static func cleanUp(settings: any SettingsStore, keychainService: String) async {
        var found = false
        for purpose in IntelligencePurpose.allCases {
            let key = AISettingsKey.route(purpose)
            if let saved = await settings.value(for: key, as: SavedName.self), saved.provider == chatGPTRaw {
                await settings.set(AIRoute.apple, for: key)
                found = true
            }
        }
        if found { await settings.set(chatGPTRaw, for: AISettingsKey.removedProviderNotice) }
        for account in ["chatgpt-plan.tokens", chatGPTRaw] {
            let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: keychainService, kSecAttrAccount: account]
            SecItemDelete(query as CFDictionary)
        }
    }
}
