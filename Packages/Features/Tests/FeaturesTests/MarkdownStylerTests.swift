import AppKit
import Testing

@testable import FeatureWorkspace

@MainActor
@Suite("Markdown styling")
struct MarkdownStylerTests {
    private func view(_ text: String) -> NSTextView {
        let view = NSTextView(usingTextLayoutManager: false)
        view.string = text
        MarkdownStyler.apply(to: view)
        return view
    }

    @Test func restylingOnlyTheEditedLineMatchesStylingTheWholePage() throws {
        let original = "# Title\nplain line\n- bullet with **bold**\n> quote\nlast [12:52]"
        let edited = view(original)
        let storage = try #require(edited.textStorage)
        let at = (original as NSString).range(of: "plain")
        storage.replaceCharacters(in: at, with: "## now a *heading*\nand")
        MarkdownStyler.apply(to: edited, touching: [NSRange(location: at.location, length: 22)])
        #expect(storage.isEqual(to: try #require(view(storage.string).textStorage)))
    }

    @Test func aPageWithACodeFenceIsStyledWhole() throws {
        let edited = view("one\ntwo **b**\nthree")
        let storage = try #require(edited.textStorage)
        storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "```\n")
        MarkdownStyler.apply(to: edited, touching: [NSRange(location: 0, length: 4)])
        #expect(storage.isEqual(to: try #require(view(storage.string).textStorage)))
    }
}
