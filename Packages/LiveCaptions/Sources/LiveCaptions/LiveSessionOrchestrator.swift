import AppCore
import Foundation

/// Live-session orchestrator: capture, ASR engine, optional streaming diarization, the post-processing chain,
/// caption lines, optional translation and crash-safe incremental persistence.
///
/// One session at a time. Volatile text is shown as a distinct line that finalizes in place; finals go through the
/// `TranscriptPostProcessor` (ignored lines are hidden but still persisted, flagged). When "Save as transcript" is on,
/// the transcript header is created at start and finalized segments are flushed every `checkpointInterval`.
public actor LiveSessionOrchestrator: LiveSessionControlling {
    private let audio: any LiveAudioProviding
    private let engines: any LiveEngineProviding
    private let transcripts: any TranscriptRepository
    private let postProcessor: any TranscriptPostProcessor
    private let postContext: @Sendable () async -> PostProcessingContext
    private let diarizer: (any StreamingDiarizer)?
    private let translation: (any TranslationRouter)?
    private let options: LiveSessionOptions
    private let log = AppLog.logger("liveSession")

    private let stateBus = Broadcaster<LiveSessionState>(initial: .idle, buffering: 16)
    private let linesBus = Broadcaster<[CaptionLine]>(initial: [], buffering: 1)
    private let eventBus = Broadcaster<LiveSessionEvent>(buffering: 32, replayLatest: false)
    private let pauseGate = PauseGate()
    private let load = TranscriptionLoad()
    /// Audio an engine has not taken yet is kept up to this many chunks, the oldest dropped first.
    private static let engineBuffer = 64

    private var currentState: LiveSessionState = .idle
    private var session: SessionContext?
    private var completedTranscriptID: TranscriptID?
    private var lastTurns: [SpeakerTurn] = []

    public init(
        audio: any LiveAudioProviding, engines: any LiveEngineProviding, transcripts: any TranscriptRepository,
        postProcessor: any TranscriptPostProcessor,
        postProcessingContext: @escaping @Sendable () async -> PostProcessingContext = { PostProcessingContext() },
        diarizer: (any StreamingDiarizer)? = nil, translation: (any TranslationRouter)? = nil,
        options: LiveSessionOptions = LiveSessionOptions()
    ) {
        self.audio = audio
        self.engines = engines
        self.transcripts = transcripts
        self.postProcessor = postProcessor
        self.postContext = postProcessingContext
        self.diarizer = diarizer
        self.translation = translation
        self.options = options
    }

    // MARK: Observation

    public nonisolated func state() -> AsyncStream<LiveSessionState> { stateBus.subscribe() }
    public nonisolated func lines() -> AsyncStream<[CaptionLine]> { linesBus.subscribe() }
    /// Notices such as device fallback, silent capture, speaker limit and pause/resume.
    public nonisolated func events() -> AsyncStream<LiveSessionEvent> { eventBus.subscribe() }
    /// `true` while capture is paused (audio is discarded, not transcribed).
    public nonisolated var isPaused: Bool { pauseGate.isPaused }
    /// Starts with the current answer: `true` while live transcription is falling behind, so other on-device work can wait.
    public nonisolated func transcriptionBehind() -> AsyncStream<Bool> { load.changes.subscribe() }

    /// Provisional speaker turns of the most recent session, for `SpeakerReconciler` once the offline pass exists.
    public func liveSpeakerTurns() -> [SpeakerTurn] { session?.timeline.turns ?? lastTurns }

    /// Whether the active session requested translation (independent of its appearance preset).
    public var translatesCaptions: Bool { session?.config.translateTo != nil }

    // MARK: Control

    public func start(_ config: LiveSessionConfig) async throws {
        switch currentState {
        case .starting, .running, .stopping: throw AppError.other("A live session is already active")
        case .idle, .failed: break
        }
        completedTranscriptID = nil
        lastTurns = []
        pauseGate.set(false)
        let ctx = SessionContext(config: config, maxRetainedLines: options.maxRetainedLines)
        session = ctx
        setState(.starting)
        linesBus.send([])
        do {
            let selection = try await engines.resolve(languageMode: config.languageMode)
            try checkStartNotCancelled(ctx)
            ctx.lanes = try await audio.lanes(for: config.source)
            guard !ctx.lanes.isEmpty else { throw AppError.deviceUnavailable }
            try checkStartNotCancelled(ctx)
            ctx.postContext = await postContext()
            try checkStartNotCancelled(ctx)

            if config.saveAsTranscript {
                ctx.createdAt = options.now()
                let when = ctx.createdAt.formatted(date: .abbreviated, time: .shortened)
                ctx.transcriptTitle = "Live captions \(when) · \(Self.sourceLabel(config.source))"
                let header = Transcript(
                    title: ctx.transcriptTitle, source: .liveCaptions, languages: ctx.fixedLanguage.map { [$0] } ?? [],
                    createdAt: ctx.createdAt, modifiedAt: ctx.createdAt)
                ctx.transcriptID = header.id
                do { try await transcripts.save(header) } catch { throw AppError.persistence(reason: String(describing: error)) }
                try checkStartNotCancelled(ctx)
            }

            var streams: [AsyncStream<AudioChunk>] = []
            for lane in ctx.lanes {
                streams.append(try await lane.source.start())
                try checkStartNotCancelled(ctx)
            }

            // No suspension points from here: tasks cannot observe a half-started session.
            ctx.phase = .running
            let transcriptionOptions = TranscriptionOptions(
                languageMode: config.languageMode, useCase: .live, modelID: selection.model,
                vocabulary: options.vocabulary, wordTimestamps: false)
            for (index, lane) in ctx.lanes.enumerated() {
                launch(lane: index, lane, chunks: streams[index], engine: selection.engine, options: transcriptionOptions, ctx: ctx)
            }
            if ctx.transcriptID != nil { launchCheckpointing(ctx) }
            if config.translateTo != nil, translation != nil { launchTranslation(ctx) }
            setState(.running)
            for warning in selection.warnings { eventBus.send(.engineNotice(warning)) }
        } catch {
            let wasCancelled = ctx.cancelRequested
            await abortStart(ctx)
            if wasCancelled {
                setState(.idle)
                throw AppError.cancelled
            }
            let appError = (error as? AppError) ?? .other(String(describing: error))
            setState(.failed(Self.describe(appError)))
            throw appError
        }
    }

    public func activeTranscriptID() async -> TranscriptID? {
        guard let session, session.phase == .running || session.phase == .starting else { return nil }
        return session.transcriptID
    }

    public func stop() async -> TranscriptID? {
        guard let ctx = session else {
            defer { completedTranscriptID = nil }
            return completedTranscriptID
        }
        switch ctx.phase {
        case .starting:
            ctx.cancelRequested = true
            return nil
        case .stopping, .finished:
            return nil
        case .running:
            break
        }
        ctx.phase = .stopping
        setState(.stopping)
        await stopSources(ctx)
        await drain(ctx)
        let id = await finish(ctx, graceful: true)
        setState(.idle)
        return id
    }

    /// SCR-022: changes what the running session's computer lane hears. Never widens on failure: the lane keeps what
    /// it had.
    public func changeComputerAudio(to audio: ComputerAudio) async throws {
        guard let ctx = session, ctx.phase == .running, let retarget = ctx.lanes.lazy.compactMap(\.retarget).first else {
            throw AppError.other("The audio source cannot be changed in this session.")
        }
        try await retarget(audio)
        ctx.computerAudio = audio
    }

    /// The Retry of the capture states: the computer lane is built again now.
    public func retryComputerAudio() async {
        guard let ctx = session, ctx.phase == .running else { return }
        for lane in ctx.lanes { await lane.retry?() }
    }

    /// Pauses transcription: audio keeps flowing from the source but is discarded until `resume()`.
    public func pause() {
        guard currentState == .running, !pauseGate.isPaused else { return }
        pauseGate.set(true)
        eventBus.send(.paused)
    }

    public func resume() {
        guard currentState == .running, pauseGate.isPaused else { return }
        pauseGate.set(false)
        eventBus.send(.resumed)
    }

    // MARK: Start helpers

    private func checkStartNotCancelled(_ ctx: SessionContext) throws {
        if ctx.cancelRequested || Task.isCancelled { ctx.cancelRequested = true; throw AppError.cancelled }
    }

    private func abortStart(_ ctx: SessionContext) async {
        ctx.phase = .stopping
        for lane in ctx.lanes { await lane.source.stop() }
        ctx.sourcesStopped = true
        cancelAll(ctx)
        load.reset()
        ctx.phase = .finished
        if session === ctx { session = nil }
    }

    // MARK: Pipeline

    private func launch(
        lane index: Int, _ lane: LiveAudioLane, chunks: AsyncStream<AudioChunk>, engine: any TranscriptionEngine,
        options transcriptionOptions: TranscriptionOptions, ctx: SessionContext
    ) {
        let capacity = Self.engineBuffer
        let (engineIn, engineOut) = AsyncStream.makeStream(of: AudioChunk.self, bufferingPolicy: .bufferingNewest(capacity))
        var diarIn: AsyncStream<AudioChunk>?
        var diarOut: AsyncStream<AudioChunk>.Continuation?
        if ctx.config.diarize, lane.diarize, diarizer != nil {
            let (s, c) = AsyncStream.makeStream(of: AudioChunk.self, bufferingPolicy: .bufferingNewest(64))
            diarIn = s
            diarOut = c
            ctx.diarizedLanes.insert(index)
        }
        let gate = pauseGate
        let load = load
        let loadSession = load.session
        let clock = ctx.clock
        let diarContinuation = diarOut
        ctx.pumpTasks.append(
            Task.detached {
                for await chunk in chunks {
                    clock.advance(to: chunk.startSeconds + chunk.duration)
                    if gate.isPaused {
                        load.report(lane: index, waiting: 0, session: loadSession)
                        continue
                    }
                    switch engineOut.yield(chunk) {
                    case .enqueued(let room):
                        load.report(lane: index, waiting: Double(capacity - room) * chunk.duration, session: loadSession)
                    case .dropped: load.report(lane: index, waiting: Double(capacity) * chunk.duration, session: loadSession)
                    default: break
                    }
                    diarContinuation?.yield(chunk)
                }
                engineOut.finish()
                diarContinuation?.finish()
            })

        ctx.activeEngineLanes += 1
        let engineID = engine.id
        ctx.engineTasks.append(
            Task {
                do {
                    for try await event in engine.stream(audio: engineIn, options: transcriptionOptions) {
                        await self.handle(event, lane: index, ctx: ctx)
                    }
                } catch is CancellationError {
                } catch {
                    await self.fail(Self.mapEngineError(error, engine: engineID), ctx: ctx)
                }
                load.close(lane: index, session: loadSession)
                await self.laneFinished(ctx)
            })

        if let diarizer, let diarIn {
            ctx.auxTasks.append(
                Task {
                    do {
                        for try await event in diarizer.stream(audio: diarIn, options: DiarizationOptions()) {
                            self.handleDiarization(event, ctx: ctx)
                        }
                    } catch is CancellationError {
                    } catch {
                        // Diarization is best effort: captions continue without speaker labels.
                        self.log.error("diarization stopped: \(String(describing: error), privacy: .public)")
                    }
                })
        }

        let source = lane.source
        ctx.auxTasks.append(
            Task {
                // A fault was said, so sound coming back is news. A source that waits or is quiet is not a fault.
                var silent = false
                // A capture state is showing and has to be cleared.
                var stated = false
                for await health in source.health {
                    switch health {
                    case .silent:
                        silent = true
                        self.eventBus.send(.captureProblem(.captureSilent(reason: "No audio is arriving from the selected source")))
                    case .deviceChanged(let to):
                        self.eventBus.send(.deviceFallback(to: to))
                    case .stopped:
                        // No more audio will report this lane, so it must not stay behind.
                        load.report(lane: index, waiting: 0, session: loadSession)
                        // Not stopped by us: the source gave up (a tap that could not be rebuilt).
                        if !ctx.sourcesStopped, ctx.phase == .running {
                            self.eventBus.send(.captureProblem(.other(Self.sourceEndedMessage(source.tag))))
                        }
                    case .interrupted:
                        load.report(lane: index, waiting: 0, session: loadSession)
                        silent = true  // `.running` then says that sound is back
                        stated = true
                        self.eventBus.send(.captureState(.interrupted))
                    case .waitingForApp, .quiet, .reconnecting, .permissionSuspected:
                        // Nothing playing anywhere is not news, unless it follows a warning.
                        if health == .quiet, ctx.computerAudio?.mode != .chosenApps, !stated { continue }
                        load.report(lane: index, waiting: 0, session: loadSession)
                        if health == .reconnecting || health == .permissionSuspected { silent = true }
                        stated = true
                        self.eventBus.send(.captureState(health))
                    case .running:
                        if silent { self.eventBus.send(.captureResumed) }
                        if stated { self.eventBus.send(.captureState(.running)) }
                        silent = false
                        stated = false
                    }
                }
            })
    }

    private func laneFinished(_ ctx: SessionContext) async {
        ctx.activeEngineLanes -= 1
        guard ctx.activeEngineLanes == 0, ctx.phase == .running else { return }
        // Every engine stream ended on its own (source ended): complete the session as if stopped.
        ctx.phase = .stopping
        setState(.stopping)
        await stopSources(ctx)
        let id = await finish(ctx, graceful: true)
        completedTranscriptID = id
        setState(.idle)
    }

    private func fail(_ error: AppError, ctx: SessionContext) async {
        guard ctx.phase == .running else {
            log.error("engine error while stopping: \(String(describing: error), privacy: .public)")
            return
        }
        ctx.phase = .stopping
        setState(.stopping)
        await stopSources(ctx)
        // Flush first: this runs inside an engine task, which must not be cancelled before the final checkpoint.
        let id = await finish(ctx, graceful: true)
        for t in ctx.engineTasks { t.cancel() }
        completedTranscriptID = id
        setState(.failed(Self.describe(error)))
    }

    private func stopSources(_ ctx: SessionContext) async {
        guard !ctx.sourcesStopped else { return }
        ctx.sourcesStopped = true
        for lane in ctx.lanes { await lane.source.stop() }
    }

    /// Waits for capture pumps and engines to flush remaining finals, cancelling them after `drainTimeout`.
    private func drain(_ ctx: SessionContext) async {
        let timeout = options.drainTimeout
        let all = ctx.pumpTasks + ctx.engineTasks
        let watchdog = Task {
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { for t in all { t.cancel() } }
        }
        for t in ctx.pumpTasks { await t.value }
        for t in ctx.engineTasks { await t.value }
        watchdog.cancel()
    }

    private func cancelAll(_ ctx: SessionContext) {
        for t in ctx.pumpTasks + ctx.engineTasks + ctx.auxTasks { t.cancel() }
        ctx.checkpointTask?.cancel()
        ctx.translationTask?.cancel()
        ctx.translationWake?.finish()
    }

    /// Final promotion and flush shared by stop, natural completion and failure. Returns the saved transcript id.
    private func finish(_ ctx: SessionContext, graceful: Bool) async -> TranscriptID? {
        for t in ctx.auxTasks { t.cancel() }
        ctx.checkpointTask?.cancel()
        await ctx.checkpointTask?.value
        if graceful { await promoteVolatile(ctx) }
        ctx.volatileTranslations.removeAll()
        ctx.translationWake?.finish()
        if graceful { await drainTranslations(ctx) } else { ctx.translationTask?.cancel() }
        linesBus.send(ctx.store.lines)
        // Unstructured on purpose: a cancelled caller (view teardown, app quit) must not drop the last flush.
        _ = await Task { await self.checkpoint(ctx) }.value
        lastTurns = ctx.timeline.turns
        load.reset()
        ctx.phase = .finished
        if session === ctx { session = nil }
        pauseGate.set(false)
        return ctx.transcriptID
    }

    /// Translation gets its own bounded flush after recognition has produced its final segments.
    private func drainTranslations(_ ctx: SessionContext) async {
        guard let worker = ctx.translationTask else { return }
        let (outcomes, continuation) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingNewest(1))
        let completion = Task { await worker.value; continuation.yield(true); continuation.finish() }
        let timeout = options.drainTimeout
        let deadline = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            continuation.yield(false); continuation.finish()
        }
        var iterator = outcomes.makeAsyncIterator()
        let completed = await iterator.next() == true
        deadline.cancel(); completion.cancel()
        if !completed {
            worker.cancel()
            eventBus.send(.translationFailed(reason: "Translation did not finish before stopping. Original captions have been saved."))
        }
    }

    /// Volatile text still on screen at stop becomes a final segment so the last words are never lost.
    private func promoteVolatile(_ ctx: SessionContext) async {
        for lane in ctx.lanes.indices {
            guard let v = ctx.store.volatileEntry(lane: lane) else { continue }
            let text = v.line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                ctx.store.removeVolatile(lane: lane)
                continue
            }
            let segment = Segment(
                start: v.start, end: max(v.start, ctx.clock.now), text: text, languageCode: v.line.language)
            await commitFinal(segment, lane: lane, ctx: ctx)
        }
    }

    // MARK: Events

    private func handle(_ event: TranscriptionEvent, lane: Int, ctx: SessionContext) async {
        guard ctx.phase != .finished else { return }
        switch event {
        case .partial(let p):
            let text = p.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            let id = ctx.store.setVolatile(
                lane: lane, text: text, start: p.start, language: p.languageCode ?? ctx.detectedLanguage ?? ctx.fixedLanguage,
                laneLabel: ctx.laneLabel(lane))
            if ctx.diarizedLanes.contains(lane) {
                relabel(ctx, lane: lane, touching: TimeRange(start: p.start, end: max(p.start, ctx.clock.now)))
            }
            queueTranslation(ctx, lineID: id, segmentID: nil, text: text, language: p.languageCode, volatile: true)
            linesBus.send(ctx.store.lines)
        case .final(let segment):
            await commitFinal(segment, lane: lane, ctx: ctx)
        case .progress:
            break
        case .languageDetected(let scores):
            if let best = scores.filter({ $0.probability.isFinite && $0.probability > 0 && $0.probability <= 1 && Self.knownLanguage($0.language) != nil }).max(by: { $0.probability < $1.probability }) {
                ctx.detectedLanguage = best.language
                // Repair only unlabelled captions; a later language detection
                // must never relabel a segment with an explicit source language.
                for index in ctx.finals.indices where Self.knownLanguage(ctx.finals[index].languageCode) == nil {
                    ctx.finals[index].languageCode = best.language
                    ctx.dirty.insert(ctx.finals[index].id)
                }
                ctx.store.updateEntries { if Self.knownLanguage($0.line.language) == nil { $0.line.language = best.language } }
                for index in ctx.pendingFinalTranslations.indices where Self.knownLanguage(ctx.pendingFinalTranslations[index].language) == nil {
                    ctx.pendingFinalTranslations[index].language = best.language
                }
                for id in Array(ctx.volatileTranslations.keys) where Self.knownLanguage(ctx.volatileTranslations[id]?.language) == nil {
                    ctx.volatileTranslations[id]?.language = best.language
                }
                linesBus.send(ctx.store.lines)
                ctx.translationWake?.yield()
            }
        }
    }

    private func commitFinal(_ segment: Segment, lane: Int, ctx: SessionContext) async {
        let processed = await postProcessor.process([segment], context: ctx.postContext)
        guard ctx.phase != .finished else { return }
        if processed.isEmpty { ctx.store.removeVolatile(lane: lane) }
        for var p in processed {
            p.languageCode = Self.knownLanguage(p.languageCode) ?? Self.knownLanguage(ctx.detectedLanguage) ?? Self.knownLanguage(ctx.fixedLanguage)
            let label = ctx.diarizedLanes.contains(lane) ? ctx.timeline.label(for: p.range) : nil
            if let index = label?.index { p.speakerID = ctx.speaker(forIndex: index).id }
            // The microphone's own lane is the user, in the saved transcript as on screen.
            if !ctx.diarizedLanes.contains(lane), ctx.laneLabel(lane) == SessionContext.youLabel { p.speakerID = ctx.youSpeaker().id }
            let isRevision = ctx.finalIndex[p.id] != nil
            ctx.record(p)
            let hidden = p.isIgnored || p.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if hidden {
                if !isRevision { ctx.store.removeVolatile(lane: lane) }
                ctx.store.removeFinal(p.id)
                ctx.pendingFinalTranslations.removeAll { $0.segmentID == p.id }
                continue
            }
            let id = ctx.store.finalize(
                lane: lane, text: p.text, start: p.start, end: p.end, language: p.languageCode, segmentID: p.id,
                laneLabel: ctx.laneLabel(lane))
            if let label {
                ctx.store.updateEntries { e in
                    if e.line.id == id {
                        e.line.speakerLabel = label.name
                        e.line.speakerSlot = label.index
                    }
                }
            }
            queueTranslation(ctx, lineID: id, segmentID: p.id, text: p.text, language: p.languageCode, volatile: false)
        }
        linesBus.send(ctx.store.lines)
    }

    private func handleDiarization(_ event: LiveDiarizationEvent, ctx: SessionContext) {
        guard ctx.phase != .finished else { return }
        switch event {
        case .turn(let turn):
            ctx.timeline.apply(turn)
            if ctx.timeline.limitReached { notifyLimitOnce(ctx) }
            for lane in ctx.diarizedLanes { relabel(ctx, lane: lane, touching: turn.range) }
            linesBus.send(ctx.store.lines)
        case .finalized:
            break
        case .speakerLimitReached:
            ctx.timeline.noteLimitReached()
            notifyLimitOnce(ctx)
        }
    }

    private func notifyLimitOnce(_ ctx: SessionContext) {
        guard !ctx.limitNotified else { return }
        ctx.limitNotified = true
        eventBus.send(.speakerLimitReached)
    }

    /// Re-labels lines (and persisted segments) of a diarized lane that overlap `range` (or all when nil).
    private func relabel(_ ctx: SessionContext, lane: Int, touching range: TimeRange? = nil) {
        var segmentChanges: [(SegmentID, SpeakerID?)] = []
        ctx.store.updateEntries { e in
            guard e.lane == lane else { return }
            let entryRange = TimeRange(start: e.start, end: max(e.end, e.start + 0.5))
            if let range, entryRange.overlap(with: range) <= 0, e.line.speakerLabel != nil { return }
            guard let label = ctx.timeline.label(for: TimeRange(start: e.start, end: e.end)) else { return }
            e.line.speakerLabel = label.name
            e.line.speakerSlot = label.index
            if let segmentID = e.segmentID {
                segmentChanges.append((segmentID, label.index.map { ctx.speaker(forIndex: $0).id }))
            }
        }
        for (id, speaker) in segmentChanges {
            if let i = ctx.finalIndex[id], ctx.finals[i].speakerID != speaker {
                ctx.mutateFinal(id) { $0.speakerID = speaker }
            }
        }
    }

    // MARK: Translation (best effort, at most one update per `translationMinInterval`)

    private func queueTranslation(
        _ ctx: SessionContext, lineID: UUID, segmentID: SegmentID?, text: String, language: LanguageCode?, volatile: Bool
    ) {
        guard ctx.config.translateTo != nil, translation != nil else { return }
        let job = SessionContext.TranslationJob(lineID: lineID, segmentID: segmentID, text: text, language: language)
        if volatile {
            ctx.volatileTranslations[lineID] = job
        } else {
            ctx.pendingFinalTranslations.removeAll { $0.segmentID == segmentID }
            if ctx.pendingFinalTranslations.count >= options.maxPendingTranslations {
                ctx.pendingFinalTranslations.removeFirst()
                if !ctx.translationBacklogNoticeSent {
                    ctx.translationBacklogNoticeSent = true
                    eventBus.send(.translationFailed(reason: "Translation is falling behind. Some captions will keep their original text."))
                }
            }
            ctx.pendingFinalTranslations.append(job)
            ctx.volatileTranslations.removeValue(forKey: lineID)
        }
        ctx.translationWake?.yield()
    }

    private static func knownLanguage(_ language: LanguageCode?) -> LanguageCode? {
        guard let language, !language.primary.rawValue.isEmpty, language.primary.rawValue != "und" else { return nil }
        return language
    }

    private func nextTranslationJob(_ ctx: SessionContext) -> SessionContext.TranslationJob? {
        func hasSource(_ job: SessionContext.TranslationJob) -> Bool {
            Self.knownLanguage(job.language) != nil || Self.knownLanguage(ctx.detectedLanguage) != nil || Self.knownLanguage(ctx.fixedLanguage) != nil
        }
        // Keep unknown-source finals in the same bounded queue until language ID
        // arrives. "Waiting for language" must not mean silently dropping them.
        if let index = ctx.pendingFinalTranslations.firstIndex(where: hasSource) {
            let job = ctx.pendingFinalTranslations.remove(at: index)
            if ctx.pendingFinalTranslations.count < options.maxPendingTranslations / 2 {
                ctx.translationBacklogNoticeSent = false
            }
            return job
        }
        guard let job = ctx.volatileTranslations.values.filter(hasSource).min(by: { $0.lineID.uuidString < $1.lineID.uuidString }) else {
            if (!ctx.pendingFinalTranslations.isEmpty || !ctx.volatileTranslations.isEmpty), !ctx.unknownTranslationSourceNoticeSent {
                ctx.unknownTranslationSourceNoticeSent = true
                eventBus.send(.translationFailed(reason: "Waiting for the spoken language before translating. Choose a source language if detection is unavailable."))
            }
            return nil
        }
        ctx.volatileTranslations.removeValue(forKey: job.lineID)
        return job
    }

    private func launchTranslation(_ ctx: SessionContext) {
        guard let target = ctx.config.translateTo, let router = translation else { return }
        let (wake, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        ctx.translationWake = continuation
        let minInterval = options.translationMinInterval
        ctx.translationTask = Task {
                let clock = ContinuousClock()
                for await _ in wake {
                    while !Task.isCancelled {
                        if let last = ctx.lastTranslationAt {
                            let wait = minInterval - last.duration(to: clock.now)
                            if wait > .zero { try? await Task.sleep(for: wait) }
                        }
                        guard !Task.isCancelled, let job = self.nextTranslationJob(ctx) else { break }
                        ctx.lastTranslationAt = clock.now
                        await self.translate(job, to: target, router: router, ctx: ctx)
                    }
                }
            }
    }

    private func translate(
        _ job: SessionContext.TranslationJob, to target: LanguageCode, router: any TranslationRouter, ctx: SessionContext
    ) async {
        guard let source = Self.knownLanguage(job.language) ?? Self.knownLanguage(ctx.detectedLanguage) ?? Self.knownLanguage(ctx.fixedLanguage) else {
            if !ctx.unknownTranslationSourceNoticeSent {
                ctx.unknownTranslationSourceNoticeSent = true
                eventBus.send(.translationFailed(reason: "Waiting for the spoken language before translating. Choose a source language if detection is unavailable."))
            }
            return
        }
        ctx.unknownTranslationSourceNoticeSent = false
        guard !LanguagePair(source: source, target: target).isSameWrittenLanguage else { return }
        do {
            let engine = try await router.engine(for: LanguagePair(source: source, target: target))
            let item = TranslationItem(segmentID: job.segmentID ?? SegmentID(), text: job.text)
            var result: TranslatedSegment?
            for try await t in engine.translate(items: [item], from: source, to: target) {
                result = t
                break
            }
            guard !Task.isCancelled, let result, ctx.phase != .finished else { return }
            guard result.segmentID == item.segmentID, !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AppError.engineFailure(result.engine, reason: "Translation returned an invalid caption result.")
            }
            if job.segmentID == nil {
                guard let entry = ctx.store.entries.first(where: { $0.line.id == job.lineID }),
                    entry.line.isVolatile, entry.line.text == CaptionLineStore.rollingTail(job.text)
                else { return }
            } else if let id = job.segmentID {
                guard let index = ctx.finalIndex[id], !ctx.finals[index].isIgnored,
                      ctx.finals[index].text == job.text, ctx.finals[index].languageCode == job.language else { return }
            }
            // English to Sinhala is always flagged low-confidence, whatever the engine reports.
            let low = result.isLowConfidence || (source.primary == .english && target.primary == .sinhala)
            let shown = (low ? LiveCaptionMarkers.lowConfidenceTranslationPrefix : "") + result.text
            ctx.store.setTranslation(shown, forLine: job.lineID)
            if let segmentID = job.segmentID {
                ctx.mutateFinal(segmentID) {
                    $0.translations.removeAll { $0.language == target }
                    $0.translations.append(SegmentTranslation(language: target, text: result.text, engine: result.engine))
                }
            }
            linesBus.send(ctx.store.lines)
        } catch {
            if !(error is CancellationError), ctx.phase == .running {
                eventBus.send(.translationFailed(reason: String(describing: error)))
            }
            log.error("translation skipped: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: Persistence (crash-safe checkpoints)

    private func launchCheckpointing(_ ctx: SessionContext) {
        let interval = options.checkpointInterval
        ctx.checkpointTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                if Task.isCancelled { break }
                _ = await self.checkpoint(ctx)
            }
        }
    }

    /// Flushes dirty segments and refreshes the transcript header. Failures never end the session.
    @discardableResult
    private func checkpoint(_ ctx: SessionContext) async -> Bool {
        guard let id = ctx.transcriptID else { return true }
        let batch = ctx.dirty.compactMap { sid in ctx.finalIndex[sid].map { ctx.finals[$0] } }.sorted { $0.start < $1.start }
        var languages = Set(ctx.finals.compactMap(\.languageCode))
        if let fixed = ctx.fixedLanguage { languages.insert(fixed) }
        var usedSpeakers = ctx.speakers.keys.sorted().compactMap { ctx.speakers[$0] }
        if let you = ctx.you { usedSpeakers.insert(you, at: 0) }
        var header = Transcript(
            id: id, title: ctx.transcriptTitle, source: .liveCaptions, duration: ctx.clock.now, languages: languages,
            speakers: usedSpeakers, createdAt: ctx.createdAt, modifiedAt: options.now())
        do {
            // The user may pin, file, rename or delete the transcript while it is still being written.
            if let stored = try await transcripts.transcript(id) {
                header.title = stored.title
                // A meeting moves its draft's start back to the recording's.
                header.createdAt = stored.createdAt
                // A meeting marks its live transcript as its own; a later checkpoint must not take that back.
                header.source = stored.source
                header.meetingID = stored.meetingID
                header.tags = stored.tags
                header.folderID = stored.folderID
                header.pinOrder = stored.pinOrder
                header.deletedAt = stored.deletedAt
            }
            if !batch.isEmpty { try await transcripts.upsertSegments(batch, for: id) }
            try await transcripts.save(header)
            for s in batch where ctx.finalIndex[s.id].map({ ctx.finals[$0] }) == s { ctx.dirty.remove(s.id) }
            return true
        } catch {
            let reason = String(describing: error)
            log.error("checkpoint failed: \(reason, privacy: .public)")
            eventBus.send(.checkpointFailed(reason))
            return false
        }
    }

    // MARK: Helpers

    private func setState(_ new: LiveSessionState) {
        currentState = new
        stateBus.send(new)
    }

    /// What a session heard, for its default title: "Mic + Zoom", "All apps", "Microphone".
    static func sourceLabel(_ source: CaptureSource) -> String {
        guard let audio = source.computerAudio else { return "Microphone" }
        let names = audio.apps.map { $0.name == $0.bundleID ? "chosen app" : $0.name }
        let computer: String
        switch audio.mode {
        case .allApps: computer = "All apps"
        case .chosenApps: computer = names.count > 2 ? "\(names.count) apps" : names.joined(separator: ", ")
        case .allExcept: computer = names.isEmpty ? "All apps" : "All except \(names.count)"
        }
        guard source.microphone != nil else { return computer }
        return "Mic + \(computer)"
    }

    static let interruptedMessage = "Computer audio stopped. Earmark is retrying."

    static func sourceEndedMessage(_ tag: AudioSourceTag) -> String {
        if case .mic = tag { return "The microphone stopped and could not be restarted." }
        return "Computer audio stopped and could not be restarted."
    }

    static func mapEngineError(_ error: any Error, engine: EngineID) -> AppError {
        if let app = error as? AppError { return app }
        return .engineFailure(engine, reason: String(describing: error))
    }

    static func describe(_ error: AppError) -> String {
        switch error {
        case .permissionDenied(let kind): "Permission denied: \(kind.rawValue)"
        case .engineFailure(let id, let reason): "\(id.rawValue): \(reason)"
        case .deviceUnavailable: "Audio device unavailable"
        case .captureSilent(let reason): reason
        case .modelNotInstalled(let model): "Model not installed: \(model.rawValue)"
        case .other(let message): message
        default: String(describing: error)
        }
    }
}
