import AppCore
import Foundation
import Synchronization

/// Scripted ASR engine: emits `events` then finishes (or throws `failure`).
public final class MockTranscriptionEngine: TranscriptionEngine {
    public let id: EngineID
    public let languages: Set<LanguageCode>
    public let events: [TranscriptionEvent]
    public let failure: AppError?
    public init(
        id: EngineID = "mock.engine", languages: Set<LanguageCode> = [.english], events: [TranscriptionEvent] = [], failure: AppError? = nil
    ) {
        self.id = id
        self.languages = languages
        self.events = events
        self.failure = failure
    }
    public func supportedLanguages(model: ModelID?) async -> Set<LanguageCode> { languages }
    public func prepare(model: ModelID) async throws {}
    public func unload() async {}
    public func transcribe(file: URL, options: TranscriptionOptions) -> AsyncThrowingStream<TranscriptionEvent, any Error> { run() }
    public func stream(
        audio: AsyncStream<AudioChunk>, options: TranscriptionOptions
    ) -> AsyncThrowingStream<TranscriptionEvent, any Error> {
        run()
    }
    private func run() -> AsyncThrowingStream<TranscriptionEvent, any Error> {
        let events = events
        let failure = failure
        return AsyncThrowingStream { c in
            for e in events { c.yield(e) }
            if let failure { c.finish(throwing: failure) } else { c.finish() }
        }
    }
}

/// Audio source that replays prepared chunks.
public final class MockAudioSource: AudioSource {
    public let tag: AudioSourceTag
    private let chunks: [AudioChunk]
    public init(tag: AudioSourceTag = .mic(deviceUID: nil), chunks: [AudioChunk] = []) {
        self.tag = tag
        self.chunks = chunks
    }
    public func start() async throws -> AsyncStream<AudioChunk> {
        let chunks = chunks
        return AsyncStream { c in
            for ch in chunks { c.yield(ch) }
            c.finish()
        }
    }
    public func stop() async {}
    public var levels: AsyncStream<Float> { AsyncStream { $0.finish() } }
    public var health: AsyncStream<AudioSourceHealth> { AsyncStream { $0.finish() } }
}

/// App list for the source picker: a fixed list that tests can replace; every watcher sees each change.
public final class MockAudioAppListing: AudioAppListing {
    private struct State {
        var apps: [AudioApp]
        var watchers: [UUID: AsyncStream<[AudioApp]>.Continuation] = [:]
    }
    private let state: Mutex<State>
    public init(apps: [AudioApp] = []) { state = Mutex(State(apps: apps)) }

    public func apps() async -> [AudioApp] { state.withLock { $0.apps } }

    public func updates() -> AsyncStream<[AudioApp]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [AudioApp].self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        state.withLock {
            $0.watchers[id] = continuation
            continuation.yield($0.apps)
        }
        continuation.onTermination = { [weak self] _ in self?.state.withLock { _ = $0.watchers.removeValue(forKey: id) } }
        return stream
    }

    public func set(_ apps: [AudioApp]) {
        state.withLock {
            $0.apps = apps
            for watcher in $0.watchers.values { watcher.yield(apps) }
        }
    }
}

/// In-memory model manager whose `ensureAvailable` emits deterministic progress.
public actor MockModelManager: ModelManaging {
    private var descriptors: [ModelDescriptor]
    private var states: [ModelID: ModelState] = [:]
    private var preflights: [ModelID: ModelPreflightResult] = [:]
    private var failures: [ModelID: AppError] = [:]
    private var consented: Set<ModelID> = []
    private var ensureCalls: [ModelID] = []
    public init(descriptors: [ModelDescriptor] = [], installed: Set<ModelID> = []) {
        self.descriptors = descriptors
        for id in installed { states[id] = .installed(bytesOnDisk: 1) }
    }
    public func catalog() -> [ModelDescriptor] { descriptors }
    public func state(of model: ModelID) -> ModelState { states[model] ?? .notInstalled }
    public nonisolated func stateChanges() -> AsyncStream<(ModelID, ModelState)> { AsyncStream { $0.finish() } }
    public func installedModels() -> Set<ModelID> { Set(states.compactMap { if case .installed = $0.value { $0.key } else { nil } }) }
    /// Test hooks: a canned preflight result, a forced download failure, and what the UI recorded.
    public func setPreflight(_ result: ModelPreflightResult) { preflights[result.model] = result }
    public func setFailure(_ error: AppError?, for model: ModelID) { failures[model] = error }
    public func setState(_ state: ModelState, for model: ModelID) { states[model] = state }
    public func consentedModels() -> Set<ModelID> { consented }
    /// Every model passed to `ensureAvailable`, in call order.
    public func ensureAvailableCalls() -> [ModelID] { ensureCalls }
    public func preflight(_ model: ModelID) -> ModelPreflightResult {
        preflights[model]
            ?? ModelPreflightResult(model: model, displayName: descriptors.first { $0.id == model }?.displayName ?? model.rawValue, downloadBytes: 0)
    }
    public func recordConsent(for model: ModelID) { consented.insert(model) }
    private func noteEnsure(_ model: ModelID) -> AppError? {
        ensureCalls.append(model)
        return failures[model]
    }
    public nonisolated func ensureAvailable(_ model: ModelID) -> AsyncThrowingStream<ModelDownloadEvent, any Error> {
        AsyncThrowingStream { c in
            Task {
                if let failure = await self.noteEnsure(model) {
                    c.finish(throwing: failure)
                    return
                }
                if await self.installedModels().contains(model) {
                    c.yield(.completed)
                    c.finish()
                    return
                }
                for f in [0.25, 0.5, 0.75, 1.0] { c.yield(.progress(fraction: f, bytesReceived: Int64(f * 100), bytesTotal: 100)) }
                c.yield(.verifying)
                await self.markInstalled(model)
                c.yield(.completed)
                c.finish()
            }
        }
    }
    private func markInstalled(_ id: ModelID) { states[id] = .installed(bytesOnDisk: 100) }
    public func pauseDownload(_ model: ModelID) {}
    public func resumeDownload(_ model: ModelID) {}
    public func cancelDownload(_ model: ModelID) {}
    public func delete(_ model: ModelID) throws { states[model] = .notInstalled }
    public func importModel(folder: URL, displayName: String, languages: Set<LanguageCode>) throws -> ModelDescriptor {
        let d = ModelDescriptor(
            id: ModelID("custom/\(displayName)"), displayName: displayName, kind: .asr, runtime: .coreML,
            languages: languages, sizeBytes: 0, license: LicenseInfo(spdx: "unknown"), isCustom: true)
        descriptors.append(d)
        states[d.id] = .installed(bytesOnDisk: 0)
        return d
    }
    public func diskUsage() -> DiskUsage { DiskUsage(totalBytes: 0, perModel: [:]) }
    public func location(of model: ModelID) throws -> URL {
        guard case .installed = states[model] else { throw AppError.modelNotInstalled(model) }
        return URL(fileURLWithPath: "/dev/null")
    }
}
