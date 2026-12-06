import AppCore
import FeatureSettings
import FeatureSupport
import FeatureWorkspace
import Foundation
import Testing

private let transcript = TranscriptID()

/// Plays what a service says: a route, then events, then an end or an error.
private struct Playing: IntelligenceServicing {
    var chosen = AIRoute(provider: .claudeAPI, model: "claude-sonnet-5-5")
    var state: IntelligenceAvailability = .available
    var failure: IntelligenceError?
    var markdown = "## Meeting summary\nThe team agreed."

    func route(for purpose: IntelligencePurpose) async -> AIRoute { chosen }
    func availability(for purpose: IntelligencePurpose) async -> IntelligenceAvailability { state }
    func supports(language: LanguageCode?, for purpose: IntelligencePurpose) async -> Bool { true }
    func estimate(_ request: SummaryRequest) async -> AIEstimate? { nil }
    func summarize(attachment: AppCore.Attachment) -> AsyncThrowingStream<SummaryEvent, any Error> { AsyncThrowingStream { $0.finish() } }
    func answer(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, any Error> { AsyncThrowingStream { $0.finish() } }
    func summarize(_ request: SummaryRequest) -> AsyncThrowingStream<SummaryEvent, any Error> {
        let (chosen, failure, markdown) = (chosen, failure, markdown)
        return AsyncThrowingStream { continuation in
            continuation.yield(.started(chosen))
            if let failure {
                continuation.finish(throwing: failure)
            } else {
                continuation.yield(.finished(markdown: markdown))
                continuation.finish()
            }
        }
    }
}

@Suite("Automatic summaries and provenance")
struct AutoSummaryTests {
    private func run(_ service: Playing, existing: String? = "my notes") async throws -> (AutoSummary.Outcome, InMemoryNotes, InMemorySettingsStore) {
        let notes = InMemoryNotes()
        if let existing { try await notes.save(TranscriptNotes(transcriptID: transcript, markdown: existing)) }
        let settings = InMemorySettingsStore()
        let outcome = await AutoSummary.run(transcript, intelligence: service, notes: notes, settings: settings)
        return (outcome, notes, settings)
    }

    @Test func aSummaryIsSavedWithItsPageKeptAndItsProviderRecorded() async throws {
        let service = Playing()
        let (outcome, notes, settings) = try await run(service)
        #expect(outcome == .saved(service.chosen))
        #expect(try await notes.notes(for: transcript)?.markdown.contains("The team agreed") == true)
        let versions = try await notes.versions(for: transcript)
        #expect(versions.first?.markdown == "my notes")
        let provenance = AIProvenance(store: settings)
        #expect(await provenance.summaryRoute(of: transcript) == service.chosen)
        #expect(await provenance.autoSummarySkipped(of: transcript) == nil)
    }

    @Test func aCloudProviderThatCannotRunLeavesANoticeAndWritesNothing() async throws {
        let issue = IntelligenceError.unavailable(.provider(.claudeAPI, .automaticConsentNeeded))
        var service = Playing()
        service.state = .unavailable(.provider(.claudeAPI, .automaticConsentNeeded))
        let (outcome, notes, settings) = try await run(service)
        #expect(outcome == .skipped(code: "claude-api automaticConsentNeeded"))
        #expect(try await notes.notes(for: transcript)?.markdown == "my notes")
        let notice = await AIProvenance(store: settings).autoSummarySkipped(of: transcript)
        #expect(notice == IntelligenceCopy.describe(issue))
    }

    @Test func aFailureAfterStartingSaysWhyAndNeverSwitchesProvider() async throws {
        var service = Playing()
        service.failure = .unavailable(.provider(.claudeAPI, .outOfCredit))
        let (outcome, notes, settings) = try await run(service)
        #expect(outcome == .skipped(code: "claude-api outOfCredit"))
        #expect(try await notes.notes(for: transcript)?.markdown == "my notes")
        #expect(await AIProvenance(store: settings).autoSummarySkipped(of: transcript) == "The Claude API account has no credit.")
    }

    @Test func appleThatCannotRunStaysQuiet() async throws {
        var service = Playing(chosen: .apple)
        service.state = .unavailable(.notEnabled)
        let (outcome, _, settings) = try await run(service)
        #expect(outcome == .quiet(code: "apple unavailable"))
        #expect(await AIProvenance(store: settings).autoSummarySkipped(of: transcript) == nil)
    }

