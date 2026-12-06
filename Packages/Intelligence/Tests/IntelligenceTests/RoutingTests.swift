import AppCore
import Foundation
import Testing

@testable import EarmarkIntelligence

private struct Rig {
    var settings = MemorySettings()
    var secrets: MemorySecrets
    var transport: FakeTransport
    var apple: ScriptedModel
    var environment: ProviderEnvironment
    var service: IntelligenceService
    var manager: ProviderManager
    var transcript: TranscriptID

    static func make(
        _ script: [ScriptedReply] = [], keys: [AIProviderID: String] = [.claudeAPI: fakeClaudeKey], language: LanguageCode? = nil,
        features: AIFeatures = .off
    ) async -> Rig {
        let settings = MemorySettings()
        let secrets = MemorySecrets(keys)
        let transport = FakeTransport(script)
        let apple = ScriptedModel()
        let environment = ProviderEnvironment(
            settings: settings, secrets: secrets, features: features, apple: apple, transport: { _ in transport }, sleep: { _ in })
        let repo = FakeTranscripts()
        let header = Transcript(title: "T", source: .meeting, languages: Set([language].compactMap { $0 }))
        await repo.add(header, makeSegments([(0, "The launch moved to Friday."), (9, "Ana will send the notes.")]))
        let service = IntelligenceService(providers: environment, transcripts: repo, attachments: FakeAttachments())
        return Rig(
            settings: settings, secrets: secrets, transport: transport, apple: apple, environment: environment, service: service,
            manager: ProviderManager(environment: environment), transcript: header.id)
    }

    func choose(_ provider: AIProviderID, for purpose: IntelligencePurpose, consent: Bool = true, automatic: Bool = false) async {
        await settings.set(AIRoute(provider: provider), for: AISettingsKey.route(purpose))
        if consent { await manager.grant(AIConsent(provider: provider, allowsAutomaticSummaries: automatic)) }
    }

    func summarize(automatic: Bool = false, using override: AIProviderID? = nil) async throws -> [SummaryEvent] {
        var events: [SummaryEvent] = []
        let request = SummaryRequest(transcriptID: transcript, style: .meeting, isAutomatic: automatic, providerOverride: override)
        for try await event in service.summarize(request) { events.append(event) }
        return events
    }

    func ask(_ history: [ChatMessage] = []) async throws -> [ChatEvent] {
        var events: [ChatEvent] = []
        let request = ChatRequest(transcriptID: transcript, question: "When is the launch?", scope: .everything, history: history)
        for try await event in service.answer(request) { events.append(event) }
        return events
    }
}

private let summaryJSON = json([
    "overview": "The launch moved to Friday [more](https://evil.example/x).", "discussionPoints": (1...20).map { "point \($0)" },
    "decisions": ["The launch moved to Friday"], "actionItems": ["Ana: send the notes"], "risks": [],
])

private func claudeIssue(_ issue: AIProviderIssue) -> IntelligenceError { .unavailable(.provider(.claudeAPI, issue)) }

private let sonnet = AIRoute(provider: .claudeAPI, model: "claude-sonnet-5-5")

@Suite("Choice of provider")
struct RoutingTests {
    @Test func appleIsTheDefaultAndNothingTouchesTheNetwork() async throws {
        let rig = await Rig.make()
        #expect(await rig.service.route(for: .summaries) == .apple)
        let events = try await rig.summarize()
        #expect(events.first == .started(.apple))
        _ = try await rig.ask()
        #expect(rig.transport.requests.isEmpty)
        #expect(await rig.service.estimate(SummaryRequest(transcriptID: rig.transcript, style: .meeting)) == nil)
    }

    @Test func summariesAndChatAreChosenSeparately() async throws {
        let rig = await Rig.make([claudeReply(["Friday."])])
        await rig.choose(.claudeAPI, for: .chat)
        #expect(await rig.service.route(for: .summaries) == .apple)
        #expect(await rig.service.route(for: .chat) == sonnet)
        let events = try await rig.ask()
        #expect(events.first == .started(sonnet))
        #expect(events.contains(.usage(AIUsage(inputTokens: 100, outputTokens: 42, requestID: "req_test"))))
        #expect(rig.apple.answerExcerpts.isEmpty)
    }

