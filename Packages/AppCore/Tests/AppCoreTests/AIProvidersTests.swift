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
        #expect(raw == ["apple", "claude-api", "openai-api", "claude-code", "codex", "chatgpt-plan"])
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

    @Test func commandLineToolsAreOffUntilTheirGatePasses() {
        // Claude Code passed GA4 (2026-12-07); Codex and Sign in with ChatGPT are still off in a release build.
        #expect(AIFeatures.releaseDefaults == AIFeatures(enabled: [.claudeCode]))
        #expect(AIFeatures.releaseDefaults.allows(.claudeCode))
        #expect(!AIFeatures.releaseDefaults.allows(.codex) && !AIFeatures.releaseDefaults.allows(.chatGPTPlan))
        for provider in AIProviderID.allCases {
            #expect(AIFeatures.off.allows(provider) == !(provider.usesCommandLine || provider.usesSignIn))
        }
        #expect(AIFeatures(enabled: [.codex]).allows(.codex))
        #expect(!AIFeatures(enabled: [.codex]).allows(.claudeCode))
        #expect(AIFeatures(enabled: [.chatGPTPlan]).allows(.chatGPTPlan))
        #expect(!AIFeatures(enabled: [.codex]).allows(.chatGPTPlan))
        #expect(AIProviderID.chatGPTPlan.usesSignIn && !AIProviderID.chatGPTPlan.usesAPIKey && !AIProviderID.chatGPTPlan.canReadImages && AIProviderID.claudeAPI.canReadImages && AIProviderID.openAIAPI.canReadImages && !AIProviderID.apple.canReadImages)
    }
}
