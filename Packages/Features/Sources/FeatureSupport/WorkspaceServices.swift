import AppCore
import Foundation

/// Something in the workspace changed that other screens show (sidebar pins, Library lists, the open transcript's tabs).
public enum WorkspaceEvent: Sendable, Equatable {
    case libraryChanged
    case foldersChanged
    case notesChanged(TranscriptID)
    case attachmentsChanged(TranscriptID)
}

/// In-process change signal for the workspace. Repositories do not notify (except folders), so the models that change
/// things send here and the sidebar and open pages listen.
public final class WorkspaceEvents: Sendable {
    private let bus = Broadcaster<WorkspaceEvent>()
    public init() {}
    public func stream() -> AsyncStream<WorkspaceEvent> { bus.stream() }
    public func send(_ event: WorkspaceEvent) { bus.send(event) }
}

/// State that outlives the page showing it. A chat answer keeps being written after its page is left, so every page of one
/// transcript must find the same conversation here.
@MainActor
public final class WorkspaceSessions {
    private var values: [TranscriptID: AnyObject] = [:]
    /// The answer being written now, by whichever page asked. The on-device model writes one at a time.
    public var generation: Task<Void, Never>?
    public nonisolated init() {}
    /// How many open pages show each conversation.
    private var pages: [TranscriptID: Int] = [:]

    /// A page showing `value` opened.
    public func retain<Value: AnyObject>(_ value: Value, for id: TranscriptID) {
        pages[id, default: 0] += 1
        if values[id] == nil { values[id] = value }
    }

    public func release(_ id: TranscriptID) {
        let left = (pages[id] ?? 0) - 1
        pages[id] = left > 0 ? left : nil
    }

    public func isShown(_ id: TranscriptID) -> Bool { pages[id] != nil }

    public func discard(_ id: TranscriptID) { values[id] = nil }

    public func value<Value: AnyObject>(for id: TranscriptID, make: () -> Value) -> Value {
        if let existing = values[id] as? Value { return existing }
        let new = make()
        values[id] = new
        return new
    }
}

/// Everything the notes, slides, chat and folder features need (SCR-018 to SCR-021).
public struct WorkspaceServices: Sendable {
    public var folders: any FolderRepository
    public var notes: any NotesRepository
    public var attachments: any AttachmentRepository
    public var chat: any ChatRepository
    /// On-device summaries and chat; `nil` hides them (previews, builds without the model).
    public var intelligence: (any IntelligenceServicing)?
    /// Which providers are set up, for "Write with" and the error bars; `nil` leaves only the chosen provider.
    public var aiProviders: (any AIProviderManaging)?
    /// Copies and reads attached files; `nil` hides "Add files".
    public var files: (any AttachmentFileManaging)?
    public let events: WorkspaceEvents
    public let sessions = WorkspaceSessions()
    /// The pictures attached to chat questions, kept with the chat (SCR-028); `nil` where nothing is kept on disk (previews).
    public var chatPictures: ChatPictureStore?
    /// Deletes attached files when a transcript is permanently deleted; `nil` where there are no files on disk.
    public var attachmentPurge: AttachmentPurge?
    /// Whether live transcription is falling behind, starting with the current answer. Chat waits while it is, so
    /// transcription has the machine first. `nil` where there is no live session to watch.
    public var transcriptionBehind: (@Sendable () -> AsyncStream<Bool>)?

    public init(
        folders: any FolderRepository, notes: any NotesRepository, attachments: any AttachmentRepository, chat: any ChatRepository,
        intelligence: (any IntelligenceServicing)? = nil, files: (any AttachmentFileManaging)? = nil,
        events: WorkspaceEvents = WorkspaceEvents()
    ) {
        self.folders = folders
        self.notes = notes
        self.attachments = attachments
        self.chat = chat
        self.intelligence = intelligence
        self.files = files
        self.events = events
    }

