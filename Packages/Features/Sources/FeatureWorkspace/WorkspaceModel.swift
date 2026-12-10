import AppCore
import FeatureSupport
import Foundation
import Observation

/// Everything the redesigned transcript page adds: tabs, notes, chat, files, the slide stage and whether summaries are possible.
@MainActor @Observable
public final class WorkspaceModel {
    public enum Tab: String, CaseIterable, Identifiable, Sendable {
        case transcript, notes, chat, files
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .transcript: "Transcript"
            case .notes: "Notes"
            case .chat: "Chat"
            case .files: "Files"
            }
        }
    }

    public enum Stage: String, Sendable { case video, slides }

    public var tab: Tab = .transcript
    public var stage: Stage = .video
    public let notes: NotesModel
    public let chat: ChatModel
    public let files: FilesModel
    /// Automatic slide capture while a meeting records video (1.2.4 N4).
    @ObservationIgnored public let autoSlides = AutoSlideCapture()

    /// For summaries (notes and files); chat has its own, because each may use a different provider.
    public private(set) var availability: IntelligenceAvailability = .unavailable(.osTooOld)
    public private(set) var languageSupported = true
    public private(set) var chatAvailability: IntelligenceAvailability = .unavailable(.osTooOld)
    public private(set) var chatLanguageSupported = true
    /// Who writes summaries and who answers chat now, read when a page opens and when the app is brought back from Settings.
    public private(set) var summariesRoute = AIRoute.apple
    public private(set) var chatRoute = AIRoute.apple
    /// Apple Intelligence is on and supports this transcript's language, so "Use Apple Intelligence for This One" may be offered.
    public private(set) var appleCanTakeOver = true
    /// Providers that can be used for one summary now (set up, with consent), Apple first when it can.
    public private(set) var writeWithChoices: [AIProviderID] = []
    /// The transcript is still being written by a running meeting or live session.
    public private(set) var isLive = false
    public private(set) var source: TranscriptSource = .file
    public private(set) var language: LanguageCode?
    public private(set) var hasSegments = false
    public private(set) var isFinalizing = false
    /// What could not be done when this transcript was made from a meeting.
    public private(set) var notice: MeetingFinalizationNotice?

    // Slides
    public private(set) var deck: Attachment?
    public var page = 0
    public private(set) var links: [SlideLink] = []
    public var followsPlayback = true

    public let transcriptID: TranscriptID
    @ObservationIgnored let services: AppServices
    @ObservationIgnored public var currentTime: @MainActor () -> TimeInterval? = { nil }
    /// Whether `currentTime` can answer. It reads only slow-changing state, so views can disable buttons with it without
    /// re-evaluating on every playback tick (reading `currentTime()` itself in a view body does).
    @ObservationIgnored public var hasClock: @MainActor () -> Bool = { false }
    @ObservationIgnored public var seek: @MainActor (TimeInterval) -> Void = { _ in }
    /// Called when this live draft has been replaced by the meeting's final transcript (open that one instead).
    @ObservationIgnored public var onSuperseded: @MainActor (TranscriptID) -> Void = { _ in }
    /// Called after a source was opened, for hosts that have their own tabs (the running meeting screen).
    @ObservationIgnored public var onOpenSource: @MainActor (ChatSource) -> Void = { _ in }
    @ObservationIgnored private var trackedJobs: Set<JobID> = []
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    /// Counted as showing the conversation, from `start` to `stop`.
    @ObservationIgnored private var holdsChat = false

    public init(transcriptID: TranscriptID, services: AppServices) {
        self.transcriptID = transcriptID
        self.services = services
        notes = NotesModel(transcriptID: transcriptID, services: services)
        chat = ChatModel.shared(for: transcriptID, services: services)
        files = FilesModel(transcriptID: transcriptID, services: services)
        bindChat()
        autoSlides.workspace = self
    }

    /// The conversation is shared between pages: whichever page is showing it supplies its notes.
    public func bindChat() { chat.notesProvider = { [notes] in notes.markdown } }

    // MARK: Lifecycle

    public func start() async {
        if !holdsChat {
            holdsChat = true
            services.workspace.sessions.retain(chat, for: transcriptID)
        }
        let events = services.workspace.events.stream()
        let liveStates = services.live.state()
        let jobEvents = services.jobQueue.events()
        for job in await services.jobQueue.jobs() { handle(job: job) }
        async let notesLoad: Void = notes.load()
        async let chatLoad: Void = chat.load()
        async let filesLoad: Void = files.load()
        _ = await (notesLoad, chatLoad, filesLoad)
        await refreshTranscript()
        await refreshDeck()
        await notes.suggestStyle(for: source)
        let liveWatcher = Task { [weak self] in for await _ in liveStates { await self?.refreshLive() } }
        let eventWatcher = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                if case .attachmentsChanged(let id) = event, id == transcriptID {
                    await files.load()
                    await refreshDeck()
                } else if case .notesChanged(let id) = event, id == transcriptID {
                    await notes.reloadIfClean()
                }
            }
        }
        let jobWatcher = Task { [weak self] in
            for await event in jobEvents {
                guard let self else { return }
                if case .updated(let job) = event { handle(job: job) }
            }
        }
        tasks = [liveWatcher, eventWatcher, jobWatcher]
        await refreshLive()
        await redirectIfSuperseded()
        await refreshFinalizationNotice()
    }

    public func stop() async {
        tasks.forEach { $0.cancel() }
        tasks = []
        // An answer being written is finished and kept (B-82).
        if holdsChat {
            holdsChat = false
            services.workspace.sessions.release(transcriptID)
            await chat.pageClosed()
        }
        await notes.flush()
        await autoSlides.stop()
    }

    public func refreshTranscript() async {
        guard let transcript = try? await services.transcripts.transcript(transcriptID) else { return }
        source = transcript.source
        language = transcript.languages.sorted { $0.rawValue < $1.rawValue }.first
        hasSegments = ((try? await services.transcripts.segments(for: transcriptID))?.isEmpty == false)
        if let intelligence = services.workspace.intelligence {
            availability = await intelligence.availability(for: .summaries)
            languageSupported = await intelligence.supports(language: language, for: .summaries)
            chatAvailability = await intelligence.availability(for: .chat)
            chatLanguageSupported = await intelligence.supports(language: language, for: .chat)
        }
        await refreshProviders()
    }

    /// Reads who is chosen for each job, and what can be used for one request. A change made in Settings reaches an open page here.
    public func refreshProviders() async {
        guard let intelligence = services.workspace.intelligence else { return }
        summariesRoute = await intelligence.route(for: .summaries)
        chatRoute = await intelligence.route(for: .chat)
        let appleOn = await intelligence.appleAvailability().isAvailable
        let appleSupported = await intelligence.appleSupports(language: language)
        appleCanTakeOver = appleOn && appleSupported
        var choices: [AIProviderID] = appleCanTakeOver ? [.apple] : []
        if let manager = services.workspace.aiProviders {
            for provider in await manager.providers() where provider != .apple {
                if await manager.status(of: provider).issue == nil { choices.append(provider) }
            }
        }
        if !choices.contains(summariesRoute.provider) { choices.append(summariesRoute.provider) }
        writeWithChoices = choices
        chat.chatRoute = chatRoute
        await chat.refreshPictureConsent()
        chat.appleCanTakeOver = appleCanTakeOver
        notes.appleCanTakeOver = appleCanTakeOver
        files.appleCanTakeOver = appleCanTakeOver
    }

    /// A meeting's finalisation job runs on the live draft; when it completes the final transcript replaces the draft.
    private func handle(job: Job) {
        guard job.kind == .finalizeMeeting else { return }
        let ongoing = job.state == .pending || job.state == .running || job.state == .paused
        if job.transcriptID == transcriptID, ongoing {
            trackedJobs.insert(job.id)
            isFinalizing = true
        } else if trackedJobs.contains(job.id) {
            if job.state == .completed, let final = job.transcriptID, final != transcriptID {
                isFinalizing = false
                trackedJobs.remove(job.id)
                Task { await supersede(by: final) }
            } else if !ongoing {
                isFinalizing = false
                trackedJobs.remove(job.id)
            }
        }
    }

    /// A draft opened after its meeting was finished ("Open last transcript", a search result) hands over at once.
    private func redirectIfSuperseded() async {
        guard !isLive, let draft = try? await services.transcripts.transcript(transcriptID), let meetingID = draft.meetingID,
            let meeting = try? await services.meetings.meetings().first(where: { $0.id == meetingID }),
            let final = meeting.transcriptID, final != transcriptID,
            let replacement = try? await services.transcripts.transcript(final), replacement.revisionOf == transcriptID
        else { return }
        // "Open live draft" after a move that failed: try again, and stay on the draft if it still cannot be moved.
        let openedForItsNotes = await finalizationNotice(of: final).notesLeftOn == transcriptID
        await supersede(by: final, staysIfUnmoved: openedForItsNotes)
    }

    /// Whatever was typed on the draft after its page was moved goes to the final transcript before opening it.
    private func supersede(by final: TranscriptID, staysIfUnmoved: Bool = false) async {
        await notes.flush()
        // Deletions still waiting for their Undo time are done before the pages move to the final transcript.
        await autoSlides.flush()
        let repository = services.workspace.notes
        // Everything still on the draft was written on the live clock.
        let offset = await services.settings.value(for: SettingsKey.meetingLiveStartOffset(transcriptID), as: TimeInterval.self) ?? 0
        let asked = (try? await services.workspace.chat.messages(for: transcriptID)) ?? []
        // Read before the move: only what is still on the draft is on the live clock, and a second hand-over running at the
        // same time must write the same times, not shift them again.
        let leftLinks = await slideLinks(of: transcriptID)
        if var late = try? await repository.notes(for: transcriptID) {
            late.markdown = LiveClock.shifting(late.markdown, by: offset)
            let current = try? await repository.notes(for: final)
            let isNewer = late.updatedAt >= (current?.updatedAt ?? .distantPast)
            if isNewer, late.markdown != current?.markdown {
                if let current, !current.markdown.isEmpty {
                    try? await repository.save(NotesVersion(transcriptID: final, markdown: current.markdown, reason: .checkpoint))
                }
                var moved = late
                moved.transcriptID = final
                try? await repository.save(moved)
            }
        }
        do {
            try await repository.moveWorkspace(from: transcriptID, to: final)
            await AIProvenance(store: services.settings).move(from: transcriptID, to: final)
            await services.workspace.chatPictures?.move(from: transcriptID, to: final)
            for message in asked {
                var moved = LiveClock.shifting(message, by: offset)
                guard moved.sources != message.sources else { continue }
                moved.transcriptID = final
                try? await services.workspace.chat.save(moved)
            }
            if offset > 0 { await shift(leftLinks, by: offset) }
            await carryBookmarks(to: final, offset: offset)
        } catch {
            // The draft keeps what it has; the final transcript says where it is.
            var notice = await finalizationNotice(of: final)
            notice.notesLeftOn = transcriptID
            await services.settings.set(notice, for: SettingsKey.meetingFinalizationNotice(final))
            if staysIfUnmoved { return }
        }
        onSuperseded(final)
    }

    /// Bookmarks added on the draft after it was moved, on the recording's clock (B-77).
    private func carryBookmarks(to final: TranscriptID, offset: TimeInterval) async {
        let repository = services.transcripts
        guard let late = try? await repository.bookmarks(for: transcriptID), !late.isEmpty,
            let present = try? await repository.bookmarks(for: final)
        else { return }
        for var bookmark in late where bookmark.deletedAt == nil {
            let time = bookmark.time + offset
            if !present.contains(where: { $0.note == bookmark.note && abs($0.time - time) < 0.01 }) {
                do { try await repository.save(TranscriptBookmark(transcriptID: final, time: time, note: bookmark.note)) } catch {
                    continue
                }
            }
            bookmark.deletedAt = Date()
            try? await repository.save(bookmark)
        }
    }

    private func slideLinks(of id: TranscriptID) async -> [AttachmentID: [SlideLink]] {
        let attachments = services.workspace.attachments
        var found: [AttachmentID: [SlideLink]] = [:]
        for file in (try? await attachments.attachments(for: id)) ?? [] {
            if let links = try? await attachments.links(for: file.id), !links.isEmpty { found[file.id] = links }
        }
        return found
    }

    private func shift(_ snapshot: [AttachmentID: [SlideLink]], by offset: TimeInterval) async {
        let attachments = services.workspace.attachments
        for (id, links) in snapshot {
            let moved = links.map { SlideLink(attachmentID: $0.attachmentID, page: $0.page, time: $0.time + offset) }
            try? await attachments.replaceLinks(moved, for: id)
        }
    }

    private func refreshLive() async {
        let active = await services.live.activeTranscriptID()
        isLive = active == transcriptID
        await refreshTranscript()
    }

    // MARK: What finalization could not do

    private func finalizationNotice(of id: TranscriptID) async -> MeetingFinalizationNotice {
        await services.settings.value(for: SettingsKey.meetingFinalizationNotice(id), as: MeetingFinalizationNotice.self)
            ?? MeetingFinalizationNotice()
    }

    /// Reads the notice for this transcript. A draft that no longer holds anything (moved on a later try) is forgotten.
    public func refreshFinalizationNotice() async {
        var notice = await finalizationNotice(of: transcriptID)
        if let draft = notice.notesLeftOn, await isEmptyWorkspace(draft) {
            notice.notesLeftOn = nil
            await services.settings.set(notice, for: SettingsKey.meetingFinalizationNotice(transcriptID))
        }
        self.notice = notice.isEmpty ? nil : notice
    }

    /// False when anything is there or cannot be read.
    private func isEmptyWorkspace(_ id: TranscriptID) async -> Bool {
        do {
            let page = try await services.workspace.notes.notes(for: id)
            let files = try await services.workspace.attachments.attachments(for: id)
            let chat = try await services.workspace.chat.messages(for: id)
            return (page?.markdown.isEmpty ?? true) && files.isEmpty && chat.isEmpty
        } catch {
            return false
        }
    }

    public func dismissNotice() async {
        notice = nil
        await services.settings.set(MeetingFinalizationNotice(), for: SettingsKey.meetingFinalizationNotice(transcriptID))
    }

    public func openDraft() {
        if let draft = notice?.notesLeftOn { onSuperseded(draft) }
    }

    // MARK: Attaching a screen or a slide to a question (SCR-028)

    /// The current picture of the recorded window (a running meeting) or the frame at the playhead (a recording with video), as
    /// PNG; nil when there is none. Set by the page that hosts this one. Only the recorded window: never the whole display.
    @ObservationIgnored public var screenFrame: @MainActor () async -> Data? = { nil }
    /// Why the screen cannot be attached right now, in words, or nil when it can. Read in a view body, so it may read observable
    /// state of the host.
    @ObservationIgnored public var screenUnavailableReason: @MainActor () -> String? = { "This recording has no video." }
    /// Slides that can be attached: a deck with at least one page.
    public var attachableDecks: [Attachment] { files.slideDecks.filter { $0.pageCount > 0 } }
    public private(set) var isAttachingPicture = false

    /// Why nothing can be attached, or nil when the screen or a slide can.
    public var attachDisabledReason: String? {
        guard screenUnavailableReason() != nil, attachableDecks.isEmpty else { return nil }
        return isLive
            ? "Turn on video to attach the screen, or add slides to attach one."
            : "This recording has no video. Add slides to attach one."
    }

    /// "Screen at 12:48" in a running meeting, "Frame at 12:11" in a recording.
    private func screenLabel() -> String {
        let prefix = isLive ? "Screen at" : "Frame at"
        guard let time = currentTime() else { return isLive ? "Screen now" : "Frame" }
        return "\(prefix) \(NotesModel.timestamp(time).trimmingCharacters(in: CharacterSet(charactersIn: "[]")))"
    }

    public func attachScreen() async {
        guard !isAttachingPicture else { return }
        if let reason = screenUnavailableReason() {
            chat.noteAttachFailure(reason)
            return
        }
        isAttachingPicture = true
        defer { isAttachingPicture = false }
        let label = screenLabel()
        guard let frame = await screenFrame() else {
            chat.noteAttachFailure("The video has no picture yet. Try again in a moment.")
            return
        }
        chat.attach(frame, kind: .screen, label: label)
    }

    /// A slide of `deck` as the picture of the next question.
    public func attachSlide(of deck: Attachment, page: Int) async {
        guard !isAttachingPicture else { return }
        isAttachingPicture = true
        defer { isAttachingPicture = false }
        guard let location = await files.location(of: deck),
            let data = await SlideSource(attachment: deck, location: location).pictureData(at: page)
        else {
            chat.noteAttachFailure("That slide could not be read, so nothing was attached.")
            return
        }
        chat.attach(data, kind: .slide, label: "Slide \(page + 1)")
    }

    // MARK: Summarise gating

    public var hasIntelligence: Bool { services.workspace.intelligence != nil }

    /// Why Chat cannot be used right now, or nil when it can. Chat is allowed during a live meeting; Summarise waits for the
    /// full transcript.
    public func chatUnavailableReason() -> String? { unavailableReason(chatAvailability, supported: chatLanguageSupported) }

    /// Why the summaries provider cannot be used (file summaries, and the first part of the Summarise gate).
    public func providerUnavailableReason() -> String? { unavailableReason(availability, supported: languageSupported) }

    private func unavailableReason(_ state: IntelligenceAvailability, supported: Bool) -> String? {
        guard hasIntelligence else { return "Summaries and chat are not available in this build." }
        if case .unavailable(let reason) = state { return IntelligenceCopy.explain(reason) }
        if !supported { return IntelligenceCopy.languageNotSupported(language?.rawValue ?? "") }
        return nil
    }

    public func summarizeUnavailableReason() -> String? {
        if let reason = providerUnavailableReason() { return reason }
        if isLive { return "Available when the meeting ends and the full transcript is ready." }
        if isFinalizing { return "The full transcript is still being prepared. Summarise will be available when it is ready." }
        if !hasSegments && notes.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && files.attachments.isEmpty {
            return "There is nothing to summarise yet."
        }
        return nil
    }

    public func setFinalizing(_ value: Bool) { isFinalizing = value }

    // MARK: Slides

    public var showsSlides: Bool { stage == .slides && deck != nil }

    public func refreshDeck() async {
        let decks = files.slideDecks
        let current = decks.first { $0.id == deck?.id } ?? decks.first
        deck = current
        if let current {
            links = (try? await services.workspace.attachments.links(for: current.id)) ?? []
            if page >= current.pageCount { page = max(0, current.pageCount - 1) }
        } else {
            links = []
            page = 0
            if stage == .slides { stage = .video }
        }
    }

    public func select(deck newDeck: Attachment) async {
        deck = newDeck
        page = 0
        links = (try? await services.workspace.attachments.links(for: newDeck.id)) ?? []
    }

    public func showSlides() { if deck != nil { stage = .slides } }
    public func showVideo() { stage = .video }

    public func goTo(page newPage: Int) {
        guard let deck else { return }
        page = min(max(0, newPage), max(0, deck.pageCount - 1))
    }

    public func next() { goTo(page: page + 1) }
    public func previous() { goTo(page: page - 1) }

    /// "Slide changes here": the current slide is up from the current playback time.
    public func linkCurrentSlide() async {
        guard let deck, let time = currentTime() else { return }
        var updated = links.filter { abs($0.time - time) > 0.5 }
        updated.append(SlideLink(attachmentID: deck.id, page: page, time: time))
        updated.sort { $0.time < $1.time }
        try? await services.workspace.attachments.replaceLinks(updated, for: deck.id)
        links = updated
    }

    /// The deck captured pictures go to.
    public static let capturedDeckTitle = "Captured slides"

    /// Adds a picture from the video to the captured deck and links it to `time` (SCR-024). Returns the slide's number,
    /// or nil when it could not be saved (`files.errorMessage` then says why).
    public func addCapturedSlide(_ png: Data, at time: TimeInterval?) async -> Int? {
        await files.load()
        let target = files.slideDecks.first { $0.kind == .images && $0.title == Self.capturedDeckTitle }
        guard let saved = await files.append(png, to: target?.id, title: Self.capturedDeckTitle) else { return nil }
        let page = saved.pageCount - 1
        await linkSlide(of: saved.id, page: page, at: time)
        await refreshDeck()
        if let current = files.slideDecks.first(where: { $0.id == saved.id }) { await select(deck: current) }
        goTo(page: page)
        showSlides()
        return page + 1
    }

    /// The slide `page` of `deckID` is up from `time`. Links that cannot be read are not replaced: that would drop every earlier
    /// slide's time.
    func linkSlide(of deckID: AttachmentID, page: Int, at time: TimeInterval?) async {
        guard let time, var updated = try? await services.workspace.attachments.links(for: deckID) else { return }
        updated.removeAll { abs($0.time - time) <= 0.5 }
        updated.append(SlideLink(attachmentID: deckID, page: page, time: time))
        updated.sort { $0.time < $1.time }
        try? await services.workspace.attachments.replaceLinks(updated, for: deckID)
    }

    func links(of deckID: AttachmentID) async throws -> [SlideLink] {
        try await services.workspace.attachments.links(for: deckID)
    }

    /// The deck automatic captures go to, when it exists.
    public var autoDeck: Attachment? {
        files.slideDecks.first { $0.kind == .images && $0.title == AutoSlideCapture.deckTitle }
    }

    /// Adds a picture to the automatic deck and links it to `time`. Unlike a manual capture it does not move the stage or the
    /// selected deck: the slide being read stays up, and the newest one is followed only by someone already on the last.
    /// Returns the new page, or nil when it could not be saved.
    func saveAutomaticSlide(_ png: Data, at time: TimeInterval?) async -> Int? {
        await files.load()
        guard let saved = await files.append(png, to: autoDeck?.id, title: AutoSlideCapture.deckTitle) else { return nil }
        let newPage = saved.pageCount - 1
        await linkSlide(of: saved.id, page: newPage, at: time)
        let wasOnLast = deck?.id == saved.id && page == newPage - 1
        await refreshDeck()
        if wasOnLast { goTo(page: newPage) }
        return newPage
    }

    /// Removes page `index` of the automatic deck and moves its links with it. True when the page is gone.
    func removeSlidePage(_ index: Int, of deckID: AttachmentID) async -> Bool {
        guard await files.removePage(index, of: deckID) != nil else { return false }
        // Links of later pages move up with their pages; the removed page's own link goes.
        if let current = try? await services.workspace.attachments.links(for: deckID) {
            let moved = current.filter { $0.page != index }.map { link -> SlideLink in
                var copy = link
                if link.page > index { copy.page -= 1 }
                return copy
            }
            try? await services.workspace.attachments.replaceLinks(moved, for: deckID)
        }
        await refreshDeck()
        return true
    }

    public func clearLinks() async {
        guard let deck else { return }
        try? await services.workspace.attachments.replaceLinks([], for: deck.id)
        links = []
    }

    /// Moves the stage to the slide that was up at `time` (playback following the deck). Without links the deck is a plain viewer.
    public func follow(time: TimeInterval) {
        guard followsPlayback, stage == .slides, !links.isEmpty else { return }
        guard let link = links.last(where: { $0.time <= time }) ?? links.first else { return }
        if link.page != page { goTo(page: link.page) }
    }

    /// The slide that was up at `time`, for the transcript's "slide N" label.
    public func slide(at time: TimeInterval) -> Int? {
        guard !links.isEmpty else { return nil }
        return (links.last { $0.time <= time } ?? links.first)?.page
    }

    /// A chat or note source was clicked: jump to the moment, the slide or the file.
    public func open(_ source: ChatSource) {
        switch source.kind {
        case .transcript:
            tab = .transcript
            if let time = source.time { seek(time) }
        case .page:
            if let id = source.attachmentID, let attachment = files.attachments.first(where: { $0.id == id }) {
                if attachment.role == .slides {
                    deck = attachment
                    page = source.page ?? 0
                    stage = .slides
                } else {
                    tab = .files
                }
            }
        case .notes, .summary:
            tab = .notes
        }
        onOpenSource(source)
    }
}
