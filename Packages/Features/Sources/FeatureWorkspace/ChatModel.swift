import AppCore
import FeatureSupport
import Foundation
import Observation

/// A conversation about one transcript. Answers are grounded in the transcript, the notes and the attached files (or only the
/// summary and notes), and carry the sources they were drawn from.
@MainActor @Observable
public final class ChatModel {
    public private(set) var messages: [ChatMessage] = []
    public var draft = ""
    public var scope: ChatScope = .everything
    public private(set) var isAnswering = false
    /// The answer has not started because live transcription is catching up.
    public private(set) var isWaitingForTranscription = false
    /// The answer so far while it streams.
    public private(set) var partial = ""
    public private(set) var errorMessage: String?
    /// How far a live transcript reached when the last answer was written.
    public private(set) var answeredUpTo: TimeInterval?
    /// Who is writing the answer now, and who wrote each earlier one (by message ID).
    public private(set) var answeringRoute: AIRoute?
    @ObservationIgnored private var routes: [String: AIRoute] = [:]
    public func route(of message: ChatMessage) -> AIRoute? { routes[message.id.description] }

    public let transcriptID: TranscriptID
    @ObservationIgnored private let services: AppServices
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Counts questions and stops: a stopped question's task must not touch the state of what came after it.
    @ObservationIgnored private var generation = 0
    /// Notes page text, supplied by the page's notes model on every question.
    @ObservationIgnored public var notesProvider: @MainActor () -> String = { "" }
    @ObservationIgnored private var keepHistory = true

    public init(transcriptID: TranscriptID, services: AppServices) {
        self.transcriptID = transcriptID
        self.services = services
    }

    /// The conversation of one transcript, the same object for every page that shows it.
    public static func shared(for transcriptID: TranscriptID, services: AppServices) -> ChatModel {
        services.workspace.sessions.value(for: transcriptID) { ChatModel(transcriptID: transcriptID, services: services) }
    }

    public func load() async {
        keepHistory = await services.settings.value(for: SettingsKey.intelligenceKeepChat, as: Bool.self) ?? true
        // An answer on its way is not in the store yet: reading now would drop what is on screen.
        guard keepHistory, !isAnswering else { return }
        let asked = generation
        let stored = (try? await services.workspace.chat.messages(for: transcriptID)) ?? []
        let recorded = await AIProvenance(store: services.settings).chatRoutes(of: transcriptID)
        if asked == generation {
            messages = stored
            routes.merge(recorded) { current, _ in current }
        }
    }

