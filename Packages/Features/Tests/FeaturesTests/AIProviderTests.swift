import AppCore
@testable import FeatureSettings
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

    @Test func providersThatAreNotBuiltAreListedAsNotAvailableYet() async {
        let (model, _, _) = await make()
        #expect(model.rows.count == 6)
        #expect(model.rowStatus(.provider(.claudeCode)).text == "Not available yet")
        #expect(model.rowStatus(.provider(.chatGPTPlan)).text == "Not available yet")
        #expect(model.actionTitle(.provider(.codex)) == nil)
        #expect(model.actionTitle(.provider(.claudeAPI)) == "Set Up…")
    }

    @Test func claudeCodeReplacesTheNotAvailableRowAndItsProblemsOpenItsSheetNeverALogin() async {
        let offered: [AIProviderID] = [.apple, .claudeAPI, .openAIAPI, .claudeCode]
        let signedOut = ScriptedAIProviders(offered: offered, ready: [.claudeCode], commandLineIssue: .signedOut)
        let (model, store, _) = await make(signedOut)
        #expect(model.rowStatus(.provider(.claudeCode)).text == "Signed out")
        #expect(model.actionTitle(.provider(.claudeCode)) == "Manage…")
        #expect(model.needs(.claudeCode) == "Sign in to it")
        model.choose(.claudeCode, for: .chat)
        #expect(model.setup == .claudeCode)
        #expect(model.route(for: .chat) == .apple)
        await model.settle()
        #expect(await store.value(for: AISettingsKey.route(.chat), as: AIRoute.self) == nil)
        let step = IntelligenceCopy.nextStep(.signedOut, of: .claudeCode) ?? ""
        #expect(step.contains("claude auth login") && step.contains("never signs in for you"))

        let ready = ScriptedAIProviders(offered: offered, ready: [.claudeCode])
        let (second, _, _) = await make(ready)
        #expect(second.rowStatus(.provider(.claudeCode)).text == "Ready")
        second.choose(.claudeCode, for: .summaries)
        #expect(second.route(for: .summaries) == AIRoute(provider: .claudeCode))
    }

    @Test func codexHasItsOwnRowStepsAndDisclosureAndNeverALogin() async {
        let offered: [AIProviderID] = [.apple, .claudeAPI, .openAIAPI, .codex]
        let unsafe = ScriptedAIProviders(offered: offered, ready: [.codex], commandLineIssue: .unsafe)
        let (model, _, _) = await make(unsafe)
        #expect(model.rowStatus(.provider(.codex)).text == "Stopped for safety")
        #expect(model.actionTitle(.provider(.codex)) == "Manage…")
        model.choose(.codex, for: .chat)
        #expect(model.setup == .codex)
        #expect(model.route(for: .chat) == .apple)
        let signIn = IntelligenceCopy.nextStep(.signedOut, of: .codex) ?? ""
        #expect(signIn.contains("codex login") && signIn.contains("never signs in for you"))
        #expect((IntelligenceCopy.nextStep(.unsafe, of: .codex) ?? "").contains("will not send anything"))
        #expect((IntelligenceCopy.nextStep(nil, of: .codex) ?? "").contains("AGENTS.md"))
        let words = ProviderDisclosure(provider: .codex)
        #expect((words.terms ?? "").contains("~/.codex/AGENTS.md"))
        #expect(words.termsTitle.contains("OpenAI"))
        #expect(ProviderDisclosure(provider: .claudeCode).termsTitle == "Anthropic's terms")
        #expect(ProviderDisclosure(provider: .claudeAPI).terms == nil)
    }

    @Test func signInWithChatGPTNeedsApprovalThenConsentThenABrowserSignInAndThenChoosesTheRoute() async {
        let offered: [AIProviderID] = [.apple, .claudeAPI, .openAIAPI, .chatGPTPlan]
        let unapproved = ScriptedAIProviders(offered: offered, commandLineIssue: .needsApproval)
        let (blocked, _, _) = await make(unapproved)
        #expect(blocked.rowStatus(.provider(.chatGPTPlan)).text == "Not available in this version")
        #expect(blocked.actionTitle(.provider(.chatGPTPlan)) == nil)
        blocked.choose(.chatGPTPlan, for: .chat)
        #expect(blocked.setup == nil && blocked.pendingConsent == nil)
        #expect((blocked.notice ?? "").contains("approval"))
        #expect(blocked.route(for: .chat) == .apple)

        let (model, _, _) = await make(ScriptedAIProviders(offered: offered))
        #expect(model.rowStatus(.provider(.chatGPTPlan)).text == "Review what is sent")
        model.choose(.chatGPTPlan, for: .chat)
        #expect(model.pendingConsent == AIProvidersModel.PendingConsent(provider: .chatGPTPlan, purpose: .chat))
        await model.acceptConsent()
        // Consent given, not signed in: the sheet with the sign-in button opens and the route waits.
        #expect(model.setup == .chatGPTPlan)
        #expect(model.route(for: .chat) == .apple)
        #expect(model.rowStatus(.provider(.chatGPTPlan)).text == "Signed out")
        await model.signIn(.chatGPTPlan)
        #expect(model.status(of: .chatGPTPlan).account == .subscription)
        #expect(model.route(for: .chat) == AIRoute(provider: .chatGPTPlan))
        #expect(model.rowStatus(.provider(.chatGPTPlan)).text == "Signed in")
        await model.signOut(.chatGPTPlan)
        #expect(model.rowStatus(.provider(.chatGPTPlan)).text == "Signed out")
        // A route that used it stays; nothing switches by itself.
        #expect(model.route(for: .chat).provider == .chatGPTPlan)
        let words = ProviderDisclosure(provider: .chatGPTPlan)
        #expect((words.terms ?? "").contains("Keychain") && words.termsTitle == "Sign in with ChatGPT")
        #expect(words.cost.contains("plan limits"))
        #expect(IntelligenceCopy.explain(.needsApproval, of: .chatGPTPlan).contains("approval"))
    }

    @Test func claudeCodeStartsOffAndAskedForConsentFirst() async {
        let offered: [AIProviderID] = [.apple, .claudeAPI, .openAIAPI, .claudeCode]
        let (model, _, _) = await make(ScriptedAIProviders(offered: offered))
        #expect(model.route(for: .summaries) == .apple)
        #expect(model.rowStatus(.provider(.claudeCode)).text == "Review what is sent")
        #expect(model.actionTitle(.provider(.claudeCode)) == "Set Up…")
        model.choose(.claudeCode, for: .summaries)
        #expect(model.pendingConsent == AIProvidersModel.PendingConsent(provider: .claudeCode, purpose: .summaries))
        #expect(model.route(for: .summaries) == .apple)
    }

    @Test func choosingAProviderDoesNothingUntilConsentThenAKeyIsNeeded() async {
        let (model, store, manager) = await make()
        model.choose(.claudeAPI, for: .chat)
        #expect(model.pendingConsent == AIProvidersModel.PendingConsent(provider: .claudeAPI, purpose: .chat))
        #expect(model.route(for: .chat) == .apple)
        await model.settle()
        #expect(await store.value(for: AISettingsKey.route(.chat), as: AIRoute.self) == nil)
        await model.acceptConsent()
        // Consent is in, but there is no key: still Apple, and the key sheet opens.
        #expect(await manager.status(of: .claudeAPI).consent?.allowsAutomaticSummaries == false)
        #expect(model.route(for: .chat) == .apple)
        #expect(model.setup == .claudeAPI)
        // The route follows once the key is accepted, without choosing again.
        await model.saveKey("test-key-claude-0000", for: .claudeAPI)
        #expect(model.status(of: .claudeAPI).keyHint == "0000")
        #expect(model.keyTests[.claudeAPI] == .accepted(models: 4))
        #expect(model.route(for: .chat).provider == .claudeAPI)
        #expect(model.route(for: .summaries) == .apple)
        await model.settle()
        #expect(await store.value(for: AISettingsKey.route(.chat), as: AIRoute.self)?.provider == .claudeAPI)
    }

    @Test func consentFromTheListDoesNotSwitchAnything() async {
        let (model, _, _) = await make()
        model.review(.openAIAPI)
        #expect(model.pendingConsent == AIProvidersModel.PendingConsent(provider: .openAIAPI, purpose: nil))
        await model.acceptConsent()
        #expect(model.setup == .openAIAPI)
        #expect(model.route(for: .summaries) == .apple && model.route(for: .chat) == .apple)
    }

    @Test func aRejectedKeyIsNotKeptAndEarlierPickersAreUntouched() async {
        let (model, _, manager) = await make()
        await manager.grant(AIConsent(provider: .claudeAPI))
        await model.refreshStatuses()
        await model.saveKey("wrong", for: .claudeAPI)
        #expect(model.keyTests[.claudeAPI] == .rejected(.keyRejected))
        #expect(await manager.status(of: .claudeAPI).keyHint == nil)
        #expect(model.route(for: .chat) == .apple)
    }

    @Test func revokingConsentKeepsTheChoiceButNothingElseTakesOver() async {
        let (model, store, manager) = await make(ScriptedAIProviders(ready: [.openAIAPI]))
        await model.refreshStatuses()
        model.choose(.openAIAPI, for: .summaries)
        model.setModel("gpt-6-luna", of: .openAIAPI, for: .summaries)
        await model.revokeConsent(for: .openAIAPI)
        #expect(model.route(for: .summaries).provider == .openAIAPI)
        #expect(model.status(of: .openAIAPI).issue == .consentNeeded)
        await model.settle()
        #expect(await store.value(for: AISettingsKey.model(.openAIAPI, .summaries), as: String.self) == "gpt-6-luna")
        _ = manager
    }

    @Test func theSwitchShowsWhatWillHappenForAutomaticSummaries() async {
        let (model, _, _) = await make(ScriptedAIProviders(ready: [.claudeAPI]))
        await model.refreshStatuses()
        model.setAutomatic(true)
        #expect(model.autoSummarize.value)
        // Another provider that was not allowed to start summaries turns it off, with a reason.
        await model.revokeAutomatic(for: .claudeAPI)
        model.choose(.claudeAPI, for: .summaries)
        model.setAutomatic(true)
        #expect(model.pendingAutomatic == .claudeAPI && !model.autoSummarize.value)
        await model.acceptAutomatic()
        #expect(model.autoSummarize.value && model.automaticAllowed(for: .claudeAPI))
    }

    @Test func switchingSummariesToAProviderWithoutPermissionTurnsTheSwitchOff() async {
        let manager = ScriptedAIProviders(ready: [.claudeAPI])
        await manager.grant(AIConsent(provider: .claudeAPI, allowsAutomaticSummaries: false))
        let (model, _, _) = await make(manager)
        model.setAutomatic(true)
        #expect(model.autoSummarize.value)
        model.choose(.claudeAPI, for: .summaries)
        #expect(!model.autoSummarize.value && model.notice?.contains("Automatic summaries are off") == true)
    }
}

