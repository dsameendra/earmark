import AppCore
import FeatureSupport
import Foundation
import Observation

/// A conversation about one transcript. Answers are grounded in the transcript, the notes and the attached files (or only the
/// summary and notes), and carry the sources they were drawn from.
@MainActor @Observable
public final class ChatModel {
    public private(set) var messages: [ChatMessage] = [] { didSet { switchNotices = nil } }
    public var draft = ""
    public var scope: ChatScope = .everything
    public private(set) var isAnswering = false
    /// The answer has not started because live transcription is catching up.
    public private(set) var isWaitingForTranscription = false
    /// The answer so far while it streams.
    public private(set) var partial = ""
    /// Why the last question failed, with what can be done about it. Nothing is retried or switched by itself.
    public private(set) var failure: AIFailure?
    public var errorMessage: String? { failure?.title }
    /// Set by the page: Apple Intelligence is on and supports this transcript's language.
    @ObservationIgnored public var appleCanTakeOver = true
    @ObservationIgnored private var failedQuestion: String?
    /// How far a live transcript reached when the last answer was written.
    public private(set) var answeredUpTo: TimeInterval?
    /// Who is writing the answer now, and who wrote each earlier one (by message ID).
    public private(set) var answeringRoute: AIRoute?
    private var routes: [String: AIRoute] = [:] { didSet { switchNotices = nil } }
    /// Every provider-switch line by the ID of the question it sits above, built in one pass and dropped when the messages or
    /// routes change (before: a scan of the whole conversation per message per render).
    @ObservationIgnored private var switchNotices: [ChatMessageID: String]?
    /// How many times the notices were rebuilt (tests).
    @ObservationIgnored public private(set) var switchNoticeBuilds = 0
    public func route(of message: ChatMessage) -> AIRoute? { routes[message.id.description] }

    // MARK: Pictures (SCR-028)

