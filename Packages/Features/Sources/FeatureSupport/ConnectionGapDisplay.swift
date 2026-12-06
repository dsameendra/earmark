import Foundation

/// One stretch of a recording during which the call was away, on the recording's own timeline (so times stay aligned).
public struct ConnectionGapSpan: Sendable, Equatable {
    public var start: TimeInterval
    public var end: TimeInterval

    public init(start: TimeInterval, end: TimeInterval) {
        self.start = start
        self.end = max(start, end)
    }

    public var duration: TimeInterval { end - start }

    /// "Connection lost at 12:48".
    public var title: String { "Connection lost at \(Self.clock(start))" }
    /// "3:04 not recorded, 12:48 to 15:52. Times stay aligned."
    public var detail: String {
        "\(ConnectionResumeText.timeLeft(duration)) not recorded \u{00B7} \(Self.clock(start)) to \(Self.clock(end)) "
            + "\u{00B7} Times stay aligned"
    }

    /// "Rejoined after 3 min" (under a minute: "Rejoined after 40 s"), said at the end of the gap.
    public var rejoined: String {
        let seconds = Int(duration.rounded())
        if seconds < 60 { return "Rejoined after \(seconds) s" }
        return "Rejoined after \(Int((duration / 60).rounded())) min"
    }

    private static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let rest = total % 60
        if hours > 0 { return String(format: "%d:%02d:%02d", hours, minutes, rest) }
        return String(format: "%d:%02d", minutes, rest)
    }

    /// The gaps a meeting's bookmarks record: a gap note sits at the moment the call went away and says how long it lasted.
    public static func spans(fromBookmarks bookmarks: [(time: TimeInterval, note: String)]) -> [ConnectionGapSpan] {
        bookmarks.compactMap { bookmark -> ConnectionGapSpan? in
            guard let seconds = ConnectionResumeText.gapSeconds(inNote: bookmark.note) else { return nil }
            return ConnectionGapSpan(start: bookmark.time, end: bookmark.time + seconds)
        }
        .sorted { $0.start < $1.start }
    }

    /// For each gap, the index of the row it sits before: the first whose start is not before the gap's start.
    /// An index equal to `rowStarts.count` means after the last row. `rowStarts` is in order.
    public static func placement(of gaps: [ConnectionGapSpan], rowStarts: [TimeInterval]) -> [Int: [ConnectionGapSpan]] {
        var placed: [Int: [ConnectionGapSpan]] = [:]
        for gap in gaps {
            let index = rowStarts.firstIndex { $0 >= gap.start } ?? rowStarts.count
            placed[index, default: []].append(gap)
        }
        return placed
    }
}

extension ConnectionResumeText {
    /// How long the gap in a gap note lasted: "Connection lost, 3:04 not recorded" gives 184. Nil for any other note.
    public static func gapSeconds(inNote note: String) -> TimeInterval? {
        guard isGapNote(note), let tail = note.split(separator: ",", maxSplits: 1).last, tail.count < note.count else { return nil }
        let word = tail.split(separator: " ").first.map(String.init) ?? ""
        let parts = word.split(separator: ":")
        guard parts.count == 2, let minutes = Int(parts[0]), let seconds = Int(parts[1]), seconds < 60 else { return nil }
        return TimeInterval(minutes * 60 + seconds)
    }
}

/// A request from the meeting screen to show the newest gap of a transcript the next time (or now, when open) it is shown.
@MainActor
public final class GapRevealCenter {
    public static let shared = GapRevealCenter()
    private var requests: Set<String> = []
    public init() {}

    /// Remembers that the transcript `key` should show its newest gap.
    public func request(key: any CustomStringConvertible) { requests.insert(key.description) }

    /// Whether `key` was asked to show its gap; asking again says no until the next request.
    public func take(key: any CustomStringConvertible) -> Bool { requests.remove(key.description) != nil }

    public func isRequested(key: any CustomStringConvertible) -> Bool { requests.contains(key.description) }
}
