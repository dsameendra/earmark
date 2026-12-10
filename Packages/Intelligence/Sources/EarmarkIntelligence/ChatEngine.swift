import AppCore
import Foundation

/// Grounded question answering: pick the few passages that matter, let the model answer from them only, then work out the
/// sources from what was supplied (the model's own timestamps are not trusted).
struct ChatEngine: Sendable {
    let model: any GenerativeModel
    var embeddingFactory: @Sendable (String?) -> (any SentenceEmbedding)? = { code in
        let e = NaturalLanguageEmbedding(languageCode: code)
        return e.isAvailable ? e : nil
    }

    struct Material: Sendable {
        var lines: [TranscriptLine]
        var notes: String
        var files: [(attachment: Attachment, pages: [AttachmentPage])]
        var languageCode: String?
    }

    /// Passages in reading order: transcript windows by time, then notes, then file pages.
    func chunks(_ material: Material, scope: ChatScope) -> [TextChunk] {
        var out: [TextChunk] = []
        if scope == .everything {
            var window: [TranscriptLine] = []
            var tokens = 0
            func flush() {
                guard let first = window.first else { return }
                out.append(
                    TextChunk(
                        text: window.map(\.rendered).joined(separator: "\n"),
                        source: ChatSource(kind: .transcript, label: TranscriptText.clock(first.start), time: first.start), order: first.start))
                window = []
                tokens = 0
            }
            for line in material.lines {
                let cost = TokenEstimate.tokens(line.rendered)
                if tokens + cost > 260, !window.isEmpty { flush() }
                window.append(line)
                tokens += cost
            }
            flush()
        }
        var position = 1_000_000.0
        for block in Self.blocks(material.notes, tokens: 240) {
            out.append(TextChunk(text: block, source: ChatSource(kind: .notes, label: "Notes"), order: position))
            position += 1
        }
        if scope == .everything {
            for (attachment, pages) in material.files where attachment.usedInContext {
                for page in pages {
                    for (part, block) in Self.blocks(page.text, tokens: 300).enumerated() {
                        let label = attachment.role == .slides ? "Slide \(page.index + 1)" : "\(attachment.title) p.\(page.index + 1)"
                        out.append(
                            TextChunk(
                                text: "\(label): \(block)",
                                source: ChatSource(kind: .page, label: label, attachmentID: attachment.id, page: page.index),
                                order: 2_000_000 + Double(page.index) + Double(part) * 0.01))
                    }
                }
            }
        }
        return out
    }