    /// A screen or slide waiting to go with the next question. Already reduced to the size that is kept and sent.
    public private(set) var picture: AIImageAttachment?
    /// Why a picture could not be attached, in words.
    public private(set) var pictureNotice: String?
    /// Set when the next question would send a picture to a provider the user has not allowed pictures for: the page asks first.
    public private(set) var pictureConsentFor: AIProviderID?
    /// Who answers now; set by the page. It decides whether a picture is sent or only the text read from it.
    public var chatRoute = AIRoute.apple
    /// How each earlier question's picture was sent, by message ID.
    public private(set) var pictureNotes: [ChatMessageID: ChatPictureNote] = [:]
    @ObservationIgnored private var failedPictures: [AIImageAttachment] = []
    @ObservationIgnored private var allowedPictures: Set<AIProviderID> = []
    /// Pictures of a conversation that is not kept on disk.
    @ObservationIgnored private var heldPictures: [ChatMessageID: Data] = [:]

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
        await refreshPictureConsent()
        keepHistory = await services.settings.value(for: SettingsKey.intelligenceKeepChat, as: Bool.self) ?? true
        // An answer on its way is not in the store yet: reading now would drop what is on screen.
        guard keepHistory, !isAnswering else { return }
        let asked = generation
        let stored = (try? await services.workspace.chat.messages(for: transcriptID)) ?? []
        let recorded = await AIProvenance(store: services.settings).chatRoutes(of: transcriptID)
        let pictures = await services.workspace.chatPictures?.notes(for: transcriptID) ?? [:]
        if asked == generation {
            messages = stored
            routes.merge(recorded) { current, _ in current }
            pictureNotes.merge(pictures) { current, _ in current }
        }
    }

    public var canSend: Bool { !isAnswering && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Asks the question in the draft, with the attached picture if there is one. A picture that would be sent to a provider the
    /// user has not allowed pictures for waits for that answer first (`pictureConsentFor`); nothing leaves before it.
    public func send() {
        let question = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isAnswering, !question.isEmpty, let intelligence = services.workspace.intelligence else { return }
        if picture != nil, chatRoute.provider.canReadImages, !allowedPictures.contains(chatRoute.provider) {
            pictureConsentFor = chatRoute.provider
            return
        }
        draft = ""
        ask(question, with: intelligence)
    }

    /// The answer to "Send this picture to Anthropic?". Allowing records the consent for this provider and sends; sending text
    /// only drops the picture and sends the question.
    public func answerPictureConsent(allow: Bool) {
        guard let provider = pictureConsentFor else { return }
        pictureConsentFor = nil
        Task { [weak self] in
            guard let self else { return }
            if allow {
                await services.settings.set(AIImageConsent(provider: provider), for: AISettingsKey.imageConsent(provider))
                allowedPictures.insert(provider)
            } else {
                picture = nil
            }
            send()
        }
    }

    /// Closes the question without sending anything; the picture stays attached.
    public func cancelPictureConsent() { pictureConsentFor = nil }

    /// Reads which providers the user has allowed pictures for (Settings may have withdrawn one).
    public func refreshPictureConsent() async {
        var allowed: Set<AIProviderID> = []
        for provider in AIProviderID.allCases where provider.canReadImages {
            let stored = await services.settings.value(for: AISettingsKey.imageConsent(provider), as: AIImageConsent.self)
            if stored?.provider == provider, stored?.version == AIImageConsent.currentVersion { allowed.insert(provider) }
        }
        allowedPictures = allowed
    }

    /// Whether the question can go: a picture alone is not a question.
    public var hasPicture: Bool { picture != nil }

    /// Puts a screen or slide beside the question. `data` is any picture; it is reduced here. Replaces one already attached.
    public func attach(_ data: Data, kind: AIImageAttachment.Kind, label: String) {
        guard let compact = PictureCompression.compact(data, kind: kind, label: label) else {
            pictureNotice = "That picture could not be read, so nothing was attached."
            return
        }
        pictureNotice = nil
        picture = compact
    }

    public func removePicture() {
        picture = nil
        pictureNotice = nil
    }

    public func noteAttachFailure(_ message: String) { pictureNotice = message }

    /// The kept picture of one question: from memory when the conversation is not saved, else from disk. nil when it was removed.
    public func pictureData(of message: ChatMessage) async -> Data? {
        if let held = heldPictures[message.id] { return held }
        return await services.workspace.chatPictures?.data(of: message.id, in: message.transcriptID)
    }

    /// `provider` is for this question only ("Use Apple Intelligence for this one").
    public func ask(_ question: String, using provider: AIProviderID? = nil) {
        guard !isAnswering, let intelligence = services.workspace.intelligence else { return }
        ask(question, with: intelligence, using: provider)
    }

    /// Asks the failed question again, by the chosen provider or, for this question only, by `provider`. The question is not
    /// added to the conversation a second time.
    public func retry(using provider: AIProviderID? = nil) {
        guard !isAnswering, let question = failedQuestion, let intelligence = services.workspace.intelligence else { return }
        ask(question, with: intelligence, using: provider, isRetry: true)
    }

    private func ask(
        _ question: String, with intelligence: any IntelligenceServicing, using provider: AIProviderID? = nil, isRetry: Bool = false
    ) {
        failure = nil
        failedQuestion = nil
        // A retry asks again with the picture the failed question carried.
        let images = isRetry ? failedPictures : (picture.map { [$0] } ?? [])
        failedPictures = []
        if !isRetry {
            picture = nil
            pictureNotice = nil
        }
        partial = ""
        isAnswering = true
        var history = messages
        let user: ChatMessage
        if isRetry, let last = messages.last, last.role == .user, last.text == question {
            user = last
            history.removeLast()
        } else {
            user = ChatMessage(transcriptID: transcriptID, role: .user, text: question, scope: scope)
            messages.append(user)
        }
        let request = ChatRequest(
            transcriptID: transcriptID, question: question, scope: scope, history: history, notesMarkdown: notesProvider(),
            providerOverride: provider, images: images)
        let note = images.first.map { pictureNote(for: $0, route: provider.map { AIRoute(provider: $0) } ?? chatRoute) }
        if let note, !isRetry || pictureNotes[user.id] == nil { pictureNotes[user.id] = note }
        let scope = scope
        answeringRoute = nil
        generation += 1
        let current = generation
        let sessions = services.workspace.sessions
        let previous = sessions.generation
        let next = Task { [weak self] in
            guard let self else { return }
            if keepHistory, !isRetry { try? await services.workspace.chat.save(user) }
            if let image = images.first, let note, !isRetry { await keep(image, note: note, of: user) }
            // Another recording's answer is still being written: this one waits for it.
            await previous?.value
            guard current == generation else { return }
            await waitForTranscription(current)
            guard current == generation else { return }
            do {
                for try await event in intelligence.answer(request) {
                    guard current == generation else { return }
                    switch event {
                    case .started(let route):
                        answeringRoute = route
                        if let image = images.first { await noteDelivery(of: image, by: route, for: user) }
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
                if current == generation {
                    failedQuestion = question
                    failedPictures = images
                    failure = AIFailure.describing(
                        error, route: answeringRoute ?? chosenRoute(provider), appleCanTakeOver: appleCanTakeOver, purpose: .chat)
                }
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
        pictureNotes = [:]
        heldPictures = [:]
        picture = nil
        failedPictures = []
        draft = ""
        failure = nil
        failedQuestion = nil
        answeredUpTo = nil
    }

    public func clear() async {
        stop()
        messages = []
        routes = [:]
        pictureNotes = [:]
        heldPictures = [:]
        picture = nil
        failedPictures = []
        try? await services.workspace.chat.clear(for: transcriptID)
        await services.workspace.chatPictures?.clear(transcriptID)
        await AIProvenance(store: services.settings).clearChat(of: transcriptID)
    }

    public func dismissError() {
        failure = nil
        failedQuestion = nil
    }

    private func chosenRoute(_ override: AIProviderID?) -> AIRoute? { override.map { AIRoute(provider: $0) } }

    // MARK: Keeping pictures

    private func pictureNote(for image: AIImageAttachment, route: AIRoute) -> ChatPictureNote {
        ChatPictureNote(
            kind: image.kind, label: image.label, provider: route.provider, model: route.model,
            delivery: route.provider.canReadImages ? .picture : .text, mediaType: image.mediaType, bytes: image.png.count)
    }

    /// The picture that was sent is kept with the question, unless the conversation is not being saved: then it lives in memory
    /// until the page closes.
    private func keep(_ image: AIImageAttachment, note: ChatPictureNote, of message: ChatMessage) async {
        guard keepHistory, let store = services.workspace.chatPictures else {
            heldPictures[message.id] = image.png
            return
        }
        do {
            try await store.save(image, note: note, message: message.id, transcript: message.transcriptID)
        } catch {
            heldPictures[message.id] = image.png
        }
    }

    /// The answer's real provider is known: say what was sent to it (the picture, or the text read from it).
    private func noteDelivery(of image: AIImageAttachment, by route: AIRoute, for message: ChatMessage) async {
        var updated = pictureNote(for: image, route: route)
        updated.sent = true
        guard pictureNotes[message.id] != updated else { return }
        pictureNotes[message.id] = updated
        await services.workspace.chatPictures?.update(updated, message: message.id, transcript: message.transcriptID)
    }

    /// A line to show above `message` when the answers before it and the answer after it came from different providers.
    public func switchNotice(before message: ChatMessage) -> String? {
        guard message.role == .user else { return nil }
        if let switchNotices { return switchNotices[message.id] }
        let built = buildSwitchNotices()
        switchNotices = built
        return built[message.id]
    }

    private func buildSwitchNotices() -> [ChatMessageID: String] {
        switchNoticeBuilds += 1
        var notices: [ChatMessageID: String] = [:]
        var nextRoute: AIRoute?
        // Forward pass: the route of the nearest earlier answer for each question.
        var previous: AIRoute?
        var earlier: [ChatMessageID: AIRoute?] = [:]
        for message in messages {
            if message.role == .user { earlier[message.id] = previous }
            if message.role == .assistant { previous = route(of: message) }
        }
        // Backward pass: the route of the nearest later answer.
        for message in messages.reversed() {
            if message.role == .assistant { nextRoute = route(of: message) }
            guard message.role == .user, let now = nextRoute, let before = earlier[message.id] ?? nil, before.provider != now.provider else { continue }
            let name = IntelligenceCopy.name(now.provider)
            notices[message.id] = now.provider.isOnDevice
                ? "Changed to \(name). Answers are written on this Mac again."
                : "Changed to \(name). Earlier messages are sent too."
        }
        return notices
    }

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
