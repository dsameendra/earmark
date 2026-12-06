import AVFoundation
import AppCore
import Foundation
import ScreenCaptureKit
import Testing

@testable import Meetings

@Suite("Video source, canvas and window states", .timeLimit(.minutes(1)))
struct VideoSourceTests {
    @Test("a window that gives pictures is not paused, even when it reads as off screen")
    func offScreenWithPictures() {
        var monitor = VideoWindowMonitor()
        #expect(monitor.frame(.complete) == nil)
        #expect(monitor.window(.offScreen) == nil)
        // Nothing new since the last look: now it is paused, once.
        #expect(monitor.window(.offScreen) == .paused)
        #expect(monitor.window(.offScreen) == nil)
        #expect(monitor.frame(.complete) == .resumed)
    }

    @Test("a suspended stream pauses and an on-screen window resumes")
    func suspended() {
        var monitor = VideoWindowMonitor()
        #expect(monitor.frame(.suspended) == .paused)
        #expect(monitor.frame(.idle) == nil)
        #expect(monitor.window(.onScreen) == .resumed)
    }

    @Test("a window is closed after two looks without it, and nothing follows")
    func closed() {
        var monitor = VideoWindowMonitor()
        #expect(monitor.window(.gone) == nil)
        #expect(monitor.window(.onScreen) == nil)
        #expect(monitor.window(.gone) == nil)
        #expect(monitor.window(.gone) == .windowClosed)
        #expect(monitor.window(.onScreen) == nil)
        #expect(monitor.frame(.complete) == nil)
    }

    @Test("a stream that ends by itself says why")
    func streamErrors() {
        func event(_ code: SCStreamError.Code) -> VideoStreamEvent {
            VideoWindowMonitor.stopped(NSError(domain: SCStreamErrorDomain, code: code.rawValue))
        }
        #expect(event(.noCaptureSource) == .windowClosed)
        #expect(event(.userStopped) == .failed("Screen sharing was stopped from the menu bar."))
        #expect(event(.systemStoppedStream) == .failed("macOS stopped the screen capture."))
    }

    @Test("each preset has a fixed canvas, rate and colour settings")
    func canvas() {
        let small = VideoEncoding(maxLongEdge: 1280, bitRate: 800_000, framesPerSecond: 8)
        #expect(small.canvas.width == 1280)
        #expect(small.canvas.height == 720)
        #expect(VideoEncoding.standard.canvas.height == 1080)
        let sharp = VideoEncoding(maxLongEdge: 2560, bitRate: 4_000_000, framesPerSecond: 30)
        #expect(sharp.canvas.height == 1440)
        let settings = small.writerSettings()
        #expect(settings[AVVideoWidthKey] as? Int == 1280)
        let compression = settings[AVVideoCompressionPropertiesKey] as? [String: Any]
        #expect(compression?[AVVideoExpectedSourceFrameRateKey] as? Int == 8)
        #expect(compression?[AVVideoMaxKeyFrameIntervalDurationKey] as? Int == 4)
        let colour = settings[AVVideoColorPropertiesKey] as? [String: Any]
        #expect(colour?[AVVideoYCbCrMatrixKey] as? String == AVVideoYCbCrMatrix_ITU_R_709_2)
        let stream = small.streamConfiguration()
        #expect(stream.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        #expect(stream.scalesToFit)
        #expect(stream.preservesAspectRatio)
        #expect(stream.minimumFrameInterval.timescale == 8)
    }

    @Test("a pick is named for what it shows")
    func labels() {
        #expect(PickedVideoContent.label(for: .window, appName: "Zoom") == "Zoom window")
        #expect(PickedVideoContent.label(for: .application, appName: "Zoom") == "All of Zoom's windows")
        #expect(PickedVideoContent.label(for: .window, appName: nil) == "Chosen window")
        #expect(PickedVideoContent.label(for: .display, appName: "Zoom") == "Whole screen")
    }
}
