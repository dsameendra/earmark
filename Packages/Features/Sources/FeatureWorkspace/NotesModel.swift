import AppCore
import FeatureSupport
import Foundation
import Observation

/// The notes page of one transcript: written by hand, autosaved, versioned, and (when asked) replaced by a summary.
@MainActor @Observable
public final class NotesModel {
    public enum SummaryState: Equatable {
        case idle
        case running(fraction: Double, detail: String)
        case failed(String)
    }

    public var markdown: String = "" {
        didSet {
            guard markdown != oldValue, isLoaded, !isApplying else { return }
            markDirty()
            scheduleSave()
        }
    }
    public private(set) var isLoaded = false
    public private(set) var versions: [NotesVersion] = []
    public private(set) var summaryState: SummaryState = .idle
    /// Parts the system declined to process during the last summary.
    public private(set) var skippedParts: [Int] = []
    /// True from the moment a summary replaced the page until the user dismisses the notice or edits further.
    public private(set) var showsSummaryNotice = false
    public private(set) var summarizedAt: Date?
    /// Who wrote the summary on the page, when one is recorded.
    public private(set) var summaryRoute: AIRoute?
    /// Why an automatic summary did not run, in Earmark's words, until it is dismissed or a summary is written.
    public private(set) var autoSummaryNotice: String?
    /// What the last failed summary can be offered (Retry, Use Apple Intelligence for This One, Settings).
    public private(set) var summaryFailure: AIFailure?
    /// Who is writing the summary now; nil until the request has started.
    public private(set) var summaryProgressRoute: AIRoute?
    /// Who wrote each earlier version of the page (by version ID), for History.
    public private(set) var versionRoutes: [String: AIRoute] = [:]
    /// Set by the page: Apple Intelligence is on and supports this transcript's language.
    @ObservationIgnored public var appleCanTakeOver = true
    public var style: SummaryStyle = .meeting
    public var includeNotes = true
    public var includeFiles = true
    public private(set) var errorMessage: String?
    public func dismissError() { errorMessage = nil }

    public let transcriptID: TranscriptID
    @ObservationIgnored private let services: AppServices
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var summaryTask: Task<Void, Never>?
    @ObservationIgnored private var isApplying = false
    @ObservationIgnored private var summaryStyle: SummaryStyle?
    /// The page differs from what is stored. Only then is it written, so a page that was merely read is never saved over.
    @ObservationIgnored private var isDirty = false
    @ObservationIgnored private var writing: Task<Void, Never>?
    @ObservationIgnored private var writesInFlight = 0
    @ObservationIgnored private let pending: PendingWrites

    public init(transcriptID: TranscriptID, services: AppServices, pending: PendingWrites = .shared) {
        self.transcriptID = transcriptID
        self.services = services
        self.pending = pending
    }

    public var isSummarizing: Bool {
        if case .running = summaryState { return true }
        return false
    }

    // MARK: Loading and saving

    public func load() async {
        let stored: TranscriptNotes?
        do {
            stored = try await services.workspace.notes.notes(for: transcriptID)
        } catch {
            // Not loaded: the page stays read-only, so an empty editor can never be saved over notes that are there.
            errorMessage = "The notes could not be read. \(String(describing: error))"
            return
        }
        apply(stored?.markdown ?? "")
        summarizedAt = stored?.summarizedAt
        summaryStyle = stored?.summaryStyle
        versions = (try? await services.workspace.notes.versions(for: transcriptID)) ?? []
        let provenance = AIProvenance(store: services.settings)
        summaryRoute = await provenance.summaryRoute(of: transcriptID)
        versionRoutes = await provenance.versionRoutes(of: transcriptID)
        autoSummaryNotice = await provenance.autoSummarySkipped(of: transcriptID)
        if let raw = await services.settings.value(for: SettingsKey.intelligenceSummaryStyle, as: String.self), let value = SummaryStyle(rawValue: raw) {
            style = value
        }
        includeNotes = await services.settings.value(for: SettingsKey.intelligenceIncludeNotes, as: Bool.self) ?? true
        includeFiles = await services.settings.value(for: SettingsKey.intelligenceIncludeFiles, as: Bool.self) ?? true
        isLoaded = true
    }

