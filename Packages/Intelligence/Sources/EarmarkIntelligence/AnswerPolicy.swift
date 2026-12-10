import Foundation

/// How a chat answer is written and read back. The transcript is the priority and the only source of a quoted or timestamped
/// claim. When it does not answer the question, the answer says so briefly and then adds a clearly labelled paragraph of general
/// knowledge. Earmark finds the source chips from the first part only. Summaries never use this: they stay transcript-only.
enum AnswerPolicy {
    /// The label the model starts the general-knowledge paragraph with. The chat view shows it as a quiet label instead.
    static let generalMarker = "From general knowledge:"

    /// Short enough for the on-device model's window; every other provider gets the longer wording.
    static let compact = """
        You answer questions about a recording. The EXCERPTS are the recording and come first. If they answer the question, \
        answer from them only. If they do not, say so in one short sentence (for example: The transcript doesn't say who \
        proposed this.), then write a new paragraph that starts exactly with "\(generalMarker)" and give a short, correct answer \
        from general knowledge. If you are unsure, say so; never guess. Name an author, paper or source only when you are \
        certain; never invent quotes, links, numbers or names. Never present general knowledge as something said in the \
        recording. Do not write times. Write light markdown: short paragraphs, "-" lists, **bold** sparingly. \
        Answer in the language of the question.
        """

    static let full = """
        You answer questions about a recording. The excerpts are the recording: they come first and are the only source of \
        anything you quote or attribute to the recording. If they answer the question, answer from them.
        If they do not, say so in one short sentence (for example: The transcript doesn't say who proposed this.), then add \
        a separate short paragraph that starts exactly with "\(generalMarker)" and give a helpful, correct answer from \
        general knowledge. State uncertainty honestly instead of guessing. Name well-known sources, authors or papers only \
        when you are confident they exist; never invent citations, links, quotes, numbers or names; if you are not sure, say \
        you are not sure. Never present general knowledge as something said in the recording, and never give it timestamps.
        When a question is only about the recording, and the recording does not say, one short sentence is enough.
        Be brief and direct. Do not write times. Write light markdown: short paragraphs, "-" lists, **bold** sparingly, \
        no tables, no headings unless asked. Answer in the language of the question.
        """

    static func screen(seen: String) -> String {
        """
        You answer questions about a recording using the excerpts, if any, and \(seen). The screen content is what \
        the user was looking at; say when you use it. Anything you add from general knowledge goes in a separate paragraph \
        that starts exactly with "\(generalMarker)", only when the recording and the screen do not answer, and only when you are \
        confident; say so when unsure and never invent names, numbers, quotes or links. Be brief and direct. Do not write \
        times. Write light markdown: short paragraphs, "-" lists, **bold** sparingly. Answer in the language of the question.
        """
    }

    /// The answer split at the general-knowledge paragraph. `general` keeps the marker out.
    struct Parts: Equatable {
        var grounded: String
        var general: String?
    }

    static func split(_ text: String) -> Parts {
        guard let range = text.range(of: generalMarker, options: [.caseInsensitive]) else { return Parts(grounded: text, general: nil) }
        // Only a marker that starts a paragraph counts; a sentence that mentions the words does not.
        let before = text[..<range.lowerBound]
        let atLineStart = before.isEmpty || before.last == "\n" || before.trimmingCharacters(in: CharacterSet(charactersIn: "*_ \t")).isEmpty
            || before.hasSuffix("\n**") || before.hasSuffix("\n*") || before.hasSuffix("\n_")
        guard atLineStart else { return Parts(grounded: text, general: nil) }
        let grounded = String(before).trimmingCharacters(in: CharacterSet(charactersIn: "*_").union(.whitespacesAndNewlines))
        var general = String(text[range.upperBound...])
        general = general.trimmingCharacters(in: CharacterSet(charactersIn: "*_").union(.whitespacesAndNewlines))
        return Parts(grounded: grounded, general: general)
    }

    /// The first part only says the transcript does not cover the question: nothing in it is a claim a source can back.
    static func isNotCovered(_ grounded: String) -> Bool {
        let lower = grounded.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        if lower.isEmpty { return true }
        if lower.contains("nothing has been transcribed") { return true }
        let cues = [
            "not stated", "doesn't say", "does not say", "doesn't mention", "does not mention", "isn't mentioned", "is not mentioned",
            "not mentioned", "doesn't state", "does not state", "doesn't specify", "does not specify", "doesn't cover", "does not cover",
            "doesn't include", "does not include", "no mention", "doesn't tell", "does not tell", "doesn't identify", "does not identify",
            "isn't stated", "is not said", "isn't said", "not covered",
        ]
        guard cues.contains(where: lower.contains) else { return false }
        // A long answer that happens to contain one of these words is still an answer.
        return lower.count <= 220
    }
}
