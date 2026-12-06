import AppCore
import Foundation

/// Summaries and chat over the library's transcripts, notes and attached files, by the provider chosen for each.
public struct IntelligenceService: IntelligenceServicing {
    private let providers: ProviderEnvironment
    private let transcripts: any TranscriptRepository
    private let attachments: any AttachmentRepository
    private let outputLanguage: @Sendable () async -> String?

    /// One model on this Mac and no choice of another.
    public init(
        model: any GenerativeModel = FoundationModelsGenerator(), transcripts: any TranscriptRepository,
        attachments: any AttachmentRepository, outputLanguage: @escaping @Sendable () async -> String? = { nil }
    ) {
        self.init(
            providers: ProviderEnvironment(appleOnly: model), transcripts: transcripts, attachments: attachments,
            outputLanguage: outputLanguage)
    }

    public init(
        providers: ProviderEnvironment, transcripts: any TranscriptRepository, attachments: any AttachmentRepository,
        outputLanguage: @escaping @Sendable () async -> String? = { nil }
    ) {
        self.providers = providers
        self.transcripts = transcripts
        self.attachments = attachments
        self.outputLanguage = outputLanguage
    }

    public func route(for purpose: IntelligencePurpose) async -> AIRoute { await providers.route(purpose) }

    public func availability(for purpose: IntelligencePurpose) async -> IntelligenceAvailability {
        do {
            _ = try await providers.resolve(purpose)
            return .available
        } catch IntelligenceError.unavailable(let reason) {
            return .unavailable(reason)
        } catch {
            return .unavailable(.other(""))
        }
    }

    public func supports(language: LanguageCode?, for purpose: IntelligencePurpose) async -> Bool {
        // Only the on-device model has a list; the others take any language.
        guard await providers.route(purpose).provider == .apple else { return true }
        return providers.apple.supports(languageCode: language?.rawValue)
    }

    /// From character counts on this Mac. Nothing is sent, not even to a counting endpoint.
    public func estimate(_ request: SummaryRequest) async -> AIEstimate? {
        let route = await providers.route(.summaries, override: request.providerOverride)
        guard route.provider != .apple, let model = route.model, let loaded = try? await loadTranscript(request.transcriptID)
        else { return nil }
        var tokens = TokenEstimate.tokens(TranscriptText.render(loaded.0))
        if request.includeNotes { tokens += TokenEstimate.tokens(request.notesMarkdown) }
        if request.includeFiles, let files = try? await fileText(for: request.transcriptID) { tokens += TokenEstimate.tokens(files) }
        return AIEstimate(
            route: route, inputTokens: tokens,
            dollars: ModelCatalog.dollars(model: model, of: route.provider, inputTokens: tokens))
    }

    // MARK: Summaries

    public func summarize(_ request: SummaryRequest) -> AsyncThrowingStream<SummaryEvent, any Error> {
        stream { continuation in
            let resolved = try await providers.resolve(
                .summaries, override: request.providerOverride, isAutomatic: request.isAutomatic)
            let model = resolved.model
            continuation.yield(.started(resolved.route))
            let (lines, language) = try await loadTranscript(request.transcriptID)
            guard model.supports(languageCode: language) else { throw IntelligenceError.languageNotSupported(language ?? "") }
            let files = request.includeFiles ? try await fileText(for: request.transcriptID) : ""
            let notes = request.includeNotes ? request.notesMarkdown : ""
            let summarizer = Summarizer(model: model)
            let output = try await summarizer.run(
                style: request.style, lines: lines, notes: notes, files: files, outputLanguage: await outputLanguage()
            ) { fraction, detail in continuation.yield(.progress(fraction: fraction, detail: detail)) }
            for part in output.skippedParts { continuation.yield(.skipped(part: part)) }
            let draft = Self.cleaned(output.draft)
            let linked = TimestampLinker.link(draft, lines: lines, titles: Self.timestampedSections)
            try Task.checkCancellation()
            if let usage = resolved.meter.usage { continuation.yield(.usage(usage)) }
            continuation.yield(.finished(markdown: SummaryMarkdown.render(linked)))
        }
    }

    public func appleAvailability() async -> IntelligenceAvailability { await providers.apple.availability() }

