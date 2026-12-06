import AppCore
import Foundation

/// Notes and chat as files. Markdown and plain text are written here; PDF and Word reuse the transcript exporters through a
/// plain document (one paragraph per segment, no timestamps), so Sinhala and other scripts are shaped the same way.
enum PackText {
    static let notesFormats: [ExportDocumentFormat] = [.markdown, .txt, .pdf, .docx]
    static let chatFormats: [ExportDocumentFormat] = [.markdown, .txt, .pdf, .docx, .json]

    static func fileExtension(_ format: ExportDocumentFormat) -> String {
        format == .markdown ? "md" : format.rawValue
    }

    // MARK: Time text (deterministic)

    static func dateText(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let day = String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        let time = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
        return "\(day) \(time)"
    }

    // MARK: Notes

    static func notes(_ meeting: PackMeeting, format: ExportDocumentFormat, calendar: Calendar) async throws -> Data {
        let body = meeting.notes ?? ""
        let byLine = summaryLine(meeting, calendar: calendar)
        switch format {
        case .markdown, .json:
            var out = "# \(meeting.title)\n\n"
            if let byLine { out += "_\(byLine)_\n\n" }
            out += body.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
            return Data(out.utf8)
        case .txt:
            var out = meeting.title + "\n" + String(repeating: "=", count: min(60, max(3, meeting.title.count))) + "\n\n"
            if let byLine { out += byLine + "\n\n" }
            out += plain(body) + "\n"
            return Data(out.utf8)
        case .pdf, .docx:
            var lines: [(speaker: String?, text: String)] = []
            if let byLine { lines.append((nil, byLine)) }
            for line in plain(body).components(separatedBy: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.append((nil, line))
            }
            return try await rendered(title: meeting.title, lines: lines, speakers: [], format: format)
        }
    }

    private static func summaryLine(_ meeting: PackMeeting, calendar: Calendar) -> String? {
        guard let by = meeting.summaryBy else { return nil }
        guard let at = meeting.notesUpdatedAt else { return "Summary written by \(by)" }
        return "Summary written by \(by), \(dateText(at, calendar: calendar))"
    }

