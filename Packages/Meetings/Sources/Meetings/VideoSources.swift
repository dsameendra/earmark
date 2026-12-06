import AVFoundation
import Foundation
@preconcurrency import ScreenCaptureKit

/// What the video shows. Earmark never changes it on its own.
public enum VideoSource: Sendable, Equatable {
    /// The meeting app's window, found by Earmark. Needs Screen Recording access.
    case meetingWindow
    /// What the user picked in the system picker.
    case picked(PickedVideoContent)
}

/// A pick from the system content picker. The filter cannot be saved, so a pick lasts as long as the app runs.
public struct PickedVideoContent: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case window, application, display }

    public let id: UUID
    public let kind: Kind
    /// "Zoom window", "All of Zoom's windows" or "Whole screen".
    public let label: String
    /// Nil only for scripted picks. ScreenCaptureKit's filter is never changed after it was made.
    private let box: FilterBox?
    public var filter: SCContentFilter? { box?.filter }

    private final class FilterBox: @unchecked Sendable {
        let filter: SCContentFilter
        init(_ filter: SCContentFilter) { self.filter = filter }
    }

    public init(id: UUID = UUID(), kind: Kind, label: String, filter: SCContentFilter? = nil) {
        self.id = id
        self.kind = kind
        self.label = label
        box = filter.map { FilterBox($0) }
    }

    public static func == (lhs: PickedVideoContent, rhs: PickedVideoContent) -> Bool { lhs.id == rhs.id }

    public static func label(for kind: Kind, appName: String?) -> String {
        switch kind {
        case .display: return "Whole screen"
        case .application:
            guard let appName, !appName.isEmpty else { return "All of an app's windows" }
            return "All of \(appName)'s windows"
        case .window:
            guard let appName, !appName.isEmpty else { return "Chosen window" }
            return "\(appName) window"
        }
    }
}

/// Where a captured window is, as the window list reports it.
enum WindowPresence: Equatable, Sendable { case onScreen, offScreen, gone }

/// Turns what the stream and the window list say into paused, resumed and closed, each said once.
///
/// The rules are untried on real windows (spike S3): a window on another Space also reads as off screen, so off screen
/// counts as paused only when no new picture has arrived since the last look.
struct VideoWindowMonitor: Sendable {
    private(set) var isPaused = false
    private(set) var isClosed = false
    private var pictureSinceLastLook = false
    /// Looks in a row that did not find the window: one alone can be a window being moved or recreated.
    private var missed = 0

    mutating func frame(_ status: SCFrameStatus) -> VideoStreamEvent? {
        guard !isClosed else { return nil }
        switch status {
        case .complete, .started:
            pictureSinceLastLook = true
            return resume()
        case .suspended: return pause()
        case .idle, .blank, .stopped: return nil
        @unknown default: return nil
        }
    }

    mutating func window(_ presence: WindowPresence) -> VideoStreamEvent? {
        guard !isClosed else { return nil }
        let pictured = pictureSinceLastLook
        pictureSinceLastLook = false
        switch presence {
        case .gone:
            missed += 1
            guard missed >= 2 else { return nil }
            isClosed = true
            return .windowClosed
        case .offScreen:
            missed = 0
            return pictured ? nil : pause()
        case .onScreen:
            missed = 0
            return resume()
        }
    }

    private mutating func pause() -> VideoStreamEvent? {
        guard !isPaused else { return nil }
        isPaused = true
        return .paused
    }

    private mutating func resume() -> VideoStreamEvent? {
        guard isPaused else { return nil }
        isPaused = false
        return .resumed
    }

    /// What a stream that ended by itself means.
    static func stopped(_ error: any Error) -> VideoStreamEvent {
        let error = error as NSError
        guard error.domain == SCStreamErrorDomain else { return .failed(error.localizedDescription) }
        switch SCStreamError.Code(rawValue: error.code) {
        case .noCaptureSource: return .windowClosed
        case .userStopped: return .failed("Screen sharing was stopped from the menu bar.")
        case .systemStoppedStream: return .failed("macOS stopped the screen capture.")
        default: return .failed(error.localizedDescription)
        }
    }
}

extension VideoEncoding {
    /// The movie keeps this size however the window is resized; the picture is fitted into it.
    public var canvas: (width: Int, height: Int) {
        let width = maxLongEdge / 2 * 2
        let height = (width * 9 / 16) / 2 * 2
        return (width, height)
    }

    /// HEVC with BT.709 colour, a keyframe at least every four seconds.
    func writerSettings() -> [String: Any] {
        let size = canvas
        let colour: [String: Any] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitRate,
            AVVideoMaxKeyFrameIntervalDurationKey: 4,
            AVVideoExpectedSourceFrameRateKey: framesPerSecond,
        ]
        return [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            AVVideoColorPropertiesKey: colour, AVVideoCompressionPropertiesKey: compression,
        ]
    }

    func streamConfiguration() -> SCStreamConfiguration {
        let size = canvas
        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height
        configuration.scalesToFit = true
        configuration.preservesAspectRatio = true
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(framesPerSecond))
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        configuration.colorSpaceName = CGColorSpace.itur_709
        configuration.showsCursor = true
        configuration.capturesAudio = false
        return configuration
    }
}
