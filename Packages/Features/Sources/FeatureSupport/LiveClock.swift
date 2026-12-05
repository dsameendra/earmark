import AppCore
import Foundation

/// What the finalizer could not do, kept so the finished transcript can say it.
public struct MeetingFinalizationNotice: Codable, Sendable, Equatable {
    /// The live draft that still holds the notes, files and chat, when they could not be moved.
    public var notesLeftOn: TranscriptID?
    public var videoNotAttached: Bool
    public init(notesLeftOn: TranscriptID? = nil, videoNotAttached: Bool = false) {
        self.notesLeftOn = notesLeftOn
        self.videoNotAttached = videoNotAttached
    }
    public var isEmpty: Bool { notesLeftOn == nil && !videoNotAttached }
}

/// Moves times written on a live draft onto the recording's clock, as the finalizer does for what it moves itself.
public enum LiveClock {
    /// Every "[mm:ss]" or "[h:mm:ss]" link in a notes page, later by `offset`.
    public static func shifting(_ markdown: String, by offset: TimeInterval) -> String {
        let seconds = Int(offset.rounded())
        guard seconds > 0 else { return markdown }
        let pattern = /\[(?:(\d{1,2}):)?(\d{2}):(\d{2})\]/
        return markdown.replacing(pattern) { match in
            let hours = match.output.1.flatMap { Int($0) } ?? 0
            let minutes = Int(match.output.2) ?? 0
            var total = hours * 3600
            total += minutes * 60
            total += (Int(match.output.3) ?? 0) + seconds
            return "[\(label(TimeInterval(total)))]"
        }
    }

    /// A chat answer's transcript sources, later by `offset`. Their labels are times too.
    public static func shifting(_ message: ChatMessage, by offset: TimeInterval) -> ChatMessage {
        guard offset > 0 else { return message }
        var moved = message
        moved.sources = message.sources.map { source in
            guard source.kind == .transcript, let time = source.time else { return source }
            var later = source
            later.time = time + offset
            later.label = label(time + offset)
            return later
        }
        return moved
    }

    /// "12:52" or "1:02:03".
    static func label(_ time: TimeInterval) -> String {
        let total = max(0, Int(time))
        let (h, m, s) = (total / 3600, (total % 3600) / 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}