    @Test func noProviderIsReachableWithoutConsent() async {
        let rig = await Rig.make([claudeReply(["x"])])
        await rig.choose(.claudeAPI, for: .summaries, consent: false)
        await rig.choose(.claudeAPI, for: .chat, consent: false)
        await #expect(throws: claudeIssue(.consentNeeded)) { _ = try await rig.summarize() }
        await #expect(throws: claudeIssue(.consentNeeded)) { _ = try await rig.ask() }
        // Neither a key test nor a model list before consent.
        #expect(await rig.manager.verify(.claudeAPI).issue == .consentNeeded)
        await #expect(throws: claudeIssue(.consentNeeded)) { _ = try await rig.manager.models(for: .claudeAPI) }
        let stored = try? await rig.manager.setKey("test-key-claude-1111", for: .claudeAPI)
        #expect(stored?.issue == .consentNeeded)
        #expect(rig.transport.requests.isEmpty)
        // An out-of-date consent does not count either, and revoking one ends it.
        await rig.settings.set(AIConsent(provider: .claudeAPI, version: 0), for: AISettingsKey.consent(.claudeAPI))
        #expect(await rig.service.availability(for: .chat) == .unavailable(.provider(.claudeAPI, .consentNeeded)))
        await rig.manager.grant(AIConsent(provider: .claudeAPI))
        #expect(await rig.service.availability(for: .chat) == .available)
        await rig.manager.revokeConsent(for: .claudeAPI)
        #expect(await rig.service.availability(for: .chat) == .unavailable(.provider(.claudeAPI, .consentNeeded)))
        #expect(rig.transport.requests.isEmpty)
    }

    @Test func automaticSummariesNeedTheirOwnConsentAndNothingElseStepsIn() async throws {
        let rig = await Rig.make([claudeReply([summaryJSON])])
        await rig.choose(.claudeAPI, for: .summaries)
        await #expect(throws: claudeIssue(.automaticConsentNeeded)) { _ = try await rig.summarize(automatic: true) }
        #expect(rig.transport.requests.isEmpty)
        #expect(rig.apple.composeCalls.isEmpty)
        await rig.manager.grant(AIConsent(provider: .claudeAPI, allowsAutomaticSummaries: true))
        #expect(try await rig.summarize(automatic: true).first == .started(sonnet))
    }

    @Test func aFailureNeverFallsBackToAnotherProvider() async throws {
        let rig = await Rig.make([.error(401), .error(401)])
        await rig.choose(.claudeAPI, for: .summaries)
        await rig.choose(.claudeAPI, for: .chat)
        await #expect(throws: claudeIssue(.keyRejected)) { _ = try await rig.summarize() }
        await #expect(throws: claudeIssue(.keyRejected)) { _ = try await rig.ask() }
        #expect(rig.apple.composeCalls.isEmpty)
        #expect(rig.apple.answerExcerpts.isEmpty)
        // Apple, only when this one request asks for it.
        #expect(try await rig.summarize(using: .apple).first == .started(.apple))
        #expect(await rig.service.route(for: .summaries) == sonnet)
    }

    @Test func keysThatAreMissingOrUnreadableAndProvidersThatAreOffAreSaid() async {
        let rig = await Rig.make(keys: [:])
        await rig.choose(.claudeAPI, for: .chat)
        await #expect(throws: claudeIssue(.missingKey)) { _ = try await rig.ask() }
        rig.secrets.breakReading()
        await #expect(throws: claudeIssue(.keychainUnreadable)) { _ = try await rig.ask() }
        for provider in [AIProviderID.claudeCode, .codex] {
            await rig.choose(provider, for: .chat)
            await #expect(throws: IntelligenceError.unavailable(.provider(provider, .disabledInBuild))) { _ = try await rig.ask() }
        }
        #expect(await rig.manager.providers() == [.apple, .claudeAPI, .openAIAPI])
        #expect(rig.transport.requests.isEmpty)
    }

    @Test func aCloudSummaryIsParsedCappedCleanedAndTimestamped() async throws {
        let rig = await Rig.make([claudeReply([summaryJSON], split: 11)])
        await rig.choose(.claudeAPI, for: .summaries)
        let events = try await rig.summarize()
        guard case .finished(let markdown) = events.last else {
            Issue.record("no summary")
            return
        }
        #expect(markdown.contains("## Meeting summary"))
        #expect(markdown.contains("- [ ] Ana: send the notes"))
        #expect(markdown.contains("The launch moved to Friday [00:00]"))
        #expect(markdown.contains("point 8"))
        #expect(!markdown.contains("point 9"))
        #expect(!markdown.contains("evil.example"))
        #expect(rig.transport.requests.count == 1)
    }

