import AppCore
import Foundation
import Synchronization

/// One capture shared by several consumers (plan 4.4), for example a meeting's recorder and its live transcript.
///
/// The source starts with the first branch that starts and stops when the last started branch stops. Every branch gets
/// the same chunks with the same times, through its own bounded streams, so a consumer that stops reading loses only its
/// own oldest audio and never stalls the others. Like the sources, the whole thing is single use.
public final class SharedAudioSource: Sendable {
    private struct State {
        var branches: [UUID: CaptureChannels] = [:]
        var started: Set<UUID> = []
        var opening: Task<Void, any Error>?
        var closed = false
        /// Told to a branch that joins late, so it knows about an interruption already under way.
        var lastHealth: AudioSourceHealth?
    }

    private let source: any AudioSource
    private let chunkBufferCount: Int
    private let state = Mutex(State())

    public init(_ source: any AudioSource, chunkBufferCount: Int = CaptureConfiguration().chunkBufferCount) {
        self.source = source
        self.chunkBufferCount = chunkBufferCount
    }

    /// Changes what the shared capture hears, for every branch.
    public func retarget(to audio: ComputerAudio) async throws {
        guard let source = source as? any RetargetableAudioSource else {
            throw AppError.other("The audio source cannot be changed in this session.")
        }
        try await source.retarget(to: audio)
    }

    public func retry() async { await (source as? any RetryableAudioSource)?.retry() }

    /// The capture has ended (or failed to start) and cannot be joined.
    var isClosed: Bool { state.withLock { $0.closed } }

    /// A new consumer's view of the capture. Read its streams before or after `start()`; stop it when done.
    public func branch() -> SharedAudioBranch {
        let id = UUID()
        let channels = CaptureChannels(chunkBufferCount: chunkBufferCount)
        state.withLock {
            if $0.closed {
                channels.finish()
                return
            }
            $0.branches[id] = channels
            if let health = $0.lastHealth { channels.healthContinuation.yield(health) }
        }
        return SharedAudioBranch(id: id, tag: source.tag, owner: self, channels: channels)
    }

    fileprivate func start(_ id: UUID) async throws {
        let opening = try state.withLock { state -> Task<Void, any Error> in
            guard !state.closed, state.branches[id] != nil, !state.started.contains(id) else { throw AppError.deviceUnavailable }
            state.started.insert(id)
            if let opening = state.opening { return opening }
            let task = Task { try await self.open() }
            state.opening = task
            return task
        }
        do {
            try await opening.value
        } catch {
            await stop(id)
            throw error
        }
        // Stopped while the capture was still starting.
        guard state.withLock({ $0.started.contains(id) }) else { throw AppError.cancelled }
    }

    fileprivate func stop(_ id: UUID) async {
        let (channels, last) = state.withLock { state -> (CaptureChannels?, Bool) in
            let channels = state.branches.removeValue(forKey: id)
            let wasStarted = state.started.remove(id) != nil
            let last = wasStarted && state.started.isEmpty && !state.closed
            if last { state.closed = true }
            return (channels, last)
        }
        channels?.healthContinuation.yield(.stopped)
        channels?.finish()
        if last {
            await source.stop()
            finishAll()
        }
    }

    private func open() async throws {
        let health = forward(source.health) { state, value in
            state.lastHealth = value
            for branch in state.branches.values { branch.healthContinuation.yield(value) }
        }
        _ = forward(source.levels) { state, value in
            for branch in state.branches.values { branch.levelContinuation.yield(value) }
        }
        var errors: Task<Void, Never>?
        if let reporting = source as? any ErrorReportingAudioSource {
            errors = forward(reporting.errors) { state, value in
                for branch in state.branches.values { branch.errorContinuation.yield(value) }
            }
        }
        let chunks: AsyncStream<AudioChunk>
        do {
            chunks = try await source.start()
        } catch {
            state.withLock { $0.closed = true }
            await source.stop()
            throw error
        }
        // Every branch went away while the source was starting.
        if state.withLock({ $0.closed }) {
            await source.stop()
            return
        }
        let reporting = errors
        Task {
            for await chunk in chunks {
                state.withLock { state in
                    // A branch that never started has asked for no audio.
                    for id in state.started { state.branches[id]?.chunkContinuation.yield(chunk) }
                }
            }
            // The source ended: let its last words arrive before the branches end.
            await health.value
            await reporting?.value
            finishAll()
        }
    }

    private func forward<Value: Sendable>(
        _ stream: AsyncStream<Value>, to deliver: @escaping @Sendable (inout State, Value) -> Void
    ) -> Task<Void, Never> {
        Task {
            for await value in stream { state.withLock { deliver(&$0, value) } }
        }
    }

    private func finishAll() {
        let branches = state.withLock { state -> [CaptureChannels] in
            state.closed = true
            let branches = Array(state.branches.values)
            state.branches = [:]
            state.started = []
            return branches
        }
        for branch in branches { branch.finish() }
    }
}

/// One consumer of a ``SharedAudioSource``.
public final class SharedAudioBranch: ErrorReportingAudioSource, RetryableAudioSource, Sendable {
    public let tag: AudioSourceTag
    public let levels: AsyncStream<Float>
    public let health: AsyncStream<AudioSourceHealth>
    public let errors: AsyncStream<AppError>
    private let id: UUID
    private let owner: SharedAudioSource
    private let chunks: AsyncStream<AudioChunk>

    fileprivate init(id: UUID, tag: AudioSourceTag, owner: SharedAudioSource, channels: CaptureChannels) {
        self.id = id
        self.tag = tag
        self.owner = owner
        chunks = channels.chunks
        levels = channels.levels
        health = channels.health
        errors = channels.errors
    }

    public func start() async throws -> AsyncStream<AudioChunk> {
        try await owner.start(id)
        return chunks
    }

    public func stop() async { await owner.stop(id) }
    /// Both act on the one capture, so every consumer of it follows.
    public func retarget(to audio: ComputerAudio) async throws { try await owner.retarget(to: audio) }
    public func retry() async { await owner.retry() }
}
