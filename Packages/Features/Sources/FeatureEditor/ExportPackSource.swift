import AppCore
import Export
import FeatureSupport
import FeatureWorkspace
import Foundation

/// Gathers what an export can contain for some transcripts, from the repositories and the files on this Mac. Nothing is sent
/// anywhere. Decks are classified here: "Captured automatically" is captured; every other live deck is added.
@MainActor
public enum ExportPackSource {
    public static func load(_ ids: [TranscriptID], services: AppServices) async -> [PackMeeting] {
        var out: [PackMeeting] = []
        for id in ids {
            guard let transcript = try? await services.transcripts.transcript(id) else { continue }
            let segments = (try? await services.transcripts.segments(for: id)) ?? []
            let document = TranscriptDocument(transcript: transcript, segments: segments)
            out.append(await meeting(document, services: services))
        }
        return out
    }

    /// For the editor, which already holds the transcript and its segments (edits included).
    public static func meeting(_ document: TranscriptDocument, services: AppServices) async -> PackMeeting {
        let id = document.transcript.id
        let workspace = services.workspace
        let provenance = AIProvenance(store: services.settings)

        let notes = try? await workspace.notes.notes(for: id)
        var summaryBy: String?
        if notes?.summarizedAt != nil, let route = await provenance.summaryRoute(of: id) { summaryBy = IntelligenceCopy.routeName(route) }

        let messages = (try? await workspace.chat.messages(for: id)) ?? []
        let routes = await provenance.chatRoutes(of: id)
        let notesByMessage = await workspace.chatPictures?.notes(for: id) ?? [:]
        var chat: [PackChatMessage] = []
        for message in messages {
            var by: String?
            if message.role == .assistant, let route = routes[message.id.description] { by = IntelligenceCopy.routeName(route) }
            var picture: PackPicture?
            if let note = notesByMessage[message.id], let url = await workspace.chatPictures?.url(of: message.id, in: id) {
                picture = PackPicture(url: url, label: note.label, fileExtension: url.pathExtension)
            }
            chat.append(PackChatMessage(message: message, answeredBy: by, picture: picture))
        }

        var decks: [PackDeck] = []
        let attachments = ((try? await workspace.attachments.attachments(for: id)) ?? []).filter { $0.deletedAt == nil }
        for attachment in attachments {
            guard let location = await workspace.files?.location(of: attachment) else { continue }
            var times: [Int: TimeInterval] = [:]
            for link in (try? await workspace.attachments.links(for: attachment.id)) ?? [] where link.attachmentID == attachment.id {
                times[link.page] = min(times[link.page] ?? link.time, link.time)
            }
            let origin: PackSlideOrigin = attachment.title == AutoSlideCapture.deckTitle ? .captured : .added
            decks.append(
                PackDeck(
                    id: attachment.id, origin: origin, title: attachment.title, kind: attachment.kind, location: location,
                    pageCount: attachment.pageCount, times: times, createdAt: attachment.createdAt))
        }
        return PackMeeting(
            document: document, date: document.transcript.createdAt, notes: notes?.markdown, notesUpdatedAt: notes?.updatedAt,
            summaryBy: summaryBy, chat: chat, decks: decks)
    }
}
