import AppCore
import Foundation

/// "Summarise automatically when a meeting finishes". Apple Intelligence that cannot run stays quiet, as it always has. Any
/// other provider that cannot run leaves a notice saying why, and never hands the job to another provider.
public enum AutoSummary {
    public enum Outcome: Sendable, Equatable {
        case saved(AIRoute)
        /// Nothing was written and nothing needs saying (Apple Intelligence off, or no text).
        case quiet(code: String)
        /// Nothing was written; the notice is saved for the meeting. `code` holds no text from the provider.
        case skipped(code: String)
    }

    public static func run(
        _ id: TranscriptID, intelligence: any IntelligenceServicing, notes: any NotesRepository, settings: any SettingsStore
    ) async -> Outcome {
        let provenance = AIProvenance(store: settings)
        let route = await intelligence.route(for: .summaries)
        func skip(_ error: any Error, code: String) async -> Outcome {
            guard route.provider != .apple else { return .quiet(code: code) }
            await provenance.setAutoSummarySkipped(IntelligenceCopy.describe(error), of: id)
            return .skipped(code: code)
        }
        if case .unavailable(let reason) = await intelligence.availability(for: .summaries) {
            return await skip(IntelligenceError.unavailable(reason), code: IntelligenceCopy.logCode(.unavailable(reason)))
        }
        let existing = try? await notes.notes(for: id)
        let includeNotes = await settings.value(for: SettingsKey.intelligenceIncludeNotes, as: Bool.self) ?? true
        let includeFiles = await settings.value(for: SettingsKey.intelligenceIncludeFiles, as: Bool.self) ?? true
        let request = SummaryRequest(
            transcriptID: id, style: .meeting, notesMarkdown: existing?.markdown ?? "", includeNotes: includeNotes,
            includeFiles: includeFiles, isAutomatic: true)
        var made = route
        do {
            for try await event in intelligence.summarize(request) {
                switch event {
                case .started(let started): made = started
                case .finished(let markdown):
                    let version = NotesVersion(transcriptID: id, markdown: existing?.markdown ?? "", reason: .beforeSummary)
                    if let existing, !existing.markdown.isEmpty { try await notes.save(version) }
                    try await notes.save(
                        TranscriptNotes(transcriptID: id, markdown: markdown, updatedAt: Date(), summarizedAt: Date(), summaryStyle: .meeting))
                    await provenance.summaryWritten(by: made, replacing: version.id, in: id)
                    await provenance.setAutoSummarySkipped(nil, of: id)
                    return .saved(made)
                default: break
                }
            }
        } catch let error as IntelligenceError {
            return await skip(error, code: IntelligenceCopy.logCode(error))
        } catch is CancellationError {
            return .quiet(code: "cancelled")
        } catch {
            return await skip(IntelligenceError.failed(""), code: "failed")
        }
        return .quiet(code: "no summary")
    }
}
