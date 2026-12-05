import AppCore
import FeatureLive
import FeatureSupport
import Foundation
import Testing

private struct FailingLive: LiveSessionControlling {
    func start(_ config: LiveSessionConfig) async throws { throw AppError.deviceUnavailable }
    func stop() async -> TranscriptID? { nil }
    func state() -> AsyncStream<LiveSessionState> { AsyncStream { _ in } }
    func lines() -> AsyncStream<[CaptionLine]> { AsyncStream { _ in } }
}

private final class ScriptedStates: LiveSessionControlling {
    let feed = AsyncStream.makeStream(of: LiveSessionState.self)
    func start(_ config: LiveSessionConfig) async throws { throw AppError.deviceUnavailable }
    func stop() async -> TranscriptID? { nil }
    func state() -> AsyncStream<LiveSessionState> { feed.stream }
    func lines() -> AsyncStream<[CaptionLine]> { AsyncStream { $0.finish() } }
}

@Suite @MainActor struct CaptureErrorTextTests {
    /// An earlier start failure must not replace what a later session reports.
    @Test func aLaterSessionReportsItsOwnFailure() async {
        let live = ScriptedStates()
        var services = AppServices.preview()
        services.settings = InMemorySettingsStore()
        services.live = live
        let model = LiveModel(services: services)
        await model.start()
        let watching = Task { await model.watchState() }
        live.feed.continuation.yield(.running)
        live.feed.continuation.yield(.failed("engine stopped"))
        #expect(await eventually { model.state == .failed("engine stopped") })
        watching.cancel()
    }

    private func failure(_ source: LiveSourceChoice) async -> String {
        var services = AppServices.preview()
        services.settings = InMemorySettingsStore()
        services.live = FailingLive()
        let model = LiveModel(services: services)
        model.source = source
        await model.start()
        guard case .failed(let message) = model.state else { return "" }
        return message
    }

    @Test func liveExplainsAFailedSourceInWords() async {
        #expect(await failure(.mic).contains("No microphone"))
        let computer = await failure(.system)
        #expect(computer.hasPrefix("Computer audio could not be captured"))
        #expect(!computer.contains("deviceUnavailable"))
    }
}
