@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Makes thumbnail pictures from real files. Every call runs off the main thread, reads a finished file and stops when its task
/// is cancelled. Nothing here records, uploads or logs anything.
public struct SystemThumbnailGenerator: ThumbnailGenerating {
    public init() {}

    // MARK: Video

    /// How far into a stretch of video to look, in turn, for a picture that is not black or flat.
    static let candidateFractions: [Double] = [0.10, 0.22, 0.35, 0.5, 0.65, 0.8, 0.03]

    @concurrent
    public func videoFrame(at url: URL, maxPixel: Int) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else { return nil }
        // Video may start after the audio did, so look inside the first stretch that has pictures.
        var range = (try? await track.load(.timeRange)) ?? .invalid
        if let segments = try? await track.load(.segments), let first = segments.first(where: { !$0.isEmpty }) {
            range = first.timeMapping.target
        }
        let length = range.duration.seconds
        guard range.isValid, length.isFinite, length > 0 else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        for fraction in Self.candidateFractions {
            guard !Task.isCancelled else { return nil }
            let time = CMTime(seconds: range.start.seconds + length * fraction, preferredTimescale: 600)
            guard let image = try? await generator.image(at: time).image else { continue }
            if !FrameStats(image).isBlank { return image }
        }
        // Every look was dark or flat: the card shows its glyph rather than a black rectangle.
        return nil
    }

    // MARK: Slides

    @concurrent
    public func slide(from plan: ThumbnailPlan, maxPixel: Int) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        switch plan.input {
        case .slidePDF(let url): return Self.firstPDFPage(url, maxPixel: maxPixel)
        case .slideImage(let url): return Self.downsample(url, maxPixel: maxPixel)
        default: return nil
        }
    }

    static func firstPDFPage(_ url: URL, maxPixel: Int) -> CGImage? {
        guard let document = CGPDFDocument(url as CFURL), let page = document.page(at: 1) else { return nil }
        let box = page.getBoxRect(.cropBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let rotation = page.rotationAngle
        let swapped = rotation == 90 || rotation == 270
        let natural = swapped ? CGSize(width: box.height, height: box.width) : box.size
        let scale = CGFloat(maxPixel) / max(natural.width, natural.height)
        let width = max(1, Int((natural.width * scale).rounded()))
        let height = max(1, Int((natural.height * scale).rounded()))
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(x: 0, y: 0, width: width, height: height), rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        return context.makeImage()
    }

    /// An image file no larger than `maxPixel` on its long side, decoded without loading the full-size picture.
    static func downsample(_ url: URL, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel, kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    // MARK: Audio

    private static let sampleRate = 8_000

    /// One bar per slice of the file: the loudest sample in a short window at the middle of each slice. Short windows keep a
    /// long recording cheap to read, and each bar is measured on its own so a cancelled task stops between bars.
    @concurrent
    public func waveformHeights(at url: URL, bars: Int) async -> [Float]? {
        let asset = AVURLAsset(url: url)
        guard bars > 0, let track = try? await asset.loadTracks(withMediaType: .audio).first,
            let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0
        else { return nil }
        let slice = duration / Double(bars)
        let window = min(slice, 0.5)
        var raw = [Float](repeating: 0, count: bars)
        for index in 0..<bars {
            guard !Task.isCancelled else { return nil }
            let start = Double(index) * slice + (slice - window) / 2
            raw[index] = Self.peak(of: asset, track: track, start: start, length: window)
        }
        return Self.normalized(raw)
    }

    private static func peak(of asset: AVAsset, track: AVAssetTrack, start: Double, length: Double) -> Float {
        guard let reader = try? AVAssetReader(asset: asset) else { return 0 }
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600), duration: CMTime(seconds: length, preferredTimescale: 600))
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false, AVNumberOfChannelsKey: 1,
                AVSampleRateKey: sampleRate,
            ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return 0 }
        reader.add(output)
        guard reader.startReading() else { return 0 }
        var peak: Float = 0
        var scratch = [Float]()
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
            if scratch.count < count { scratch = [Float](repeating: 0, count: count) }
            let copied = scratch.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size, destination: base)
                    == kCMBlockBufferNoErr
            }
            guard copied else { continue }
            for sample in scratch.prefix(count) { peak = max(peak, abs(sample)) }
        }
        return peak
    }

    /// Scales so the loud end (the 90th percentile) reaches 1. Silent audio stays flat.
    static func normalized(_ raw: [Float]) -> [Float] {
        guard !raw.isEmpty else { return raw }
        let sorted = raw.sorted()
        let reference = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))]
        guard reference > 0.0005 else { return [Float](repeating: 0, count: raw.count) }
        return raw.map { min(1, $0 / reference) }
    }
}

/// How dark and how flat a picture is, measured on a 16 by 16 copy, so a black first frame or a fade is not used as a thumbnail.
struct FrameStats: Sendable {
    var mean: Double
    var spread: Double

    var isBlank: Bool { mean < 0.06 || spread < 0.04 }
    var score: Double { mean + spread }

    init(mean: Double, spread: Double) {
        self.mean = mean
        self.spread = spread
    }

    init(_ image: CGImage) {
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard
                let context = CGContext(
                    data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else {
            self.init(mean: 0, spread: 0)
            return
        }
        let total = pixels.reduce(0) { $0 + Int($1) }
        let low = Double(pixels.min() ?? 0) / 255
        let high = Double(pixels.max() ?? 0) / 255
        self.init(mean: Double(total) / Double(pixels.count) / 255, spread: high - low)
    }
}

/// Pictures to and from the bytes the cache keeps.
enum ThumbnailImageCoding {
    static func jpeg(_ image: CGImage, quality: Double = 0.78) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    static func image(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}
