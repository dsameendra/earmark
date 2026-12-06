import AppCore
import FeatureSupport
import Foundation
import Observation

/// Slides and files attached to one transcript.
@MainActor @Observable
public final class FilesModel {
    public private(set) var attachments: [Attachment] = []
    public private(set) var isImporting = false
    public private(set) var summarizing: Set<AttachmentID> = []
    public private(set) var errorMessage: String?
    /// A failed summary of one file, with what can be done about it.
    public private(set) var failure: AIFailure?
    /// Who summarised each file, by attachment.
    public private(set) var routes: [AttachmentID: AIRoute] = [:]
    @ObservationIgnored public var appleCanTakeOver = true
    @ObservationIgnored private var failedAttachment: Attachment?

    public let transcriptID: TranscriptID
    @ObservationIgnored private let services: AppServices

    public init(transcriptID: TranscriptID, services: AppServices) {
        self.transcriptID = transcriptID
        self.services = services
    }

    public var canAdd: Bool { services.workspace.files != nil }
    public var slideDecks: [Attachment] { attachments.filter { $0.role == .slides } }

    public func load() async {
        attachments = (try? await services.workspace.attachments.attachments(for: transcriptID)) ?? []
        let provenance = AIProvenance(store: services.settings)
        for attachment in attachments where attachment.summary?.isEmpty == false {
            if let route = await provenance.attachmentRoute(of: attachment.id) { routes[attachment.id] = route }
        }
    }

    /// Copies the chosen PDFs and images in and reads their text. Presentation files get a plain explanation.
    public func add(_ urls: [URL], role: Attachment.Role) async {
        guard let files = services.workspace.files, !urls.isEmpty else { return }
        isImporting = true
        errorMessage = nil
        do {
            _ = try await files.attach(urls, role: role, to: transcriptID)
        } catch let error as AppError {
            errorMessage = Self.describe(error)
        } catch {
            errorMessage = String(describing: error)
        }
        isImporting = false
        await load()
        services.workspace.events.send(.attachmentsChanged(transcriptID))
    }

    /// Adds one picture as the last page of `deck` (a new deck when nil). Returns the deck, or nil with an error shown.
    func append(_ png: Data, to deck: AttachmentID?, title: String) async -> Attachment? {
        guard let files = services.workspace.files else { return nil }
        errorMessage = nil
        do {
            let saved = try await files.appendImage(png, to: deck, title: title, transcript: transcriptID)
            await load()
            services.workspace.events.send(.attachmentsChanged(transcriptID))
            return saved
        } catch let error as AppError {
            errorMessage = Self.describe(error)
        } catch {
            errorMessage = "The slide could not be saved. \(error.localizedDescription)"
        }
        return nil
    }

    /// Removes one page of an image deck (SCR-030). Returns the deck as saved, or nil.
    func removePage(_ index: Int, of deck: AttachmentID) async -> Attachment? {
        guard let files = services.workspace.files else { return nil }
        var saved: Attachment?
        do {
            saved = try await files.removePage(index, of: deck, transcript: transcriptID)
        } catch {
            errorMessage = "The slide could not be deleted. Nothing was changed. \(error.localizedDescription)"
        }
        await load()
        services.workspace.events.send(.attachmentsChanged(transcriptID))
        return saved
    }

    public func remove(_ attachment: Attachment) async {
        try? await services.workspace.files?.remove(attachment)
        await load()
        services.workspace.events.send(.attachmentsChanged(transcriptID))
    }

    public func setUsedInContext(_ attachment: Attachment, _ value: Bool) async {
        var changed = attachment
        changed.usedInContext = value
        try? await services.workspace.attachments.save(changed)
        await load()
    }

    public func setRole(_ attachment: Attachment, _ role: Attachment.Role) async {
        var changed = attachment
        changed.role = role
        try? await services.workspace.attachments.save(changed)
        await load()
        services.workspace.events.send(.attachmentsChanged(transcriptID))
    }

    /// Asks again for the file whose summary failed; `provider` is for this file only.
    public func retry(using provider: AIProviderID? = nil) async {
        guard let attachment = failedAttachment else { return }
        await summarize(attachment, using: provider)
    }

    public func summarize(_ attachment: Attachment, using provider: AIProviderID? = nil) async {
        guard let intelligence = services.workspace.intelligence, !summarizing.contains(attachment.id) else { return }
        summarizing.insert(attachment.id)
        errorMessage = nil
        failure = nil
        failedAttachment = nil
        defer { summarizing.remove(attachment.id) }
        var madeBy = AIRoute.apple
        do {
            for try await event in intelligence.summarize(attachment: attachment, providerOverride: provider) {
                if case .started(let route) = event { madeBy = route }
                if case .finished(let markdown) = event {
                    // Read again: the file may have been removed or changed while the summary was written.
                    let current = try await services.workspace.attachments.attachments(for: transcriptID)
                    guard var changed = current.first(where: { $0.id == attachment.id }) else { continue }
                    changed.summary = markdown
                    changed.summarizedAt = Date()
                    try await services.workspace.attachments.save(changed)
                    await AIProvenance(store: services.settings).summarized(attachment.id, by: madeBy)
                }
            }
        } catch {
            if error is IntelligenceError {
                failedAttachment = attachment
                failure = AIFailure.describing(
                    error, route: provider.map { AIRoute(provider: $0) }, appleCanTakeOver: appleCanTakeOver, purpose: .summaries)
            } else {
                errorMessage = NotesModel.describe(error)
            }
        }
        await load()
    }

    public func location(of attachment: Attachment) async -> URL? { await services.workspace.files?.location(of: attachment) }
    public func dismissError() {
        errorMessage = nil
        failure = nil
        failedAttachment = nil
    }

    static func describe(_ error: AppError) -> String {
        if case .other(let message) = error { return message }
        return String(describing: error)
    }
}
