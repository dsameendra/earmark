#if DEBUG
    import AppCore
    import FeatureSupport
    import Foundation
    import os

    /// Scripted meetings for `-UseMocks`, so every Meetings state can be shown without a call, a recording or a prompt.
    ///
    /// - `-EarmarkTestMeetingState detected|failing|recording|transcribing|videoFailed|ending`
    /// - `-EarmarkTestMeetings YES` adds past meetings, one of them still being processed.
    @MainActor
    enum MockMeetings {
        /// Returns the transcripts the scripted meetings need beside the sample library.
        static func apply(to services: inout AppServices) -> [Transcript] {
            var transcripts: [Transcript] = []
            if UITestConfiguration.value("-EarmarkTestMeetings") == "YES" { addPastMeetings(to: &services, &transcripts) }
            guard let state = UITestConfiguration.value("-EarmarkTestMeetingState") else { return transcripts }
            let draft = Transcript(title: "Zoom meeting", source: .meeting, createdAt: Date(timeIntervalSinceNow: -768))
            transcripts.append(draft)
            let capture = MockMeetingCapture(scenario: state, draft: draft.id)
            services.meetingCapture = capture
            services.live = MockMeetingLive(capture: capture)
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
            services.meetings = InMemoryMeetings(items: [recorded, processing])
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

        init(scenario: String, draft: TranscriptID) {
            self.scenario = scenario
            self.draft = draft
            let since = Date(timeIntervalSinceNow: -768)
            let first: MeetingCaptureState =
                switch scenario {
                case "recording", "videoFailed", "ending": .capturing(.zoom, mode: .transcribeAndRecord, since: since)
                case "transcribing": .capturing(.zoom, mode: .transcribeOnly, since: since)
                default: .idle
                }
            current = OSAllocatedUnfairLock(initialState: first)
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

        func notices() -> AsyncStream<[String]> {
            let failed = scenario == "videoFailed"
            return AsyncStream { $0.yield(failed ? ["Video is not being recorded. Audio continues."] : []) }
        }

        func ownsLiveSession() async -> Bool { isCapturing }
        func recordsVideo() async -> Bool { isCapturing && scenario == "recording" }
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
                case "detected", "failing":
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