    public func appleSupports(language: LanguageCode?) async -> Bool { providers.apple.supports(languageCode: language?.rawValue) }

    public func summarize(attachment: Attachment) -> AsyncThrowingStream<SummaryEvent, any Error> {
        summarize(attachment: attachment, providerOverride: nil)
    }

    public func summarize(attachment: Attachment, providerOverride: AIProviderID?) -> AsyncThrowingStream<SummaryEvent, any Error> {
        stream { continuation in
            let resolved = try await providers.resolve(.summaries, override: providerOverride)
            let model = resolved.model
            continuation.yield(.started(resolved.route))
            let pages = try await attachments.pages(for: attachment.id)
            let label = attachment.role == .slides ? "Slide" : "Page"
            let text = pages.filter { !$0.text.isEmpty }.map { "\(label) \($0.index + 1): \($0.text)" }.joined(separator: "\n\n")
            guard !text.isEmpty else { throw IntelligenceError.failed("No text could be read from this file.") }
            let summarizer = Summarizer(model: model)
            let language = await outputLanguage()
            var material = text
            if TokenEstimate.tokens(text) > summarizer.budget {
                // Long file: digest parts first, then summarise the digests.
                var skipped: [Int] = []
                let parts = summarizer.split(text, tokens: Int(Double(summarizer.budget) * 0.6))
                material = try await summarizer.digestAll(
                    parts, style: .general, label: "Reading part", base: 0, span: 0.85, skipped: &skipped
                ) { fraction, detail in continuation.yield(.progress(fraction: fraction, detail: detail)) }
                for part in skipped { continuation.yield(.skipped(part: part)) }
            }
            continuation.yield(.progress(fraction: 0.9, detail: "Writing the summary"))
            let summary = try await model.summarizeDocument(text: material, perPage: attachment.role == .slides, outputLanguage: language)
            try Task.checkCancellation()
            if let usage = resolved.meter.usage { continuation.yield(.usage(usage)) }
            continuation.yield(.finished(markdown: OutputSanitizer.clean(summary)))
        }
    }

    // MARK: Chat

    public func answer(_ request: ChatRequest) -> AsyncThrowingStream<ChatEvent, any Error> {
        stream { continuation in
            let resolved = try await providers.resolve(.chat, override: request.providerOverride)
            // A picture is sent as a picture only to a provider that reads them and that the user allowed it for; every other
            // provider gets the text read from it on this Mac. Either way, or the request fails here and nothing is sent.
            let pictures = try await pictures(for: request.images, route: resolved.route)
            let model = resolved.model
            continuation.yield(.started(resolved.route))
            let (lines, language) = try await loadTranscript(request.transcriptID)
            guard model.supports(languageCode: language) else { throw IntelligenceError.languageNotSupported(language ?? "") }
            var files: [(attachment: Attachment, pages: [AttachmentPage])] = []
            if request.scope == .everything {
                for attachment in try await attachments.attachments(for: request.transcriptID) where attachment.usedInContext {
                    files.append((attachment, try await attachments.pages(for: attachment.id)))
                }
            }
            let material = ChatEngine.Material(lines: lines, notes: request.notesMarkdown, files: files, languageCode: language)
            for try await event in ChatEngine(model: model).answer(request: request, material: material, pictures: pictures) {
                if case .finished = event, let usage = resolved.meter.usage { continuation.yield(.usage(usage)) }
                continuation.yield(Self.cleaned(event))
            }
            try Task.checkCancellation()
        }
    }

