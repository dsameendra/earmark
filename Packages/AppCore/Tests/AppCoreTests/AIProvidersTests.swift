import Foundation
import Testing

@testable import AppCore

@Suite("AI providers")
struct AIProvidersTests {
    @Test func theDefaultRouteIsAppleOnThisMac() {
        #expect(AIRoute() == AIRoute.apple)
        #expect(AIRoute.apple.provider.isOnDevice)
        #expect(AIProviderID.allCases.filter(\.isOnDevice) == [.apple])
    }

    @Test func identifiersAreStableSettingValues() {
        let raw = AIProviderID.allCases.map(\.rawValue)
        #expect(raw == ["apple", "claude-api", "openai-api", "claude-code", "codex"])
        #expect(AISettingsKey.route(.chat) == "intelligence.route.chat")
        #expect(AISettingsKey.model(.claudeAPI, .summaries) == "intelligence.model.claude-api.summaries")
        #expect(AISettingsKey.consent(.openAIAPI) == "intelligence.consent.openai-api")
    }

    @Test func routesAndConsentSurviveCoding() throws {
        let route = AIRoute(provider: .claudeAPI, model: "claude-sonnet-5-5")
        #expect(try JSONDecoder().decode(AIRoute.self, from: JSONEncoder().encode(route)) == route)
        let consent = AIConsent(provider: .claudeAPI, grantedAt: Date(timeIntervalSince1970: 10))
        #expect(try JSONDecoder().decode(AIConsent.self, from: JSONEncoder().encode(consent)) == consent)
        #expect(!consent.allowsAutomaticSummaries)
    }

    @Test func commandLineToolsAreOnInReleasesAfterTheirGatesPassed() {
        // Claude Code passed GA4 and Codex passed GA5 (2026-12-07, Codex inside its sandbox).
        #expect(AIFeatures.releaseDefaults == AIFeatures(enabled: [.claudeCode, .codex]))
        #expect(AIFeatures.releaseDefaults.allows(.claudeCode) && AIFeatures.releaseDefaults.allows(.codex))
        for provider in AIProviderID.allCases {
            #expect(AIFeatures.off.allows(provider) == !provider.usesCommandLine)
        }
        #expect(AIFeatures(enabled: [.codex]).allows(.codex))
        #expect(!AIFeatures(enabled: [.codex]).allows(.claudeCode))
        #expect(AIProviderID.claudeAPI.canReadImages && AIProviderID.openAIAPI.canReadImages && !AIProviderID.apple.canReadImages)
    }

    @Test func aRemovedProviderCannotBeDecodedAndItsNoticeKeyIsStable() {
        // Sign in with ChatGPT was removed in 1.2.5 (SCR-031): a saved route naming it no longer decodes.
        let saved = Data(#"{"provider":"chatgpt-plan","model":"gpt-6.2-sol"}"#.utf8)
        #expect((try? JSONDecoder().decode(AIRoute.self, from: saved)) == nil)
        #expect(AISettingsKey.removedProviderNotice == "intelligence.removedProviderNotice")
    }
}