    /// In-memory services for previews and tests.
    public static func inMemory(intelligence: (any IntelligenceServicing)? = nil, files: (any AttachmentFileManaging)? = nil) -> WorkspaceServices {
        WorkspaceServices(
            folders: InMemoryFolders(), notes: InMemoryNotes(), attachments: InMemoryAttachments(), chat: InMemoryChat(),
            intelligence: intelligence, files: files)
    }
}

// MARK: - In-memory repositories

public actor InMemoryFolders: FolderRepository {
    private var items: [Folder]
    private let bus = Broadcaster<Void>()
    public init(items: [Folder] = []) { self.items = items }
    public func folders() async throws -> [Folder] { items.sorted { $0.createdAt < $1.createdAt } }
    public func save(_ folder: Folder) async throws {
        if let index = items.firstIndex(where: { $0.id == folder.id }) { items[index] = folder } else { items.append(folder) }
        bus.send(())
    }
    public func delete(_ id: FolderID) async throws {
        items.removeAll { $0.id == id }
        bus.send(())
    }
    public nonisolated func changes() -> AsyncStream<Void> { bus.stream() }
}

public actor InMemoryNotes: NotesRepository {
    private var pages: [TranscriptID: TranscriptNotes] = [:]
    private var history: [TranscriptID: [NotesVersion]] = [:]
    public init() {}
    public func notes(for transcript: TranscriptID) async throws -> TranscriptNotes? { pages[transcript] }
    public func save(_ notes: TranscriptNotes) async throws { pages[notes.transcriptID] = notes }
    public func versions(for transcript: TranscriptID) async throws -> [NotesVersion] {
        (history[transcript] ?? []).sorted { $0.createdAt > $1.createdAt }
    }
    public func save(_ version: NotesVersion) async throws { history[version.transcriptID, default: []].append(version) }
    public func moveWorkspace(from: TranscriptID, to: TranscriptID) async throws {
        if let page = pages.removeValue(forKey: from) {
            if pages[to] == nil {
                var moved = page
                moved.transcriptID = to
                pages[to] = moved
            } else {
                history[to, default: []].append(NotesVersion(transcriptID: to, markdown: page.markdown, reason: .checkpoint))
            }
        }
        if let versions = history.removeValue(forKey: from) {
            history[to, default: []] += versions.map { var v = $0; v.transcriptID = to; return v }
        }
    }
}

public actor InMemoryAttachments: AttachmentRepository {
    private var items: [Attachment] = []
    private var pageStore: [AttachmentID: [AttachmentPage]] = [:]
    private var linkStore: [AttachmentID: [SlideLink]] = [:]
    public init() {}
    public func attachments(for transcript: TranscriptID) async throws -> [Attachment] {
        items.filter { $0.transcriptID == transcript && $0.deletedAt == nil }.sorted { $0.createdAt < $1.createdAt }
    }
    public func save(_ attachment: Attachment) async throws {
        if let index = items.firstIndex(where: { $0.id == attachment.id }) { items[index] = attachment } else { items.append(attachment) }
    }
    public func softDelete(_ id: AttachmentID) async throws {
        if let index = items.firstIndex(where: { $0.id == id }) { items[index].deletedAt = Date() }
    }
    public func pages(for attachment: AttachmentID) async throws -> [AttachmentPage] { pageStore[attachment] ?? [] }
    public func replacePages(_ pages: [AttachmentPage], for attachment: AttachmentID) async throws { pageStore[attachment] = pages }
    public func links(for attachment: AttachmentID) async throws -> [SlideLink] { (linkStore[attachment] ?? []).sorted { $0.time < $1.time } }
    public func replaceLinks(_ links: [SlideLink], for attachment: AttachmentID) async throws { linkStore[attachment] = links }
}

