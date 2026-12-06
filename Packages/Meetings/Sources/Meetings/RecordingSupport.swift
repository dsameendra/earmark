import AVFoundation
import AppCore
import Foundation

// MARK: - Manifest

/// Written next to the tracks when recording starts and rewritten as it progresses. It makes an interrupted recording
/// recoverable: it carries the meeting identity that the `Recorder` protocol itself cannot.
public struct RecordingManifest: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        /// Tracks are being written (or the app died while they were).
        case recording
        /// Capture stopped; tracks are complete, mix may be pending.
        case stopped
        /// Mix done and the meeting finalized by the recorder (recovery has nothing to do).
        case finalized
    }
    public struct Bookmark: Codable, Sendable, Equatable {
        public var time: TimeInterval
        public var note: String
        public init(time: TimeInterval, note: String) {
            self.time = time
            self.note = note
        }
    }

    /// A stretch where the call was away (N5). Times are seconds on the recording's timeline. `end` is nil while the
    /// meeting is still waiting; a crash or quit closes it at the recording's length.
    public struct ConnectionGapMark: Codable, Sendable, Equatable {
        public var start: TimeInterval
        public var end: TimeInterval?
        /// `ConnectionLossReason.rawValue`; text so older readers and later reasons never fail to decode.
        public var reason: String
        public init(start: TimeInterval, end: TimeInterval? = nil, reason: String) {
            self.start = start
            self.end = end
            self.reason = reason
        }
        public func duration(upTo total: TimeInterval) -> TimeInterval { max(0, (end ?? total) - start) }
    }

    /// The note the transcript and the timeline show for a gap. The interface recognises it by this prefix.
    public static let gapNotePrefix = "Connection lost"
    public static func gapNote(seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return "\(gapNotePrefix), \(total / 60):\(String(format: "%02d", total % 60)) not recorded"
    }

    /// The bookmarks of the meeting plus one at the start of each gap the user has not got one for yet (a crash while
    /// waiting, or a meeting finalised from its manifest alone). Gaps still open end at `duration`.
    public var bookmarksIncludingGaps: [Bookmark] {
        var all = bookmarks
        for gap in connectionGaps ?? [] {
            let note = Self.gapNote(seconds: gap.duration(upTo: duration))
            if all.contains(where: { $0.note.hasPrefix(Self.gapNotePrefix) && abs($0.time - gap.start) < 0.5 }) { continue }
            all.append(Bookmark(time: gap.start, note: note))
        }
        return all
    }

    public static let fileName = "meeting.json"

    public var version: Int
    public var meetingID: MeetingID
    public var app: MeetingApp
    public var startedAt: Date
    public var state: State
    public var tracks: [RecordingTrack]
    public var includesVideo: Bool
    public var wantsMix: Bool
    public var keepSeparateTracks: Bool
    public var duration: TimeInterval
    public var bookmarks: [Bookmark]
    public var haltedReason: String?
    /// Folder of this recording relative to the library root (prefixed onto `Recording` track paths), if known.
    public var relativeDirectory: String?
    /// How long after the audio began the first video frame arrived. Nil in older recordings and until video stops.
    public var videoStartOffset: TimeInterval? = nil
    /// One entry per stretch of video: turning video off and on again during a meeting starts a new file. Nil in older
    /// recordings, which have one file timed by `videoStartOffset`.
    public var videoSegments: [VideoSegment]? = nil
    public struct VideoSegment: Codable, Sendable, Equatable {
        public var file: String
        /// How long after the audio began this file's first frame arrived.
        public var offset: TimeInterval?
        public init(file: String, offset: TimeInterval? = nil) {
            self.file = file
            self.offset = offset
        }
    }
    /// How long after the recording began the live transcript did. Notes, slides and bookmarks made during the meeting
    /// are on the live clock and move by this much. Nil without live transcription and in older recordings.
    public var liveStartOffset: TimeInterval? = nil
    /// The spoken language chosen for this meeting, so the transcript made afterwards uses it too. Nil follows Settings.
    public var languageMode: LanguageMode? = nil
    /// Where the call was away during the meeting; the computer track is silence there and the times stay aligned. Nil in
    /// older recordings and when the connection never dropped.
    public var connectionGaps: [ConnectionGapMark]? = nil

    public func write(to directory: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(self).write(to: directory.appendingPathComponent(Self.fileName), options: .atomic)
    }

    public static func read(from directory: URL) throws -> RecordingManifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Self.self, from: Data(contentsOf: directory.appendingPathComponent(fileName)))
    }
}

