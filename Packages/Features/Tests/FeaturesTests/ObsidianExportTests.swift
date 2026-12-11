import Foundation
import Testing

@testable import FeatureSupport
@testable import FeatureWorkspace

@MainActor
@Suite("Obsidian export")
struct ObsidianExportTests {
    @Test func cliParsesVaultPathsFromPlainAndLabeledOutput() {
        #expect(ObsidianCLI.parseVaultPath("/Users/sithumuthsara/Notes Vault") == "/Users/sithumuthsara/Notes Vault")
        #expect(ObsidianCLI.parseVaultPath("path\t/Users/sithumuthsara/Notes Vault\n") == "/Users/sithumuthsara/Notes Vault")
        #expect(ObsidianCLI.parseVaultPath("path       /Users/sithumuthsara/Notes Vault") == "/Users/sithumuthsara/Notes Vault")
        #expect(ObsidianCLI.parseVaultPath("{\"path\":\"/Users/sithumuthsara/Notes Vault\"}") == "/Users/sithumuthsara/Notes Vault")
    }

    @Test func frontmatterEscapesTitleAndIncludesAvailableSummaryDetails() {
        let text = ObsidianExportModel.frontmatter(
            title: "Linux \"Day 2\"\nNotes", createdAt: Date(timeIntervalSince1970: 0),
            summaryProvider: "Apple Intelligence", summaryDate: Date(timeIntervalSince1970: 0))

        #expect(text.hasPrefix("---\ntitle: \"Linux \\\"Day 2\\\"\\nNotes\"\ndate: "))
        #expect(text.contains("source: Earmark\ntags:\n  - meeting-notes\n"))
        #expect(text.contains("summary_provider: \"Apple Intelligence\"\nsummary_date: "))
        #expect(text.hasSuffix("---\n\n"))
    }

    @Test func transcriptLinkPathEncodesMarkdownAndObsidianReservedCharacters() {
        #expect(
            ObsidianExportModel.linkPath("../Transcript/Linux & DevOps #2 - Transcript.md")
                == "../Transcript/Linux%20%26%20DevOps%20%232%20-%20Transcript.md")
    }

    @Test func writerNeverSilentlyOverwritesAndReplaceReplacesTheSelectedFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ObsidianExport-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = [
            ObsidianOutput(directory: ObsidianExportModel.summaryDirectoryName, suffix: "", data: Data("old note".utf8)),
            ObsidianOutput(
                directory: ObsidianExportModel.transcriptDirectoryName, suffix: " - Transcript", data: Data("old transcript".utf8)),
        ]
        let updated = [
            ObsidianOutput(directory: ObsidianExportModel.summaryDirectoryName, suffix: "", data: Data("new note".utf8)),
            ObsidianOutput(
                directory: ObsidianExportModel.transcriptDirectoryName, suffix: " - Transcript", data: Data("new transcript".utf8)),
        ]

        let written = try ObsidianExportModel.install(original, baseName: "Résumé 日 02", in: folder, replacing: false)
        #expect(written.map(\.lastPathComponent) == ["Résumé 日 02.md", "Résumé 日 02 - Transcript.md"])
        #expect(written.map { $0.deletingLastPathComponent().lastPathComponent } == ["Summary", "Transcript"])
        #expect(try String(contentsOf: written[0], encoding: .utf8) == "old note")
        #expect(throws: (any Error).self) {
            try ObsidianExportModel.install(updated, baseName: "Résumé 日 02", in: folder, replacing: false)
        }

        let replaced = try ObsidianExportModel.install(updated, baseName: "Résumé 日 02", in: folder, replacing: true)
        #expect(try String(contentsOf: replaced[0], encoding: .utf8) == "new note")
        #expect(try String(contentsOf: replaced[1], encoding: .utf8) == "new transcript")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["Summary", "Transcript"])
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("Summary").path) == ["Résumé 日 02.md"])
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("Transcript").path) == [
                "Résumé 日 02 - Transcript.md"
            ])
    }
}