@Suite("Provider wording and the image seam")
struct ProviderWordingTests {
    @Test func modelNamesAreReadable() {
        #expect(IntelligenceCopy.modelName("claude-sonnet-5-5") == "Sonnet 5.5")
        #expect(IntelligenceCopy.modelName("claude-haiku-4-5-20251001") == "Haiku 4.5")
        #expect(IntelligenceCopy.modelName("gpt-6.2-sol") == "gpt-6.2-sol")
    }

    @Test func onlyAppleIsSaidToStayOnTheMac() {
        for provider in AIProviderID.allCases {
            let says = IntelligenceCopy.chatDestination(provider).contains("on this Mac")
            #expect(says == provider.isOnDevice)
            #expect(IntelligenceCopy.destination(provider).contains("Stays on this Mac") == provider.isOnDevice)
        }
    }

    @Test func onlyTheAPIProvidersAreSentPicturesAndOnlyTheirConsentListNamesThem() {
        for provider in AIProviderID.allCases {
            let sent = provider == .claudeAPI || provider == .openAIAPI
            #expect(provider.canReadImages == sent)
            #expect(IntelligenceCopy.leavesMacLines(for: provider).contains { $0.contains("picture") } == sent)
            #expect(IntelligenceCopy.neverLeavesLine(for: provider).contains("slide images") == !sent)
            #expect((IntelligenceCopy.amendedConsentNote(for: provider) != nil) == sent)
        }
    }

