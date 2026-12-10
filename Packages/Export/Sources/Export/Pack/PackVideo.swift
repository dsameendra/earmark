import Foundation
import ZIPFoundation

/// Copies and archives a recording without ever holding it in memory: a file clone when the destination is on the same volume
/// (instant, no extra space), otherwise 4 MB chunks with progress and cancellation. Nothing here writes a half file under its
/// final name: the caller gives a path inside a staging folder.
enum PackVideo {
    static let chunk = 4 * 1024 * 1024

    static func isReadable(_ media: PackMedia) -> Bool {
        let started = media.needsSecurityScope && media.url.startAccessingSecurityScopedResource()
        defer { if started { media.url.stopAccessingSecurityScopedResource() } }
        return FileManager.default.isReadableFile(atPath: media.url.path)
    }

    /// - Parameter report: bytes copied so far, then the total.
    static func copy(_ media: PackMedia, to destination: URL, allowClone: Bool = true, report: @Sendable (Int64, Int64) -> Void) throws {
        try Task.checkCancellation()
        let started = media.needsSecurityScope && media.url.startAccessingSecurityScopedResource()
        defer { if started { media.url.stopAccessingSecurityScopedResource() } }
        guard FileManager.default.isReadableFile(atPath: media.url.path) else { throw PackError.cannotReadVideo(media.url.lastPathComponent) }
        let total = ExportPackPlanner.fileSize(media.url)
        try? FileManager.default.removeItem(at: destination)
        // Same APFS volume: a clone shares the data blocks, so it is instant and costs no space.
        if allowClone, clonefile(media.url.path, destination.path, 0) == 0 {
            report(total, total)
            return
        }
        try stream(from: media.url, to: destination, total: total, report: report)
    }

    private static func stream(from source: URL, to destination: URL, total: Int64, report: @Sendable (Int64, Int64) -> Void) throws {
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw PackError.cannotWrite("The file \(destination.lastPathComponent) cannot be created.")
        }
        let input: FileHandle
        do { input = try FileHandle(forReadingFrom: source) } catch { throw PackError.cannotReadVideo(source.lastPathComponent) }
        let output = try FileHandle(forWritingTo: destination)
        defer {
            try? input.close()
            try? output.close()
        }
        var done: Int64 = 0
        var lastReported: Int64 = 0
        while true {
            try Task.checkCancellation()
            let data: Data?
            do { data = try input.read(upToCount: chunk) } catch { throw PackError.cannotReadVideo(source.lastPathComponent) }
            guard let data, !data.isEmpty else { break }
            try output.write(contentsOf: data)
            done += Int64(data.count)
            if done - lastReported >= 16 * 1024 * 1024 {
                lastReported = done
                report(done, total)
            }
        }
        report(done, max(total, done))
    }

    /// Adds the video to the archive straight from its file, so a zip never needs a staged copy of it (which would double the
    /// space and the time).
    static func addToArchive(
        _ media: PackMedia, as entryPath: String, in archive: Archive, report: @Sendable (Int64, Int64) -> Void
    ) throws {
        let started = media.needsSecurityScope && media.url.startAccessingSecurityScopedResource()
        defer { if started { media.url.stopAccessingSecurityScopedResource() } }
        let input: FileHandle
        do { input = try FileHandle(forReadingFrom: media.url) } catch { throw PackError.cannotReadVideo(media.url.lastPathComponent) }
        defer { try? input.close() }
        let total = ExportPackPlanner.fileSize(media.url)
        var lastReported: Int64 = 0
        // Video is already compressed: store it.
        try archive.addEntry(
            with: entryPath, type: .file, uncompressedSize: total, compressionMethod: .none, bufferSize: chunk
        ) { position, size in
            try Task.checkCancellation()
            try input.seek(toOffset: UInt64(position))
            let data = try input.read(upToCount: size) ?? Data()
            let end = position + Int64(data.count)
            if end - lastReported >= 16 * 1024 * 1024 || end >= total {
                lastReported = end
                report(end, total)
            }
            return data
        }
    }
}
