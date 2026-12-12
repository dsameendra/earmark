import AppCore
import DesignSystem
import FeatureSupport
import Foundation

/// What the save sheet is saving: the Notes page, or chat answers.
enum ObsidianExportKind: Sendable {
    case notes, chat
}

/// Which chat answers go into the note.
enum ObsidianChatSelection: Hashable, Sendable {
    case answer(ChatMessageID)
    case conversation
}

/// One answer with the question that led to it and who wrote it.
struct ObsidianChatTurn: Identifiable, Sendable {
    var question: String?
    var answer: ChatMessage
    var route: AIRoute?
    /// Apple Intelligence answers on this Mac; its general knowledge is labelled "may be wrong".
    var answeredOnDevice: Bool
    var id: ChatMessageID { answer.id }

    /// Pairs each answer with the question before it. A question that was never answered is left out.
    static func turns(
        from messages: [ChatMessage], route: (ChatMessage) -> AIRoute?, fallbackOnDevice: Bool
    ) -> [ObsidianChatTurn] {
        var question: String?
        var result: [ObsidianChatTurn] = []
        for message in messages {
            switch message.role {
            case .user:
                question = message.text
            case .assistant:
                let used = route(message)
                result.append(
                    ObsidianChatTurn(
                        question: question, answer: message, route: used, answeredOnDevice: used?.provider.isOnDevice ?? fallbackOnDevice))
                question = nil
            }
        }
        return result
    }
}

/// Writes chat answers as one Markdown note. Pure text work, so it is tested without a window.
@MainActor
enum ObsidianChatNote {
    static let directoryName = "Chat"
    static let generalKnowledgeLabel = "General knowledge, not from this transcript"
    static let mayBeWrong = "May be wrong, check it."
    private static let headingLimit = 100

    /// The note: frontmatter, a title, and for each answer its question, the answer, who wrote it and where it came from.
    static func document(turns: [ObsidianChatTurn], recordingTitle: String) -> String {
        let providers = turns.compactMap { $0.route.map(IntelligenceCopy.routeName) }.reduce(into: [String]()) { list, name in
            if !list.contains(name) { list.append(name) }
        }
        var text = frontmatter(
            title: "Chat: \(oneLine(recordingTitle, limit: headingLimit))", recording: recordingTitle,
            date: turns.first?.answer.createdAt ?? Date(), providers: providers)
        text += "# Chat: \(oneLine(recordingTitle, limit: headingLimit))\n"
        for turn in turns { text += "\n" + section(turn) }
        return text
    }

    static func frontmatter(title: String, recording: String, date: Date, providers: [String]) -> String {
        var text = "---\ntitle: \(ObsidianExportModel.yamlString(title))\ndate: \(ObsidianExportModel.dateStamp(date))\nsource: Earmark\n"
        text += "tags:\n  - earmark-chat\nrecording: \(ObsidianExportModel.yamlString(recording))\n"
        if !providers.isEmpty {
            text += "answered_by:\n" + providers.map { "  - \(ObsidianExportModel.yamlString($0))\n" }.joined()
        }
        return text + "---\n\n"
    }

    private static func section(_ turn: ObsidianChatTurn) -> String {
        var text = ""
        if let question = turn.question?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty {
            let line = oneLine(question, limit: headingLimit)
            text += "## \(line)\n\n"
            if line != question { text += quote(question) + "\n\n" }
        } else {
            text += "## Answer\n\n"
        }
        text += answer(turn.answer.text, onDevice: turn.answeredOnDevice) + "\n"
        let footer = footerLine(turn)
        if !footer.isEmpty { text += "\n\(footer)\n" }
        return text
    }

    /// The answer as written, with what the recording said kept apart from what was added from general knowledge, as in the app.
    static func answer(_ text: String, onDevice: Bool) -> String {
        let parts = AnswerSections.split(text, marker: AnswerBody.generalMarker)
        var result = demoteHeadings(parts.grounded.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let general = parts.general else { return result }
        let label = onDevice ? "\(generalKnowledgeLabel). \(mayBeWrong)" : generalKnowledgeLabel
        if !result.isEmpty { result += "\n\n" }
        result += "**\(label)**"
        if !general.isEmpty { result += "\n\n" + demoteHeadings(general) }
        return result
    }

    /// An answer sits under a second-level heading, so its own headings move down two levels (and stay out of code blocks).
    static func demoteHeadings(_ text: String) -> String {
        var inFence = false
        var lines: [String] = []
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { inFence.toggle() }
            let hashes = line.prefix(while: { $0 == "#" }).count
            if !inFence, (1...6).contains(hashes), line.dropFirst(hashes).first == " " {
                lines.append(String(repeating: "#", count: min(6, hashes + 2)) + line.dropFirst(hashes))
            } else {
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
    }

    /// "Answered by Apple Intelligence · Sources: 12:52, Slide 12", in italics. Empty when there is neither.
    private static func footerLine(_ turn: ObsidianChatTurn) -> String {
        var parts: [String] = []
        if let route = turn.route { parts.append("Answered by \(inline(IntelligenceCopy.routeName(route)))") }
        let labels = turn.answer.sources.map { inline($0.label) }
        if !labels.isEmpty { parts.append("Sources: " + labels.joined(separator: ", ")) }
        return parts.isEmpty ? "" : "*" + parts.joined(separator: " · ") + "*"
    }

    /// File and provider names can hold characters Markdown reads as formatting.
    static func inline(_ text: String) -> String {
        var result = ""
        for character in text where character != "\n" {
            if "\\*_[]`<>".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }

    static func oneLine(_ text: String, limit: Int) -> String {
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    private static func quote(_ text: String) -> String {
        text.components(separatedBy: .newlines).map { $0.isEmpty ? ">" : "> \($0)" }.joined(separator: "\n")
    }

    /// A proposed file name: the question for one answer, the recording for the whole conversation.
    static func defaultName(turns: [ObsidianChatTurn], whole: Bool, recordingTitle: String) -> String {
        let date = ObsidianExportModel.dateStamp(turns.first?.answer.createdAt ?? Date())
        if !whole, let question = turns.first?.question, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // A question mark would become a dash in the file name; the question reads fine without it.
            let name = oneLine(question, limit: 60).replacingOccurrences(of: "?", with: "")
            return "\(ObsidianExportModel.noteFileName(name)) - \(date)"
        }
        return "\(ObsidianExportModel.noteFileName(recordingTitle)) - Chat - \(date)"
    }
}
