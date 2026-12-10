import AppCore
import Foundation

/// Limits and clock for planning. Injected so tests can use tiny decks and a fixed day.
public struct PackPolicy: Sendable {
    /// A PDF deck estimated above this many bytes asks before it is written.
    public var largeDeckBytes: Int64
    /// The split size of "Split into PDFs".
    public var splitPages: Int
    /// A reduced picture is at most this many points wide.
    public var reducedWidth: Int
    /// A zip holding more video than this is warned about (decimal bytes: 1 GB).
    public var largeVideoBytes: Int64
    public var calendar: Calendar
    public var now: Date
    public init(
        largeVideoBytes: Int64 = 1_000_000_000, largeDeckBytes: Int64 = 500_000_000, splitPages: Int = 100, reducedWidth: Int = 1600, calendar: Calendar = Calendar(identifier: .gregorian),
        now: Date = Date()
    ) {
        self.largeVideoBytes = largeVideoBytes
        self.largeDeckBytes = largeDeckBytes
        self.splitPages = splitPages
        self.reducedWidth = reducedWidth
        self.calendar = calendar
        self.now = now
    }
}

public enum PackNaming {
    /// `base` made unique against `taken` (case-insensitive) with ` (2)`, ` (3)`. A dot in a folder name is not an extension.
    static func unique(_ base: String, taken: inout Set<String>) -> String {
        var candidate = base
        var counter = 2
        while taken.contains(candidate.lowercased()) {
            candidate = "\(base) (\(counter))"
            counter += 1
        }
        taken.insert(candidate.lowercased())
        return candidate
    }

    public static func dayText(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%02d-%02d-%02d", total / 3600, total / 60 % 60, total % 60)
    }
}

public enum ExportPackPlanner {
    // MARK: Availability