    /// What one question carries from the screen (SCR-028). Nothing about a picture or the text read from it is logged.
    private func pictures(for images: [AIImageAttachment], route: AIRoute) async throws -> ChatPictures {
        guard !images.isEmpty else { return ChatPictures() }
        let provider = route.provider
        guard images.count <= PictureLimits.maxPictures else {
            throw IntelligenceError.failed("Too many pictures are attached. Send at most \(PictureLimits.maxPictures).")
        }
        if provider.canReadImages {
            guard await providers.imageConsent(provider) != nil else {
                throw IntelligenceError.unavailable(.provider(provider, .imageConsentNeeded))
            }
            do {
                return ChatPictures(images: try images.map { try PicturePreparation.prepare($0) })
            } catch PictureError.tooLarge {
                throw IntelligenceError.failed("The picture is too large to send. Nothing was sent.")
            } catch {
                throw IntelligenceError.failed("The picture could not be read. Nothing was sent.")
            }
        }
        // Text only: Apple Intelligence, Claude Code, Codex and Sign in with ChatGPT. A small window gets less.
        let limit = provider == .apple ? 2400 : PictureLimits.maxReadCharacters
        var texts: [ReadText] = []
        for image in images {
            guard image.png.count <= PictureLimits.maxInputBytes else {
                throw IntelligenceError.failed("The picture is too large to read. Nothing was sent.")
            }
            let text = await ScreenText.read(image, maxCharacters: limit)
            guard !text.isEmpty else {
                let name = Self.plainName(provider)
                throw IntelligenceError.failed(
                    "\(name) cannot see pictures and no text could be read from \(image.label.lowercased()). Nothing was sent. Ask without the picture.")
            }
            texts.append(ReadText(label: image.label, text: text))
        }
        return ChatPictures(readTexts: texts)
    }

    private static func plainName(_ provider: AIProviderID) -> String {
        switch provider {
        case .apple: "Apple Intelligence"
        case .claudeAPI: "The Claude API"
        case .openAIAPI: "The OpenAI API"
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .chatGPTPlan: "ChatGPT"
        }
    }

    /// Runs `body` as the work of one stream: cancelling the stream cancels it, and every error leaves as Earmark's own.
    private func stream<Event: Sendable>(
        _ body: @escaping @Sendable (AsyncThrowingStream<Event, any Error>.Continuation) async throws -> Void
    ) -> AsyncThrowingStream<Event, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await body(continuation)
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: IntelligenceError.cancelled)
                } catch {
                    continuation.finish(throwing: Self.normalize(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Loading

    static let timestampedSections: Set<String> = [
        "Discussion points", "Decisions", "Action items", "Risks and open questions", "Key concepts", "Announcements and deadlines",
        "Key points", "Details",
    ]

    static func cleaned(_ draft: SummaryDraft) -> SummaryDraft {
        SummaryDraft(
            sections: draft.sections.map { section in
                var section = section
                section.paragraph = section.paragraph.map(OutputSanitizer.clean)
                section.bullets = section.bullets.map(OutputSanitizer.clean)
                return section
            })
    }

    static func cleaned(_ event: ChatEvent) -> ChatEvent {
        switch event {
        case .partial(let text): .partial(OutputSanitizer.clean(text))
        case .finished(let text, let sources, let upTo): .finished(text: OutputSanitizer.clean(text), sources: sources, upTo: upTo)
        case .started, .usage: event
        }
    }

    private func loadTranscript(_ id: TranscriptID) async throws -> ([TranscriptLine], String?) {
        let header = try await transcripts.transcript(id)
        let segments = try await transcripts.segments(for: id)
        let lines = TranscriptText.lines(segments: segments, speakers: header?.speakers ?? [])
        let language = header?.languages.map(\.rawValue).sorted().first ?? segments.compactMap(\.languageCode?.rawValue).first
        return (lines, language)
    }

    /// Slides and files marked for use, as "Title, Slide N: text" blocks.
    private func fileText(for transcript: TranscriptID) async throws -> String {
        var blocks: [String] = []
        for attachment in try await attachments.attachments(for: transcript) where attachment.usedInContext {
            let label = attachment.role == .slides ? "Slide" : "Page"
            let pages = try await attachments.pages(for: attachment.id).filter { !$0.text.isEmpty }
            guard !pages.isEmpty else { continue }
            blocks.append("FILE \(attachment.title):\n" + pages.map { "\(label) \($0.index + 1): \($0.text)" }.joined(separator: "\n"))
        }
        return blocks.joined(separator: "\n\n")
    }

    static func normalize(_ error: any Error) -> any Error {
        if let known = error as? IntelligenceError { return known }
        if let failure = error as? ModelFailure {
            switch failure {
            case .tooLong: return IntelligenceError.failed("The text is too long to process.")
            case .declined: return IntelligenceError.declined(part: 0)
            case .other(let reason): return IntelligenceError.failed(reason)
            }
        }
        return IntelligenceError.failed(String(describing: error))
    }
}