    /// Markdown reduced to readable plain text: markers go, lists and links stay legible.
    static func plain(_ markdown: String) -> String {
        var lines: [String] = []
        for raw in markdown.components(separatedBy: "\n") {
            var line = raw
            let trimmed = line.drop { $0 == " " }
            if trimmed.hasPrefix("#") {
                line = String(trimmed.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                let indent = line.prefix { $0 == " " }
                line = indent + "- " + trimmed.dropFirst(2)
            } else if trimmed.hasPrefix("> ") {
                line = String(trimmed.dropFirst(2))
            }
            line = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "").replacingOccurrences(of: "`", with: "")
            line = line.replacingOccurrences(of: #"\[([^\]]*)\]\(([^)]*)\)"#, with: "$1 ($2)", options: .regularExpression)
            lines.append(line)
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Chat

    static func who(_ entry: PackChatMessage, nameAI: Bool) -> String {
        switch entry.message.role {
        case .user: "You"
        case .assistant: nameAI ? (entry.answeredBy ?? "Assistant") : "Assistant"
        }
    }

    static func sourcesText(_ message: ChatMessage) -> String? {
        let labels = message.sources.map(\.label).filter { !$0.isEmpty }
        return labels.isEmpty ? nil : labels.joined(separator: ", ")
    }

    /// `pictures[i]` is the file name written for the i-th message's picture, when pictures are exported.
    static func chat(
        _ meeting: PackMeeting, messages: [PackChatMessage], format: ExportDocumentFormat, choices: ExportPackChoices,
        pictureNames: [ChatMessageID: String], calendar: Calendar
    ) async throws -> Data {
        switch format {
        case .markdown:
            var out = "# \(meeting.title): chat\n"
            for entry in messages {
                let m = entry.message
                out += "\n## \(who(entry, nameAI: choices.chatNameAI)) · \(dateText(m.createdAt, calendar: calendar))\n\n\(m.text)\n"
                if let name = pictureNames[m.id], let picture = entry.picture {
                    out += "\n![\(picture.label)](\(name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name))\n"
                }
                if choices.chatShowSources, let sources = sourcesText(m) { out += "\nSources: \(sources)\n" }
            }
            return Data(out.utf8)
        case .txt:
            var out = "\(meeting.title): chat\n\n"
            for entry in messages {
                let m = entry.message
                out += "\(who(entry, nameAI: choices.chatNameAI)) (\(dateText(m.createdAt, calendar: calendar))):\n\(m.text)\n"
                if let name = pictureNames[m.id], let picture = entry.picture { out += "[Picture: \(picture.label), file \(name)]\n" }
                if choices.chatShowSources, let sources = sourcesText(m) { out += "Sources: \(sources)\n" }
                out += "\n"
            }
            return Data(out.utf8)
        case .json:
            var list: [[String: Any]] = []
            for entry in messages {
                let m = entry.message
                var item: [String: Any] = [
                    "role": m.role.rawValue, "text": m.text, "time": dateText(m.createdAt, calendar: calendar),
                ]
                if choices.chatNameAI, m.role == .assistant, let by = entry.answeredBy { item["answeredBy"] = by }
                if choices.chatShowSources, !m.sources.isEmpty { item["sources"] = m.sources.map(\.label) }
                if let name = pictureNames[m.id] { item["picture"] = name }
                list.append(item)
            }
            let root: [String: Any] = ["transcript": meeting.title, "messages": list]
            do {
                return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            } catch {
                throw PackError.cannotWrite("The chat could not be written as JSON.")
            }
        case .pdf, .docx:
            var lines: [(speaker: String?, text: String)] = []
            var speakers: [String] = []
            for entry in messages {
                let m = entry.message
                let name = who(entry, nameAI: choices.chatNameAI)
                if !speakers.contains(name) { speakers.append(name) }
                let paragraphs = m.text.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                for (index, paragraph) in paragraphs.enumerated() { lines.append((index == 0 ? name : nil, paragraph)) }
                if paragraphs.isEmpty { lines.append((name, "")) }
                if let file = pictureNames[m.id], let picture = entry.picture { lines.append((nil, "[Picture: \(picture.label), file \(file)]")) }
                if choices.chatShowSources, let sources = sourcesText(m) { lines.append((nil, "Sources: \(sources)")) }
            }
            return try await rendered(title: meeting.title + ": chat", lines: lines, speakers: speakers, format: format)
        }
    }

    // MARK: PDF and Word through the transcript exporters

    private static func rendered(
        title: String, lines: [(speaker: String?, text: String)], speakers names: [String], format: ExportDocumentFormat
    ) async throws -> Data {
        let speakers = names.map { Speaker(name: $0, colorHex: "#808080") }
        let byName = Dictionary(uniqueKeysWithValues: speakers.map { ($0.name, $0.id) })
        var segments: [Segment] = []
        for (index, line) in lines.enumerated() {
            let t = Double(index)
            segments.append(Segment(start: t, end: t + 0.5, text: line.text.isEmpty ? " " : line.text, speakerID: line.speaker.flatMap { byName[$0] }))
        }
        if segments.isEmpty { segments.append(Segment(start: 0, end: 0.5, text: " ")) }
        let transcript = Transcript(title: title, source: .file, duration: Double(segments.count), speakers: speakers)
        let options = ExportOptions(
            format: format == .pdf ? .pdf : .docx, timestamps: .none, includeSpeakers: !speakers.isEmpty, mergeSameSpeaker: false,
            paragraphGrouping: false)
        let document = TranscriptDocument(transcript: transcript, segments: segments)
        let artifact =
            format == .pdf
            ? try await PDFExporter().export(document, options: options)
            : try await DOCXExporter().export(document, options: options)
        return artifact.data
    }
}