    /// Splits text into paragraph blocks of about `tokens` tokens.
    static func blocks(_ text: String, tokens: Int) -> [String] {
        let paragraphs = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        var result: [String] = []
        var current = ""
        for paragraph in paragraphs {
            if TokenEstimate.tokens(current + "\n" + paragraph) > tokens, !current.isEmpty {
                result.append(current)
                current = ""
            }
            current += (current.isEmpty ? "" : "\n") + paragraph
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// The transcript passages a time or "so far" question is about, most important first. Word search would miss them:
    /// "Catch me up" shares no words with what was said. Empty means search as usual.
    func routed(_ route: ChatRoute, material: Material, budget: Int) -> [TextChunk] {
        guard let end = material.lines.last?.end else { return [] }
        var spoken = material
        spoken.notes = ""
        spoken.files = []
        switch route {
        case .search:
            return []
        case .recent(let seconds, _):
            spoken.lines = material.lines.filter { $0.end >= end - seconds }
            // Newest first, so a window too long for the model keeps its latest part.
            return chunks(spoken, scope: .everything).reversed()
        case .decisions, .actions:
            let all = chunks(spoken, scope: .everything)
            if all.reduce(0, { $0 + $1.tokens }) <= budget { return all }
            // Too long to read whole: the latest passage, then the ones that sound like a decision or a promise.
            let latest = Array(all.suffix(1))
            let cues = Retriever.rank(question: route.cues, chunks: all, limit: 24)
            return latest + cues.filter { !latest.contains($0) }
        }
    }

    func answer(
        request: ChatRequest, material: Material, pictures: ChatPictures = ChatPictures()
    ) -> AsyncThrowingStream<ChatEvent, any Error> {
        let model = model
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let all = chunks(material, scope: request.scope)
                    let upTo = material.lines.last?.end
                    // A picture is something to answer from even when nothing has been said yet.
                    guard !all.isEmpty || !pictures.isEmpty else {
                        let text = request.scope == .summaryAndNotes
                            ? "There is no summary or notes yet. Write notes or summarise the recording first."
                            : "Nothing has been transcribed yet."
                        continuation.yield(.finished(text: text, sources: [], upTo: upTo))
                        continuation.finish()
                        return
                    }
                    let route = request.scope == .everything ? ChatRoute(question: request.question) : .search
                    // "Catch me up" is about the transcript alone: earlier turns would only be repeated.
                    let history = route.isQuickAction ? [] : Array(request.history.suffix(4))
                    let historyTokens = history.reduce(0) { $0 + TokenEstimate.tokens($1.text) }
                    let readTokens = pictures.readTexts.reduce(0) { $0 + TokenEstimate.tokens($1.text) }
                    let reserve = 700 + 900 + historyTokens + readTokens + TokenEstimate.tokens(request.question)
                    var budget = max(400, model.contextTokens - reserve)
                    if let limit = model.chatInputLimit { budget = min(budget, limit) }
                    var pool = routed(route, material: material, budget: budget)
                    if pool.isEmpty {
                        let ranked = Retriever.rank(
                            question: request.question, chunks: all, limit: 24, embedding: embeddingFactory(material.languageCode))
                        // When nothing matches the words, a few passages (notes first) let the model judge for itself that the
                        // transcript is silent; it is not left to answer blind.
                        let notes = all.filter { $0.source.kind == .notes }
                        pool = ranked.isEmpty ? Array((notes + all.filter { $0.source.kind != .notes }).prefix(4)) : ranked
                    }
                    var used: [TextChunk] = []
                    for chunk in pool {
                        guard chunk.tokens <= budget else { continue }
                        used.append(chunk)
                        budget -= chunk.tokens
                    }
                    // Nothing fits or matches: the model still answers, from general knowledge, and says the transcript is silent.
                    let excerpts = used.sorted { $0.order < $1.order }.map { "[\($0.source.label)] \($0.text)" }.joined(separator: "\n\n")
                    var final = ""
                    for try await partial in model.answer(
                        question: route.prompt(for: request.question), excerpts: excerpts, history: history, pictures: pictures) {
                        try Task.checkCancellation()
                        final = partial
                        continuation.yield(.partial(partial))
                    }
                    // A cancelled stream just ends: it must not pass for a finished answer.
                    try Task.checkCancellation()
                    continuation.yield(.finished(text: final, sources: Self.sources(for: final, among: used), upTo: upTo))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// The supplied passages that the answer visibly draws on (shared words), strongest first, at most four, in reading order.
    static func sources(for answer: String, among used: [TextChunk]) -> [ChatSource] {
        // Only the part that speaks about the recording can have sources; general knowledge never does.
        let grounded = AnswerPolicy.split(answer).grounded
        if AnswerPolicy.isNotCovered(grounded) { return [] }
        let words = Set(Words.content(grounded).map(Retriever.stem))
        guard !words.isEmpty else { return [] }
        let scored = used.map { chunk -> (TextChunk, Int) in
            (chunk, Set(Words.content(chunk.text).map(Retriever.stem)).intersection(words).count)
        }.filter { $0.1 >= 2 }
        var seen = Set<String>()
        return scored.sorted { $0.1 > $1.1 }.prefix(4).sorted { $0.0.order < $1.0.order }.compactMap { entry in
            seen.insert(entry.0.source.id).inserted ? entry.0.source : nil
        }
    }
}

/// How a question picks what to read. Recognised in English; anything else is answered by word search as before.
enum ChatRoute: Equatable, Sendable {
    case search
    /// The last `seconds` of the transcript. `summary` replaces the question with a request for what was said.
    case recent(seconds: TimeInterval, summary: Bool)
    case decisions
    case actions

    private static let catchUpSeconds: TimeInterval = 300
    private static let spelled: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
        "fifteen": 15, "twenty": 20, "thirty": 30, "few": 5, "couple": 2,
    ]

    init(question: String) {
        let words = Words.tokens(question)
        let text = words.joined(separator: " ")
        if text == "catch me up" || text == "what did i miss" {
            self = .recent(seconds: Self.catchUpSeconds, summary: true)
        } else if text == "decisions so far" {
            self = .decisions
        } else if text == "action items so far" {
            self = .actions
        } else if let minutes = Self.minutes(in: words, hyphenated: question.lowercased().contains("last-minute")) {
            self = .recent(seconds: TimeInterval(minutes * 60), summary: false)
        } else {
            self = .search
        }
    }

    /// "the last five minutes", "past 10 minutes", "last few minutes", "last minute".
    private static func minutes(in words: [String], hyphenated: Bool) -> Int? {
        for (index, word) in words.enumerated() where word == "last" || word == "past" {
            var rest = Array(words.dropFirst(index + 1).prefix(4))
            if rest.first == "minute" {
                if !hyphenated, Self.namesAWindow(words, at: index) { return 1 }
                continue
            }
            guard let unit = rest.firstIndex(where: { $0 == "minutes" || $0 == "minute" || $0 == "mins" }) else { continue }
            rest = rest.prefix(unit).filter { $0 != "of" && $0 != "a" }
            guard rest.count == 1, let count = Int(rest[0]) ?? spelled[rest[0]], count > 0 else { continue }
            return min(count, 600)
        }
        return nil
    }

    /// "last minute" is also an adjective ("a last minute change") and an idiom ("at the last minute"). It means a stretch
    /// of the recording only after "in", "during", "over" or "within", before "of", or at the end of the question.
    private static func namesAWindow(_ words: [String], at index: Int) -> Bool {
        var before = Array(words.prefix(index))
        if before.last == "the" { before.removeLast() }
        if before.last == "at" { return false }
        if ["in", "during", "over", "within"].contains(before.last ?? "") { return true }
        let after = words.dropFirst(index + 2).first
        return after == nil || after == "of"
    }

    var isQuickAction: Bool {
        switch self {
        case .search: false
        case .recent(_, let summary): summary
        case .decisions, .actions: true
        }
    }

    /// What the model is asked, given the user's words. It is not told what the excerpts are otherwise, and the small model
    /// stops after one item unless asked for every one.
    func prompt(for question: String) -> String {
        switch self {
        case .search:
            question
        case .recent(_, let summary):
            summary
                ? "The excerpts are the latest part of a conversation. Summarise it in three to six short points, covering each topic."
                : "The excerpts are exactly the part of the recording asked about. \(question)"
        case .decisions:
            "Read all the excerpts, then list every decision stated in them, one per line. There may be several."
        case .actions:
            "Read all the excerpts, then list each thing a person said they will do, one per line, with who and by when. "
                + "Include every such promise. Leave out what is already done and anything nobody took on."
        }
    }

    var cues: String {
        switch self {
        case .decisions: "decision decided agreed agree approve going chose confirmed"
        case .actions: "will action need todo send write post share follow deadline tomorrow monday friday week"
        case .search, .recent: ""
        }
    }
}
