import AppCore
import DesignSystem
import Foundation

/// Finds the files a transcript's thumbnail is made from: its slides, its video or its audio, in the order the Settings choice
/// gives, and a fingerprint of them. Reads the library only; nothing is opened for writing.
public struct ServicesThumbnailResolver: ThumbnailResolving {
    private let services: AppServices

    public init(services: AppServices) { self.services = services }

    public func segments(for transcript: Transcript) async -> [Segment] {
        (try? await services.transcripts.segments(for: transcript.id)) ?? []
    }

    public func plan(for transcript: Transcript, preferVideoFrame: Bool) async -> ThumbnailPlan {
        let roots = await services.mediaRoots()
        let slides = await slidePlan(for: transcript)
        let media = await mediaPlans(for: transcript, roots: roots)
        let chosen: ThumbnailPlan?
        if preferVideoFrame {
            chosen = media.video ?? slides ?? media.audio
        } else {
            chosen = slides ?? media.video ?? media.audio
        }
        if var chosen {
            chosen.fingerprint += "|video:\(preferVideoFrame)"
            return chosen
        }
        let modified = Int(transcript.modifiedAt.timeIntervalSince1970 * 1000)
        return ThumbnailPlan(
            kind: .textPreview, input: .text, fingerprint: "text|\(modified)|\(ThumbnailHash.of(transcript.title))|\(transcript.source.rawValue)",
            mediaMissing: media.missing)
    }

    // MARK: Slides

    private func slidePlan(for transcript: Transcript) async -> ThumbnailPlan? {
        guard let files = services.workspace.files,
            let decks = try? await services.workspace.attachments.attachments(for: transcript.id)
        else { return nil }
        // A deck the user added comes before the automatic captures.
        let ordered = decks.filter { $0.role == .slides }.sorted { lhs, rhs in
            let lhsAuto = lhs.title == SlideDeckNames.automatic
            let rhsAuto = rhs.title == SlideDeckNames.automatic
            return lhsAuto == rhsAuto ? lhs.createdAt < rhs.createdAt : !lhsAuto
        }
        for deck in ordered {
            let location = await files.location(of: deck)
            let kind: ThumbnailKind = deck.title == SlideDeckNames.automatic ? .capturedSlide : .firstSlide
            let input: ThumbnailPlan.Input
            let file: URL
            if deck.kind == .pdf {
                file = location
                input = .slidePDF(location)
            } else {
                guard let first = Self.firstImage(in: location) else { continue }
                file = first
                input = .slideImage(first)
            }
            guard let stat = Self.stat(file) else { continue }
            return ThumbnailPlan(
                kind: kind, input: input, fingerprint: "slides|\(deck.id)|\(deck.pageCount)|\(stat)", slideCount: deck.pageCount)
        }
        return nil
    }

    static func firstImage(in folder: URL) -> URL? {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let images: Set<String> = ["png", "jpg", "jpeg", "heic", "tiff", "gif"]
        return urls.filter { images.contains($0.pathExtension.lowercased()) }.min { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: Media

    private struct MediaPlans {
        var video: ThumbnailPlan?
        var audio: ThumbnailPlan?
        var missing = false
    }

    private func mediaPlans(for transcript: Transcript, roots: [URL]) async -> MediaPlans {
        var plans = MediaPlans()
        if let assetID = transcript.mediaAssetID, let repository = services.media {
            if let asset = try? await repository.asset(assetID), asset.deletedAt == nil {
                let located = Self.locate(asset, roots: roots)
                if let located, let stat = Self.stat(located.url, scoped: located.scoped) {
                    let fingerprint = "asset|\(assetID)|\(stat)"
                    if asset.kind == .video {
                        plans.video = ThumbnailPlan(
                            kind: .videoFrame, input: .video(located.url), fingerprint: fingerprint, needsSecurityScope: located.scoped)
                    } else {
                        plans.audio = ThumbnailPlan(
                            kind: .waveform, input: .audio(located.url), fingerprint: fingerprint, needsSecurityScope: located.scoped)
                    }
                } else {
                    plans.missing = true
                }
            } else {
                plans.missing = true
            }
        }
        if let meeting = await meeting(for: transcript), let tracks = meeting.recording?.tracks, !tracks.isEmpty {
            var found = false
            if let track = tracks.first(where: { $0.role == .video }), let url = MediaFiles.resolve(track.relativePath, roots: roots),
                let stat = Self.stat(url)
            {
                plans.video = plans.video ?? ThumbnailPlan(kind: .videoFrame, input: .video(url), fingerprint: "meeting|\(track.relativePath)|\(stat)")
                found = true
            }
            let audioTrack = tracks.first { $0.role == .mix } ?? tracks.first { $0.role != .video }
            if let track = audioTrack, let url = MediaFiles.resolve(track.relativePath, roots: roots), let stat = Self.stat(url) {
                plans.audio = plans.audio ?? ThumbnailPlan(kind: .waveform, input: .audio(url), fingerprint: "meeting|\(track.relativePath)|\(stat)")
                found = true
            }
            if !found, plans.video == nil, plans.audio == nil { plans.missing = true }
        }
        if plans.video != nil || plans.audio != nil { plans.missing = false }
        return plans
    }

    private func meeting(for transcript: Transcript) async -> Meeting? {
        guard transcript.source == .meeting || transcript.meetingID != nil,
            let all = try? await services.meetings.meetings()
        else { return nil }
        return all.first { $0.id == transcript.meetingID || $0.transcriptID == transcript.id }
    }

    private static func locate(_ asset: MediaAsset, roots: [URL]) -> (url: URL, scoped: Bool)? {
        if asset.isOwnedByLibrary {
            guard let path = asset.libraryRelativePath, let url = MediaFiles.resolve(path, roots: roots) else { return nil }
            return (url, false)
        }
        guard let bookmark = asset.bookmark else { return nil }
        var stale = false
        guard
            let url = try? URL(
                resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale),
            FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
        else { return nil }
        return (url, true)
    }

    /// Modified time (milliseconds) and size: what changes when a file is replaced or edited.
    static func stat(_ url: URL, scoped: Bool = false) -> String? {
        let started = scoped && url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        var fresh = url
        fresh.removeAllCachedResourceValues()
        guard let values = try? fresh.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
            let modified = values.contentModificationDate
        else { return nil }
        return "\(Int(modified.timeIntervalSince1970 * 1000))-\(values.fileSize ?? 0)"
    }
}