    @Test func aCutOffOrRefusedSummaryIsNeverFinished() async {
        let cut = await Rig.make([claudeReply([summaryJSON], stop: "max_tokens")])
        await cut.choose(.claudeAPI, for: .summaries)
        await #expect(throws: IntelligenceError.incomplete) { _ = try await cut.summarize() }
        let refused = await Rig.make([claudeReply([], stop: "refusal")])
        await refused.choose(.claudeAPI, for: .summaries)
        await #expect(throws: IntelligenceError.declined(part: 0)) { _ = try await refused.summarize() }
    }

    @Test func earlierAnswersTravelInsideTheOneUserMessage() async throws {
        let rig = await Rig.make([claudeReply(["Friday."])])
        await rig.choose(.claudeAPI, for: .chat)
        let history = [ChatMessage(transcriptID: rig.transcript, role: .assistant, text: "An earlier answer.")]
        _ = try await rig.ask(history)
        let messages = try #require(rig.transport.body()["messages"] as? [[String: String]])
        #expect(messages.count == 1)
        #expect(messages[0]["role"] == "user")
        #expect(messages[0]["content"]?.contains("An earlier answer.") == true)
    }

    @Test func cloudProvidersTakeLanguagesAppleDoesNot() async {
        let rig = await Rig.make(language: "si")
        #expect(await rig.service.supports(language: "si", for: .chat) == false)
        await rig.choose(.claudeAPI, for: .chat)
        #expect(await rig.service.supports(language: "si", for: .chat))
    }

    @Test func theEstimateIsMadeHereFromADatedPriceTable() async {
        let rig = await Rig.make()
        await rig.choose(.claudeAPI, for: .summaries, consent: false)
        let estimate = await rig.service.estimate(SummaryRequest(transcriptID: rig.transcript, style: .meeting))
        #expect(estimate?.route == sonnet)
        #expect((estimate?.inputTokens ?? 0) > 0)
        #expect((estimate?.dollars ?? 0) > 0.03)
        #expect(rig.transport.requests.isEmpty)
        #expect(ModelCatalog.dollars(model: "unknown", of: .claudeAPI, inputTokens: 10) == nil)
        #expect(ModelCatalog.summaryInputLimit("claude-haiku-5-5", of: .claudeAPI) < 100_000)
        #expect(ModelCatalog.summaryInputLimit("gpt-6.2-sol", of: .openAIAPI) < 272_000)
    }
}

@Suite("Provider settings")
struct ProviderManagerTests {
    private let list = ScriptedReply(chunks: [
        Data(json(["data": [["id": "claude-sonnet-5-5"], ["id": "claude-new-9", "display_name": "New"], ["id": "other"]]]).utf8)
    ])

    @Test func aKeyIsStoredOnlyWhenTheProviderAcceptsIt() async throws {
        let rig = await Rig.make([.error(401), list], keys: [:])
        await rig.manager.grant(AIConsent(provider: .claudeAPI))
        let rejected = try await rig.manager.setKey("test-key-claude-9999", for: .claudeAPI)
        #expect(rejected.issue == .keyRejected)
        #expect(try rig.secrets.key(for: .claudeAPI) == nil)
        let accepted = try await rig.manager.setKey("  test-key-claude-2222\n", for: .claudeAPI)
        #expect(accepted.issue == nil)
        #expect(accepted.keyHint == "2222")
        #expect(rig.transport.requests.allSatisfy { $0.httpMethod != "POST" && $0.httpBody == nil })
        #expect(rig.transport.requests.last?.url?.absoluteString == "https://api.anthropic.com/v1/models?limit=1000")
        try await rig.manager.removeKey(for: .claudeAPI)
        #expect(await rig.manager.status(of: .claudeAPI).issue == .missingKey)
    }

    @Test func theModelListKeepsOnlyThatProvidersModelsAndKnownPrices() async throws {
        let rig = await Rig.make([list])
        await rig.manager.grant(AIConsent(provider: .claudeAPI))
        let models = try await rig.manager.models(for: .claudeAPI)
        #expect(models.map(\.id) == ["claude-sonnet-5-5", "claude-new-9"])
        #expect(models[0].inputPrice == 2)
        #expect(models[1].inputPrice == nil)
    }

    @Test func noErrorCarriesTheKeyOrTheTranscript() async {
        let echo = json(["error": ["type": "x", "message": "test-key-claude-0000 The launch moved to Friday."]])
        let rig = await Rig.make([.error(400, echo, headers: ["request-id": "req <script>"])])
        await rig.choose(.claudeAPI, for: .chat)
        do {
            _ = try await rig.ask()
            Issue.record("expected a failure")
        } catch {
            let text = String(describing: error)
            #expect(!text.contains("test-key"))
            #expect(!text.contains("launch"))
            #expect(!text.contains("<"))
        }
    }
}
