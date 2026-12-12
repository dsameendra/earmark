import AppCore
import Foundation
import Testing

@testable import FeatureSupport
@testable import FeatureWorkspace

@MainActor
@Suite("Obsidian chat export")
struct ObsidianChatExportTests {
    private let apple = AIRoute(provider: .apple, model: nil)
    private let claude = AIRoute(provider: .claudeAPI, model: nil)

    private func message(_ role: ChatMessage.Role, _ text: String, sources: [ChatSource] = [], at seconds: TimeInterval = 0)
        -> ChatMessage
    {
        ChatMessage(
            transcriptID: TranscriptID(), role: role, text: text, sources: sources, createdAt: Date(timeIntervalSince1970: seconds))
    }

    private func turn(_ question: String?, _ answer: String, route: AIRoute? = nil, sources: [ChatSource] = [], onDevice: Bool = true)
        -> ObsidianChatTurn
    {
        ObsidianChatTurn(
            question: question, answer: message(.assistant, answer, sources: sources, at: 1_800_000_000), route: route,
            answeredOnDevice: onDevice)
    }

    // MARK: Pairing

    @Test func eachAnswerIsPairedWithTheQuestionBeforeItAndUnansweredQuestionsAreLeftOut() {
        let q1 = message(.user, "What was decided?")
        let a1 = message(.assistant, "Ship on Friday.")
        let q2 = message(.user, "Who owns it?")
        let a2 = message(.assistant, "Priya.")
        let q3 = message(.user, "Anything else?")

        let turns = ObsidianChatTurn.turns(from: [q1, a1, q2, a2, q3], route: { $0.id == a2.id ? claude : nil }, fallbackOnDevice: true)

        #expect(turns.map(\.answer.id) == [a1.id, a2.id])
        #expect(turns.map(\.question) == ["What was decided?", "Who owns it?"])
        #expect(turns[0].route == nil && turns[0].answeredOnDevice)
        #expect(turns[1].route == claude && !turns[1].answeredOnDevice)
    }

    // MARK: Text

    @Test func generalKnowledgeStaysLabelledAndApartFromWhatTheRecordingSaid() {
        let text = "The plan ships Friday.\n\nFrom general knowledge: Friday releases are common."
        let cloud = ObsidianChatNote.answer(text, onDevice: false)
        #expect(cloud == "The plan ships Friday.\n\n**General knowledge, not from this transcript**\n\nFriday releases are common.")
        let local = ObsidianChatNote.answer(text, onDevice: true)
        #expect(local.contains("**General knowledge, not from this transcript. May be wrong, check it.**"))
        #expect(!local.contains("From general knowledge:"))
        #expect(ObsidianChatNote.answer("Just the recording.", onDevice: true) == "Just the recording.")
    }