    /// Picks the summary style a transcript starts with: its stored default, otherwise by where it came from.
    public func suggestStyle(for source: TranscriptSource) async {
        let raw = await services.settings.value(for: SettingsKey.intelligenceSummaryStyle, as: String.self)
        if let raw, let value = SummaryStyle(rawValue: raw) { style = value } else { style = source == .meeting ? .meeting : .general }
    }

    private func apply(_ text: String) {
        isApplying = true
        markdown = text
        isApplying = false
    }

    /// Picks up a page written elsewhere (a summary that finished after this page was reopened), unless there are edits here.
    public func reloadIfClean() async {
        guard isLoaded, !isDirty, writesInFlight == 0 else { return }
        guard let stored = try? await services.workspace.notes.notes(for: transcriptID) else { return }
        guard !isDirty, writesInFlight == 0, stored.markdown != markdown else { return }
        apply(stored.markdown)
        summarizedAt = stored.summarizedAt
        summaryStyle = stored.summaryStyle
        versions = (try? await services.workspace.notes.versions(for: transcriptID)) ?? []
    }

    private func markDirty() {
        isDirty = true
        pending.add(self) { await self.flush() }
    }

    private func scheduleSave() {
        showsSummaryNotice = false
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            await self?.save()
        }
    }

    /// Writes the page now (leaving the page, summarising, closing the window).
    public func flush() async {
        saveTask?.cancel()
        saveTask = nil
        guard isLoaded else { return }
        await save()
    }

    /// Writes the page if it has edits, after any write already on its way, and returns once it is stored.
    private func save() async {
        let previous = writing
        guard isDirty else {
            await previous?.value
            return
        }
        isDirty = false
        writesInFlight += 1
        let notes = TranscriptNotes(
            transcriptID: transcriptID, markdown: markdown, updatedAt: Date(), summarizedAt: summarizedAt, summaryStyle: summaryStyle)
        // Its own task: cancelling the autosave delay must not cancel a write that has started.
        let task = Task {
            await previous?.value
            do {
                try await services.workspace.notes.save(notes)
                errorMessage = nil
                writesInFlight -= 1
                services.workspace.events.send(.notesChanged(transcriptID))
            } catch {
                writesInFlight -= 1
                isDirty = true
                errorMessage = "The notes could not be saved. \(String(describing: error))"
            }
        }
        writing = task
        await task.value
        if !isDirty && writesInFlight == 0 { pending.remove(self) }
    }

    // MARK: Summary

    /// Replaces the page with a summary of the transcript (and, when switched on, the notes already on the page and attached
    /// files). The page as it was is saved as a version first, so nothing the user wrote is lost.
    public func summarize(using provider: AIProviderID? = nil) {
        guard isLoaded, !isSummarizing, let intelligence = services.workspace.intelligence else { return }
        summaryTask?.cancel()
        errorMessage = nil
        skippedParts = []
        summaryState = .running(fraction: 0, detail: "Preparing")
        summaryFailure = nil
        summaryProgressRoute = nil
        let request = SummaryRequest(
            transcriptID: transcriptID, style: style, notesMarkdown: markdown, includeNotes: includeNotes, includeFiles: includeFiles,
            providerOverride: provider)
        let chosen = style
        summaryTask = Task { [weak self] in
            guard let self else { return }
            await flush()
            let before = markdown
            var madeBy = AIRoute.apple
            do {
                for try await event in intelligence.summarize(request) {
                    switch event {
                    case .started(let route):
                        madeBy = route
                        summaryProgressRoute = route
                    case .usage: break
                    case .progress(let fraction, let detail): summaryState = .running(fraction: fraction, detail: detail)
                    case .skipped(let part): skippedParts.append(part)
                    case .finished(let result):
                        // Keep what is stored now: the page may have been reopened and edited while the summary was written.
                        let stored = try await services.workspace.notes.notes(for: transcriptID)
                        let version = NotesVersion(transcriptID: transcriptID, markdown: stored?.markdown ?? before, reason: .beforeSummary)
                        try await services.workspace.notes.save(version)
                        let provenance = AIProvenance(store: services.settings)
                        await provenance.summaryWritten(by: madeBy, replacing: version.id, in: transcriptID)
                        await provenance.setAutoSummarySkipped(nil, of: transcriptID)
                        summaryRoute = madeBy
                        versionRoutes = await provenance.versionRoutes(of: transcriptID)
                        autoSummaryNotice = nil
                        summarizedAt = Date()
                        summaryStyle = chosen
                        apply(result)
                        markDirty()
                        await save()
                        versions = (try? await services.workspace.notes.versions(for: transcriptID)) ?? []
                        showsSummaryNotice = true
                        summaryState = .idle
                    }
                }
                if case .running = summaryState { summaryState = .idle }
            } catch IntelligenceError.cancelled {
                summaryState = .idle
            } catch is CancellationError {
                summaryState = .idle
            } catch {
                summaryState = .failed(Self.describe(error))
                summaryFailure = AIFailure.describing(error, route: madeBy == .apple ? provider.map { AIRoute(provider: $0) } : madeBy, appleCanTakeOver: appleCanTakeOver, purpose: .summaries)
            }
        }
    }

    public func cancelSummary() {
        summaryTask?.cancel()
        summaryState = .idle
    }

    public func dismissSummaryNotice() { showsSummaryNotice = false }

    public func dismissAutoSummaryNotice() {
        autoSummaryNotice = nil
        let id = transcriptID
        let store = services.settings
        Task { await AIProvenance(store: store).setAutoSummarySkipped(nil, of: id) }
    }
    public func dismissFailure() {
        if case .failed = summaryState { summaryState = .idle }
        summaryFailure = nil
    }

    /// The estimate shown in the Summarise sheet for `provider` (nil: the chosen one). Nothing is sent.
    public func estimate(using provider: AIProviderID?) async -> AIEstimate? {
        guard let intelligence = services.workspace.intelligence else { return nil }
        let request = SummaryRequest(
            transcriptID: transcriptID, style: style, notesMarkdown: markdown, includeNotes: includeNotes, includeFiles: includeFiles,
            providerOverride: provider)
        return await intelligence.estimate(request)
    }

    /// The page as it was before the last summary.
    public var versionBeforeSummary: NotesVersion? { versions.first { $0.reason == .beforeSummary } }

    public func undoSummary() async {
        guard let version = versionBeforeSummary else { return }
        await restore(version)
        showsSummaryNotice = false
    }

    /// Puts an earlier version back. The page as it is now is kept as a version too.
    public func restore(_ version: NotesVersion) async {
        await flush()
        let current = NotesVersion(transcriptID: transcriptID, markdown: markdown, reason: .beforeRestore)
        try? await services.workspace.notes.save(current)
        let provenance = AIProvenance(store: services.settings)
        await provenance.restored(version.id, keeping: current.id, in: transcriptID)
        summaryRoute = await provenance.summaryRoute(of: transcriptID)
        apply(version.markdown)
        markDirty()
        await save()
        versions = (try? await services.workspace.notes.versions(for: transcriptID)) ?? []
    }

    /// A manual checkpoint of the page.
    public func saveCheckpoint() async {
        await flush()
        try? await services.workspace.notes.save(NotesVersion(transcriptID: transcriptID, markdown: markdown, reason: .checkpoint))
        versions = (try? await services.workspace.notes.versions(for: transcriptID)) ?? []
    }

    static func describe(_ error: any Error) -> String {
        if error is IntelligenceError { return IntelligenceCopy.describe(error) }
        return String(describing: error)
    }

    // MARK: Timestamps

    /// "[12:52]": a link in the notes that jumps playback back to that moment.
    public static func timestamp(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let (h, m, s) = (total / 3600, (total % 3600) / 60, total % 60)
        return h > 0 ? String(format: "[%d:%02d:%02d]", h, m, s) : String(format: "[%02d:%02d]", m, s)
    }
}

