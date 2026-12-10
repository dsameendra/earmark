import Foundation
import Testing

@testable import DesignSystem

@Suite("Markdown answers")
struct MarkdownTests {
    @Test func paragraphsAndBulletsAreSeparateBlocks() {
        let blocks = MarkdownParser.parse("Intro line.\n\n- one\n- two\n\nClosing.")
        #expect(blocks == [
            .paragraph("Intro line."), .listItem(depth: 0, marker: .bullet, text: "one"), .listItem(depth: 0, marker: .bullet, text: "two"),
            .paragraph("Closing."),
        ])
    }

    @Test func aListRightAfterAParagraphLineStillStartsAList() {
        let blocks = MarkdownParser.parse("The trade-off is:\n- more traffic\n- less memory")
        #expect(blocks.count == 3)
        #expect(blocks[1] == .listItem(depth: 0, marker: .bullet, text: "more traffic"))
    }

    @Test func numberedAndNestedLists() {
        let blocks = MarkdownParser.parse("1. First\n2) Second\n  - nested a\n    - deeper\n10. Tenth")
        #expect(blocks == [
            .listItem(depth: 0, marker: .number(1), text: "First"), .listItem(depth: 0, marker: .number(2), text: "Second"),
            .listItem(depth: 1, marker: .bullet, text: "nested a"), .listItem(depth: 2, marker: .bullet, text: "deeper"),
            .listItem(depth: 0, marker: .number(10), text: "Tenth"),
        ])
    }

    @Test func nestingIsCappedSoAnswersCannotIndentWithoutEnd() {
        let blocks = MarkdownParser.parse(String(repeating: " ", count: 400) + "- deep")
        #expect(blocks == [.listItem(depth: MarkdownParser.maxDepth, marker: .bullet, text: "deep")])
    }

    @Test func boldItalicAndCodeAreNotListMarkers() {
        let blocks = MarkdownParser.parse("**Bold** start\n*Italic* start\n-5 degrees")
        #expect(blocks == [.paragraph("**Bold** start\n*Italic* start\n-5 degrees")])
    }

    @Test func headingsQuotesRulesAndCode() {
        let blocks = MarkdownParser.parse("## Title\n> quoted\n\n---\n```swift\nlet a = 1\n- not a list\n```\nafter")
        #expect(blocks == [
            .heading(level: 2, text: "Title"), .quote("quoted"), .rule,
            .code(language: "swift", text: "let a = 1\n- not a list", isOpen: false), .paragraph("after"),
        ])
    }

    @Test func tablesDegradeToRows() {
        let blocks = MarkdownParser.parse("| Stage | Splits |\n|---|:--:|\n| 1 | optimizer |\n| 2 | gradients |")
        #expect(blocks == [
            .tableRow(cells: ["Stage", "Splits"], isHeader: true), .tableRow(cells: ["1", "optimizer"], isHeader: false),
            .tableRow(cells: ["2", "gradients"], isHeader: false),
        ])
    }

    // MARK: Streaming

    @Test func everyPrefixOfAnAnswerParsesAndTheBlockCountNeverShrinksByMoreThanOne() {
        let answer = "Intro **bold** text.\n\n- one\n- two with `code`\n\n```\nlet x = 1\n```\n\n1. step\n2. step two\n\nDone."
        var previous = 0
        for end in answer.indices {
            let blocks = MarkdownParser.parse(String(answer[...end]))
            #expect(blocks.count >= previous - 1)
            previous = blocks.count
        }
    }

    @Test func anUnclosedCodeFenceIsCodeAlready() {
        #expect(MarkdownParser.parse("Look:\n```\nlet a") == [.paragraph("Look:"), .code(language: nil, text: "let a", isOpen: true)])
    }

    @Test func aMarkerWithNothingAfterItYetShowsNothing() {
        #expect(MarkdownParser.parse("Text\n-") == [.paragraph("Text")])
        #expect(MarkdownParser.parse("Text\n\n##") == [.paragraph("Text")])
        #expect(MarkdownParser.parse("Text\n\n3.") == [.paragraph("Text")])
    }

    @Test func anOpenBoldIsClosedWhileStreaming() {
        let open = MarkdownInline.attributed("a **bol", streaming: true)
        #expect(String(open.characters) == "a bol")
        let dangling = MarkdownInline.attributed("a **", streaming: true)
        #expect(String(dangling.characters) == "a ")
        let notStreaming = MarkdownInline.attributed("a **bol", streaming: false)
        #expect(String(notStreaming.characters).contains("**"))
    }

    @Test func inlineMarksAreRendered() {
        let text = MarkdownInline.attributed("**bold** and *it* and `code`")
        #expect(String(text.characters) == "bold and it and code")
    }

    // MARK: Hostile input

    @Test func onlyHttpsLinksKeepTheirTarget() {
        let text = MarkdownInline.attributed("[a](https://example.com/x) [b](javascript:alert(1)) [c](file:///etc/passwd) [d](http://example.com) [e](https://u:p@example.com)")
        let targets = text.runs.compactMap(\.link)
        #expect(targets.map(\.absoluteString) == ["https://example.com/x"])
    }

    @Test func htmlIsOnlyText() {
        let blocks = MarkdownParser.parse("<script>alert(1)</script>\n<img src=x onerror=y>")
        #expect(blocks == [.paragraph("<script>alert(1)</script>\n<img src=x onerror=y>")])
    }

    @Test func hugeAndOddInputDoesNotHangOrCrash() {
        let big = String(repeating: "- item **x\n", count: 20_000)
        #expect(MarkdownParser.parse(big).count == 20_000)
        _ = MarkdownParser.parse(String(repeating: "`", count: 5000))
        _ = MarkdownParser.parse(String(repeating: "|", count: 5000))
        _ = MarkdownParser.parse("\u{0}\u{202E}\r\r\n\t\t")
        _ = MarkdownInline.attributed(String(repeating: "**", count: 3001), streaming: true)
    }

    // MARK: Copy

    @Test func plainTextHasNoMarkup() {
        let plain = MarkdownParser.plainText("Intro **bold**.\n\n- one\n- two\n\n```\ncode\n```")
        #expect(plain == "Intro bold.\n\n- one\n- two\n\ncode")
    }

    // MARK: General knowledge

    @Test func theGeneralParagraphIsSplitOff() {
        let split = AnswerSections.split(
            "The transcript doesn't say who proposed this.\n\nFrom general knowledge: It came from Microsoft's DeepSpeed team.", marker: "From general knowledge:")
        #expect(split.grounded == "The transcript doesn't say who proposed this.")
        #expect(split.general == "It came from Microsoft's DeepSpeed team.")
    }

    @Test func aSentenceThatMentionsTheMarkerDoesNotSplit() {
        let text = "The speaker said: From general knowledge: this is fine."
        #expect(AnswerSections.split(text, marker: "From general knowledge:").general == nil)
    }

    @Test func aMarkerStillArrivingIsHeldBack() {
        let split = AnswerSections.split("The transcript is silent.\n\nFrom gen", marker: "From general knowledge:")
        #expect(split.grounded == "The transcript is silent.")
        #expect(split.general == nil)
        #expect(AnswerSections.split("From general knowledge:", marker: "From general knowledge:").general == "")
    }

    @Test func aBoldMarkerStillSplits() {
        let split = AnswerSections.split("Not said.\n\n**From general knowledge:** It is X.", marker: "From general knowledge:")
        #expect(split.general == "It is X.")
    }
}
