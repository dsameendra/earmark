import AppCore
import Foundation

/// Maps time counted in samples fed to a consumer back onto chunk time, which may jump forward (a source that waited,
/// restarted or was paused). With contiguous chunks this is `first chunk start + fed time`.
public struct ChunkTimeline: Sendable {
    /// Forward differences below this are not gaps.
    public static let tolerance: TimeInterval = 0.1

    private var breakpoints: [(fed: TimeInterval, media: TimeInterval)] = []
    private var fedSamples = 0

    public init() {}

    /// Seconds of audio fed so far.
    public var fed: TimeInterval { Double(fedSamples) / AudioChunk.sampleRate }

    /// Call for every chunk, in order. Returns true when this chunk does not follow the previous one.
    @discardableResult
    public mutating func feed(_ chunk: AudioChunk) -> Bool {
        let at = fed
        var jumped = false
        if breakpoints.isEmpty {
            breakpoints.append((at, chunk.startSeconds))
        } else if chunk.startSeconds - start(at) > Self.tolerance {
            breakpoints.append((at, chunk.startSeconds))
            jumped = true
        }
        fedSamples += chunk.samples.count
        return jumped
    }

    /// Chunk time of something that starts at `time` fed seconds. At a gap, the time after it.
    public func start(_ time: TimeInterval) -> TimeInterval {
        map(time, using: breakpoints.last { $0.fed <= time })
    }

    /// Chunk time of something that ends at `time` fed seconds. At a gap, the time before it.
    public func end(_ time: TimeInterval) -> TimeInterval {
        map(time, using: breakpoints.last { $0.fed < time })
    }

    /// A span of fed time as the spans of chunk time it covers: one, or one on each side of every gap inside it.
    public func ranges(from lower: TimeInterval, to upper: TimeInterval) -> [TimeRange] {
        var cuts = [lower]
        cuts += breakpoints.map(\.fed).filter { $0 > lower && $0 < upper }
        cuts.append(upper)
        return zip(cuts, cuts.dropFirst()).map { TimeRange(start: start($0), end: end($1)) }
    }

    private func map(_ time: TimeInterval, using point: (fed: TimeInterval, media: TimeInterval)?) -> TimeInterval {
        guard let point = point ?? breakpoints.first else { return time }
        return point.media + (time - point.fed)
    }
}
