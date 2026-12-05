import AppCore
import Foundation
import Testing

@testable import AudioCapture

/// Chunk times against the host clock, with a scripted backend (no hardware).
@Suite(.timeLimit(.minutes(1))) struct CaptureTimelineTests {
    private static let base: UInt64 = 1_000_000_000

    private func ticks(_ seconds: Double) -> UInt64 { Self.base + UInt64(seconds * HostClock.ticksPerSecond) }

    private func session(origin: UInt64? = nil) async throws -> (CaptureSession, ScriptedCaptureBackend, CaptureChannels) {
        var config = CaptureConfiguration(originHostTime: origin)
        config.pollInterval = .seconds(60)  // pumped by hand
        let channels = CaptureChannels(chunkBufferCount: 64)
        let session = CaptureSession(tag: .system, config: config, channels: channels)
        let backend = ScriptedCaptureBackend()
        try await session.begin(backend: backend, deviceUID: nil)
        return (session, backend, channels)
    }

    private func starts(_ session: CaptureSession, _ channels: CaptureChannels) async -> [Double] {
        await session.stop()
        var out: [Double] = []
        for await chunk in channels.chunks { out.append((chunk.startSeconds * 100).rounded() / 100) }
        return out
    }

    @Test func contiguousAudioStartsAtZeroAndCountsSamples() async throws {
        let (session, backend, channels) = try await session()
        backend.pushConstant(0.5, seconds: 0.2, hostTime: ticks(0))
        await session.pump()
        // A late host time without a restart changes nothing.
        backend.pushConstant(0.5, seconds: 0.1, hostTime: ticks(5))
        await session.pump()
        #expect(await starts(session, channels) == [0, 0.1, 0.2])
    }

    @Test func aRestartKeepsTheTimeThatWasLost() async throws {
        let (session, backend, channels) = try await session()
        backend.pushConstant(0.5, seconds: 0.15, hostTime: ticks(0))
        await session.pump()
        try await session.restart(deviceUID: nil)
        backend.pushConstant(0.5, seconds: 0.2, hostTime: ticks(3))
        await session.pump()
        // The half chunk from before the gap stays before it.
        #expect(await starts(session, channels) == [0, 0.1, 3, 3.1])
    }

    @Test func aSharedOriginPlacesALateSource() async throws {
        let origin = ticks(0)
        let (first, mic, firstChannels) = try await session(origin: origin)
        let (second, remote, secondChannels) = try await session(origin: origin)
        mic.pushConstant(0.5, seconds: 0.1, hostTime: ticks(0.25))
        remote.pushConstant(0.5, seconds: 0.1, hostTime: ticks(30))
        await first.pump()
        await second.pump()
        #expect(await starts(first, firstChannels) == [0.25])
        #expect(await starts(second, secondChannels) == [30])
    }

    @Test func withoutHostTimesNothingJumps() async throws {
        let (session, backend, channels) = try await session()
        backend.pushConstant(0.5, seconds: 0.1)
        await session.pump()
        try await session.restart(deviceUID: nil)
        backend.pushConstant(0.5, seconds: 0.1)
        await session.pump()
        #expect(await starts(session, channels) == [0, 0.1])
    }
}
