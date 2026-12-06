import AppCore
import Foundation

// MARK: - Inputs (plain values gathered by the app; the engine never reads a database)

/// A picture attached to a chat question, as kept on this Mac.
public struct PackPicture: Sendable, Hashable {
    public var url: URL
    public var label: String
    public var fileExtension: String
    public init(url: URL, label: String, fileExtension: String = "jpg") {
        self.url = url
        self.label = label
        self.fileExtension = fileExtension
    }
}

public struct PackChatMessage: Sendable, Hashable {
    public var message: ChatMessage
    /// "Claude API, claude-sonnet-4", "Apple Intelligence": who answered. Nil for questions and when unknown.
    public var answeredBy: String?
    public var picture: PackPicture?
    public init(message: ChatMessage, answeredBy: String? = nil, picture: PackPicture? = nil) {
        self.message = message
        self.answeredBy = answeredBy
        self.picture = picture
    }
}

public enum PackSlideOrigin: String, Sendable, Hashable { case added, captured }

/// One deck of slides on disk.
public struct PackDeck: Sendable, Hashable, Identifiable {
    public var id: AttachmentID
    public var origin: PackSlideOrigin
    public var title: String
    public var kind: Attachment.Kind
    /// The PDF file, or the folder of numbered pictures (`0001.png`...).
    public var location: URL
    public var pageCount: Int
    /// Seconds into the recording when a page was up (`SlideLink`), by zero-based page.
    public var times: [Int: TimeInterval]
    public var createdAt: Date
    public init(
        id: AttachmentID = AttachmentID(), origin: PackSlideOrigin, title: String, kind: Attachment.Kind, location: URL, pageCount: Int,
        times: [Int: TimeInterval] = [:], createdAt: Date = Date()
    ) {
        self.id = id
        self.origin = origin
        self.title = title
        self.kind = kind
        self.location = location
        self.pageCount = pageCount
        self.times = times
        self.createdAt = createdAt
    }

    /// The file holding page `index` for a picture deck.
    func pictureURL(_ index: Int) -> URL { location.appendingPathComponent(String(format: "%04d.png", index + 1)) }
}

/// Everything one meeting or transcript can put into an export.
public struct PackMeeting: Sendable {
    public var document: TranscriptDocument
    /// Date shown in names: the meeting's date.
    public var date: Date
    public var notes: String?
    public var notesUpdatedAt: Date?
    /// "Claude API, claude-sonnet-4": who wrote the summary on the page, when one did.
    public var summaryBy: String?
    public var chat: [PackChatMessage]
    public var decks: [PackDeck]
    public init(
        document: TranscriptDocument, date: Date? = nil, notes: String? = nil, notesUpdatedAt: Date? = nil, summaryBy: String? = nil,
        chat: [PackChatMessage] = [], decks: [PackDeck] = []
    ) {
        self.document = document
        self.date = date ?? document.transcript.createdAt
        self.notes = notes
        self.notesUpdatedAt = notesUpdatedAt
        self.summaryBy = summaryBy
        self.chat = chat
        self.decks = decks
    }