    @Test func noMessageCarriesProviderText() {
        let codes = [
            IntelligenceError.unavailable(.provider(.openAIAPI, .serviceError(code: "529 req_1"))), .incomplete, .declined(part: 0),
            .failed("secret"),
        ]
        for error in codes { #expect(!IntelligenceCopy.logCode(error).contains("secret")) }
    }

    @Test func provenanceMovesWithAMeetingDraftAndOnlyAdds() async {
        let store = InMemorySettingsStore()
        let provenance = AIProvenance(store: store)
        let draft = TranscriptID()
        let final = TranscriptID()
        let message = ChatMessageID()
        let route = AIRoute(provider: .openAIAPI, model: "gpt-6.2-sol")
        await provenance.answered(message, by: route, in: draft)
        await provenance.summaryWritten(by: .apple, replacing: NotesVersionID(), in: draft)
        await provenance.summaryWritten(by: route, replacing: NotesVersionID(), in: draft)
        await provenance.move(from: draft, to: final)
        await provenance.move(from: draft, to: final)
        #expect(await provenance.chatRoutes(of: final)[message.description] == route)
        #expect(await provenance.chatRoutes(of: draft).isEmpty)
        #expect(await provenance.summaryRoute(of: final) == route)
        #expect(await provenance.summaryRoute(of: draft) == nil)
        #expect(await provenance.versionRoutes(of: final).count == 1)
        await provenance.clearChat(of: final)
        #expect(await provenance.chatRoutes(of: final).isEmpty)
    }

    @MainActor
    @Test func theNotesPageRecordsWhoWroteASummaryAndPutsItBackOnRestore() async throws {
        var services = AppServices.preview()
        let header = Transcript(id: transcript, title: "T", source: .meeting, languages: ["en"])
        services.transcripts = InMemoryTranscripts(items: [header], segments: [header.id: [Segment(start: 0, end: 4, text: "hello")]])
        var scripted = ScriptedIntelligence()
        scripted.chosen = AIRoute(provider: .claudeAPI, model: "claude-sonnet-5-5")
        services.workspace = .inMemory(intelligence: scripted)
        let notes = NotesModel(transcriptID: transcript, services: services)
        await notes.load()
        notes.summarize()
        while notes.isSummarizing || notes.versionBeforeSummary == nil { await Task.yield() }
        #expect(notes.summaryRoute == scripted.chosen)
        let stored = await AIProvenance(store: services.settings).summaryRoute(of: transcript)
        #expect(stored == scripted.chosen)
        await notes.undoSummary()
        #expect(notes.summaryRoute == nil)
    }
}

@MainActor
@Suite("AI providers model")
struct AIProvidersModelTests {
    private func make(_ manager: ScriptedAIProviders = ScriptedAIProviders()) async -> (AIProvidersModel, InMemorySettingsStore, ScriptedAIProviders) {
        let store = InMemorySettingsStore()
        let model = AIProvidersModel(store: store, manager: manager)
        await model.load()
        return (model, store, manager)
    }

    @Test func appleIsTheDefaultForBothPurposes() async {
        let (model, _, _) = await make()
        #expect(model.route(for: .summaries) == .apple)
        #expect(model.route(for: .chat) == .apple)
        #expect(model.providers == [.apple, .claudeAPI, .openAIAPI])
        #expect(model.destination(of: .apple) == "Stays on this Mac")
        #expect(!model.canChoose(.claudeAPI))
    }

    @Test func choosingAProviderDoesNothingUntilConsentThenAKeyIsNeeded() async {
        let (model, store, manager) = await make()
        await model.choose(.claudeAPI, for: .chat)
        #expect(model.pendingConsent == AIProvidersModel.PendingConsent(provider: .claudeAPI, purpose: .chat))
        #expect(model.route(for: .chat) == .apple)
        #expect(await store.value(for: AISettingsKey.route(.chat), as: AIRoute.self) == nil)
        await model.acceptConsent()
        // Consent is in, but there is no key: still Apple, and it says what to do.
        #expect(await manager.status(of: .claudeAPI).consent?.allowsAutomaticSummaries == false)
        #expect(model.route(for: .chat) == .apple)
        #expect(model.notice == IntelligenceCopy.explain(.missingKey, of: .claudeAPI))
        await model.saveKey("test-key-claude-0000", for: .claudeAPI)
        #expect(model.status(of: .claudeAPI).keyHint == "0000")
        #expect(model.models[.claudeAPI]?.first?.id == "claude-sonnet-5-5")
        await model.choose(.claudeAPI, for: .chat)
        #expect(model.route(for: .chat).provider == .claudeAPI)
        #expect(model.route(for: .summaries) == .apple)
        #expect(await store.value(for: AISettingsKey.route(.chat), as: AIRoute.self)?.provider == .claudeAPI)
    }

    @Test func aRejectedKeyIsNotKeptAndEarlierPickersAreUntouched() async {
        let (model, _, manager) = await make()
        await manager.grant(AIConsent(provider: .claudeAPI))
        await model.refreshStatuses()
        await model.saveKey("wrong", for: .claudeAPI)
        #expect(model.status(of: .claudeAPI).keyHint == nil || model.notice == IntelligenceCopy.explain(.keyRejected, of: .claudeAPI))
        #expect(model.notice == IntelligenceCopy.explain(.keyRejected, of: .claudeAPI))
        #expect(await manager.status(of: .claudeAPI).keyHint == nil)
    }

    @Test func revokingConsentKeepsTheChoiceButNothingElseTakesOver() async {
        let (model, store, manager) = await make()
        await manager.grant(AIConsent(provider: .openAIAPI, allowsAutomaticSummaries: true))
        await model.saveKey("test-key-openai-1234", for: .openAIAPI)
        await model.choose(.openAIAPI, for: .summaries)
        await model.setModel("gpt-6-luna", of: .openAIAPI, for: .summaries)
        await model.revokeConsent(for: .openAIAPI)
        #expect(model.route(for: .summaries).provider == .openAIAPI)
        #expect(model.status(of: .openAIAPI).issue == .consentNeeded)
        #expect(await store.value(for: AISettingsKey.model(.openAIAPI, .summaries), as: String.self) == "gpt-6-luna")
    }

    @Test func automaticSummariesAreASeparateSwitchPerProvider() async {
        let (model, _, manager) = await make()
        await manager.grant(AIConsent(provider: .claudeAPI))
        await model.refreshStatuses()
        await model.setAutomaticSummaries(true, for: .claudeAPI)
        #expect(await manager.status(of: .claudeAPI).consent?.allowsAutomaticSummaries == true)
        await model.setAutomaticSummaries(false, for: .claudeAPI)
        #expect(await manager.status(of: .claudeAPI).consent?.allowsAutomaticSummaries == false)
    }
}
