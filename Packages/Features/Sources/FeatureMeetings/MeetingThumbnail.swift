@preconcurrency import AVFoundation
import CoreGraphics
import Foundation

/// One still from a saved meeting video, for its card. Reads a finished file only: nothing is captured.
enum MeetingThumbnail {
    static func make(url: URL, maxSize: CGSize = CGSize(width: 480, height: 270)) async -> CGImage? {
        let work = Task.detached(priority: .utility) { await frame(url: url, maxSize: maxSize) }
        // A card that scrolls away or changes stops its decode.
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    private static func frame(url: URL, maxSize: CGSize) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
            let segments = try? await track.load(.segments),
            // Video may start after the audio did, so look inside the first stretch that has pictures.
            let first = segments.first(where: { !$0.isEmpty })
        else { return nil }
        let range = first.timeMapping.target
        let into = min(range.duration.seconds / 3, 10)
        let time = CMTime(seconds: range.start.seconds + into, preferredTimescale: 600)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = maxSize
        return try? await generator.image(at: time).image
    }
}