    @Test func aRequestWithAnImageForAProviderThatCannotReadOneSaysSoAndOffersApple() {
        let error = IntelligenceError.unavailable(.provider(.claudeAPI, .imagesNotSupported))
        let failure = AIFailure.describing(error, route: nil, appleCanTakeOver: true, purpose: .chat)
        #expect(failure.title == "Claude API cannot read images" && failure.actions == [.useApple])
    }

    private func failure(_ issue: AIProviderIssue, _ provider: AIProviderID, apple: Bool = true) -> AIFailure {
        AIFailure.describing(IntelligenceError.unavailable(.provider(provider, issue)), route: nil, appleCanTakeOver: apple, purpose: .summaries)
    }

    @Test func theFailureBarAndTheRowsUseTheSameWordsFromIntelligenceCopy() {
        for provider in [AIProviderID.claudeAPI, .openAIAPI, .claudeCode, .codex] {
            for issue in [AIProviderIssue.offline, .missingKey, .keyRejected, .consentNeeded, .signedOut, .notInstalled, .outOfCredit] {
                let said = failure(issue, provider)
                #expect(said.title == IntelligenceCopy.explain(issue, of: provider), "\(provider) \(issue)")
            }
        }
        #expect(failure(.offline, .claudeAPI).title == "No internet connection.")
    }