/// Identity of the meeting being recorded (passed to the recorder because `Recorder.start` carries none).
public struct RecordingSession: Sendable, Equatable {
    public var meetingID: MeetingID
    public var app: MeetingApp
    public var startedAt: Date
    /// Folder of the recording relative to the library root (e.g. `Meetings/2026-11-22 Zoom`); prefixed onto the
    /// `Recording` track paths so they resolve from the library root. `nil` keeps paths relative to the recording folder.
    public var relativeDirectory: String?
    /// The browser chosen for a browser call, so video shows the same one the audio comes from.
    public var videoTargetBundleID: String?
    /// Host time (`mach_absolute_time` units) the sources count from: time zero of the recording. Nil lines the tracks up
    /// on whichever of them starts first.
    public var originHostTime: UInt64?
    /// The spoken language chosen for this meeting, saved in the manifest.
    public var languageMode: LanguageMode? = nil
    /// What video shows when it starts.
    public var videoSource: VideoSource = .meetingWindow
    public init(
        meetingID: MeetingID = MeetingID(), app: MeetingApp, startedAt: Date = Date(), relativeDirectory: String? = nil,
        videoTargetBundleID: String? = nil, originHostTime: UInt64? = nil, languageMode: LanguageMode? = nil,
        videoSource: VideoSource = .meetingWindow
    ) {
        self.videoSource = videoSource
        self.languageMode = languageMode
        self.originHostTime = originHostTime
        self.videoTargetBundleID = videoTargetBundleID
        self.meetingID = meetingID
        self.app = app
        self.startedAt = startedAt
        self.relativeDirectory = relativeDirectory
    }
}

// MARK: - Errors and events

public enum RecorderError: Error, Equatable, Sendable {
    case alreadyRecording
    case notRecording
    case insufficientDiskSpace(availableBytes: Int64, requiredBytes: Int64)
    case cannotCreateDirectory(String)
    case cannotWriteTrack(String)
}

public enum RecorderEvent: Sendable, Equatable {
    case started(directory: URL)
    /// Tracks were flushed to disk (media seconds written on the longest track).
    case flushed(seconds: TimeInterval)
    /// Free space fell below the stop threshold: capture halted, files are finalized, call `stop()` to get the result.
    case stoppedLowDisk(availableBytes: Int64)
    case videoFailed(reason: String)
    /// Video is being started (window lookup, permission). Audio does not wait for it.
    case videoStarting
    case videoStarted
    /// Video was turned off during the meeting. What was recorded is kept.
    case videoStopped
    /// The window is minimised or hidden: no frames until it returns.
    case videoPaused
    case videoResumed
    case videoWindowClosed
    /// Free space is too low for video: it stopped (or did not start) and audio carries on.
    case videoDiskLow
    /// What the video that is about to be reported as started shows.
    case videoSource(String)
    /// How much the video files of this recording hold so far.
    case videoBytes(Int64)
    /// Video was asked for but the browser is not known; it starts once one is chosen.
    case videoAwaitingBrowser
    /// A track write failed (disk error); capture halted, call `stop()` to keep what was written.
    case writeFailed(reason: String)
    case mixFailed(reason: String)
    case stopped(Recording)
}

// MARK: - Disk space

public protocol DiskSpaceProviding: Sendable {
    /// Bytes available for writing at `url` (nearest existing ancestor is queried).
    func availableBytes(at url: URL) -> Int64
}

public struct SystemDiskSpace: DiskSpaceProviding {
    public init() {}
    public func availableBytes(at url: URL) -> Int64 {
        var target = url
        while !FileManager.default.fileExists(atPath: target.path), target.pathComponents.count > 1 {
            target.deleteLastPathComponent()
        }
        let values = try? target.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage { return important }
        return Int64(values?.volumeAvailableCapacity ?? 0)
    }
}

// MARK: - Video seam

