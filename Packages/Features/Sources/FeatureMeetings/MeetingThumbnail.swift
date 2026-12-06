import CoreGraphics
import FeatureSupport
import Foundation

/// One still from a saved meeting video, for its card. Reads a finished file only: nothing is captured. Shares the Library's
/// frame choice, which skips black and flat frames.
enum MeetingThumbnail {
    static func make(url: URL, maxPixel: Int = 480) async -> CGImage? {
        await SystemThumbnailGenerator().videoFrame(at: url, maxPixel: maxPixel)
    }
}
