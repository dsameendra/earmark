import AppCore
import CoreGraphics
import Foundation

/// The glyph a card draws when it has no picture.
public enum ThumbnailGlyph: String, Codable, Sendable {
    case document, video, audio, captions, dictation, folder
}

/// What a thumbnail shows. The name is what VoiceOver hears, so a card reads "Q3 planning review, first slide, 51:20".
public enum ThumbnailKind: String, Codable, Sendable, CaseIterable {
    case videoFrame, firstSlide, capturedSlide, waveform, textPreview, liveCaptions, dictation, folder, placeholder

    public var accessibilityName: String {
        switch self {
        case .videoFrame: "video frame"
        case .firstSlide: "first slide"
        case .capturedSlide: "captured slide"
        case .waveform: "audio waveform"
        case .textPreview: "text preview"
        case .liveCaptions: "live captions"
        case .dictation: "dictation"
        case .folder: "folder collage"
        case .placeholder: "no preview"
        }
    }

    /// Kinds that are pictures or bars drawn from a file (and so can outlive the file as a dimmed cached copy).
    var isDerivedFromMedia: Bool { self == .videoFrame || self == .firstSlide || self == .capturedSlide || self == .waveform }
}

/// Bars for a waveform thumbnail: heights 0...1 and a speaker colour slot per bar (0 when nobody is known).
public struct WaveformBars: Sendable, Equatable {
    public var heights: [Float]
    public var speakerSlots: [Int]
    public init(heights: [Float], speakerSlots: [Int] = []) {
        self.heights = heights
        self.speakerSlots = speakerSlots
    }
}

/// One finished thumbnail. Drawing and colours are the view's job, so the same data serves light, dark and Increase Contrast.
public struct Thumbnail: Sendable {
    public enum Content: Sendable {
        case image(CGImage)
        case bars(WaveformBars)
        case text(title: String, lines: [String])
        case glyph
    }

    public var kind: ThumbnailKind
    public var content: Content
    public var glyph: ThumbnailGlyph
    /// For slides: how many there are ("1 / 14", "Captured 3").
    public var slideCount: Int?
    /// Made from a cached copy because the media is gone.
    public var isStale: Bool

    public init(kind: ThumbnailKind, content: Content, glyph: ThumbnailGlyph = .document, slideCount: Int? = nil, isStale: Bool = false) {
        self.kind = kind
        self.content = content
        self.glyph = glyph
        self.slideCount = slideCount
        self.isStale = isStale
    }

    public static func glyph(_ kind: ThumbnailKind, _ glyph: ThumbnailGlyph) -> Thumbnail {
        Thumbnail(kind: kind, content: .glyph, glyph: glyph)
    }
}

/// What to draw for one transcript and where its data comes from. Built from the library; the fingerprint says whether a
/// cached entry still matches the files it was made from.
public struct ThumbnailPlan: Sendable, Equatable {
    public enum Input: Sendable, Equatable {
        case video(URL)
        case slidePDF(URL)
        case slideImage(URL)
        case audio(URL)
        case text
        case glyph
    }

    public var kind: ThumbnailKind
    public var input: Input
    /// Changes when the media, the slides, the title text or the pictures chosen in Settings change.
    public var fingerprint: String
    public var slideCount: Int?
    /// The file the plan reads is outside the library and needs its bookmark's access.
    public var needsSecurityScope: Bool
    /// The transcript refers to media that cannot be found. A cached picture is then kept, dimmed.
    public var mediaMissing: Bool

    public init(
        kind: ThumbnailKind, input: Input, fingerprint: String, slideCount: Int? = nil, needsSecurityScope: Bool = false,
        mediaMissing: Bool = false
    ) {
        self.kind = kind
        self.input = input
        self.fingerprint = fingerprint
        self.slideCount = slideCount
        self.needsSecurityScope = needsSecurityScope
        self.mediaMissing = mediaMissing
    }
}

/// Finds what a transcript's thumbnail is made from. The real one reads the library; tests give a fixed answer.
public protocol ThumbnailResolving: Sendable {
    func plan(for transcript: Transcript, preferVideoFrame: Bool) async -> ThumbnailPlan
    /// The transcript's segments, for the text preview and for speaker colours.
    func segments(for transcript: Transcript) async -> [Segment]
}

/// Makes the pictures. The real one uses AVFoundation, PDFKit and ImageIO; tests count calls and hold them.
public protocol ThumbnailGenerating: Sendable {
    func videoFrame(at url: URL, maxPixel: Int) async -> CGImage?
    func slide(from plan: ThumbnailPlan, maxPixel: Int) async -> CGImage?
    func waveformHeights(at url: URL, bars: Int) async -> [Float]?
}

/// Names shared by the places that write and read slides.
public enum SlideDeckNames {
    /// The deck automatic captures go to. It identifies a captured slide.
    public static let automatic = "Captured automatically"
}

/// What a cached thumbnail is stored as. One entry per transcript, with the fingerprint of what it was made from.
struct ThumbnailRecord: Codable, Sendable {
    static let currentVersion = 1
    var version = ThumbnailRecord.currentVersion
    var kind: ThumbnailKind
    var glyph: ThumbnailGlyph = .document
    var fingerprint: String
    var slideCount: Int?
    var bars: [UInt8]?
    var slots: [UInt8]?
    var title: String?
    var lines: [String]?
    var jpeg: Data?
}

/// A hash that is the same in every run (Swift's own `hashValue` is not), for fingerprints kept on disk.
enum ThumbnailHash {
    static func of(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return String(hash, radix: 16)
    }
}
