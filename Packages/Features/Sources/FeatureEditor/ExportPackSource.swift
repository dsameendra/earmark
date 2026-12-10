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
        let media = await mediaStatus(for: document.transcript, services: services)
        return PackMeeting(
            document: document, date: document.transcript.createdAt, notes: notes?.markdown, notesUpdatedAt: notes?.updatedAt,
            summaryBy: summaryBy, chat: chat, decks: decks, media: media)
    }

    // MARK: Recording

    /// The recording of a transcript: its media asset (an import or a recorded session), or the tracks of its meeting. Video wins
    /// over audio. A linked file that cannot be opened is `.missing` (Relink), a transcript that never had media is `.none`.
    static func mediaStatus(for transcript: Transcript, services: AppServices) async -> PackMediaStatus {
        let roots = await services.mediaRoots()
        var video: PackMedia?
        var audio: PackMedia?
        var linked = false
        if let assetID = transcript.mediaAssetID, let repository = services.media {
            linked = true
            if let asset = try? await repository.asset(assetID), asset.deletedAt == nil, let found = locate(asset, roots: roots) {
                if asset.kind == .video { video = found } else { audio = found }
            }
        }
        if transcript.source == .meeting || transcript.meetingID != nil, let all = try? await services.meetings.meetings(),
            let meeting = all.first(where: { $0.id == transcript.meetingID || $0.transcriptID == transcript.id }),
            let tracks = meeting.recording?.tracks, !tracks.isEmpty
        {
            linked = true
            if video == nil, let track = tracks.first(where: { $0.role == .video }),
                let url = MediaFiles.resolve(track.relativePath, roots: roots)
            {
                video = PackMedia(kind: .video, url: url, bytes: fileSize(url))
            }
            if audio == nil, let track = tracks.first(where: { $0.role == .mix }) ?? tracks.first(where: { $0.role != .video }),
                let url = MediaFiles.resolve(track.relativePath, roots: roots)
            {
                audio = PackMedia(kind: .audio, url: url, bytes: fileSize(url))
            }
        }
        if let video { return .file(video) }
        if let audio { return .file(audio) }
        return linked ? .missing : .none
    }

    private static func locate(_ asset: MediaAsset, roots: [URL]) -> PackMedia? {
        let kind: PackMedia.Kind = asset.kind == .video ? .video : .audio
        if asset.isOwnedByLibrary || asset.bookmark == nil {
            guard let path = asset.libraryRelativePath, let url = MediaFiles.resolve(path, roots: roots) else { return nil }
            return PackMedia(kind: kind, url: url, bytes: fileSize(url))
        }
        guard let bookmark = asset.bookmark else { return nil }
        var stale = false
        guard
            let url = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
        else { return nil }
        // Access is held only while measuring; the export starts it again around the copy.
        let started = url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        guard FileManager.default.isReadableFile(atPath: url.path(percentEncoded: false)) else { return nil }
        return PackMedia(kind: kind, url: url, bytes: fileSize(url), needsSecurityScope: true)
    }

    private static func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }
}