public actor InMemoryChat: ChatRepository {
    private var items: [ChatMessage] = []
    public init() {}
    public func messages(for transcript: TranscriptID) async throws -> [ChatMessage] {
        items.filter { $0.transcriptID == transcript }.sorted { $0.createdAt < $1.createdAt }
    }
    public func save(_ message: ChatMessage) async throws {
        if let index = items.firstIndex(where: { $0.id == message.id }) { items[index] = message } else { items.append(message) }
    }
    public func clear(for transcript: TranscriptID) async throws { items.removeAll { $0.transcriptID == transcript } }
    public func clearAll() async throws { items.removeAll() }
}

// MARK: - Scripted intelligence (tests, previews, UI tests)

/// A deterministic stand-in for the on-device model: previews, unit tests and UI tests (`-EarmarkTestIntelligence`). It can also
/// stand in for a cloud provider (`chosen`) and fail the way one does (`failure`), without any request being made.
public struct ScriptedIntelligence: IntelligenceServicing {
    public var state: IntelligenceAvailability
    public var summaryMarkdown: String
    public var answer: String
    public var answerSources: [ChatSource]
    public var unsupportedLanguages: Set<String>
    /// Who the stand-in says it is.
    public var chosen = AIRoute.apple
    /// Thrown by every request that is not run by Apple Intelligence (a request for Apple once never fails).
    public var failure: IntelligenceError?
    /// The estimate shown for a request that is not run by Apple Intelligence.
    public var estimatedDollars: Double? = 0.08
    /// Called with every chat request, so a test can see what a question carried (pictures included).
    public var onAnswer: (@Sendable (ChatRequest) -> Void)?

    public init(
        state: IntelligenceAvailability = .available,
        summaryMarkdown: String = "## Summary\nThe team agreed the plan.\n\n## Action items\n- [ ] Ana: send the notes",
        answer: String = "The release moved to September 26.", answerSources: [ChatSource] = [ChatSource(kind: .transcript, label: "00:20", time: 20)],
        unsupportedLanguages: Set<String> = ["si"]
    ) {
        self.state = state
        self.summaryMarkdown = summaryMarkdown
        self.answer = answer
        self.answerSources = answerSources
        self.unsupportedLanguages = unsupportedLanguages
    }

    /// The route for a request: `chosen`, or Apple when the request asks for it once.
    private func resolved(_ override: AIProviderID?) -> AIRoute {
        guard let override else { return chosen }
        if override == .apple { return .apple }
        return override == chosen.provider ? chosen : AIRoute(provider: override, model: Self.defaultModel(override))
    }

    private static func defaultModel(_ provider: AIProviderID) -> String? {
        switch provider {
        case .claudeAPI: "claude-sonnet-5-5"
        case .openAIAPI: "gpt-6.2-sol"
        case .chatGPTPlan: "gpt-6.2-sol"
        case .apple, .claudeCode, .codex: nil
        }
    }

    public func route(for purpose: IntelligencePurpose) async -> AIRoute { chosen }
    public func availability(for purpose: IntelligencePurpose) async -> IntelligenceAvailability {
        chosen.provider == .apple ? state : .available
    }
    public func supports(language: LanguageCode?, for purpose: IntelligencePurpose) async -> Bool {
        guard chosen.provider == .apple else { return true }
        return await appleSupports(language: language)
    }
    public func appleAvailability() async -> IntelligenceAvailability { state }
    public func appleSupports(language: LanguageCode?) async -> Bool {
        language.map { !unsupportedLanguages.contains($0.rawValue) } ?? true
    }
    public func estimate(_ request: SummaryRequest) async -> AIEstimate? {
        let route = resolved(request.providerOverride)
        guard route.provider != .apple else { return nil }
        return AIEstimate(route: route, inputTokens: 20_000, dollars: estimatedDollars)
    }

