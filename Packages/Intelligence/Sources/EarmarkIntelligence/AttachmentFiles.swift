import AppCore
import Foundation

/// Copies attached PDFs and images into the library (`Attachments/<transcript>/<attachment>/`) and stores each page's text.
public struct AttachmentFiles: AttachmentFileManaging {
    private let root: @Sendable () async -> URL
    private let repository: any AttachmentRepository

    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "tif", "tiff"]

    /// - Parameter root: the library's `Attachments` folder (created when needed).
    public init(root: @escaping @Sendable () async -> URL, repository: any AttachmentRepository) {
        self.root = root
        self.repository = repository
    }

    public func attach(_ urls: [URL], role: Attachment.Role, to transcript: TranscriptID) async throws -> [Attachment] {
        let pdfs = urls.filter { $0.pathExtension.lowercased() == "pdf" }
        let images = urls.filter { Self.imageExtensions.contains($0.pathExtension.lowercased()) }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        let others = urls.filter { !pdfs.contains($0) && !images.contains($0) }
        if let first = others.first {
            let name = first.pathExtension.lowercased()
            if ["ppt", "pptx", "key", "odp"].contains(name) {
                throw AppError.other("\(first.lastPathComponent) is a presentation file. Export it as a PDF first (Keynote or PowerPoint: File, Export to PDF), then add the PDF.")
            }
            throw AppError.other("\(first.lastPathComponent) cannot be added. Use a PDF or images (PNG, JPEG, HEIC).")
        }
        let base = await root()
        var made: [Attachment] = []
        for pdf in pdfs {
            made.append(try await addPDF(pdf, role: role, transcript: transcript, base: base))
        }
        if !images.isEmpty {
            made.append(try await addImages(images, role: role, transcript: transcript, base: base))
        }
        return made
    }

    public func location(of attachment: Attachment) async -> URL {
        await root().appendingPathComponent(attachment.relativePath)
    }

    public func remove(_ attachment: Attachment) async throws {
        try await repository.softDelete(attachment.id)
    }

    public func appendImage(_ png: Data, to deck: AttachmentID?, title: String, transcript: TranscriptID) async throws -> Attachment {
        let base = await root()
        let existing = try await repository.attachments(for: transcript).first { $0.id == deck && $0.kind == .images }
        let id = existing?.id ?? AttachmentID()
        var attachment =
            existing
            ?? Attachment(
                id: id, transcriptID: transcript, role: .slides, kind: .images, title: title,
                relativePath: "\(transcript.rawValue.uuidString)/\(id.rawValue.uuidString)", pageCount: 0)
        // A deck that was attached to a live draft keeps its folder when the meeting moves it to the final transcript.
        let folder = base.appendingPathComponent(attachment.relativePath, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let index = attachment.pageCount
        let destination = folder.appendingPathComponent(String(format: "%04d.png", index + 1))
        try png.write(to: destination, options: .atomic)
        let page = await DocumentTextExtractor.imagePage(at: destination)
        var pages = try await repository.pages(for: id)
        pages.removeAll { $0.index >= index }
        pages.append(AttachmentPage(attachmentID: id, index: index, text: page.text))
        attachment.pageCount = index + 1
        if !page.text.isEmpty { attachment.recognizedPageCount += 1 }
        // A summary of fewer slides no longer describes the deck.
        attachment.summary = nil
        attachment.summarizedAt = nil
        try await repository.save(attachment)
        try await repository.replacePages(pages, for: id)
        return attachment
    }

    /// Takes page `index` out of an image deck and closes the gap (SCR-030). Files are numbered `0001.png`, so each later page
    /// is renamed one down, in order; the saved texts follow.
    public func removePage(_ index: Int, of deck: AttachmentID, transcript: TranscriptID) async throws -> Attachment? {
        let base = await root()
        guard var attachment = try await repository.attachments(for: transcript).first(where: { $0.id == deck && $0.kind == .images }),
            index >= 0, index < attachment.pageCount
        else { return nil }
        let folder = base.appendingPathComponent(attachment.relativePath, isDirectory: true)
        let fm = FileManager.default
        let count = attachment.pageCount
        func file(_ number: Int) -> URL { folder.appendingPathComponent(String(format: "%04d.png", number)) }
        try? fm.removeItem(at: file(index + 1))
        if index + 1 < count {
            for number in (index + 2)...count where fm.fileExists(atPath: file(number).path) {
                try fm.moveItem(at: file(number), to: file(number - 1))
            }
        }
        var pages = try await repository.pages(for: deck)
        let removed = pages.first { $0.index == index }
        pages.removeAll { $0.index == index }
        pages = pages.map { page in
            var moved = page
            if page.index > index { moved.index -= 1 }
            return moved
        }
        pages.sort { $0.index < $1.index }
        attachment.pageCount = count - 1
        if let removed, !removed.text.isEmpty { attachment.recognizedPageCount = max(0, attachment.recognizedPageCount - 1) }
        attachment.summary = nil
        attachment.summarizedAt = nil
        try await repository.save(attachment)
        try await repository.replacePages(pages, for: deck)
        return attachment
    }

    // MARK: Adding

    private func addPDF(_ url: URL, role: Attachment.Role, transcript: TranscriptID, base: URL) async throws -> Attachment {
        let id = AttachmentID()
        let relative = "\(transcript.rawValue.uuidString)/\(id.rawValue.uuidString)/\(url.lastPathComponent)"
        let destination = base.appendingPathComponent(relative)
        try copy(url, to: destination)
        let pages: [ExtractedPage]
        do { pages = try await DocumentTextExtractor.pdfPages(at: destination) } catch {
            try? FileManager.default.removeItem(at: destination.deletingLastPathComponent())
            throw error
        }
        let attachment = Attachment(
            id: id, transcriptID: transcript, role: role, kind: .pdf, title: url.deletingPathExtension().lastPathComponent,
            relativePath: relative, pageCount: pages.count, recognizedPageCount: pages.filter(\.recognized).count)
        try await repository.save(attachment)
        try await repository.replacePages(pages.enumerated().map { AttachmentPage(attachmentID: id, index: $0.offset, text: $0.element.text) }, for: id)
        return attachment
    }

    private func addImages(_ urls: [URL], role: Attachment.Role, transcript: TranscriptID, base: URL) async throws -> Attachment {
        let id = AttachmentID()
        let relative = "\(transcript.rawValue.uuidString)/\(id.rawValue.uuidString)"
        let folder = base.appendingPathComponent(relative, isDirectory: true)
        var pages: [ExtractedPage] = []
        for (index, url) in urls.enumerated() {
            let name = String(format: "%04d.%@", index + 1, url.pathExtension.lowercased())
            let destination = folder.appendingPathComponent(name)
            try copy(url, to: destination)
            pages.append(await DocumentTextExtractor.imagePage(at: destination))
        }
        let title = urls.count == 1 ? urls[0].deletingPathExtension().lastPathComponent : "Images (\(urls.count))"
        let attachment = Attachment(
            id: id, transcriptID: transcript, role: role, kind: .images, title: title, relativePath: relative, pageCount: pages.count,
            recognizedPageCount: pages.filter { !$0.text.isEmpty }.count)
        try await repository.save(attachment)
        try await repository.replacePages(pages.enumerated().map { AttachmentPage(attachmentID: id, index: $0.offset, text: $0.element.text) }, for: id)
        return attachment
    }

    private func copy(_ source: URL, to destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.copyItem(at: source, to: destination)
    }
}