    /// Whether `item` can be exported for these meetings, with the words shown beside it.
    public static func availability(_ item: ExportPackItem, in meetings: [PackMeeting], chatSelection: Set<ChatMessageID>? = nil) -> PackAvailability {
        let many = meetings.count > 1
        func among(_ count: Int) -> String { "In \(count) of \(meetings.count) meetings" }
        switch item {
        case .transcript:
            let withText = meetings.filter { !$0.document.segments.isEmpty }
            guard !withText.isEmpty else { return .unavailable(reason: "This transcript has no text yet.") }
            if many {
                let minutes = Int(withText.reduce(0) { $0 + $1.document.transcript.duration } / 60)
                let length = minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) min" : "\(minutes) min"
                return .available(detail: "\(withText.count) transcripts, \(length)")
            }
            let t = withText[0].document
            let speakers = t.transcript.speakers.count
            let minutes = max(1, Int((t.transcript.duration / 60).rounded()))
            let who = speakers == 1 ? "1 speaker" : "\(speakers) speakers"
            return .available(detail: "\(who), \(minutes) min, \(t.segments.count) segments")
        case .notes:
            let with = meetings.filter(\.hasNotes)
            guard !with.isEmpty else {
                return .unavailable(reason: many ? "None of these has notes or a summary yet." : "No notes or summary yet. Write some, or choose Summarise.")
            }
            if many { return .available(detail: among(with.count)) }
            return .available(detail: with[0].summaryBy == nil ? "Your notes" : "Your notes and the AI summary")
        case .chat:
            let counts = meetings.map { messages(of: $0, selection: chatSelection).count }
            let total = counts.reduce(0, +)
            guard total > 0 else {
                return .unavailable(reason: many ? "None of these has a chat yet." : "No chat yet. Ask a question in the Chat tab first.")
            }
            if many { return .available(detail: "\(among(counts.filter { $0 > 0 }.count)), \(total) messages") }
            return .available(detail: "\(total) message\(total == 1 ? "" : "s"), with sources and the AI that answered")
        case .slidesAdded:
            let decks = meetings.map { $0.decks(.added) }
            let with = decks.filter { !$0.isEmpty }
            guard !with.isEmpty else {
                return .unavailable(reason: many ? "None of these has slides or files attached." : "Nothing is attached. Add slides or files on the Slides tab.")
            }
            let files = with.reduce(0) { $0 + $1.count }
            if many { return .available(detail: "\(among(with.count)), \(files) files") }
            return .available(detail: "\(files) file\(files == 1 ? "" : "s") attached to the meeting")
        case .video:
            return videoAvailability(meetings)
        case .slidesCaptured:
            let decks = meetings.map { $0.decks(.captured) }
            let with = decks.filter { !$0.isEmpty }
            guard !with.isEmpty else {
                return .unavailable(reason: many ? "None of these has slides captured automatically." : "No slides were captured automatically during this meeting.")
            }
            let slides = with.reduce(0) { $0 + $1.reduce(0) { $0 + $1.pageCount } }
            if many { return .available(detail: "\(among(with.count)), \(slides) slides") }
            return .available(detail: "\(slides) slide\(slides == 1 ? "" : "s") taken during the meeting")
        }
    }

    private static func videoAvailability(_ meetings: [PackMeeting]) -> PackAvailability {
        let withVideo = meetings.compactMap(\.video)
        if !withVideo.isEmpty {
            let bytes = withVideo.reduce(Int64(0)) { $0 + $1.bytes }
            if meetings.count > 1 { return .available(detail: "In \(withVideo.count) of \(meetings.count) meetings, \(PackSize.text(bytes)) in all") }
            return .available(detail: "The recording as it is (\(withVideo[0].fileExtension.uppercased())), \(PackSize.text(bytes))")
        }
        var audio = 0
        var missing = 0
        for meeting in meetings {
            switch meeting.media {
            case .file: audio += 1
            case .missing: missing += 1
            case .none: break
            }
        }
        if meetings.count > 1 {
            var parts: [String] = []
            if audio > 0 { parts.append("\(audio) audio only") }
            if missing > 0 { parts.append("\(missing) with the media missing") }
            let extra = parts.isEmpty ? "" : " (" + parts.joined(separator: ", ") + ")"
            return .unavailable(reason: "None of these has a video recording" + extra + ".")
        }
        switch meetings.first?.media ?? .none {
        case .file: return .unavailable(reason: "Audio only. This recording has no video.")
        case .missing: return .unavailable(reason: "Media missing. The recording file cannot be found; relink it from the Library.")
        case .none: return .unavailable(reason: "No recording. This transcript was saved without audio or video.")
        }
    }

    /// Whether merging transcripts into one file makes sense for this transcript format, and why not.
    public static func mergeUnavailableReason(for format: ExportFormat) -> String? {
        [.markdown, .txt].contains(format) ? nil : "Merging works with Markdown and plain text. The other formats stay one file per meeting."
    }

    static func messages(of meeting: PackMeeting, selection: Set<ChatMessageID>?) -> [PackChatMessage] {
        guard let selection else { return meeting.chat }
        return meeting.chat.filter { selection.contains($0.message.id) }
    }

    // MARK: Plan

    /// The files an export will write, with sizes: measured for text, estimated for slides.
    /// - Parameter largeDeckDecided: the user already chose what to do with a large deck (`choices.largeDeck` applies).
    public static func plan(
        meetings: [PackMeeting], choices: ExportPackChoices, chatSelection: Set<ChatMessageID>? = nil, rootName override: String? = nil,
        largeDeckDecided: Bool = false, policy: PackPolicy = PackPolicy(), exporter: any Exporter = ExportService()
    ) async throws -> PackPlan {
        var files: [PackPlanFile] = []
        var issues: [PackIssue] = []
        let many = meetings.count > 1
        var folders: [String] = []
        var taken = Set<String>()
        for meeting in meetings {
            folders.append(many ? PackNaming.unique(FileNames.sanitize(meeting.title), taken: &taken) : "")
        }
        func path(_ meeting: Int, _ name: String) -> String { many ? "\(folders[meeting])/\(name)" : name }

        let items = choices.included
        let tFormat = choices.transcript.format
        let mergeReason = mergeUnavailableReason(for: tFormat)
        let merged = many && choices.mergeTranscripts && mergeReason == nil

        if items.contains(.transcript) {
            var total: Int64 = 0
            for (index, meeting) in meetings.enumerated() where !meeting.document.segments.isEmpty {
                try Task.checkCancellation()
                let size = Int64(try await exporter.export(meeting.document, options: choices.transcript).data.count)
                total += size
                if !merged {
                    files.append(
                        PackPlanFile(
                            path: path(index, "Transcript.\(tFormat.fileExtension)"), kind: .transcript, item: .transcript, estimatedBytes: size,
                            meeting: index, work: .transcript(meeting: index)))
                }
            }
            if merged, total > 0 {
                files.append(
                    PackPlanFile(
                        path: "Transcripts.\(tFormat.fileExtension)", kind: .mergedTranscripts, item: .transcript, estimatedBytes: total, meeting: nil,
                        work: .mergedTranscripts))
            }
        }

        if items.contains(.notes) {
            let format = PackText.notesFormats.contains(choices.notesFormat) ? choices.notesFormat : .markdown
            for (index, meeting) in meetings.enumerated() where meeting.hasNotes {
                try Task.checkCancellation()
                let data = try await PackText.notes(meeting, format: format, calendar: policy.calendar)
                files.append(
                    PackPlanFile(
                        path: path(index, "Notes and summary.\(PackText.fileExtension(format))"), kind: .notes, item: .notes,
                        estimatedBytes: Int64(data.count), meeting: index, work: .notes(meeting: index)))
            }
        }

        if items.contains(.chat) {
            let format = PackText.chatFormats.contains(choices.chatFormat) ? choices.chatFormat : .markdown
            for (index, meeting) in meetings.enumerated() {
                let messages = messages(of: meeting, selection: chatSelection)
                guard !messages.isEmpty else { continue }
                try Task.checkCancellation()
                var pictureNames: [ChatMessageID: String] = [:]
                var pictureFiles: [PackPlanFile] = []
                if choices.chatIncludePictures {
                    var number = 0
                    for (position, entry) in messages.enumerated() {
                        guard let picture = entry.picture, FileManager.default.fileExists(atPath: picture.url.path) else { continue }
                        number += 1
                        let name = String(format: "Chat pictures/%03d %@.%@", number, FileNames.sanitize(picture.label, fallback: "Picture"), picture.fileExtension)
                        pictureNames[entry.message.id] = name
                        let message = meeting.chat.firstIndex { $0.message.id == entry.message.id } ?? position
                        pictureFiles.append(
                            PackPlanFile(
                                path: path(index, name), kind: .chatPicture, item: .chat, estimatedBytes: fileSize(picture.url), meeting: index,
                                work: .chatPicture(meeting: index, message: message, name: name)))
                    }
                }
                let data = try await PackText.chat(
                    meeting, messages: messages, format: format, choices: choices, pictureNames: pictureNames, calendar: policy.calendar)
                files.append(
                    PackPlanFile(
                        path: path(index, "Chat.\(PackText.fileExtension(format))"), kind: .chat, item: .chat, estimatedBytes: Int64(data.count),
                        meeting: index, work: .chat(meeting: index)))
                files += pictureFiles
            }
        }

        for (index, meeting) in meetings.enumerated() {
            let wantAdded = items.contains(.slidesAdded) && !meeting.decks(.added).isEmpty
            let wantCaptured = items.contains(.slidesCaptured) && !meeting.decks(.captured).isEmpty
            guard wantAdded || wantCaptured else { continue }
            let added = wantAdded ? scan(meeting.decks(.added), issues: &issues) : []
            let captured = wantCaptured ? scan(meeting.decks(.captured), issues: &issues) : []
            let combine =
                choices.combineSlides && wantAdded && wantCaptured && choices.addedSlidesFormat == .pdfDeck
                && choices.capturedSlidesFormat == .pdfDeck && !added.isEmpty && !captured.isEmpty
            if combine {
                let sources = added + captured
                slidesPDF(
                    name: "Slides", item: .slidesAdded, sources: sources, ordered: true, meeting: index, path: { path(index, "Slides/\($0)") },
                    choices: choices, decided: largeDeckDecided, policy: policy, files: &files, issues: &issues, picturesFallback: nil)
                continue
            }
            for (origin, sources, format) in [
                (PackSlideOrigin.added, added, choices.addedSlidesFormat), (.captured, captured, choices.capturedSlidesFormat),
            ] where !sources.isEmpty {
                let item: ExportPackItem = origin == .added ? .slidesAdded : .slidesCaptured
                let label = origin == .added ? "Slides added" : "Slides captured"
                if format == .pdfDeck {
                    slidesPDF(
                        name: label, item: item, sources: sources, ordered: false, meeting: index, path: { path(index, "Slides/\($0)") },
                        choices: choices, decided: largeDeckDecided, policy: policy, files: &files, issues: &issues,
                        picturesFallback: { slidePictures(label: label, item: item, sources: sources, meeting: index, path: { path(index, "Slides/\($0)") }) })
                } else {
                    files += slidePictures(label: label, item: item, sources: sources, meeting: index, path: { path(index, "Slides/\($0)") })
                }
            }
        }

        if items.contains(.video) {
            for (index, meeting) in meetings.enumerated() {
                guard let video = meeting.video else { continue }
                try Task.checkCancellation()
                files.append(
                    PackPlanFile(
                        path: path(index, "Recording.\(video.fileExtension)"), kind: .video, item: .video, estimatedBytes: video.bytes, meeting: index,
                        work: .video(meeting: index)))
                if choices.videoCaptions, !meeting.document.segments.isEmpty {
                    var options = choices.transcript
                    options.format = .srt
                    let size = Int64(try await exporter.export(meeting.document, options: options).data.count)
                    files.append(
                        PackPlanFile(
                            path: path(index, "Recording.srt"), kind: .videoCaptions, item: .video, estimatedBytes: size, meeting: index,
                            work: .videoCaptions(meeting: index)))
                }
            }
        }

        let first = meetings.first
        let day = PackNaming.dayText(many ? policy.now : (first?.date ?? policy.now), calendar: policy.calendar)
        let base = many ? "\(meetings.count) meetings" : FileNames.sanitize(first?.title ?? "Export")
        var root = "\(base) \(day)"
        if let override, !override.trimmingCharacters(in: .whitespaces).isEmpty { root = FileNames.sanitize(override, fallback: root) }

        var plan = PackPlan(
            rootName: root, container: choices.container, files: files, issues: issues, isSingleFile: false, meetingCount: meetings.count,
            meetings: meetings, choices: choices, chatSelection: chatSelection)
        plan.largeVideoBytes = policy.largeVideoBytes
        if files.count == 1, choices.container == .folder, !many, let only = files.first, only.kind != .slidePicture, only.kind != .chatPicture {
            plan.isSingleFile = true
            let title = FileNames.sanitize(first?.title ?? "Export")
            let name = (only.path as NSString).lastPathComponent
            plan.files[0].path = "\(title) - \(name)"
            plan.rootName = plan.files[0].path
        }
        return plan
    }

    // MARK: Slides

    /// Pages that exist on disk; what is gone becomes an issue.
    private static func scan(_ decks: [PackDeck], issues: inout [PackIssue]) -> [SlideSource] {
        var out: [SlideSource] = []
        let fm = FileManager.default
        for deck in decks.sorted(by: { $0.createdAt < $1.createdAt }) {
            var pages: [Int] = []
            var missing: [String] = []
            switch deck.kind {
            case .pdf:
                if fm.fileExists(atPath: deck.location.path) { pages = Array(0..<deck.pageCount) } else { missing = [deck.title] }
            case .images:
                for index in 0..<deck.pageCount {
                    if fm.fileExists(atPath: deck.pictureURL(index).path) { pages.append(index) } else { missing.append("\(deck.title), slide \(index + 1)") }
                }
            }
            if !missing.isEmpty {
                let total = deck.kind == .pdf ? 1 : deck.pageCount
                issues.append(.missingFiles(deck: deck.title, missing: missing.count, of: total, names: Array(missing.prefix(5))))
            }
            if !pages.isEmpty { out.append(SlideSource(deck: deck, pages: pages)) }
        }
        return out
    }

    static func fileSize(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private static func pageBytes(_ source: SlideSource) -> Int64 {
        switch source.deck.kind {
        case .pdf:
            let count = max(1, source.deck.pageCount)
            return fileSize(source.deck.location) * Int64(source.pages.count) / Int64(count)
        case .images:
            return source.pages.reduce(Int64(0)) { sum, page in
                sum + fileSize(source.deck.pictureURL(page))
            }
        }
    }

    /// Estimated size of a reduced picture page.
    static let reducedPageBytes: Int64 = 500_000

    private static func slidesPDF(
        name: String, item: ExportPackItem, sources: [SlideSource], ordered: Bool, meeting: Int, path: (String) -> String,
        choices: ExportPackChoices, decided: Bool, policy: PackPolicy, files: inout [PackPlanFile], issues: inout [PackIssue],
        picturesFallback: (() -> [PackPlanFile])?
    ) {
        let slides = sources.reduce(0) { $0 + $1.pages.count }
        let full = sources.reduce(Int64(0)) { $0 + pageBytes($1) }
        let large = full > policy.largeDeckBytes
        var choice = ExportLargeDeckChoice.keepFull
        if large {
            let reducible = sources.contains { $0.deck.kind != .pdf }
            if decided {
                choice = choices.largeDeck
            } else {
                choice = reducible ? .reduce : .keepFull
                issues.append(.largeDeck(item: item, slides: slides, bytes: full, reducible: reducible))
            }
        }
        if choice == .imagesOnly, let picturesFallback {
            files += picturesFallback()
            return
        }
        let reduce = choice == .reduce
        let size: Int64
        if reduce {
            size = sources.reduce(Int64(0)) { sum, s in
                sum + (s.deck.kind == .pdf ? pageBytes(s) : min(pageBytes(s), Int64(s.pages.count) * reducedPageBytes))
            }
        } else {
            size = full
        }
        if choice == .split {
            let ordered = flatten(sources, ordered: ordered)
            let parts = stride(from: 0, to: ordered.count, by: policy.splitPages).map { Array(ordered[$0..<min($0 + policy.splitPages, ordered.count)]) }
            for (number, part) in parts.enumerated() {
                let group = regroup(part)
                let bytes = group.reduce(Int64(0)) { $0 + pageBytes($1) }
                files.append(
                    PackPlanFile(
                        path: path("\(name) part \(number + 1).pdf"), kind: .slidesPDF, item: item, estimatedBytes: bytes, meeting: meeting,
                        work: .slidesPDF(decks: group, reduce: false)))
            }
            return
        }
        let groups = ordered ? regroup(flatten(sources, ordered: true)) : sources
        files.append(
            PackPlanFile(
                path: path("\(name).pdf"), kind: .slidesPDF, item: item, estimatedBytes: size, meeting: meeting,
                work: .slidesPDF(decks: groups, reduce: reduce)))
    }

    /// Pages as (deck, page) pairs, in deck order or by time when `ordered`. Pages without a time come first, in order.
    private static func flatten(_ sources: [SlideSource], ordered: Bool) -> [(deck: PackDeck, page: Int)] {
        var pairs: [(deck: PackDeck, page: Int)] = []
        for source in sources { for page in source.pages { pairs.append((source.deck, page)) } }
        guard ordered else { return pairs }
        return pairs.enumerated().sorted {
            let a = $0.element.deck.times[$0.element.page] ?? -1
            let b = $1.element.deck.times[$1.element.page] ?? -1
            return (a, $0.offset) < (b, $1.offset)
        }.map(\.element)
    }

    /// Consecutive pages of one deck become one source again, so the writer opens each file once per run.
    private static func regroup(_ pairs: [(deck: PackDeck, page: Int)]) -> [SlideSource] {
        var out: [SlideSource] = []
        for pair in pairs {
            if var last = out.last, last.deck.id == pair.deck.id {
                last.pages.append(pair.page)
                out[out.count - 1] = last
            } else {
                out.append(SlideSource(deck: pair.deck, pages: [pair.page]))
            }
        }
        return out
    }

    private static func slidePictures(label: String, item: ExportPackItem, sources: [SlideSource], meeting: Int, path: (String) -> String) -> [PackPlanFile] {
        var out: [PackPlanFile] = []
        var number = 0
        for source in sources {
            for page in source.pages {
                number += 1
                var name = String(format: "%03d", number)
                if let time = source.deck.times[page] {
                    name += " " + PackNaming.clock(time)
                } else if sources.count > 1 || source.deck.origin == .added {
                    name += " " + FileNames.sanitize(source.deck.title, fallback: "Slides") + " p\(page + 1)"
                }
                let bytes = source.deck.kind == .images ? pageBytes(SlideSource(deck: source.deck, pages: [page])) : 300_000
                out.append(
                    PackPlanFile(
                        path: path("\(label)/\(name).png"), kind: .slidePicture, item: item, estimatedBytes: bytes, meeting: meeting,
                        work: .slidePictures(deck: SlideSource(deck: source.deck, pages: [page]))))
            }
        }
        return out
    }
}
