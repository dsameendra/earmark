import AVFoundation
import AppCore
import CoreImage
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
    private let encoding: @Sendable () async -> VideoEncoding
    private let lock = OSAllocatedUnfairLock()
    private var stream: SCStream?
    private var output: FrameWriter?
    private let broadcaster = Broadcaster<VideoStreamEvent>()

    public init(
        signatures: [MeetingAppSignature] = MeetingAppSignature.defaults, framesPerSecond: Int = 10,
        encoding: @escaping @Sendable () async -> VideoEncoding = { .standard }
    ) {
        self.signatures = signatures
        self.framesPerSecond = framesPerSecond
        self.encoding = encoding
    }

    public func events() -> AsyncStream<VideoStreamEvent> { broadcaster.stream() }

    public func reserveBytes() async -> Int64 { await encoding().reserveBytes }

    public func start(app: MeetingApp, to url: URL) async throws {
        try await start(app: app, targetBundleID: nil, to: url)
    }

    /// A window as the choice below sees it.
    struct WindowCandidate: Sendable {
        var bundleID: String
        var title: String
        var width: Double
        var height: Double
    }

    /// The window to record: the meeting app's largest; for browser calls only the chosen browser when one is known,
    /// and a window titled like a Meet call wins.
    static func chooseWindow(
        _ windows: [WindowCandidate], app: MeetingApp, targetBundleID: String?, signatures: [MeetingAppSignature]
    ) -> Int? {
        let isBrowserCall = app == .meet || app == .browser
        let matches: (String) -> Bool
        if isBrowserCall {
            var browsers = BrowserSignature.defaults
            if let targetBundleID {
                let chosen = browsers.filter { $0.captureBundleID == targetBundleID || $0.matches(targetBundleID) }
                if !chosen.isEmpty { browsers = chosen }
            }
            let signature = MeetingAppSignature(app: app, bundleIDPrefixes: browsers.flatMap(\.bundleIDPrefixes))
            matches = { signature.matches($0) }
        } else if let signature = signatures.first(where: { $0.app == app }) {
            matches = { signature.matches($0) }
        } else {
            return nil
        }
        var found = windows.indices.filter { windows[$0].width >= 200 && windows[$0].height >= 150 && matches(windows[$0].bundleID) }
        if isBrowserCall {
            let calls = found.filter { MeetTitle.isMeetCall(windows[$0].title) }
            if !calls.isEmpty { found = calls }
        }
        func area(_ index: Int) -> Double { windows[index].width * windows[index].height }
        return found.max { area($0) < area($1) }
    }

    public func start(app: MeetingApp, targetBundleID: String?, to url: URL) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let onScreen = content.windows.filter(\.isOnScreen)
        let candidates = onScreen.map { window in
            WindowCandidate(
                bundleID: window.owningApplication?.bundleIdentifier ?? "", title: window.title ?? "",
                width: window.frame.width, height: window.frame.height)
        }
        guard let index = Self.chooseWindow(candidates, app: app, targetBundleID: targetBundleID, signatures: signatures) else {
            throw VideoRecordingError.noMeetingWindow
        }
        let window = onScreen[index]
        let filter = SCContentFilter(desktopIndependentWindow: window)
        // The window frame is in points: record its pixels (Retina), up to the quality setting's long edge.
        let chosen = await encoding()
        let scale = Double(filter.pointPixelScale)
        let longEdge = max(window.frame.width, window.frame.height) * scale
        let fit = min(1, Double(chosen.maxLongEdge) / longEdge) * scale
        let width = Int(window.frame.width * fit) / 2 * 2
        let height = Int(window.frame.height * fit) / 2 * 2
        let writer = try FrameWriter(url: url, width: width, height: height, bitRate: chosen.bitRate, events: broadcaster)

        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(framesPerSecond))
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = true
        configuration.capturesAudio = false
        // One surface is held back for "Capture slide".
        configuration.queueDepth = 5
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

    /// Compile-checked only, like the rest of the stream handling.
    public func latestFrame() async -> Data? {
        lock.withLock { output }?.latestFramePNG()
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
    /// The newest complete picture. Idle frames carry no pixels, so a still window keeps its last one.
    private let newest = OSAllocatedUnfairLock<CVPixelBuffer?>(uncheckedState: nil)

    /// Encoded only when asked for.
    func latestFramePNG() -> Data? {
        guard let buffer = newest.withLockUnchecked({ $0 }), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CIContext().pngRepresentation(of: CIImage(cvPixelBuffer: buffer), format: .RGBA8, colorSpace: space)
    }
    private let events: Broadcaster<VideoStreamEvent>

    init(url: URL, width: Int, height: Int, bitRate: Int, events: Broadcaster<VideoStreamEvent>) throws {
        self.events = events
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
        events.send(.failed(error.localizedDescription))
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        // Every later frame sees the failed writer: report it once.
        if writer.status == .failed, !reportedFailure {
            reportedFailure = true
            events.send(.failed(writer.error?.localizedDescription ?? "the video file failed"))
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
        if let pixels = sampleBuffer.imageBuffer { newest.withLockUnchecked { $0 = pixels } }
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
