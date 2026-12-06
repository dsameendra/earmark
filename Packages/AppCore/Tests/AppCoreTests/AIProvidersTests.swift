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

    @Test func commandLineToolsAreOffUntilTheirGatePasses() {
        #expect(AIFeatures.releaseDefaults == AIFeatures.off)
        for provider in AIProviderID.allCases {
            #expect(AIFeatures.off.allows(provider) == !provider.usesCommandLine)
        }
        #expect(AIFeatures(enabled: [.codex]).allows(.codex))
        #expect(!AIFeatures(enabled: [.codex]).allows(.claudeCode))
    }
}