    public var canSend: Bool { !isAnswering && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Asks the question in the draft.
    public func send() {
        let question = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isAnswering, !question.isEmpty, let intelligence = services.workspace.intelligence else { return }
        draft = ""
        ask(question, with: intelligence)
    }

    /// `provider` is for this question only ("Use Apple Intelligence for this one").
    public func ask(_ question: String, using provider: AIProviderID? = nil) {
        guard !isAnswering, let intelligence = services.workspace.intelligence else { return }
        ask(question, with: intelligence, using: provider)
    }

    private func ask(_ question: String, with intelligence: any IntelligenceServicing, using provider: AIProviderID? = nil) {
        errorMessage = nil
        partial = ""
        isAnswering = true
        let history = messages
        let user = ChatMessage(transcriptID: transcriptID, role: .user, text: question, scope: scope)
        messages.append(user)
        let request = ChatRequest(
            transcriptID: transcriptID, question: question, scope: scope, history: history, notesMarkdown: notesProvider(),
            providerOverride: provider)
        let scope = scope
        answeringRoute = nil
        generation += 1
        let current = generation
        let sessions = services.workspace.sessions
        let previous = sessions.generation
        let next = Task { [weak self] in
            guard let self else { return }
            if keepHistory { try? await services.workspace.chat.save(user) }
            // Another recording's answer is still being written: this one waits for it.
            await previous?.value
            guard current == generation else { return }
            await waitForTranscription(current)
            guard current == generation else { return }
            do {
                for try await event in intelligence.answer(request) {
                    guard current == generation else { return }
                    switch event {
                    case .started(let route): answeringRoute = route
                    case .usage: break
                    case .partial(let text): partial = text
                    case .finished(let text, let sources, let upTo):
                        let answer = ChatMessage(transcriptID: transcriptID, role: .assistant, text: text, sources: sources, scope: scope)
                        messages.append(answer)
                        answeredUpTo = upTo
                        if let route = answeringRoute { routes[answer.id.description] = route }
                        if keepHistory { await store(answer, route: answeringRoute) }
                    }
                }
            } catch IntelligenceError.cancelled {
            } catch is CancellationError {
            } catch {
                if current == generation { errorMessage = NotesModel.describe(error) }
            }
            guard current == generation else { return }
            partial = ""
            answeringRoute = nil
            isAnswering = false
            discardIfClosed()
        }
        task = next
        sessions.generation = next
    }

    /// Live transcription comes first: an answer starts only once it has caught up. One already being written carries on.
    private func waitForTranscription(_ asked: Int) async {
        guard let behind = services.workspace.transcriptionBehind else { return }
        for await isBehind in behind() {
            guard isBehind, asked == generation else { break }
            isWaitingForTranscription = true
        }
        if asked == generation { isWaitingForTranscription = false }
    }

    /// A meeting can be finalized while its answer is written: the conversation has then moved to the final transcript.
    private func store(_ answer: ChatMessage, route: AIRoute?) async {
        var answer = answer
        if let final = await replacement() {
            let offset = await services.settings.value(for: SettingsKey.meetingLiveStartOffset(transcriptID), as: TimeInterval.self)
            answer = LiveClock.shifting(answer, by: offset ?? 0)
            answer.transcriptID = final
        }
        try? await services.workspace.chat.save(answer)
        if let route { await AIProvenance(store: services.settings).answered(answer.id, by: route, in: answer.transcriptID) }
    }

    private func replacement() async -> TranscriptID? {
        guard let draft = try? await services.transcripts.transcript(transcriptID), let meetingID = draft.meetingID,
            let meeting = try? await services.meetings.meetings().first(where: { $0.id == meetingID }),
            let final = meeting.transcriptID, final != transcriptID,
            let replacement = try? await services.transcripts.transcript(final), replacement.revisionOf == transcriptID
        else { return nil }
        return final
    }

    public func stop() {
        generation += 1
        task?.cancel()
        partial = ""
        isAnswering = false
        isWaitingForTranscription = false
    }

    /// The last page may have closed. Without kept history the conversation ends with it, once nothing is being answered.
    func pageClosed() async {
        keepHistory = await services.settings.value(for: SettingsKey.intelligenceKeepChat, as: Bool.self) ?? true
        discardIfClosed()
    }

    private func discardIfClosed() {
        guard !keepHistory, !isAnswering, !services.workspace.sessions.isShown(transcriptID) else { return }
        services.workspace.sessions.discard(transcriptID)
        // A page that comes back may still hold this object.
        messages = []
        routes = [:]
        draft = ""
        errorMessage = nil
        answeredUpTo = nil
    }

    public func clear() async {
        stop()
        messages = []
        routes = [:]
        try? await services.workspace.chat.clear(for: transcriptID)
        await AIProvenance(store: services.settings).clearChat(of: transcriptID)
    }

    public func dismissError() { errorMessage = nil }

    /// One-click questions offered while a meeting or live session is still being transcribed. `Intelligence` recognises
    /// these words and reads the matching part of the transcript.
    public static let quickActions: [(id: String, question: String)] = [
        ("catchUp", "Catch me up"), ("decisions", "Decisions so far"), ("actions", "Action items so far"),
    ]

    /// Starter questions that fit what the recording is.
    public static func suggestions(for source: TranscriptSource, hasFiles: Bool, isLive: Bool = false) -> [String] {
        if isLive { return quickActions.map(\.question) }
        return switch source {
        case .meeting, .liveCaptions:
            ["What were the action items?", "What was decided?", "Summarise what was said so far"]
        case .file:
            hasFiles
                ? ["Summarise the key concepts", "What are the deadlines?", "Quiz me on this lecture"]
                : ["Summarise the key points", "What are the deadlines?", "Quiz me on this recording"]
        case .dictation:
            ["Summarise this", "List any tasks mentioned"]
        }
    }
}