    @Test func noFailureLeadsToADeadEndAndTheCommandLineOnesSayWhatToDo() {
        for issue in [AIProviderIssue.needsApproval, .disabledInBuild] {
            let said = failure(issue, .chatGPTPlan)
            #expect(!said.actions.contains(.openSettings))
            #expect(said.actions == [.useApple])
        }
        let missing = failure(.notInstalled, .claudeCode)
        #expect(missing.detail == IntelligenceCopy.nextStep(.notInstalled, of: .claudeCode))
        #expect(missing.detail.contains("Check Again"))
        #expect(failure(.signedOut, .codex).detail.contains("codex login"))
        // With Apple unable to help, a state nothing can fix is a plain message with Dismiss.
        #expect(failure(.needsApproval, .chatGPTPlan, apple: false).actions == [.dismiss])
    }

    @Test func onlyTheFirstFixingButtonIsProminentAndIncompleteIsNotBlamedOnTheConnection() {
        let credit = failure(.outOfCredit, .claudeAPI)
        #expect(credit.actions == [.openAccount, .retry, .useApple])
        #expect(credit.primary == .openAccount)
        #expect(failure(.offline, .claudeAPI).primary == .retry)
        #expect(failure(.needsApproval, .chatGPTPlan).primary == nil)
        let early = AIFailure.describing(IntelligenceError.incomplete, route: AIRoute(provider: .claudeCode, model: nil), appleCanTakeOver: true, purpose: .chat)
        #expect(early.title == "The answer stopped early")
        #expect(!early.detail.contains("connection"))
    }

    @Test func theRetryClaimIsMadeOnlyWhereARetryHappened() {
        let limited = AIProviderIssue.rateLimited(retryAfter: 5)
        #expect(failure(limited, .claudeAPI).detail.contains("already retried"))
        #expect(!failure(limited, .claudeCode).detail.contains("retried"))
        #expect(!failure(.rateLimited(retryAfter: nil), .openAIAPI).detail.contains("retried"))
    }

    @Test func theConsentSheetLeadsWithShortLinesAndNeverFoldsTheInstructionFileAway() {
        for provider in AIProviderID.allCases where provider != .apple {
            let lines = ProviderDisclosure(provider: provider).summary
            #expect(lines.map(\.label).starts(with: ["Sends", "Not sent", "Cost"]))
            #expect(lines.allSatisfy { $0.text.count < 120 })
            #expect(lines.contains { $0.text.contains("instruction file") } == provider.usesCommandLine)
        }
        #expect((ProviderDisclosure(provider: .claudeCode).terms ?? "").contains("CLAUDE.md"))
    }

    @Test func noAutomaticFallbackIsEverOffered() {
        let error = IntelligenceError.unavailable(.provider(.openAIAPI, .offline))
        let failure = AIFailure.describing(error, route: nil, appleCanTakeOver: false, purpose: .summaries)
        #expect(failure.actions == [.retry])
    }
}

@MainActor
@Suite("Failures, retry and labels in the workspace")
struct ProviderWorkspaceTests {
    private func make(_ scripted: ScriptedIntelligence, ready: Set<AIProviderID> = []) async -> (AppServices, WorkspaceModel) {
        let header = Transcript(id: transcript, title: "T", source: .meeting, languages: ["en"])
        var services = AppServices.preview()
        services.transcripts = InMemoryTranscripts(items: [header], segments: [header.id: [Segment(start: 0, end: 4, text: "hello")]])
        services.workspace = .inMemory(intelligence: scripted)
        services.workspace.aiProviders = ScriptedAIProviders(ready: ready)
        return (services, WorkspaceModel(transcriptID: transcript, services: services))
    }

