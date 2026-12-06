import AppCore
import Foundation

public enum VideoAttachmentError: Error, Equatable, Sendable {
    case nothingToAttach
    case failed(String)
}

/// Joins a meeting's video to its audio and makes it what the transcript plays: at the end of finalization, and for
/// recordings made before video was attached (decision 13).
public enum VideoAttachment {
    /// The window video with the meeting audio in it, as the meeting's video track (so deleting the meeting removes it).
    /// Returns nil when there is no video, or it could not be combined.
    static func movie(
        _ meeting: inout Meeting, directory: URL, audioTracks: [RecordingTrack], meetings: any MeetingRepository,
        warnings: inout [FinalizationWarning]
    ) async -> RecordingTrack? {
        let fm = FileManager.default
        guard var recording = meeting.recording, let first = recording.tracks.first(where: { $0.role == .video }) else { return nil }
        let name = (first.relativePath as NSString).lastPathComponent
        if name == VideoMuxer.outputName { return first }  // an earlier pass already combined it
        let manifest = try? RecordingManifest.read(from: directory)
        let pieces = recording.tracks.filter { $0.role == .video }.compactMap { track -> VideoMuxer.Piece? in
            let file = (track.relativePath as NSString).lastPathComponent
            let url = directory.appendingPathComponent(file)
            guard fm.fileExists(atPath: url.path) else { return nil }
            let segment = manifest?.videoSegments?.first { $0.file == file }
            let fallback = file == MeetingRecorder.videoFile ? manifest?.videoStartOffset : nil
            return VideoMuxer.Piece(video: url, offset: segment?.offset ?? fallback ?? 0)
        }
        guard !pieces.isEmpty else { return nil }
        let audio = [RecordingTrack.Role.mix, .remote, .mic].lazy
            .compactMap { role in audioTracks.first { $0.role == role } }
            .map { directory.appendingPathComponent(($0.relativePath as NSString).lastPathComponent) }
            .first { fm.fileExists(atPath: $0.path) }
        guard let audio else {
            warnings.append(.videoNotAttached(reason: "there is no audio to join it to; its file is kept"))
            return nil
        }
        let joined: [URL]
        do {
            joined = try await VideoMuxer.combine(
                pieces: pieces, audio: audio, to: directory.appendingPathComponent(VideoMuxer.outputName))
        } catch {
            AppLog.logger("meetings.video").error("could not combine video: \(String(describing: error), privacy: .public)")
            warnings.append(.videoNotAttached(reason: String(describing: error)))
            return nil
        }
        if joined.count < pieces.count {
            warnings.append(.videoNotAttached(reason: "part of the video could not be read; its file is kept"))
        }
        let joinedNames = Set(joined.map(\.lastPathComponent))
        let prefix = (first.relativePath as NSString).deletingLastPathComponent
        let combined = RecordingTrack(
            role: .video, relativePath: prefix.isEmpty ? VideoMuxer.outputName : prefix + "/" + VideoMuxer.outputName)
        // A piece that could not be joined stays listed, after the movie, so deleting the meeting removes it too.
        let unjoined = recording.tracks.filter {
            $0.role == .video && !joinedNames.contains(($0.relativePath as NSString).lastPathComponent)
        }
        recording.tracks.removeAll { $0.role == .video }
        recording.tracks.append(combined)
        recording.tracks += unjoined
        meeting.recording = recording
        do { try await meetings.save(meeting) } catch { return nil }
        // Recovery reads the manifest: it has to name the files that exist.
        if var manifest {
            let kept = manifest.tracks.filter {
                $0.role == .video && !joinedNames.contains(($0.relativePath as NSString).lastPathComponent)
            }
            manifest.tracks.removeAll { $0.role == .video }
            manifest.tracks.append(RecordingTrack(role: .video, relativePath: VideoMuxer.outputName))
            manifest.tracks += kept
            try? manifest.write(to: directory)
        }
        // Only after the meeting points at the combined movie.
        for url in joined { try? fm.removeItem(at: url) }
        return combined
    }

    /// Attaches the video of an older meeting to its transcript. Where no start time was saved the video is laid at the
    /// start of the audio, so the two may be a little out of step.
    public static func attachSaved(
        meetingID: MeetingID, recordingsRoot: URL, meetings: any MeetingRepository, transcripts: any TranscriptRepository,
        media: any MediaRepository
    ) async throws {
        guard var meeting = try await meetings.meetings().first(where: { $0.id == meetingID }), let recording = meeting.recording,
            let video = recording.tracks.first(where: { $0.role == .video }), let transcriptID = meeting.transcriptID,
            var transcript = try await transcripts.transcript(transcriptID)
        else { throw VideoAttachmentError.nothingToAttach }
        let directory = recordingsRoot.appendingPathComponent(video.relativePath).deletingLastPathComponent()
        var warnings: [FinalizationWarning] = []
        guard
            let track = await movie(
                &meeting, directory: directory, audioTracks: recording.tracks, meetings: meetings, warnings: &warnings)
        else {
            let reasons: [String] = warnings.compactMap { if case .videoNotAttached(let reason) = $0 { reason } else { nil } }
            throw VideoAttachmentError.failed(reasons.first ?? "the video file is missing")
        }
        let asset = MediaAsset(
            kind: .video, libraryRelativePath: track.relativePath, duration: recording.duration, isOwnedByLibrary: true)
        try await media.save(asset)
        transcript.mediaAssetID = asset.id
        transcript.modifiedAt = Date()
        try await transcripts.save(transcript)
    }
}