    public var title: String { document.transcript.title }
    var hasNotes: Bool { !(notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    func decks(_ origin: PackSlideOrigin) -> [PackDeck] { decks.filter { $0.origin == origin && $0.pageCount > 0 } }
}

// MARK: - Availability

/// Whether an item can be exported, and if not why (shown beside the disabled row).
public enum PackAvailability: Sendable, Equatable {
    case available(detail: String)
    case unavailable(reason: String)
    public var isAvailable: Bool { if case .available = self { true } else { false } }
    public var text: String {
        switch self {
        case .available(let detail): detail
        case .unavailable(let reason): reason
        }
    }
}

// MARK: - Plan

public enum PackFileKind: String, Sendable, Hashable { case transcript, mergedTranscripts, notes, chat, chatPicture, slidesPDF, slidePicture }

/// One file the export will write. The size is a measurement for text and an estimate for slides.
public struct PackPlanFile: Sendable, Hashable, Identifiable {
    public var id: String { path }
    /// Relative to the pack's folder, with `/` separators.
    public var path: String
    public var kind: PackFileKind
    public var item: ExportPackItem
    public var estimatedBytes: Int64
    /// Index into the meetings handed to the planner; nil for a merged file.
    public var meeting: Int?
    var work: PackWork
    public static func == (a: PackPlanFile, b: PackPlanFile) -> Bool { a.path == b.path && a.estimatedBytes == b.estimatedBytes }
    public func hash(into hasher: inout Hasher) { hasher.combine(path) }
}

/// What a plan file means to the runner.
enum PackWork: Sendable {
    case transcript(meeting: Int)
    case mergedTranscripts
    case notes(meeting: Int)
    case chat(meeting: Int)
    case chatPicture(meeting: Int, message: Int, name: String)
    case slidesPDF(decks: [SlideSource], reduce: Bool)
    case slidePictures(deck: SlideSource)
}

/// A page range of a deck.
struct SlideSource: Sendable {
    var deck: PackDeck
    /// Zero-based pages to include, in order.
    var pages: [Int]
}

public enum PackIssue: Sendable, Equatable {
    /// A deck would make a PDF bigger than the limit.
    /// `reducible`: some slides are pictures, which Reduce can scale down. A deck of PDF pages is never changed (its text stays
    /// sharp), so Reduce would do nothing for it.
    case largeDeck(item: ExportPackItem, slides: Int, bytes: Int64, reducible: Bool)
    /// Files of a deck that are gone from disk; the rest is exported.
    case missingFiles(deck: String, missing: Int, of: Int, names: [String])
}

public struct PackPlan: Sendable {
    /// Name of the folder or zip (without `.zip`), or of the single file when `isSingleFile`.
    public var rootName: String
    public var container: ExportContainer
    public var files: [PackPlanFile]
    public var issues: [PackIssue]
    /// A lone file written directly, without a folder around it.
    public var isSingleFile: Bool
    public var meetingCount: Int
    let meetings: [PackMeeting]
    let choices: ExportPackChoices
    let chatSelection: Set<ChatMessageID>?

    public var estimatedBytes: Int64 { files.reduce(0) { $0 + $1.estimatedBytes } }
    public var isEmpty: Bool { files.isEmpty }
    /// `Name.zip`, `Name` (folder) or the single file's name.
    public var outputName: String {
        if isSingleFile, let file = files.first { return file.path }
        return container == .zip ? rootName + ".zip" : rootName
    }
    public var largeDeck: [PackIssue] { issues.filter { if case .largeDeck = $0 { true } else { false } } }
    public var missingFiles: [PackIssue] { issues.filter { if case .missingFiles = $0 { true } else { false } } }
}

// MARK: - Result, progress, errors

public struct PackProgress: Sendable, Equatable {
    /// One-based.
    public var step: Int
    public var stepCount: Int
    public var item: ExportPackItem
    public var path: String
    /// "Building the PDF, slide 18 of 42".
    public var detail: String?
    /// 0...1 across the whole export.
    public var fraction: Double
}

public struct PackSkip: Sendable, Equatable {
    public var path: String
    public var reason: String
}

public struct PackResult: Sendable {
    public var location: URL
    public var files: [String]
    public var skipped: [PackSkip]
    public var bytes: Int64
    public var finishedAt: Date
    public var isPartial: Bool { !skipped.isEmpty }
    /// Files saved per item, for the summary rows.
    public var savedByItem: [ExportPackItem: Int]
}

public enum PackError: Error, Equatable, LocalizedError {
    case nothingToExport
    /// Every chosen file was unreadable: no empty folder or archive is made.
    case nothingReadable
    case notEnoughRoom(needed: Int64, available: Int64, volume: String)
    case cannotWrite(String)

    public var errorDescription: String? {
        switch self {
        case .nothingToExport:
            "There is nothing to export. Choose at least one item."
        case .nothingReadable:
            "Nothing could be read for this export, so nothing was saved. The slides or pictures may have been moved or deleted."
        case .notEnoughRoom(let needed, let available, let volume):
            "Not enough room to save. The pack needs about \(PackSize.text(needed)) and \(volume) has \(PackSize.text(available)) free. Nothing was written, and nothing was left behind."
        case .cannotWrite(let reason):
            "Could not write the export. \(reason) Nothing was left behind."
        }
    }
}

public enum PackSize {
    /// "86 KB", "11 MB", "1.8 GB": decimal units, no fractions below 10.
    public static func text(_ bytes: Int64) -> String {
        let b = Double(max(0, bytes))
        if b < 1000 { return "\(Int(b)) bytes" }
        let units = ["KB", "MB", "GB", "TB"]
        var value = b / 1000
        var unit = 0
        while value >= 1000, unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        let whole = value >= 10
        let shown = whole ? String(Int(value.rounded())) : String(format: "%.1f", value)
        return "\(shown) \(units[unit])"
    }
}

// MARK: - Tree for the preview

/// One line of "What will be saved": the folder or archive, folders inside it, and files, with sizes.
public struct PackTreeRow: Sendable, Hashable, Identifiable {
    public var id: String
    public var depth: Int
    public var name: String
    public var isFolder: Bool
    /// The root row is the folder or the .zip.
    public var isRoot: Bool
    public var isArchive: Bool
    public var bytes: Int64
    /// A folded run of many files ("410 more pictures").
    public var isSummary: Bool
}

extension PackPlan {
    /// The preview tree. A folder with more than `fold` files shows its first two and one line for the rest.
    public func treeRows(fold: Int = 8) -> [PackTreeRow] {
        guard !files.isEmpty else { return [] }
        var rows: [PackTreeRow] = []
        if isSingleFile, let file = files.first {
            return [PackTreeRow(id: file.path, depth: 0, name: file.path, isFolder: false, isRoot: true, isArchive: false, bytes: file.estimatedBytes, isSummary: false)]
        }
        rows.append(
            PackTreeRow(
                id: "/", depth: 0, name: container == .zip ? rootName + ".zip" : rootName, isFolder: true, isRoot: true,
                isArchive: container == .zip, bytes: estimatedBytes, isSummary: false))
        // Files grouped by their folder, folders in first-seen order, files before sub-folders.
        func build(_ prefix: [String], _ entries: [(parts: [String], file: PackPlanFile)], depth: Int) {
            var folderOrder: [String] = []
            var byFolder: [String: [(parts: [String], file: PackPlanFile)]] = [:]
            var direct: [(parts: [String], file: PackPlanFile)] = []
            for entry in entries {
                if entry.parts.count == 1 {
                    direct.append(entry)
                } else {
                    let head = entry.parts[0]
                    if byFolder[head] == nil { folderOrder.append(head) }
                    byFolder[head, default: []].append((Array(entry.parts.dropFirst()), entry.file))
                }
            }
            let shown = direct.count > fold ? Array(direct.prefix(2)) : direct
            for entry in shown {
                rows.append(
                    PackTreeRow(
                        id: entry.file.path, depth: depth, name: entry.parts[0], isFolder: false, isRoot: false, isArchive: false,
                        bytes: entry.file.estimatedBytes, isSummary: false))
            }
            if direct.count > fold {
                let rest = direct.dropFirst(2)
                rows.append(
                    PackTreeRow(
                        id: "\(prefix.joined(separator: "/"))#more", depth: depth, name: "\(rest.count) more files", isFolder: false, isRoot: false,
                        isArchive: false, bytes: rest.reduce(0) { $0 + $1.file.estimatedBytes }, isSummary: true))
            }
            for folder in folderOrder {
                let inner = byFolder[folder] ?? []
                rows.append(
                    PackTreeRow(
                        id: (prefix + [folder]).joined(separator: "/") + "/", depth: depth, name: folder, isFolder: true, isRoot: false,
                        isArchive: false, bytes: inner.reduce(0) { $0 + $1.file.estimatedBytes }, isSummary: false))
                build(prefix + [folder], inner, depth: depth + 1)
            }
        }
        build([], files.map { ($0.path.components(separatedBy: "/"), $0) }, depth: 1)
        return rows
    }
}
