import AppCore
import SwiftUI

/// Words and symbols for the Export sheet and the Settings summary (N6).
public enum ExportPackText {
    public static func title(_ item: ExportPackItem, many: Bool = false) -> String {
        switch item {
        case .transcript: many ? "Transcripts" : "Transcript"
        case .notes: many ? "Notes and summaries" : "Notes and summary"
        case .chat: "Chat"
        case .slidesAdded: "Slides you added"
        case .slidesCaptured: "Slides captured automatically"
        case .video: many ? "Videos" : "Video"
        }
    }

    public static func symbol(_ item: ExportPackItem) -> String {
        switch item {
        case .transcript: "text.alignleft"  // stock-chrome: item glyph
        case .notes: "doc.text"  // stock-chrome: item glyph
        case .chat: "bubble.left"  // stock-chrome: item glyph
        case .slidesAdded: "rectangle.on.rectangle"  // stock-chrome: item glyph
        case .slidesCaptured: "viewfinder"  // stock-chrome: item glyph
        case .video: "film"  // stock-chrome: item glyph
        }
    }

    public static func title(_ format: ExportDocumentFormat) -> String {
        switch format {
        case .markdown: "Markdown (.md)"
        case .txt: "Plain text (.txt)"
        case .pdf: "PDF (.pdf)"
        case .docx: "Word (.docx)"
        case .json: "JSON (.json)"
        }
    }

    public static func title(_ format: ExportSlideFormat) -> String {
        switch format {
        case .pdfDeck: "PDF deck"
        case .images: "Pictures"
        }
    }

    public static func title(_ choice: ExportLargeDeckChoice) -> String {
        switch choice {
        case .reduce: "Reduce pictures to 1600 pt wide"
        case .keepFull: "Keep full size"
        case .split: "Split into PDFs of 100 slides"
        case .imagesOnly: "Pictures only, no deck PDF"
        }
    }

    /// One line for Settings: what is remembered.
    public static func includedSummary(_ choices: ExportPackChoices) -> String {
        let names = ExportPackItem.allCases.filter { choices.included.contains($0) }.map { title($0) }
        return names.isEmpty ? "Nothing" : names.joined(separator: ", ")
    }

    public static func formatsSummary(_ choices: ExportPackChoices) -> String {
        [
            title(choices.notesFormat).components(separatedBy: " (").first ?? "", title(choices.addedSlidesFormat),
        ].joined(separator: ", ")
    }
}

/// Opens the Export sheet for these transcripts from anywhere in the window (Library selection, a finished meeting). The shell
/// sets it; the default does nothing.
private struct ExportTranscriptsKey: EnvironmentKey {
    static let defaultValue: @MainActor @Sendable ([TranscriptID]) -> Void = { _ in }
}

extension EnvironmentValues {
    public var exportTranscripts: @MainActor @Sendable ([TranscriptID]) -> Void {
        get { self[ExportTranscriptsKey.self] }
        set { self[ExportTranscriptsKey.self] = newValue }
    }
}
