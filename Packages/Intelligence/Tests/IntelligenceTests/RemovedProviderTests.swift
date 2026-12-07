import AppCore
import Foundation
import Testing

@testable import EarmarkIntelligence

@Suite("A removed provider")
struct RemovedProviderTests {
    @Test func aSavedChatGPTChoiceFallsBackToAppleWithOneNoticeAndNeverToACloudProvider() async throws {
        let settings = MemorySettings()
        // What an older build saved.
        struct Saved: Codable, Sendable { var provider: String; var model: String? }
        await settings.set(Saved(provider: "chatgpt-plan", model: "gpt-6.2-sol"), for: AISettingsKey.route(.chat))
        await settings.set(AIRoute(provider: .claudeAPI, model: "m"), for: AISettingsKey.route(.summaries))

        // Before the clean-up the saved choice cannot be read, so a request already uses Apple Intelligence.
        #expect(await settings.value(for: AISettingsKey.route(.chat), as: AIRoute.self) == nil)
        let environment = ProviderEnvironment(settings: settings, secrets: MemorySecrets())
        #expect(await environment.route(.chat).provider == .apple)

        await RemovedProviders.cleanUp(settings: settings, keychainService: "test.earmark.removed.\(UUID().uuidString)")
        #expect(await settings.value(for: AISettingsKey.route(.chat), as: AIRoute.self) == .apple)
        #expect(await settings.value(for: AISettingsKey.route(.summaries), as: AIRoute.self)?.provider == .claudeAPI)
        #expect(await settings.value(for: AISettingsKey.removedProviderNotice, as: String.self) == "chatgpt-plan")
    }

    @Test func noNoticeIsLeftWhenNothingRemovedWasChosen() async throws {
        let settings = MemorySettings()
        await settings.set(AIRoute(provider: .codex), for: AISettingsKey.route(.chat))
        await RemovedProviders.cleanUp(settings: settings, keychainService: "test.earmark.removed.\(UUID().uuidString)")
        #expect(await settings.value(for: AISettingsKey.removedProviderNotice, as: String.self) == nil)
        #expect(await settings.value(for: AISettingsKey.route(.chat), as: AIRoute.self)?.provider == .codex)
    }
}
