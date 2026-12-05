import AVFoundation
import CoreMedia
import Foundation

/// Puts the meeting audio into the window video, so the transcript has one playable movie. Samples are copied, not
/// re-encoded.
enum VideoMuxer {
    static let outputName = "meeting.mov"

    enum Failure: Error, Equatable {
        case noVideoTrack, noAudioTrack, cannotExport, empty
    }

    /// One stretch of video and how long after the audio began its first frame arrived; negative trims the video.
    struct Piece: Sendable {
        var video: URL
        var offset: TimeInterval
    }

    static func combine(video: URL, audio: URL, videoStartOffset: TimeInterval, to output: URL) async throws {
        _ = try await combine(pieces: [Piece(video: video, offset: videoStartOffset)], audio: audio, to: output)
    }

    /// Lays the pieces on the audio's timeline with nothing shown between them. A piece that cannot be read is left out;
    /// the pieces that went in are returned.
    static func combine(pieces: [Piece], audio: URL, to output: URL) async throws -> [URL] {
        let audioAsset = AVURLAsset(url: audio)
        guard let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first else { throw Failure.noAudioTrack }
        let audioRange = try await audioTrack.load(.timeRange)

        let composition = AVMutableComposition()
        guard
            let outVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
            let outAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure.cannotExport }
        try outAudio.insertTimeRange(audioRange, of: audioTrack, at: .zero)

        var joined: [URL] = []
        var end = CMTime.zero
        var failure: any Error = Failure.noVideoTrack
        for piece in pieces.sorted(by: { $0.offset < $1.offset }) {
            let asset = AVURLAsset(url: piece.video)
            let track: AVAssetTrack
            var source: CMTimeRange
            do {
                guard let found = try await asset.loadTracks(withMediaType: .video).first else { continue }
                track = found
                source = try await track.load(.timeRange)
            } catch {
                failure = error
                continue
            }
            var at = CMTime(seconds: max(0, piece.offset), preferredTimescale: 600)
            if piece.offset < 0 {
                let skip = CMTime(seconds: -piece.offset, preferredTimescale: 600)
                source = CMTimeRange(start: source.start + skip, end: source.end)
            }
            // A piece never overlaps the one before it.
            if at < end { at = end }
            guard source.duration > .zero else {
                failure = Failure.empty
                continue
            }
            if at > end { outVideo.insertEmptyTimeRange(CMTimeRange(start: end, end: at)) }
            try outVideo.insertTimeRange(source, of: track, at: at)
            if joined.isEmpty { outVideo.preferredTransform = try await track.load(.preferredTransform) }
            end = at + source.duration
            joined.append(piece.video)
        }
        guard !joined.isEmpty else { throw failure }

        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw Failure.cannotExport
        }
        // Written beside the target and moved into place, so a half-written movie is never attached.
        let partial = output.deletingLastPathComponent().appendingPathComponent("partial-" + output.lastPathComponent)
        let fm = FileManager.default
        try? fm.removeItem(at: partial)
        do {
            try await export.export(to: partial, as: .mov)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
        let written = AVURLAsset(url: partial)
        let hasVideo = try await !written.loadTracks(withMediaType: .video).isEmpty
        let hasAudio = try await !written.loadTracks(withMediaType: .audio).isEmpty
        guard hasVideo, hasAudio else {
            try? fm.removeItem(at: partial)
            throw Failure.empty
        }
        try? fm.removeItem(at: output)
        try fm.moveItem(at: partial, to: output)
        return joined
    }
}
