import AppCore
import Foundation

/// Which provider and model made each summary and chat answer. Kept in settings, not the database (SCR-026: no migration), so it
/// is moved and cleared by hand with the notes and chats it describes.
public struct AIProvenance: Sendable {
    private let store: any SettingsStore
    public init(store: any SettingsStore) { self.store = store }

    // MARK: Summaries

    /// Who wrote the summary now on the page.
    public func summaryRoute(of transcript: TranscriptID) async -> AIRoute? {
        await store.value(for: AISettingsKey.summaryMadeBy(transcript), as: AIRoute.self)
    }

    /// A summary replaced the page: the old page, saved as `version`, keeps its own provenance.
    public func summaryWritten(by route: AIRoute, replacing version: NotesVersionID, in transcript: TranscriptID) async {
        var versions = await versionRoutes(of: transcript)
        if let previous = await summaryRoute(of: transcript) { versions[version.description] = previous }
        await store.set(versions, for: AISettingsKey.versionsMadeBy(transcript))
        await store.set(route, for: AISettingsKey.summaryMadeBy(transcript))
    }

    public func versionRoutes(of transcript: TranscriptID) async -> [String: AIRoute] {
        await store.value(for: AISettingsKey.versionsMadeBy(transcript), as: [String: AIRoute].self) ?? [:]
    }

    /// An earlier version was put back; the page as it was is kept as `current`.
    public func restored(_ version: NotesVersionID, keeping current: NotesVersionID, in transcript: TranscriptID) async {
        var versions = await versionRoutes(of: transcript)
        let now = await summaryRoute(of: transcript)
        if let now { versions[current.description] = now }
        await store.set(versions, for: AISettingsKey.versionsMadeBy(transcript))
        await store.set(versions[version.description], for: AISettingsKey.summaryMadeBy(transcript))
    }

    // MARK: Chat

    public func chatRoutes(of transcript: TranscriptID) async -> [String: AIRoute] {
        await store.value(for: AISettingsKey.chatMadeBy(transcript), as: [String: AIRoute].self) ?? [:]
    }

    public func answered(_ message: ChatMessageID, by route: AIRoute, in transcript: TranscriptID) async {
        var routes = await chatRoutes(of: transcript)
        routes[message.description] = route
        await store.set(routes, for: AISettingsKey.chatMadeBy(transcript))
    }

    public func clearChat(of transcript: TranscriptID) async {
        await store.set([String: AIRoute]?.none, for: AISettingsKey.chatMadeBy(transcript))
    }

    // MARK: Files

    public func attachmentRoute(of attachment: AttachmentID) async -> AIRoute? {
        await store.value(for: AISettingsKey.attachmentMadeBy(attachment), as: AIRoute.self)
    }

    public func summarized(_ attachment: AttachmentID, by route: AIRoute) async {
        await store.set(route, for: AISettingsKey.attachmentMadeBy(attachment))
    }

    // MARK: A live draft handing over to its final transcript

    /// Safe to run twice: it adds to what the final transcript has and never overwrites it.
    public func move(from draft: TranscriptID, to final: TranscriptID) async {
        guard draft != final else { return }
        let chat = await chatRoutes(of: draft)
        if !chat.isEmpty {
            let merged = await chatRoutes(of: final).merging(chat) { kept, _ in kept }
            await store.set(merged, for: AISettingsKey.chatMadeBy(final))
            await clearChat(of: draft)
        }
        let versions = await versionRoutes(of: draft)
        if !versions.isEmpty {
            let merged = await versionRoutes(of: final).merging(versions) { kept, _ in kept }
            await store.set(merged, for: AISettingsKey.versionsMadeBy(final))
            await store.set([String: AIRoute]?.none, for: AISettingsKey.versionsMadeBy(draft))
        }
        if let summary = await summaryRoute(of: draft) {
            if await summaryRoute(of: final) == nil { await store.set(summary, for: AISettingsKey.summaryMadeBy(final)) }
            await store.set(AIRoute?.none, for: AISettingsKey.summaryMadeBy(draft))
        }
    }

    // MARK: Automatic summaries that did not run

    public func autoSummarySkipped(of transcript: TranscriptID) async -> String? {
        await store.value(for: AISettingsKey.autoSummarySkipped(transcript), as: String.self)
    }

    public func setAutoSummarySkipped(_ reason: String?, of transcript: TranscriptID) async {
        await store.set(reason, for: AISettingsKey.autoSummarySkipped(transcript))
    }
}
