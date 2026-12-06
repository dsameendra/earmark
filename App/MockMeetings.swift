#if DEBUG
    import AppCore
    import FeatureSupport
    import Foundation
    import os

    /// Scripted meetings for `-UseMocks`, so every Meetings state can be shown without a call, a recording or a prompt.
    ///
    /// - `-EarmarkTestMeetingState detected|failing|starting|recording|transcribing|ending|videoStarting|videoPaused|videoClosed|videoFailed|videoDiskLow`
    /// - `-EarmarkTestMeetings YES` adds past meetings, one of them still being processed.
    @MainActor
    enum MockMeetings {
        /// The transcript a scripted running meeting is writing.
        static let draftID = TranscriptID()

        static var draftSegments: [Segment] {
            [
                Segment(start: 722, end: 728, text: "Can everyone see the release checklist now?", languageCode: .english),
                Segment(start: 731, end: 738, text: "Yes. The only open item is the signing step.", languageCode: .english),
                Segment(start: 750, end: 758, text: "Then we ship on Thursday if the update test passes.", languageCode: .english),
            ]
        }

        /// Returns the transcripts the scripted meetings need beside the sample library.
        static func apply(to services: inout AppServices) -> [Transcript] {
            var transcripts: [Transcript] = []
            if UITestConfiguration.value("-EarmarkTestMeetings") == "YES" { addPastMeetings(to: &services, &transcripts) }
            guard let state = UITestConfiguration.value("-EarmarkTestMeetingState") else { return transcripts }
            let draft = Transcript(
                id: draftID, title: "Zoom meeting", source: .meeting, languages: ["en"], createdAt: Date(timeIntervalSinceNow: -768))
            transcripts.append(draft)
            let capture = MockMeetingCapture(scenario: state, draft: draft.id)
            services.meetingCapture = capture
            services.live = MockMeetingLive(capture: capture)
            services.videoPicker = MockVideoPicker()
            services.meetingDetector = MockMeetingDetector(scenario: state)
            return transcripts
        }

        private static func addPastMeetings(to services: inout AppServices, _ transcripts: inout [Transcript]) {
            let weekly = Transcript(title: "Design review", source: .meeting, duration: 1684)
            let standup = Transcript(title: "Standup", source: .meeting, duration: 571)
            transcripts += [weekly, standup]
            var recorded = Meeting(app: .zoom, startedAt: Date(timeIntervalSinceNow: -7200), transcriptID: weekly.id)
            recorded.recording = Recording(
                tracks: [
                    RecordingTrack(role: .mic, relativePath: "mock/mic.caf"), RecordingTrack(role: .remote, relativePath: "mock/remote.caf"),
                    RecordingTrack(role: .video, relativePath: "mock/meeting.mov"),
                ], duration: 1684)
            let processing = Meeting(
                app: .teams, startedAt: Date(timeIntervalSinceNow: -3600), endedAt: Date(timeIntervalSinceNow: -3029),
                transcriptID: standup.id)
            let silent = Transcript(title: "Old recording", source: .meeting, duration: 300)
            transcripts.append(silent)
            var old = Meeting(app: .zoom, startedAt: Date(timeIntervalSinceNow: -86_400), transcriptID: silent.id)
            old.recording = Recording(
                tracks: [
                    RecordingTrack(role: .mix, relativePath: "mock/old.m4a"), RecordingTrack(role: .video, relativePath: "mock/video.mov"),
                ], duration: 300)
            services.meetings = InMemoryMeetings(items: [recorded, processing, old])
            services.jobQueue = PlaceholderJobQueue(seed: [
                Job(
                    kind: .finalizeMeeting, state: .running, input: URL(fileURLWithPath: "/tmp/earmark-mock-meeting"),
                    transcriptID: standup.id, progress: 0.4)
            ])
        }
    }

    final class MockMeetingCapture: MeetingCapturing {
        let scenario: String
        let draft: TranscriptID
        private let bus = FeatureSupport.Broadcaster<MeetingCaptureState>()
        private let current: OSAllocatedUnfairLock<MeetingCaptureState>
        private let videoBus = FeatureSupport.Broadcaster<MeetingVideoState>()
        private let video: OSAllocatedUnfairLock<MeetingVideoState>

        init(scenario: String, draft: TranscriptID) {
            self.scenario = scenario
            self.draft = draft
            let since = Date(timeIntervalSinceNow: -768)
            let first: MeetingCaptureState =
                switch scenario {
                case "recording", "ending", "videoStarting", "videoPaused", "videoClosed", "videoFailed", "videoDiskLow": .capturing(.zoom, mode: .transcribeAndRecord, since: since)
                case "transcribing": .capturing(.zoom, mode: .transcribeOnly, since: since)
                case "starting": .starting
                default: .idle
                }
            current = OSAllocatedUnfairLock(initialState: first)
            let picture: MeetingVideoState =
                switch scenario {
                case "recording": .recording
                case "videoStarting": .starting
                case "videoPaused": .paused
                case "videoClosed": .windowClosed
                case "videoFailed": .failed("Video could not be recorded.")
                case "videoDiskLow": .diskLow
                case "transcribing": .unavailable
                default: .off
                }
            video = OSAllocatedUnfairLock(initialState: picture)
        }

        var isCapturing: Bool {
            if case .capturing = current.withLock({ $0 }) { return true }
            return false
        }

        private func publish(_ state: MeetingCaptureState) {
            current.withLock { $0 = state }
            bus.send(state)
        }

        func start(app: MeetingApp, mode: MeetingCaptureMode) async throws {
            if scenario == "failing" { throw AppError.other("The microphone could not be started.") }
            publish(.capturing(app, mode: mode, since: Date()))
        }

        func stop() async -> TranscriptID? {
            publish(.idle)
            return draft
        }

        func state() -> AsyncStream<MeetingCaptureState> { bus.stream(initial: current.withLock { $0 }) }

        func lines() -> AsyncStream<[CaptionLine]> {
            AsyncStream { continuation in
                continuation.yield([
                    CaptionLine(text: "Can everyone see the release checklist now?", isVolatile: false),
                    CaptionLine(text: "Yes. The only open item is the signing step.", isVolatile: true),
                ])
            }
        }

        func notices() -> AsyncStream<[String]> { AsyncStream { $0.yield([]) } }

        func videoStates() -> AsyncStream<MeetingVideoState> { videoBus.stream(initial: video.withLock { $0 }) }

        func setVideo(_ on: Bool) async {
            let next: MeetingVideoState = on ? .recording : .off
            video.withLock { $0 = next }
            videoBus.send(next)
        }

        private let detailBus = FeatureSupport.Broadcaster<MeetingVideoDetail>()

        func setVideoSource(_ choice: MeetingVideoChoice) async {
            detailBus.send(MeetingVideoDetail(source: choice, bytes: 48_000_000))
            await setVideo(choice.isOn)
        }

        func videoDetails() -> AsyncStream<MeetingVideoDetail> {
            let source: MeetingVideoChoice = video.withLock { $0 }.isOn ? .meetingWindow : .off
            return detailBus.stream(initial: MeetingVideoDetail(source: source, shown: "Zoom window"))
        }

        func levels() async -> MeetingLevels? { isCapturing ? MeetingLevels(microphone: 0.44, computer: 0.66) : nil }

        func ownsLiveSession() async -> Bool { isCapturing }

        func recordingFreeBytes() async -> Int64? { 120_000_000_000 }

        func changeComputerAudio(to audio: ComputerAudio) async throws {}

        func captureStatus() -> AsyncStream<LiveCaptureStatus> {
            let running = isCapturing
            return AsyncStream { continuation in
                guard running else { return }
                Task { @MainActor in
                    let selection = LiveSourceSelection(microphone: true, computerAudio: .chosen([MockSources.zoom]))
                    continuation.yield(LiveCaptureStatus(selection: selection, health: MockSources.health))
                }
            }
        }
    }

    /// The system picker, scripted: a window is chosen at once.
    struct MockVideoPicker: MeetingVideoPicking {
        func pick() async throws -> MeetingVideoPick? { MeetingVideoPick(label: "Keynote window") }
    }

    /// A live session that is the mock meeting's own transcript while it captures.
    struct MockMeetingLive: LiveSessionControlling {
        let capture: MockMeetingCapture
        func start(_ config: LiveSessionConfig) async throws {}
        func stop() async -> TranscriptID? { await capture.stop() }
        func activeTranscriptID() async -> TranscriptID? { capture.isCapturing ? capture.draft : nil }
        func state() -> AsyncStream<LiveSessionState> {
            let running = capture.isCapturing
            return AsyncStream { $0.yield(running ? .running : .idle) }
        }
        func lines() -> AsyncStream<[CaptionLine]> { capture.lines() }
    }

    /// A Zoom call that is detected (`detected`, `failing`), or one that ends while it is being captured (`ending`).
    struct MockMeetingDetector: MeetingDetector {
        let scenario: String
        func events() -> AsyncStream<MeetingEvent> {
            AsyncStream { continuation in
                switch scenario {
                case "detected", "failing", "starting":
                    continuation.yield(.started(.zoom, at: Date()))
                case "ending":
                    let task = Task {
                        // After the capture state has been followed.
                        try? await Task.sleep(for: .seconds(2))
                        continuation.yield(.ended(.zoom, at: Date()))
                    }
                    continuation.onTermination = { _ in task.cancel() }
                default:
                    break
                }
            }
        }
    }
#endif
