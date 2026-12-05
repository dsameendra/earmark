import AVFoundation
import AppCore
import CoreMedia
import Foundation
@preconcurrency import ScreenCaptureKit
import os

public enum VideoRecordingError: Error, Equatable, Sendable {
    case noMeetingWindow
    case writerFailed(String)
}

/// Opt-in meeting-window video (MTG-AC-09): `SCStream` of the app's largest on-screen window encoded to HEVC `.mov` with
/// `AVAssetWriter` (10 s movie fragments so an interrupted file stays playable). The first `start` triggers the Screen
/// Recording permission prompt: the permission is needed only at that moment, never at launch.
///
/// Compile-checked only: ScreenCaptureKit behaviour, the TCC prompt and HEVC output are unverified on a real meeting.
public final class ScreenCaptureVideoRecorder: MeetingVideoRecording, @unchecked Sendable {
    private let signatures: [MeetingAppSignature]
    private let framesPerSecond: Int
    private let bitRate: Int
    private let lock = OSAllocatedUnfairLock()
    private var stream: SCStream?
    private var output: FrameWriter?
    public let interruptions: AsyncStream<String>
    private let interrupted: AsyncStream<String>.Continuation

    public init(signatures: [MeetingAppSignature] = MeetingAppSignature.defaults, framesPerSecond: Int = 10, bitRate: Int = 1_500_000) {
        self.signatures = signatures
        self.framesPerSecond = framesPerSecond
        self.bitRate = bitRate
        (interruptions, interrupted) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    public func start(app: MeetingApp, to url: URL) async throws {
        // Meet and browser calls live in a browser window: any known browser counts, and a window titled like a Meet call wins.
        let isBrowserCall = app == .meet || app == .browser
        let signature: MeetingAppSignature
        if isBrowserCall {
            signature = MeetingAppSignature(app: app, bundleIDPrefixes: BrowserSignature.defaults.flatMap(\.bundleIDPrefixes))
        } else if let found = signatures.first(where: { $0.app == app }) {
            signature = found
        } else {
            throw VideoRecordingError.noMeetingWindow
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        var windows = content.windows.filter { window in
            window.isOnScreen && window.frame.width >= 200 && window.frame.height >= 150
                && (window.owningApplication?.bundleIdentifier).map(signature.matches) == true
        }
        if isBrowserCall {
            let meetWindows = windows.filter { MeetTitle.isMeetCall($0.title ?? "") }
            if !meetWindows.isEmpty { windows = meetWindows }
        }
        guard let window = windows.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else {
            throw VideoRecordingError.noMeetingWindow
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        // The window frame is in points: record its pixels (Retina), up to a 2560 pixel long edge.
        let scale = Double(filter.pointPixelScale)
        let longEdge = max(window.frame.width, window.frame.height) * scale
        let fit = min(1, 2560 / longEdge) * scale
        let width = Int(window.frame.width * fit) / 2 * 2
        let height = Int(window.frame.height * fit) / 2 * 2
        let writer = try FrameWriter(url: url, width: width, height: height, bitRate: bitRate, interrupted: interrupted)

        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(framesPerSecond))
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = true
        configuration.capturesAudio = false
        let stream = SCStream(filter: filter, configuration: configuration, delegate: writer)
        try stream.addStreamOutput(writer, type: .screen, sampleHandlerQueue: writer.queue)
        try await stream.startCapture()
        lock.withLock {
            self.stream = stream
            self.output = writer
        }
    }

    public func firstFrameHostSeconds() async -> Double? {
        lock.withLock { output }?.firstFrameSeconds
    }

    public func stop() async throws {
        let (stream, writer) = lock.withLock { () -> (SCStream?, FrameWriter?) in
            defer {
                self.stream = nil
                self.output = nil
            }
            return (self.stream, self.output)
        }
        try? await stream?.stopCapture()
        try await writer?.finish()
    }
}

/// Receives screen frames and appends them to an HEVC `AVAssetWriter`.
private final class FrameWriter: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "lk.dumindu.earmark.meetings.video")
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private var sessionStarted = false
    private var reportedFailure = false
    private let firstFrame = OSAllocatedUnfairLock<Double?>(initialState: nil)
    /// ScreenCaptureKit stamps frames with the host clock, the same one the audio chunks carry.
    var firstFrameSeconds: Double? { firstFrame.withLock { $0 } }
    private let interrupted: AsyncStream<String>.Continuation

    init(url: URL, width: Int, height: Int, bitRate: Int, interrupted: AsyncStream<String>.Continuation) throws {
        self.interrupted = interrupted
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
        input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitRate],
            ])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw VideoRecordingError.writerFailed("cannot add video input") }
        writer.add(input)
        guard writer.startWriting() else { throw VideoRecordingError.writerFailed(writer.error?.localizedDescription ?? "startWriting") }
        super.init()
    }

    /// macOS ended the stream: the window closed, sharing was stopped from the menu bar, or capture failed.
    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        interrupted.yield(error.localizedDescription)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        // Every later frame sees the failed writer: report it once.
        if writer.status == .failed, !reportedFailure {
            reportedFailure = true
            interrupted.yield(writer.error?.localizedDescription ?? "the video file failed")
        }
        guard type == .screen, sampleBuffer.isValid, writer.status == .writing else { return }
        // Only complete frames carry pixel data (idle/blank frames are status-only).
        guard
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
            let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete
        else { return }
        if !sessionStarted {
            writer.startSession(atSourceTime: sampleBuffer.presentationTimeStamp)
            sessionStarted = true
            let seconds = sampleBuffer.presentationTimeStamp.seconds
            firstFrame.withLock { $0 = seconds }
        }
        if input.isReadyForMoreMediaData { input.append(sampleBuffer) }
    }

    func finish() async throws {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
        guard sessionStarted else {
            writer.cancelWriting()
            throw VideoRecordingError.noMeetingWindow
        }
        // A writer that already failed cannot be marked finished.
        guard writer.status == .writing else { throw VideoRecordingError.writerFailed(writer.error?.localizedDescription ?? "failed") }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status == .failed { throw VideoRecordingError.writerFailed(writer.error?.localizedDescription ?? "failed") }
    }
}
