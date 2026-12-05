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

    /// `videoStartOffset` is how long after the audio began the first video frame arrived; negative trims the video.
    static func combine(video: URL, audio: URL, videoStartOffset: TimeInterval, to output: URL) async throws {
        let videoAsset = AVURLAsset(url: video)
        let audioAsset = AVURLAsset(url: audio)
        guard let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first else { throw Failure.noVideoTrack }
        guard let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first else { throw Failure.noAudioTrack }
        let videoRange = try await videoTrack.load(.timeRange)
        let audioRange = try await audioTrack.load(.timeRange)

        let composition = AVMutableComposition()
        guard
            let outVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
            let outAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure.cannotExport }
        try outAudio.insertTimeRange(audioRange, of: audioTrack, at: .zero)

        let offset = CMTime(seconds: videoStartOffset, preferredTimescale: 600)
        var source = videoRange
        var at = CMTime.zero
        if videoStartOffset >= 0 {
            at = offset
        } else {
            let skip = CMTime(seconds: -videoStartOffset, preferredTimescale: 600)
            source = CMTimeRange(start: videoRange.start + skip, end: videoRange.end)
        }
        guard source.duration > .zero else { throw Failure.empty }
        if at > .zero { outVideo.insertEmptyTimeRange(CMTimeRange(start: .zero, duration: at)) }
        try outVideo.insertTimeRange(source, of: videoTrack, at: at)
        outVideo.preferredTransform = try await videoTrack.load(.preferredTransform)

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
    }
}