    public func summarize(_ request: SummaryRequest) -> AsyncThrowingStream<SummaryEvent, any Error> {
        let markdown = summaryMarkdown + (request.includeNotes && !request.notesMarkdown.isEmpty ? "\n\n## My notes\n" + request.notesMarkdown : "")
        let route = resolved(request.providerOverride)
        let failure = route.provider == .apple ? nil : failure
        return AsyncThrowingStream { continuation in
            continuation.yield(.started(route))
            if let failure {
                continuation.finish(throwing: failure)
                return
            }
            continuation.yield(.progress(fraction: 0.5, detail: "Reading part 1 of 1"))
            continuation.yield(.finished(markdown: markdown))
            continuation.finish()
        }
    }

    public func summarize(attachment: Attachment) -> AsyncThrowingStream<SummaryEvent, any Error> {
        summarize(attachment: attachment, providerOverride: nil)
    }

    public func summarize(attachment: Attachment, providerOverride: AIProviderID?) -> AsyncThrowingStream<SummaryEvent, any Error> {
        let route = resolved(providerOverride)
        let failure = route.provider == .apple ? nil : failure
        return AsyncThrowingStream { continuation in
            continuation.yield(.started(route))
            if let failure {
                continuation.finish(throwing: failure)
                return
            }
            continuation.yield(.finished(markdown: "- Key point one\n- Key point two"))
            continuation.finish()
        }
    }

    public func answer(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, any Error> {
        let (text, sources, route) = (answer, answerSources, resolved(request.providerOverride))
        let failure = route.provider == .apple ? nil : failure
        onAnswer?(request)
        return AsyncThrowingStream { continuation in
            continuation.yield(.started(route))
            if let failure {
                continuation.finish(throwing: failure)
                return
            }
            continuation.yield(.partial(String(text.prefix(12))))
            continuation.yield(.finished(text: text, sources: sources, upTo: nil))
            continuation.finish()
        }
    }
}

// MARK: - Drag and drop

import CoreTransferable
import UniformTypeIdentifiers

/// What is being dragged inside Earmark: transcripts (Library rows, the transcript page), a folder (Library cards) or a pinned
/// sidebar row. One payload type, so every drop target decodes it the same way (two JSON payload types are ambiguous).
public struct WorkspaceDrag: Codable, Sendable, Transferable {
    public var transcripts: [TranscriptID]
    public var folder: FolderID?
    /// A pinned sidebar row (`folder-…` or `transcript-…`) being reordered.
    public var pinnedRow: String?

    public init(transcripts: [TranscriptID] = [], folder: FolderID? = nil, pinnedRow: String? = nil) {
        self.transcripts = transcripts
        self.folder = folder
        self.pinnedRow = pinnedRow
    }

    public static var transferRepresentation: some TransferRepresentation { CodableRepresentation(contentType: .json) }
}

/// The drag in progress, set when a drag starts, so drop targets can show what dropping would do while the pointer is over them
/// (SwiftUI gives a target no payload before the drop).
@MainActor @Observable
public final class WorkspaceDragState {
    public static let shared = WorkspaceDragState()

    public enum Kind: Equatable, Sendable {
        case transcripts(Int)
        case folder
        case pinnedRow
    }

    public private(set) var kind: Kind?
    private init() {}

    /// Called as a drag starts; returns the payload for `draggable`.
    public func begin(_ drag: WorkspaceDrag) -> WorkspaceDrag {
        if drag.folder != nil {
            kind = .folder
        } else if drag.pinnedRow != nil {
            kind = .pinnedRow
        } else {
            kind = .transcripts(drag.transcripts.count)
        }
        return drag
    }

    public func end() { kind = nil }

}


/// The next free pin position, after every pinned folder and transcript (SCR-018).
public enum PinOrder {
    public static func next(services: AppServices) async -> Int {
        var query = LibraryQuery()
        query.pinnedOnly = true
        let transcripts = ((try? await services.transcripts.list(query)) ?? []).compactMap(\.pinOrder)
        let folders = ((try? await services.workspace.folders.folders()) ?? []).compactMap(\.pinOrder)
        return (transcripts + folders).max().map { $0 + 1 } ?? 0
    }
}
