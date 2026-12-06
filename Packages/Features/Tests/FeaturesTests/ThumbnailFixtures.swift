@preconcurrency import AVFoundation
import AppCore
import CoreGraphics
import FeatureSupport
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Real files made here, no models and no screen: a tiny video, a one-page PDF, a picture and a tone.
enum ThumbnailFixtures {
    static func need<T>(_ value: T?) throws -> T {
        guard let value else { throw CocoaError(.fileReadUnknown) }
        return value
    }

    static func tempFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "earmark-thumbs-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A video of `frames` frames at 10 per second: the first `blackFrames` are black, the rest are a bright picture with detail.
    static func writeVideo(_ url: URL, frames: Int, blackFrames: Int) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(
            mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        writer.add(input)
        guard writer.startWriting() else { throw CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        for index in 0..<frames {
            while !input.isReadyForMoreMediaData { await Task.yield() }
            let buffer = try pixelBuffer(bright: index >= blackFrames)
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 10))
        }
        input.markAsFinished()
        await writer.finishWriting()
    }

    private static func pixelBuffer(bright: Bool) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &made)
        guard let buffer = made else { throw CocoaError(.fileWriteUnknown) }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw CocoaError(.fileWriteUnknown) }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for row in 0..<64 {
            let line = base.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self)
            for column in 0..<64 {
                let value: UInt8 = bright ? UInt8(60 + (column * 3) % 190) : 0
                line[column * 4] = value
                line[column * 4 + 1] = bright ? UInt8(120 + row % 100) : 0
                line[column * 4 + 2] = value
                line[column * 4 + 3] = 255
            }
        }
        return buffer
    }

    /// A one-page PDF with a dark bar on white.
    static func writePDF(_ url: URL) throws {
        var box = CGRect(x: 0, y: 0, width: 400, height: 225)
        guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else { throw CocoaError(.fileWriteUnknown) }
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(gray: 0.1, alpha: 1))
        context.fill(CGRect(x: 30, y: 150, width: 240, height: 30))
        context.endPDFPage()
        context.closePDF()
    }

    static func writePNG(_ url: URL, width: Int = 800, height: Int = 450) throws {
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        context.setFillColor(CGColor(gray: 0.95, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(gray: 0.2, alpha: 1))
        context.fill(CGRect(x: 40, y: 300, width: 400, height: 50))
        guard let image = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Two seconds of a 440 Hz tone, loud in the second half only when `quietFirstHalf`; silence when `amplitude` is 0.
    static func writeTone(_ url: URL, amplitude: Float, quietFirstHalf: Bool = false) throws {
        let format = try Self.need(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
        ])
        let frames = AVAudioFrameCount(32_000)
        let buffer = try Self.need(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try Self.need(buffer.floatChannelData?[0])
        for index in 0..<Int(frames) {
            let scale: Float = quietFirstHalf && index < Int(frames) / 2 ? 0.05 : 1
            samples[index] = amplitude * scale * sinf(Float(index) * 2 * .pi * 440 / 16_000)
        }
        try file.write(from: buffer)
    }

    /// A solid-colour picture (for fake generators).
    static func image(gray: CGFloat = 0.6, width: Int = 64, height: Int = 36) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: gray, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(gray: 0.1, alpha: 1))
        context.fill(CGRect(x: 4, y: 4, width: width / 2, height: height / 3))
        return context.makeImage()!
    }
}

/// Counts what was asked of it and can hold work until released.
final class FakeGenerator: ThumbnailGenerating, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var running = 0
    private var peak = 0
    private var gate: Gate?

    actor Gate {
        private var open = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if open { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func release() {
            open = true
            for waiter in waiters { waiter.resume() }
            waiters = []
        }
    }

    var callCount: Int { lock.withLock { calls } }
    var highWater: Int { lock.withLock { peak } }
    var inFlight: Int { lock.withLock { running } }
    func hold(_ gate: Gate) { lock.withLock { self.gate = gate } }

    private func enter() async {
        let gate = lock.withLock { () -> Gate? in
            calls += 1
            running += 1
            peak = max(peak, running)
            return self.gate
        }
        await gate?.wait()
    }

    private func leave() { lock.withLock { running -= 1 } }

    func videoFrame(at url: URL, maxPixel: Int) async -> CGImage? {
        await enter()
        defer { leave() }
        return ThumbnailFixtures.image()
    }

    func slide(from plan: ThumbnailPlan, maxPixel: Int) async -> CGImage? {
        await enter()
        defer { leave() }
        return ThumbnailFixtures.image(gray: 0.9)
    }

    func waveformHeights(at url: URL, bars: Int) async -> [Float]? {
        await enter()
        defer { leave() }
        return (0..<bars).map { Float($0 % 7 + 1) / 8 }
    }
}

/// Answers with the plans it was given; counts how often it was asked.
final class FakeResolver: ThumbnailResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var plans: [TranscriptID: ThumbnailPlan] = [:]
    private var lines: [TranscriptID: [Segment]] = [:]
    private var asked = 0

    var planRequests: Int { lock.withLock { asked } }
    func set(_ plan: ThumbnailPlan, for id: TranscriptID) { lock.withLock { plans[id] = plan } }
    func set(segments: [Segment], for id: TranscriptID) { lock.withLock { lines[id] = segments } }

    func plan(for transcript: Transcript, preferVideoFrame: Bool) async -> ThumbnailPlan {
        lock.withLock {
            asked += 1
            return plans[transcript.id]
                ?? ThumbnailPlan(kind: .textPreview, input: .text, fingerprint: "text|\(transcript.title)")
        }
    }

    func segments(for transcript: Transcript) async -> [Segment] { lock.withLock { lines[transcript.id] ?? [] } }
}
