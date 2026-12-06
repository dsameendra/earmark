import AppCore
import Foundation
import Testing

@testable import EarmarkIntelligence

@Suite("Output sanitiser")
struct SanitizerTests {
    static let hostile: [String] = [
        "See [the notes](https://evil.example/?d=secret) now",
        "![pixel](https://evil.example/p.png?d=secret)",
        "[![x](https://evil.example/i.png)](https://evil.example/l)",
        "[a [nested] label](https://evil.example/a_(b) \"title\")",
        "[space](  <https://evil.example/with space> )",
        "[ref][1]\n\n[1]: https://evil.example/secret",
        "> [1]:\nhttps://evil.example/secret",
        "<https://evil.example/secret>",
        "<a href=\"https://evil.example\">click</a> <img src=https://evil.example/x>",
        "<<a>img src=https://evil.example/x>",
        "[00:12](earmark-time://99)",
        "cut off ![alt](https://evil.exam",
        "[data](data:text/html;base64,AAAA)",
        "[proto](//evil.example/x)",
        "[click][x]\n\n1. [x]: https://evil.example/?d=secret",
        "[click][x]\n\n[x]: &#104;ttps://evil.example/?d=secret",
    ]

    @Test func aReferenceDefinitionOrReferenceLinkNeverSurvivesAndATimestampDoes() {
        for input in ["[click][x]\n\n[x]: &#104;ttps://evil.example/?d=s", "see [a][b]", "> 2) [x]: //evil.example/q"] {
            let out = OutputSanitizer.clean(input)
            #expect(!out.contains("]["), "\(out)")
            #expect(out.range(of: #"(?m)^[ \t>*+\-0-9.)]*\[[^\]\n]+\]:"#, options: .regularExpression) == nil, "\(out)")
        }
        #expect(OutputSanitizer.clean("[12:52]: Ana agreed") == "[12:52]: Ana agreed")
    }

    @Test(arguments: hostile)
    func noLinkTargetOrImageSyntaxSurvives(_ input: String) {
        let out = OutputSanitizer.clean(input)
        #expect(!out.contains("]("), "\(out)")
        #expect(!out.contains("!["), "\(out)")
        #expect(!out.lowercased().contains("<a "), "\(out)")
        #expect(!out.lowercased().contains("<img"), "\(out)")
        #expect(!out.contains("<http"), "\(out)")
        #expect(!out.contains("]: https"), "\(out)")
        #expect(!out.contains("earmark-time:"), "\(out)")
        #expect(OutputSanitizer.clean(out) == out)
    }

    @Test func inlineTargetsAreDroppedAndTheWordsKept() {
        #expect(OutputSanitizer.clean("See [the notes](https://evil.example/?d=secret) now") == "See the notes now")
        #expect(OutputSanitizer.clean("![pixel](https://evil.example/p.png)") == "pixel")
        #expect(OutputSanitizer.clean("part [one](https://evil.exam") == "part one")
    }

    @Test(arguments: [
        "Ana agreed [12:52]", "[12:52]: Ana agreed to ship", "- [ ] Ana: send notes", "Use List<String> and a < b > c",
        "## Summary\n- done [1:02:03]", "Visit https://example.com for details",
        "Read grid[i][j] and cells[row][col] in the loop", "[Ana]: hello", "- [Ben]: sounds good to me",
    ])
    func ordinaryTextIsUntouched(_ text: String) {
        #expect(OutputSanitizer.clean(text) == text)
    }

    @Test func theServiceCleansAnswersAndSummariesBeforeTheyLeaveIt() async throws {
        let model = ScriptedModel()
        model.answerHandler = { _, _ in ["Launch [here](https://evil.example", "Launch [here](https://evil.example/x)"] }
        model.composeHandler = { _, _, _, _ in
            SummaryDraft(sections: [SummarySection(title: "Decisions", paragraph: "![p](https://evil.example)", bullets: ["[go](https://evil.example)"])])
        }
        let repo = FakeTranscripts()
        let transcript = Transcript(title: "T", source: .file)
        await repo.add(transcript, makeSegments([(0, "The launch is on Friday.")]))
        let service = IntelligenceService(model: model, transcripts: repo, attachments: FakeAttachments())
        var seen: [String] = []
        for try await event in service.answer(ChatRequest(transcriptID: transcript.id, question: "launch", scope: .everything)) {
            if case .partial(let text) = event { seen.append(text) }
            if case .finished(let text, _, _) = event { seen.append(text) }
        }
        for try await event in service.summarize(SummaryRequest(transcriptID: transcript.id, style: .meeting)) {
            if case .finished(let markdown) = event { seen.append(markdown) }
        }
        #expect(seen.count == 4)
        #expect(seen.allSatisfy { !$0.contains("evil.example") }, "\(seen)")
    }
}

@Suite("Input budgets")
struct BudgetTests {
    private struct Capped: GenerativeModel {
        let contextTokens = 1_000_000
        var summaryInputLimit: Int? { 1000 }
        func availability() async -> IntelligenceAvailability { .available }
        func supports(languageCode: String?) -> Bool { true }
        func digest(text: String, style: SummaryStyle) async throws -> ChunkDigest { ChunkDigest() }
        func compose(style: SummaryStyle, material: String, notes: String, files: String, outputLanguage: String?) async throws -> SummaryDraft {
            SummaryDraft(sections: [])
        }
        func answer(question: String, excerpts: String, history: [ChatMessage]) -> AsyncThrowingStream<String, any Error> {
            AsyncThrowingStream { $0.finish() }
        }
        func summarizeDocument(text: String, perPage: Bool, outputLanguage: String?) async throws -> String { "" }
    }

    @Test func aLargeWindowDoesNotMeanSendingEverything() {
        #expect(Summarizer(model: Capped()).budget == 1000)
        #expect(Summarizer(model: ScriptedModel(contextTokens: 8192)).budget == 5263)
        #expect(Summarizer(model: ScriptedModel(contextTokens: 4096)).budget == 1781)
    }
}
