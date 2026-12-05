import AppCore
import Foundation
import Testing

@testable import EarmarkIntelligence

@Suite("Captured slides (SCR-024)", .timeLimit(.minutes(1)))
struct CapturedSlideTests {
    /// A 1 x 1 PNG.
    private let png = Data(
        base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhWpS1QAAAABJRU5ErkJggg==")!

    @Test("the first capture makes the deck and later ones append; another transcript's deck is not used")
    func appends() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("captured-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = FakeAttachments()
        let files = AttachmentFiles(root: { root }, repository: repository)
        let transcript = TranscriptID()

        let first = try await files.appendImage(png, to: nil, title: "Captured slides", transcript: transcript)
        #expect(first.kind == .images && first.role == .slides && first.pageCount == 1)
        let second = try await files.appendImage(png, to: first.id, title: "Captured slides", transcript: transcript)
        #expect(second.id == first.id && second.pageCount == 2)
        let folder = await files.location(of: second)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["0001.png", "0002.png"])
        #expect(try await repository.pages(for: second.id).map(\.index) == [0, 1])
        #expect(try await repository.attachments(for: transcript).count == 1)

        let other = try await files.appendImage(png, to: first.id, title: "Captured slides", transcript: TranscriptID())
        #expect(other.id != first.id && other.pageCount == 1)
        let unknown = try await files.appendImage(png, to: AttachmentID(), title: "Captured slides", transcript: transcript)
        #expect(unknown.id != first.id && unknown.pageCount == 1)
    }
}