/// Records the meeting window to a movie file. The ScreenCaptureKit implementation is opt-in; tests use a fake.
public protocol MeetingVideoRecording: Sendable {
    /// Starts writing a movie to `url` for the app's meeting window. Throws (e.g. permission denied) without
    /// affecting audio recording.
    func start(app: MeetingApp, to url: URL) async throws
    /// As above, for a call known to run in one particular browser.
    func start(app: MeetingApp, targetBundleID: String?, to url: URL) async throws
    /// Records `source`. Returns what is shown, in words, when that is known.
    func start(source: VideoSource, app: MeetingApp, targetBundleID: String?, to url: URL) async throws -> String?
    func stop() async throws
    /// The newest picture of the window as PNG; nil when there is none.
    func latestFrame() async -> Data?
    /// The newest picture as a small grey grid for automatic slide capture; nil when there is none. Cheap: no encoding, and
    /// no picture is kept.
    func latestFrameGrid() async -> VideoFrameGrid?
    /// Host-clock time of the first recorded frame, in seconds; nil before one arrives.
    func firstFrameHostSeconds() async -> Double?
    /// What happens to the video after it starts. A `stop()` call is not an event. Each call returns a new stream, so
    /// video can be started again on the same recorder.
    func events() -> AsyncStream<VideoStreamEvent>
    /// Free space video needs to start and to carry on; 0 for no limit of its own.
    func reserveBytes() async -> Int64
}

extension MeetingVideoRecording {
    public func start(source: VideoSource, app: MeetingApp, targetBundleID: String?, to url: URL) async throws -> String? {
        try await start(app: app, targetBundleID: targetBundleID, to: url)
        if case .picked(let content) = source { return content.label }
        return nil
    }
    public func start(app: MeetingApp, targetBundleID: String?, to url: URL) async throws { try await start(app: app, to: url) }
    public func firstFrameHostSeconds() async -> Double? { nil }
    public func latestFrame() async -> Data? { nil }
    public func latestFrameGrid() async -> VideoFrameGrid? { nil }
    public func events() -> AsyncStream<VideoStreamEvent> { AsyncStream { $0.finish() } }
    public func reserveBytes() async -> Int64 { 0 }
}

public enum VideoStreamEvent: Sendable, Equatable {
    case paused, resumed, windowClosed
    /// The stream or the file writer failed.
    case failed(String)
}

/// How the window video is encoded. The App derives it from the quality setting.
public struct VideoEncoding: Sendable, Equatable {
    /// Longest edge of the recorded picture, in pixels.
    public var maxLongEdge: Int
    public var bitRate: Int
    public var framesPerSecond: Int
    public init(maxLongEdge: Int, bitRate: Int, framesPerSecond: Int = 15) {
        self.maxLongEdge = maxLongEdge
        self.bitRate = bitRate
        self.framesPerSecond = framesPerSecond
    }
    public static let standard = VideoEncoding(maxLongEdge: 1920, bitRate: 1_800_000)
    /// Bytes an hour at the full bit rate.
    public var hourlyBytes: Int64 { Int64(bitRate) / 8 * 3600 }
    /// Room for a quarter of an hour, so video stops well before audio would.
    public var reserveBytes: Int64 { 200_000_000 + hourlyBytes / 4 }
}

// MARK: - Mix

/// Mixes the mic and remote tracks (sample-aligned, summed with clipping) into one AAC `.m4a`.
enum TrackMixer {
    static func mix(tracks: [URL], to output: URL) throws {
        let readers = try tracks.map { try CAFTrackReader(url: $0) }
        defer { readers.forEach { $0.close() } }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: CAFLayout.sampleRate, AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000,
        ]
        try? FileManager.default.removeItem(at: output)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: CAFLayout.sampleRate, channels: 1, interleaved: false)
        else { throw RecorderError.cannotWriteTrack("mix format") }
        var file: AVAudioFile? = try AVAudioFile(
            forWriting: output, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let block = 16_384
        while readers.contains(where: { $0.framesRemaining > 0 }) {
            var mixed = [Float](repeating: 0, count: block)
            var longest = 0
            for reader in readers {
                let samples = try reader.read(maxFrames: block)
                longest = max(longest, samples.count)
                for i in samples.indices { mixed[i] += samples[i] }
            }
            guard longest > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(longest)) else { break }
            buffer.frameLength = AVAudioFrameCount(longest)
            let channel = buffer.floatChannelData![0]
            for i in 0..<longest { channel[i] = max(-1, min(1, mixed[i])) }
            try file?.write(from: buffer)
        }
        file = nil  // releases the AVAudioFile, which finalizes the m4a
    }
}
