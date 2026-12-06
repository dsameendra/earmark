import AppCore
import Foundation
import Synchronization
import Testing

@testable import AudioCapture

/// A source the test drives by hand; it counts how often it is started and stopped.
private final class HandSource: ErrorReportingAudioSource, Sendable {
    let tag = AudioSourceTag.mic(deviceUID: nil)
    let channels = CaptureChannels(chunkBufferCount: 256)
    let starts = Mutex(0)
    let stops = Mutex(0)
    let failure = Mutex<AppError?>(nil)
    var levels: AsyncStream<Float> { channels.levels }
    var health: AsyncStream<AudioSourceHealth> { channels.health }
    var errors: AsyncStream<AppError> { channels.errors }

    func start() async throws -> AsyncStream<AudioChunk> {
        starts.withLock { $0 += 1 }
        if let error = failure.withLock({ $0 }) { throw error }
        return channels.chunks
    }
    func stop() async {
        stops.withLock { $0 += 1 }
        channels.finish()
    }
    func send(_ start: TimeInterval) {
        channels.chunkContinuation.yield(AudioChunk(samples: [0.5], startSeconds: start, source: tag))
    }
}

private func times(_ stream: AsyncStream<AudioChunk>) async -> [TimeInterval] {
    var result: [TimeInterval] = []
    for await chunk in stream { result.append(chunk.startSeconds) }
    return result
}

@Suite(.timeLimit(.minutes(1))) struct SharedAudioSourceTests {
    @Test func oneCaptureStartsWithTheFirstBranchAndStopsWithTheLast() async throws {
        let source = HandSource()
        let shared = SharedAudioSource(source)
        let recorder = shared.branch()
        let transcript = shared.branch()
        #expect(source.starts.withLock { $0 } == 0)
        let first = Recorder(try await recorder.start())
        let second = Recorder(try await transcript.start())
        #expect(source.starts.withLock { $0 } == 1)
        source.send(0)
        source.send(7)  // a jump reaches both with the same time
        #expect(await first.wait { $0.count == 2 })
        #expect(await second.wait { $0.count == 2 })
        #expect(first.values.map(\.startSeconds) == [0, 7])
        #expect(second.values.map(\.startSeconds) == [0, 7])

        await transcript.stop()
        #expect(source.stops.withLock { $0 } == 0)
        source.send(8)
        #expect(await first.wait { $0.count == 3 })
        #expect(second.values.count == 2)
        await recorder.stop()
        #expect(source.stops.withLock { $0 } == 1)
    }

    @Test func aBranchThatStopsReadingLosesOnlyItsOwnOldestAudio() async throws {
        let source = HandSource()
        let shared = SharedAudioSource(source, chunkBufferCount: 4)
        let busy = shared.branch()
        let paused = shared.branch()
        let busyChunks = Recorder(try await busy.start())
        let pausedChunks = try await paused.start()
        for second in 0..<10 {
            source.send(TimeInterval(second))
            #expect(await busyChunks.wait { $0.count == second + 1 })
        }
        await busy.stop()
        await paused.stop()
        #expect(await times(pausedChunks) == [6, 7, 8, 9])
    }

    @Test func aBranchThatJoinsLateHearsOfAnInterruption() async throws {
        let source = HandSource()
        let shared = SharedAudioSource(source)
        let early = shared.branch()
        let earlyHealth = Recorder(early.health)
        _ = try await early.start()
        source.channels.healthContinuation.yield(.interrupted)
        source.channels.errorContinuation.yield(.deviceUnavailable)
        #expect(await earlyHealth.wait { $0.contains(.interrupted) })
        let late = shared.branch()
        let lateHealth = Recorder(late.health)
        #expect(await lateHealth.wait { $0.first == .interrupted })
        await early.stop()
        await late.stop()
    }

    @Test func aSourceThatEndsByItselfEndsEveryBranch() async throws {
        let source = HandSource()
        let shared = SharedAudioSource(source)
        let branch = shared.branch()
        let health = Recorder(branch.health)
        let chunks = try await branch.start()
        source.send(1)
        source.channels.healthContinuation.yield(.stopped)
        source.channels.finish()
        #expect(await times(chunks) == [1])
        #expect(await health.wait { $0.last == .stopped })
    }

    @Test func aFailedStartReachesEveryBranchAndIsNotRetried() async {
        let source = HandSource()
        source.failure.withLock { $0 = .permissionDenied(.microphone) }
        let shared = SharedAudioSource(source)
        let first = shared.branch()
        let second = shared.branch()
        await #expect(throws: AppError.permissionDenied(.microphone)) { _ = try await first.start() }
        await #expect(throws: AppError.self) { _ = try await second.start() }
        #expect(source.starts.withLock { $0 } == 1)
    }

    @Test func stoppingABranchThatNeverStartedLeavesTheCaptureAlone() async throws {
        let source = HandSource()
        let shared = SharedAudioSource(source)
        let used = shared.branch()
        let unused = shared.branch()
        _ = try await used.start()
        await unused.stop()
        #expect(source.stops.withLock { $0 } == 0)
        await used.stop()
        #expect(source.stops.withLock { $0 } == 1)
    }
}

@Suite(.timeLimit(.minutes(1))) struct SharedCaptureTests {
    @Test func notEnabledTheSourceIsUntouchedAndNothingIsLent() async throws {
        let source = HandSource()
        let capture = SharedCapture(isEnabled: false)
        #expect(capture.share(source, as: .microphone) as AnyObject === source)
        try await capture.lending { #expect(capture.lent(.microphone) == nil) }
    }

    @Test func onlyTheWorkItIsLentToBorrows() async throws {
        let capture = SharedCapture(isEnabled: true)
        _ = capture.share(HandSource(), as: .computer)
        let (entered, enter) = AsyncStream.makeStream(of: Void.self)
        let (release, done) = AsyncStream.makeStream(of: Void.self)
        let meeting = Task {
            try await capture.lending {
                #expect(capture.lent(.computer) != nil)
                enter.yield()
                for await _ in release { break }
            }
        }
        for await _ in entered { break }
        #expect(capture.lent(.computer) == nil)  // someone else's session starting at the same time
        done.yield()
        try await meeting.value
    }

    @Test func theRecorderAndTheCaptionsReadOneCapture() async throws {
        let source = HandSource()
        let capture = SharedCapture(isEnabled: true)
        let recorder = capture.share(source, as: .computer)
        let recorded = Recorder(try await recorder.start())
        #expect(capture.lent(.computer) == nil)  // the user's own captions are not the meeting's
        let borrowed = Mutex<SharedAudioBranch?>(nil)
        try await capture.lending {
            #expect(capture.lent(.microphone) == nil)
            let branch = capture.lent(.computer)
            borrowed.withLock { $0 = branch }
        }
        let captions = try #require(borrowed.withLock { $0 })
        let heard = Recorder(try await captions.start())
        source.send(4)
        #expect(await recorded.wait { $0.count == 1 })
        #expect(await heard.wait { $0.count == 1 })
        #expect(source.starts.withLock { $0 } == 1)
        await recorder.stop()
        await captions.stop()
        #expect(source.stops.withLock { $0 } == 1)
        try await capture.lending {
            #expect(capture.lent(.computer) == nil)  // ended: the next session makes its own
        }
        capture.end()
    }
}
