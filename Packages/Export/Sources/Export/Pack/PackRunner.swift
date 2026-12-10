import AppCore
import Foundation
import ZIPFoundation

/// Writes a ``PackPlan``: a folder or a `.zip`, built in a hidden staging folder beside the destination and moved into place at
/// the end, so a cancel, a full disk or any failure leaves nothing behind. Everything happens on this Mac.
public struct ExportPackRunner: Sendable {
    private let policy: PackPolicy
    private let freeSpace: @Sendable (URL) -> Int64?
    private let exporter: any Exporter

    /// Free bytes at a location; the system's answer by default, a fake in tests.
    public static let systemFreeSpace: @Sendable (URL) -> Int64? = { url in
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    public init(policy: PackPolicy = PackPolicy(), freeSpace: @escaping @Sendable (URL) -> Int64? = ExportPackRunner.systemFreeSpace, exporter: any Exporter = ExportService()) {
        self.policy = policy
        self.freeSpace = freeSpace
        self.exporter = exporter
    }

    /// - Parameters:
    ///   - parent: the folder the result is created in.
    ///   - progress: called before each file and for each slide of a deck.
    /// - Throws: ``PackError``, or `CancellationError` when the task is cancelled (nothing is left behind either way).
    public func run(_ plan: PackPlan, into parent: URL, progress: @escaping @Sendable (PackProgress) -> Void = { _ in }) async throws -> PackResult {
        guard !plan.files.isEmpty else { throw PackError.nothingToExport }
        let fm = FileManager.default
        do { try fm.createDirectory(at: parent, withIntermediateDirectories: true) } catch {
            throw PackError.cannotWrite("The folder \(parent.lastPathComponent) cannot be used.")
        }
        let needed = neededBytes(plan, parent: parent)
        if let free = freeSpace(parent), free < needed {
            let volume = (try? parent.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? "this disk"
            throw PackError.notEnoughRoom(needed: needed, available: free, volume: volume)
        }
        Self.sweepStaleStaging(in: parent, now: policy.now)
        let staging = parent.appendingPathComponent("\(Self.stagingPrefix)\(UUID().uuidString)", isDirectory: true)
        var zipTemp: URL?
        // Videos a zip reads straight from their files instead of staging a copy.
        var direct: [String: PackMedia] = [:]
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            var skipped: [PackSkip] = []
            let written = try await writeFiles(plan, staging: staging, skipped: &skipped, direct: &direct, progress: progress)
            // Every file unreadable: no empty folder, archive or file named like a result.
            guard !written.isEmpty else { throw PackError.nothingReadable }
            let result: PackResult
            if plan.isSingleFile, let name = written.first {
                let target = unique(name, in: parent)
                try fm.moveItem(at: staging.appendingPathComponent(name), to: parent.appendingPathComponent(target))
                try? fm.removeItem(at: staging)
                result = makeResult(parent.appendingPathComponent(target), plan, written, skipped, staging: nil, bytesFrom: parent.appendingPathComponent(target))
            } else if plan.container == .zip {
                let temp = parent.appendingPathComponent("\(Self.stagingPrefix)\(UUID().uuidString).zip")
                zipTemp = temp
                try await zip(written, from: staging, direct: direct, root: plan.rootName, to: temp, progress: progress, plan: plan)
                let target = unique(plan.rootName + ".zip", in: parent)
                try fm.moveItem(at: temp, to: parent.appendingPathComponent(target))
                zipTemp = nil
                let bytes = Self.size(of: staging) + direct.values.reduce(Int64(0)) { $0 + $1.bytes }
                try? fm.removeItem(at: staging)
                var r = makeResult(parent.appendingPathComponent(target), plan, written, skipped, staging: nil, bytesFrom: nil)
                r.bytes = bytes
                result = r
            } else {
                let target = unique(plan.rootName, in: parent)
                let bytes = Self.size(of: staging)
                try fm.moveItem(at: staging, to: parent.appendingPathComponent(target, isDirectory: true))
                var r = makeResult(parent.appendingPathComponent(target, isDirectory: true), plan, written, skipped, staging: nil, bytesFrom: nil)
                r.bytes = bytes
                result = r
            }
            return result
        } catch {
            try? fm.removeItem(at: staging)
            if let zipTemp { try? fm.removeItem(at: zipTemp) }
            throw Self.map(error, needed: needed, parent: parent)
        }
    }

    // MARK: Leftovers

    static let stagingPrefix = ".Earmark export "
    /// A run that is still going touches its staging folder every few seconds; anything this old is from a crash or a quit.
    static let staleAfter: TimeInterval = 24 * 3600

    /// Removes staging folders and archives an earlier run left behind (a crash, a force quit, a power cut).
    static func sweepStaleStaging(in parent: URL, now: Date) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: parent.path) else { return }
        for name in names where name.hasPrefix(stagingPrefix) {
            let url = parent.appendingPathComponent(name)
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            guard let changed = values?.contentModificationDate, now.timeIntervalSince(changed) > staleAfter else { continue }
            try? fm.removeItem(at: url)
        }
    }

    // MARK: Steps

    private func writeFiles(_ plan: PackPlan, staging: URL, skipped: inout [PackSkip], direct: inout [String: PackMedia], progress: @escaping @Sendable (PackProgress) -> Void) async throws -> [String] {
        let fm = FileManager.default
        let inZip = plan.container == .zip && !plan.isSingleFile
        // A zip reads its video from the original file, so the first phase only does the small files.
        let first = inZip ? plan.files.filter { $0.kind != .video } : plan.files
        let phase = inZip && first.count != plan.files.count ? 0.1 : 1.0
        let total = Double(max(1, first.reduce(Int64(0)) { $0 + $1.estimatedBytes } + Int64(plan.files.count)))
        var doneWeight = 0.0
        var written: [String] = []
        let count = plan.files.count
        let pictureNames = chatPictureNames(plan)
        for (offset, file) in plan.files.enumerated() {
            try Task.checkCancellation()
            if inZip, file.kind == .video, case .video(let index) = file.work {
                if let media = plan.meetings[index].video, fm.isReadableFile(atPath: media.url.path) {
                    direct[file.path] = media
                    written.append(file.path)
                } else {
                    skipped.append(PackSkip(path: file.path, reason: "The video could not be found, so it was not saved."))
                }
                continue
            }
            let weight = Double(file.estimatedBytes + 1)
            let base = doneWeight
            let step = offset + 1
            let report: @Sendable (String?, Double) -> Void = { detail, inner in
                progress(
                    PackProgress(
                        step: step, stepCount: count, item: file.item, path: file.path, detail: detail,
                        fraction: min(0.99, phase * (base + weight * inner) / total)))
            }
            report(nil, 0)
            let url = staging.appendingPathComponent(file.path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let missing = try await produce(file, plan: plan, to: url, pictureNames: pictureNames, report: report)
            if fm.fileExists(atPath: url.path) { written.append(file.path) }
            else { skipped.append(PackSkip(path: file.path, reason: "Nothing could be read for this file.")) }
            if !missing.isEmpty, fm.fileExists(atPath: url.path) {
                skipped.append(PackSkip(path: file.path, reason: "\(missing.count) slide\(missing.count == 1 ? "" : "s") could not be read."))
            }
            doneWeight += weight
        }
        // A deck that was already gone when the plan was made.
        for issue in plan.missingFiles {
            if case .missingFiles(let deck, let missing, let of, _) = issue {
                skipped.append(PackSkip(path: deck, reason: "\(missing) of \(of) can no longer be found."))
            }
        }
        return written
    }

    private func chatPictureNames(_ plan: PackPlan) -> [Int: [ChatMessageID: String]] {
        var out: [Int: [ChatMessageID: String]] = [:]
        for file in plan.files {
            if case .chatPicture(let meeting, let message, let name) = file.work {
                // A picture that is gone is not written, so the chat must not point at it.
                guard let picture = plan.meetings[meeting].chat[message].picture,
                    FileManager.default.fileExists(atPath: picture.url.path)
                else { continue }
                out[meeting, default: [:]][plan.meetings[meeting].chat[message].message.id] = name
            }
        }
        return out
    }

    private func produce(
        _ file: PackPlanFile, plan: PackPlan, to url: URL, pictureNames: [Int: [ChatMessageID: String]], report: @escaping @Sendable (String?, Double) -> Void
    ) async throws -> [String] {
        let choices = plan.choices
        switch file.work {
        case .transcript(let index):
            try await exporter.export(plan.meetings[index].document, options: choices.transcript).data.write(to: url, options: .atomic)
        case .mergedTranscripts:
            try await mergedTranscripts(plan).write(to: url, options: .atomic)
        case .notes(let index):
            let format = PackText.notesFormats.contains(choices.notesFormat) ? choices.notesFormat : .markdown
            try await PackText.notes(plan.meetings[index], format: format, calendar: policy.calendar).write(to: url, options: .atomic)
        case .chat(let index):
            let format = PackText.chatFormats.contains(choices.chatFormat) ? choices.chatFormat : .markdown
            let meeting = plan.meetings[index]
            let messages = ExportPackPlanner.messages(of: meeting, selection: plan.chatSelection)
            try await PackText.chat(
                meeting, messages: messages, format: format, choices: choices, pictureNames: pictureNames[index] ?? [:], calendar: policy.calendar
            ).write(to: url, options: .atomic)
        case .chatPicture(let index, let message, _):
            guard let picture = plan.meetings[index].chat[message].picture,
                FileManager.default.fileExists(atPath: picture.url.path)
            else { return [] }
            try FileManager.default.copyItem(at: picture.url, to: url)
        case .slidesPDF(let decks, let reduce):
            let missing = try await PackSlides.writePDF(decks, reduce: reduce, reducedWidth: policy.reducedWidth, to: url) { page, total in
                report("Building the PDF, slide \(page) of \(total)", Double(page) / Double(max(1, total)))
            }
            return missing
        case .slidePictures(let deck):
            if try !PackSlides.writePicture(deck, to: url) { return ["slide"] }
        case .video(let index):
            guard let media = plan.meetings[index].video, PackVideo.isReadable(media) else { return [] }
            try PackVideo.copy(media, to: url) { done, total in
                let text = "Copying the video, \(PackSize.text(done)) of \(PackSize.text(total))"
                report(text, total > 0 ? Double(done) / Double(total) : 1)
            }
        case .videoCaptions:
            var options = choices.transcript
            options.format = .srt
            guard case .videoCaptions(let index) = file.work else { return [] }
            try await exporter.export(plan.meetings[index].document, options: options).data.write(to: url, options: .atomic)
        }
        return []
    }

    private func mergedTranscripts(_ plan: PackPlan) async throws -> Data {
        let markdown = plan.choices.transcript.format == .markdown
        let ordered = plan.meetings.filter { !$0.document.segments.isEmpty }.enumerated().sorted {
            ($0.element.date, $0.offset) < ($1.element.date, $1.offset)
        }.map(\.element)
        var parts: [String] = []
        for meeting in ordered {
            let data = try await exporter.export(meeting.document, options: plan.choices.transcript).data
            parts.append(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let separator = markdown ? "\n\n---\n\n" : "\n\n" + String(repeating: "=", count: 40) + "\n\n"
        return Data((parts.joined(separator: separator) + "\n").utf8)
    }

    private func zip(
        _ files: [String], from staging: URL, direct: [String: PackMedia], root: String, to url: URL, progress: @escaping @Sendable (PackProgress) -> Void, plan: PackPlan
    ) async throws {
        let archive = try Archive(url: url, accessMode: .create)
        // The small files are done (10%); the video, if any, takes the rest by bytes.
        let hasDirect = !direct.isEmpty
        let allBytes = max(1, direct.values.reduce(Int64(0)) { $0 + $1.bytes })
        var videoDone: Int64 = 0
        var floor = 0.1
        for (offset, path) in files.enumerated() {
            try Task.checkCancellation()
            if let media = direct[path] {
                let before = videoDone
                let step = plan.files.firstIndex { $0.path == path }.map { $0 + 1 } ?? plan.files.count
                try PackVideo.addToArchive(media, as: "\(root)/\(path)", in: archive) { done, total in
                    let all = Double(before + done) / Double(allBytes)
                    progress(
                        PackProgress(
                            step: step, stepCount: plan.files.count, item: .video, path: path,
                            detail: "Adding the video to the .zip, \(PackSize.text(done)) of \(PackSize.text(total))",
                            fraction: min(0.99, 0.1 + 0.89 * all)))
                }
                videoDone += media.bytes
                floor = min(0.99, 0.1 + 0.89 * Double(videoDone) / Double(allBytes))
                continue
            }
            progress(
                PackProgress(
                    step: plan.files.count, stepCount: plan.files.count, item: plan.files.last?.item ?? .transcript, path: path,
                    detail: "Adding to the .zip, file \(offset + 1) of \(files.count)", fraction: hasDirect ? floor : 0.99))
            let ext = (path as NSString).pathExtension.lowercased()
            let packed = ["pdf", "png", "jpg", "jpeg", "docx"].contains(ext)
            try archive.addEntry(with: "\(root)/\(path)", fileURL: staging.appendingPathComponent(path), compressionMethod: packed ? .none : .deflate)
        }
    }

    // MARK: Helpers

    /// Space the export needs at `parent`. A zip is built from a staged copy of the small files plus the archive, so they count
    /// twice; its video is read from the original, so it counts once. A folder copies the video, except on the same volume where
    /// a clone costs nothing.
    private func neededBytes(_ plan: PackPlan, parent: URL) -> Int64 {
        let video = plan.videoBytes
        let rest = plan.estimatedBytes - video
        if plan.isSingleFile || plan.container == .folder {
            let clones = plan.files.filter { $0.kind == .video }.allSatisfy { file in
                guard case .video(let index) = file.work, let media = plan.meetings[index].video else { return false }
                return Self.canClone(media.url, to: parent)
            }
            return clones ? rest : plan.estimatedBytes
        }
        return rest * 2 + video
    }

    static func canClone(_ source: URL, to parent: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.volumeIdentifierKey, .volumeSupportsFileCloningKey]
        guard let a = try? source.resourceValues(forKeys: keys), let b = try? parent.resourceValues(forKeys: keys),
            let idA = a.volumeIdentifier as? NSObject, let idB = b.volumeIdentifier as? NSObject
        else { return false }
        return idA.isEqual(idB) && b.volumeSupportsFileCloning == true
    }

    private func makeResult(_ location: URL, _ plan: PackPlan, _ written: [String], _ skipped: [PackSkip], staging: URL?, bytesFrom: URL?) -> PackResult {
        var byItem: [ExportPackItem: Int] = [:]
        let kinds = Dictionary(plan.files.map { ($0.path, $0.item) }, uniquingKeysWith: { a, _ in a })
        for path in written { if let item = kinds[path] { byItem[item, default: 0] += 1 } }
        return PackResult(
            location: location, files: written, skipped: skipped, bytes: bytesFrom.map(Self.size(of:)) ?? 0, finishedAt: policy.now,
            savedByItem: byItem)
    }

    private func unique(_ name: String, in folder: URL) -> String {
        let fm = FileManager.default
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        var candidate = name
        var counter = 2
        while fm.fileExists(atPath: folder.appendingPathComponent(candidate).path) {
            candidate = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
            counter += 1
        }
        return candidate
    }

    static func size(of url: URL) -> Int64 {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        if !isDirectory.boolValue { return ExportPackPlanner.fileSize(url) }
        var total: Int64 = 0
        let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey], options: [])
        while let next = walker?.nextObject() as? URL { total += ExportPackPlanner.fileSize(next) }
        return total
    }

    static func map(_ error: any Error, needed: Int64, parent: URL) -> any Error {
        if error is CancellationError || error is PackError { return error }
        let ns = error as NSError
        let full = (ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError) || (ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC))
        if full {
            let volume = (try? parent.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? "this disk"
            let free = (try? parent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
            return PackError.notEnoughRoom(needed: needed, available: free, volume: volume)
        }
        if ns.domain == NSCocoaErrorDomain, [NSFileWriteNoPermissionError, NSFileWriteVolumeReadOnlyError].contains(ns.code) {
            return PackError.cannotWrite("The folder is read-only or you do not have permission to write to it.")
        }
        return PackError.cannotWrite(ns.localizedDescription)
    }
}
