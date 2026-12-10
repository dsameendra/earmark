import Foundation

// MARK: - Export pack choices (SCR-029)

/// One thing an export can contain.
public enum ExportPackItem: String, Codable, Sendable, CaseIterable, Hashable {
    case transcript, notes, chat, slidesAdded, slidesCaptured
    /// The recording's video file (SCR-034). Never part of the default choices: it can be very large.
    case video

    /// What the Export sheet starts with: everything except the video.
    public static let defaults: Set<ExportPackItem> = Set(allCases).subtracting([.video])
}

/// Formats offered for the notes page and for chat.
public enum ExportDocumentFormat: String, Codable, Sendable, CaseIterable, Hashable {
    case markdown, txt, pdf, docx, json
}

/// How slides are written.
public enum ExportSlideFormat: String, Codable, Sendable, CaseIterable, Hashable {
    /// One PDF with a page per slide.
    case pdfDeck
    /// A folder of pictures.
    case images
}

/// Where the result goes.
public enum ExportContainer: String, Codable, Sendable, CaseIterable, Hashable {
    case folder, zip
}

/// What to do with a deck too large to write comfortably as one full-size PDF.
public enum ExportLargeDeckChoice: String, Codable, Sendable, CaseIterable, Hashable {
    /// Scale pictures down so the PDF stays small (text in a PDF deck stays sharp).
    case reduce
    case keepFull
    /// Several PDFs of at most 100 slides.
    case split
    /// No PDF: only the pictures.
    case imagesOnly
}

/// What the Export sheet remembers between uses (names and places are never part of it). Every field has a default and decoding
/// tolerates missing keys, so a value stored by an older build keeps working.
public struct ExportPackChoices: Codable, Sendable, Hashable {
    public var included: Set<ExportPackItem>
    /// The transcript's format, speaker names, timestamps and language. `format` is the transcript's format.
    public var transcript: ExportOptions
    public var notesFormat: ExportDocumentFormat
    public var chatFormat: ExportDocumentFormat
    public var addedSlidesFormat: ExportSlideFormat
    public var capturedSlidesFormat: ExportSlideFormat
    /// Added and captured slides in one PDF, in time order (only when both are PDF decks).
    public var combineSlides: Bool
    public var container: ExportContainer
    /// With several transcripts: one file instead of one per meeting (Markdown and plain text only).
    public var mergeTranscripts: Bool
    public var chatShowSources: Bool
    public var chatNameAI: Bool
    /// Pictures attached to chat questions are exported only when this is on.
    public var chatIncludePictures: Bool
    public var largeDeck: ExportLargeDeckChoice
    /// With the video: also save the transcript as `Recording.srt` beside it, so a player shows captions (SCR-034). Captions are
    /// never burned into the video.
    public var videoCaptions: Bool

    public init(
        included: Set<ExportPackItem> = ExportPackItem.defaults,
        transcript: ExportOptions = ExportOptions(format: .markdown, paragraphGrouping: true),
        notesFormat: ExportDocumentFormat = .markdown, chatFormat: ExportDocumentFormat = .markdown,
        addedSlidesFormat: ExportSlideFormat = .pdfDeck, capturedSlidesFormat: ExportSlideFormat = .pdfDeck,
        combineSlides: Bool = false, container: ExportContainer = .folder, mergeTranscripts: Bool = false,
        chatShowSources: Bool = true, chatNameAI: Bool = true, chatIncludePictures: Bool = false,
        largeDeck: ExportLargeDeckChoice = .reduce, videoCaptions: Bool = false
    ) {
        self.included = included
        self.transcript = transcript
        self.notesFormat = notesFormat
        self.chatFormat = chatFormat
        self.addedSlidesFormat = addedSlidesFormat
        self.capturedSlidesFormat = capturedSlidesFormat
        self.combineSlides = combineSlides
        self.container = container
        self.mergeTranscripts = mergeTranscripts
        self.chatShowSources = chatShowSources
        self.chatNameAI = chatNameAI
        self.chatIncludePictures = chatIncludePictures
        self.largeDeck = largeDeck
        self.videoCaptions = videoCaptions
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ExportPackChoices()
        included = try c.decodeIfPresent(Set<ExportPackItem>.self, forKey: .included) ?? d.included
        transcript = try c.decodeIfPresent(ExportOptions.self, forKey: .transcript) ?? d.transcript
        notesFormat = try c.decodeIfPresent(ExportDocumentFormat.self, forKey: .notesFormat) ?? d.notesFormat
        chatFormat = try c.decodeIfPresent(ExportDocumentFormat.self, forKey: .chatFormat) ?? d.chatFormat
        addedSlidesFormat = try c.decodeIfPresent(ExportSlideFormat.self, forKey: .addedSlidesFormat) ?? d.addedSlidesFormat
        capturedSlidesFormat = try c.decodeIfPresent(ExportSlideFormat.self, forKey: .capturedSlidesFormat) ?? d.capturedSlidesFormat
        combineSlides = try c.decodeIfPresent(Bool.self, forKey: .combineSlides) ?? d.combineSlides
        container = try c.decodeIfPresent(ExportContainer.self, forKey: .container) ?? d.container
        mergeTranscripts = try c.decodeIfPresent(Bool.self, forKey: .mergeTranscripts) ?? d.mergeTranscripts
        chatShowSources = try c.decodeIfPresent(Bool.self, forKey: .chatShowSources) ?? d.chatShowSources
        chatNameAI = try c.decodeIfPresent(Bool.self, forKey: .chatNameAI) ?? d.chatNameAI
        chatIncludePictures = try c.decodeIfPresent(Bool.self, forKey: .chatIncludePictures) ?? d.chatIncludePictures
        largeDeck = try c.decodeIfPresent(ExportLargeDeckChoice.self, forKey: .largeDeck) ?? d.largeDeck
        videoCaptions = try c.decodeIfPresent(Bool.self, forKey: .videoCaptions) ?? d.videoCaptions
    }
}