    private func cloud() -> ScriptedIntelligence {
        var scripted = ScriptedIntelligence()
        scripted.chosen = AIRoute(provider: .claudeAPI, model: "claude-sonnet-5-5")
        return scripted
    }

    @Test func aFailedQuestionOffersRetryAndAppleOnceAndRetryDoesNotAskTwice() async {
        var scripted = cloud()
        scripted.failure = .unavailable(.provider(.claudeAPI, .offline))
        let (_, workspace) = await make(scripted, ready: [.claudeAPI])
        await workspace.refreshTranscript()
        let chat = workspace.chat
        chat.ask("What is open?")
        while chat.isAnswering { await Task.yield() }
        #expect(chat.failure?.actions == [.retry, .useApple])
        #expect(chat.messages.filter { $0.role == .user }.count == 1)
        // No answer came from anyone else: nothing switched by itself.
        #expect(chat.messages.allSatisfy { $0.role == .user })
        chat.retry(using: .apple)
        while chat.isAnswering { await Task.yield() }
        #expect(chat.failure == nil)
        #expect(chat.messages.filter { $0.role == .user }.count == 1)
        #expect(chat.messages.last?.role == .assistant)
        #expect(chat.route(of: chat.messages.last!)?.provider == .apple)
    }

    @Test func aSwitchBetweenProvidersIsNamedBeforeTheNextQuestion() async {
        let (_, workspace) = await make(ScriptedIntelligence())
        let chat = workspace.chat
        chat.ask("First?")
        while chat.isAnswering { await Task.yield() }
        chat.ask("Second?", using: .claudeAPI)
        while chat.isAnswering { await Task.yield() }
        let second = chat.messages.first { $0.text == "Second?" }!
        #expect(chat.switchNotice(before: second) == "Changed to Claude API. Earlier messages are sent too.")
        let first = chat.messages.first { $0.text == "First?" }!
        #expect(chat.switchNotice(before: first) == nil)
    }

    @Test func aFailedSummaryKeepsThePageAndOffersChoices() async throws {
        var scripted = cloud()
        scripted.failure = .unavailable(.provider(.claudeAPI, .outOfCredit))
        let (_, workspace) = await make(scripted, ready: [.claudeAPI])
        await workspace.notes.load()
        workspace.notes.markdown = "my notes"
        workspace.notes.summarize()
        while workspace.notes.isSummarizing { await Task.yield() }
        #expect(workspace.notes.markdown == "my notes")
        #expect(workspace.notes.summaryFailure?.actions == [.openAccount, .retry, .useApple])
        workspace.notes.summarize(using: .apple)
        while workspace.notes.isSummarizing || workspace.notes.versionBeforeSummary == nil { await Task.yield() }
        #expect(workspace.notes.summaryFailure == nil && workspace.notes.summaryRoute == .apple)
    }

    @Test func writeWithListsOnlyProvidersThatAreSetUp() async {
        let (_, workspace) = await make(ScriptedIntelligence(), ready: [.openAIAPI])
        await workspace.refreshProviders()
        #expect(workspace.writeWithChoices == [.apple, .openAIAPI])
        #expect(workspace.appleCanTakeOver)
    }

    @Test func appleIsNotOfferedWhenItCannotTakeOver() async {
        var scripted = cloud()
        scripted.unsupportedLanguages = ["en"]
        let (_, workspace) = await make(scripted, ready: [.claudeAPI])
        await workspace.refreshTranscript()
        #expect(!workspace.appleCanTakeOver)
        #expect(!workspace.writeWithChoices.contains(.apple))
    }

    @Test func aRequestCarriesItsPicturesAndOnlyTheAPIProvidersReadThem() {
        let request = ChatRequest(
            transcriptID: transcript, question: "What is on this slide?", scope: .everything,
            images: [AIImageAttachment(kind: .slide, png: Data([0]), label: "Slide 1")])
        #expect(request.images.count == 1)
        // Only the API providers are sent the picture; the others are sent text read from it (SCR-028).
        #expect(AIProviderID.allCases.filter(\.canReadImages) == [.claudeAPI, .openAIAPI])
    }
}
