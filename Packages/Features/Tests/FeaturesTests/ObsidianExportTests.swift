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

    @Test func savedCopyLinksToTheTranscriptWithTheSameFinalName() throws {
        let prepared = ObsidianPreparedExport(summaryBody: "---\n---\n\n# Title\n", transcript: Data("t".utf8))
        let original = prepared.outputs(baseName: "Linux #2")
        let copy = prepared.outputs(baseName: "Linux #2 (2)")

        let originalSummary = String(decoding: original[0].data, as: UTF8.self)
        let copySummary = String(decoding: copy[0].data, as: UTF8.self)
        #expect(originalSummary.contains("](../Transcript/Linux%20%232%20-%20Transcript.md)"))
        #expect(copySummary.contains("](../Transcript/Linux%20%232%20%282%29%20-%20Transcript.md)"))
        #expect(!copySummary.contains("Linux%20%232%20-%20Transcript.md"))
        #expect(prepared.outputs(baseName: "x").count == 2)
        #expect(ObsidianPreparedExport(summaryBody: "a", transcript: nil).outputs(baseName: "x").count == 1)
    }

    @Test func failedInstallLeavesNothingBehindAndKeepsExistingFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ObsidianExport-\(UUID().uuidString)")
        let transcriptFolder = folder.appendingPathComponent("Transcript")
        try FileManager.default.createDirectory(at: transcriptFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("keep".utf8).write(to: transcriptFolder.appendingPathComponent("Note - Transcript.md"))
        let outputs = [
            ObsidianOutput(directory: "Summary", suffix: "", data: Data("new note".utf8)),
            ObsidianOutput(directory: "Transcript", suffix: " - Transcript", data: Data("new transcript".utf8)),
        ]

        #expect(throws: (any Error).self) { try ObsidianExportModel.install(outputs, baseName: "Note", in: folder, replacing: false) }
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("Summary").path))
        #expect(try String(contentsOf: transcriptFolder.appendingPathComponent("Note - Transcript.md"), encoding: .utf8) == "keep")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["Transcript"])
    }

    @Test func replaceWorksWhenOnlyOneOfTheFilesExists() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ObsidianExport-\(UUID().uuidString)")
        let summaryFolder = folder.appendingPathComponent("Summary")
        try FileManager.default.createDirectory(at: summaryFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("old".utf8).write(to: summaryFolder.appendingPathComponent("Note.md"))
        let outputs = [
            ObsidianOutput(directory: "Summary", suffix: "", data: Data("new note".utf8)),
            ObsidianOutput(directory: "Transcript", suffix: " - Transcript", data: Data("new transcript".utf8)),
        ]

        let written = try ObsidianExportModel.install(outputs, baseName: "Note", in: folder, replacing: true)
        #expect(try String(contentsOf: written[0], encoding: .utf8) == "new note")
        #expect(try String(contentsOf: written[1], encoding: .utf8) == "new transcript")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["Summary", "Transcript"])
    }

    @Test func destinationFoldersStayInsideTheVault() {
        let root = URL(fileURLWithPath: "/tmp/Vault", isDirectory: true)
        #expect(ObsidianExportModel.folderURL("", under: root)?.path == "/tmp/Vault")
        #expect(ObsidianExportModel.folderURL("Projects/2026", under: root)?.path == "/tmp/Vault/Projects/2026")
        #expect(ObsidianExportModel.folderURL("../Other", under: root) == nil)
        #expect(ObsidianExportModel.folderURL("Projects/../../Other", under: root) == nil)
        #expect(ObsidianExportModel.folderURL("/etc", under: root) == nil)
        #expect(ObsidianExportModel.folderURL("a:b", under: root) == nil)
    }

    @Test func noteNamesAreValidOnDiskAndLinkableInObsidian() {
        #expect(ObsidianExportModel.noteFileName("Q3 #planning [draft] ^x") == "Q3 -planning -draft- -x")
        #expect(ObsidianExportModel.noteFileName("a/b:c") == "a-b-c")
        #expect(ObsidianExportModel.noteFileName("   ") == "Earmark Note")
    }

    @Test func yamlStringEscapesEveryLineBreakAndControlCharacter() {
        #expect(ObsidianExportModel.yamlString("a\r\nb\tc\u{0007}d") == "\"a\\r\\nb\\tcd\"")
    }

    @Test func aCommandThatDoesNotFinishIsStoppedAndReported() async throws {
        let started = Date()
        await #expect(throws: ObsidianCLIError.timedOut) {
            try await ObsidianCLI.run(URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], timeout: 0.3)
        }
        #expect(Date().timeIntervalSince(started) < 5)
        let output = try await ObsidianCLI.run(URL(fileURLWithPath: "/bin/echo"), arguments: ["/tmp/Vault"], timeout: 5)
        #expect(output.trimmingCharacters(in: .whitespacesAndNewlines) == "/tmp/Vault")
    }
}