    @Test func answerHeadingsMoveBelowTheQuestionHeadingButCodeBlocksAreLeftAlone() {
        let text = "# Plan\nText\n## Steps\n```\n# not a heading\n```\n####### seven\n#hashtag"
        #expect(
            ObsidianChatNote.demoteHeadings(text)
                == "### Plan\nText\n#### Steps\n```\n# not a heading\n```\n####### seven\n#hashtag")
        #expect(ObsidianChatNote.demoteHeadings("##### Deep") == "###### Deep")
    }

    @Test func documentHasFrontmatterTitleQuestionAnswerAndFooter() {
        let sources = [
            ChatSource(kind: .transcript, label: "12:52", time: 772), ChatSource(kind: .page, label: "Notes_v2 [draft].pdf p.2"),
        ]
        let text = ObsidianChatNote.document(
            turns: [turn("What was decided?", "Ship on Friday.", route: apple, sources: sources)], recordingTitle: "Release \"planning\"")

        #expect(text.hasPrefix("---\ntitle: \"Chat: Release \\\"planning\\\"\"\ndate: "))
        #expect(text.contains("source: Earmark\ntags:\n  - earmark-chat\nrecording: \"Release \\\"planning\\\"\"\n"))
        #expect(text.contains("answered_by:\n  - \"Apple Intelligence\"\n---\n\n# Chat: Release \"planning\"\n"))
        #expect(text.contains("\n## What was decided?\n\nShip on Friday.\n"))
        #expect(text.contains("\n*Answered by Apple Intelligence · Sources: 12:52, Notes\\_v2 \\[draft\\].pdf p.2*\n"))
        // A short one-line question is the heading only; it is not repeated as a quote.
        #expect(!text.contains("> What was decided?"))
    }

    @Test func aLongOrMultiLineQuestionKeepsItsFullTextAsAQuote() {
        let long = "Explain the migration plan\nin detail and list every risk " + String(repeating: "word ", count: 30)
        let text = ObsidianChatNote.document(turns: [turn(long, "Answer.")], recordingTitle: "R")

        #expect(text.contains("\n## Explain the migration plan in detail and list every risk word"))
        #expect(text.contains("…\n\n> Explain the migration plan\n> in detail and list every risk word"))
    }

    @Test func noFooterAndNoProviderListWhenNothingIsKnown() {
        let text = ObsidianChatNote.document(turns: [turn(nil, "Hello.")], recordingTitle: "R")
        #expect(text.contains("\n## Answer\n\nHello.\n"))
        #expect(!text.contains("answered_by"))
        #expect(!text.contains("*Answered by"))
        #expect(!text.contains("Sources:"))
    }

    @Test func eachProviderIsListedOnceAcrossTheConversation() {
        let text = ObsidianChatNote.document(
            turns: [turn("a", "1", route: apple), turn("b", "2", route: claude), turn("c", "3", route: apple)], recordingTitle: "R")
        #expect(text.contains("answered_by:\n  - \"Apple Intelligence\"\n  - \"Claude API\"\n---"))
    }

    @Test func proposedNamesFollowTheQuestionOrTheRecording() {
        let turns = [turn("What's #1 in [the] plan?", "x")]
        let single = ObsidianChatNote.defaultName(turns: turns, whole: false, recordingTitle: "Release planning")
        #expect(single.hasPrefix("What's -1 in -the- plan - 20"))
        let whole = ObsidianChatNote.defaultName(turns: turns, whole: true, recordingTitle: "Release planning")
        #expect(whole.hasPrefix("Release planning - Chat - 20"))
        #expect(ObsidianChatNote.defaultName(turns: [turn(nil, "x")], whole: false, recordingTitle: "T").hasPrefix("T - Chat - 20"))
    }

    // MARK: Saving

    private func workspace() async -> WorkspaceModel {
        let id = TranscriptID()
        let header = Transcript(id: id, title: "Release planning", source: .meeting, languages: ["en"])
        var services = AppServices.preview()
        services.transcripts = InMemoryTranscripts(items: [header], segments: [header.id: [Segment(start: 0, end: 4, text: "hello")]])
        let model = WorkspaceModel(transcriptID: id, services: services)
        await model.refreshTranscript()
        return model
    }

    /// The vault is chosen by hand so the test never asks a real Obsidian for its vault.
    private func model(vault: URL) async -> ObsidianExportModel {
        let model = ObsidianExportModel(workspace: await workspace(), kind: .chat)
        await model.chooseVault(vault)
        return model
    }

    private func temporaryVault() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ObsidianChat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func oneAnswerIsSavedUnderChatAndAnExistingNoteNeedsAChoice() async throws {
        let vault = try temporaryVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let model = await model(vault: vault)
        let first = turn("What was decided?", "Ship on Friday.", route: apple)
        let second = turn("Who owns it?", "Priya.", route: apple)
        model.configureChat(turns: [first, second], answerID: first.id)
        model.noteName = "Decision"

        #expect(model.canSave(notes: ""))
        #expect(model.selectedChatTurns.map(\.id) == [first.id])
        await model.save(notes: "", includeTranscript: false)
        let file = vault.appendingPathComponent("Chat/Decision.md")
        #expect(model.savedFiles == [file])
        let saved = try String(contentsOf: file, encoding: .utf8)
        #expect(saved.contains("Ship on Friday.") && !saved.contains("Priya."))
        #expect(saved.contains("recording: \"Release planning\""))

        await model.save(notes: "", includeTranscript: false)
        #expect(model.hasCollision)
        #expect(model.savedFiles.isEmpty)
        #expect(try String(contentsOf: file, encoding: .utf8) == saved)

        await model.saveNewCopy()
        #expect(model.savedFiles == [vault.appendingPathComponent("Chat/Decision (2).md")])
        #expect(try FileManager.default.contentsOfDirectory(atPath: vault.path).sorted() == ["Chat"])
    }

    @Test func theWholeConversationIsSavedInOrderAndSwitchingTheChoiceUpdatesAnUntouchedName() async throws {
        let vault = try temporaryVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let model = await model(vault: vault)
        let first = turn("What was decided?", "Ship on Friday.")
        let second = turn("Who owns it?", "Priya.")
        model.configureChat(turns: [first, second], answerID: second.id)
        await model.load()

        // `load()` would ask a running Obsidian for its vault, so the vault is chosen again afterwards.
        await model.chooseVault(vault)
        #expect(model.noteName.hasPrefix("Who owns it - 20"))
        model.selectChat(.conversation)
        #expect(model.noteName.hasPrefix("Release planning - Chat - 20"))
        #expect(model.selectedChatTurns.count == 2)

        model.noteName = "My own name"
        model.selectChat(.answer(first.id))
        #expect(model.noteName == "My own name")

        model.selectChat(.conversation)
        await model.save(notes: "", includeTranscript: false)
        let saved = try String(contentsOf: vault.appendingPathComponent("Chat/My own name.md"), encoding: .utf8)
        let one = try #require(saved.range(of: "## What was decided?"))
        let two = try #require(saved.range(of: "## Who owns it?"))
        #expect(one.lowerBound < two.lowerBound)
    }

    @Test func openingTheSheetAgainStartsFresh() async throws {
        let vault = try temporaryVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let model = await model(vault: vault)
        let only = turn("Q", "A")
        model.configureChat(turns: [only], answerID: only.id)
        model.noteName = "Once"
        await model.save(notes: "", includeTranscript: false)
        #expect(model.lastSavedName == "Once" && !model.savedFiles.isEmpty)

        model.configureChat(turns: [only], answerID: nil)
        #expect(model.savedFiles.isEmpty && model.lastSavedName.isEmpty && model.noteName.isEmpty)
        #expect(model.chatSelection == .conversation && model.chatAnswerID == nil)
    }

    @Test func thereIsNothingToSaveWithoutAnswers() async throws {
        let vault = try temporaryVault()
        defer { try? FileManager.default.removeItem(at: vault) }
        let model = await model(vault: vault)
        model.configureChat(turns: [], answerID: nil)
        #expect(!model.canSave(notes: ""))
        model.noteName = "Empty"
        await model.save(notes: "", includeTranscript: false)
        #expect(model.errorMessage == "There is nothing to save yet.")
        #expect(try FileManager.default.contentsOfDirectory(atPath: vault.path).isEmpty)
    }
}
