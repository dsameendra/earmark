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

    @Test("removing a page closes the gap in files and texts (SCR-030)")
    func removesAPage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("captured-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = FakeAttachments()
        let files = AttachmentFiles(root: { root }, repository: repository)
        let transcript = TranscriptID()
        var deck = try await files.appendImage(png + Data([1]), to: nil, title: "Captured automatically", transcript: transcript)
        for tag in 2...4 { deck = try await files.appendImage(png + Data([UInt8(tag)]), to: deck.id, title: "x", transcript: transcript) }
        let folder = await files.location(of: deck)
        func tags() throws -> [UInt8] {
            try ["0001", "0002", "0003", "0004"].compactMap { try? Data(contentsOf: folder.appendingPathComponent("\($0).png")).last }
        }
        #expect(try tags() == [1, 2, 3, 4])

        let middle = try await files.removePage(1, of: deck.id, transcript: transcript)
        #expect(middle?.pageCount == 3)
        #expect(try tags() == [1, 3, 4])
        #expect(try await repository.pages(for: deck.id).map(\.index) == [0, 1, 2])
        let first = try await files.removePage(0, of: deck.id, transcript: transcript)
        #expect(first?.pageCount == 2)
        #expect(try tags() == [3, 4])
        let last = try await files.removePage(1, of: deck.id, transcript: transcript)
        #expect(last?.pageCount == 1)
        #expect(try tags() == [3])
        #expect(try await files.removePage(5, of: deck.id, transcript: transcript) == nil)
        #expect(try await files.removePage(0, of: AttachmentID(), transcript: transcript) == nil)
        #expect(try await files.removePage(0, of: deck.id, transcript: TranscriptID()) == nil)
        let stored = try await repository.attachments(for: transcript).first
        #expect(stored?.pageCount == 1)
    }

    @Test("a removal that fails part way puts every file and the deck back (SCR-030)")
    func failedRemovalChangesNothing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("captured-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = FakeAttachments()
        let files = AttachmentFiles(root: { root }, repository: repository)
        let transcript = TranscriptID()
        var deck = try await files.appendImage(png + Data([1]), to: nil, title: "Captured automatically", transcript: transcript)
        for tag in 2...3 { deck = try await files.appendImage(png + Data([UInt8(tag)]), to: deck.id, title: "x", transcript: transcript) }
        let folder = await files.location(of: deck)
        await repository.failPages(true)
        await #expect(throws: (any Error).self) { _ = try await files.removePage(0, of: deck.id, transcript: transcript) }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(names == ["0001.png", "0002.png", "0003.png"])
        let tags = try names.map { try Data(contentsOf: folder.appendingPathComponent($0)).last }
        #expect(tags == [1, 2, 3])
        #expect(try await repository.attachments(for: transcript).first?.pageCount == 3)
    }

    @Test("a conformer without its own page removal refuses (SCR-030)")
    func defaultRefuses() async {
        struct Bare: AttachmentFileManaging {
            func attach(_ urls: [URL], role: AppCore.Attachment.Role, to transcript: TranscriptID) async throws -> [AppCore.Attachment] { [] }
            func location(of attachment: AppCore.Attachment) async -> URL { URL(fileURLWithPath: "/") }
            func remove(_ attachment: AppCore.Attachment) async throws {}
        }
        await #expect(throws: AppError.self) { _ = try await Bare().removePage(0, of: AttachmentID(), transcript: TranscriptID()) }
    }
}
