import AppCore
import CoreGraphics
import DesignSystem
import Foundation

/// Produces one thumbnail: from the disk cache when it still matches the files, otherwise made now, off the main thread, in a
/// bounded line, and kept. Stateless apart from the cache and the gate it was given.
struct ThumbnailEngine: Sendable {
    let resolver: any ThumbnailResolving
    let generator: any ThumbnailGenerating
    let cache: ThumbnailDiskCache
    let gate: ConcurrencyGate

    /// Long side of the stored picture, in pixels: twice a Comfortable card.
    static let maxPixel = 512
    static let barCount = 64
    static let previewLineCount = 6
    static let previewLineLength = 96

    /// nil when the caller was cancelled (scrolled away): nothing is kept and nothing is shown.
    @concurrent
    func produce(_ transcript: Transcript, preferVideoFrame: Bool) async -> Thumbnail? {
        let generation = await cache.generation(for: transcript.id)
        let plan = await resolver.plan(for: transcript, preferVideoFrame: preferVideoFrame)
        guard !Task.isCancelled else { return nil }
        let record = await cache.load(transcript.id)
        // The media is gone: keep showing what it looked like, dimmed.
        if plan.mediaMissing, let record, record.kind.isDerivedFromMedia, let stale = Self.thumbnail(from: record, stale: true) {
            return stale
        }
        if let record, record.fingerprint == plan.fingerprint, let hit = Self.thumbnail(from: record, stale: false) { return hit }
        guard let outcome = await gate.run({ await self.generate(plan, for: transcript) }) else { return nil }
        guard let (thumbnail, made) = outcome else {
            // Could not be made (unreadable file, not ready): a glyph now, and another try next time it is asked for.
            return Thumbnail.glyph(.placeholder, Self.glyph(for: plan, transcript: transcript))
        }
        guard !Task.isCancelled else { return thumbnail }
        // Refused by the cache when the entry was removed while this was being made.
        await cache.store(made, for: transcript.id, ifGeneration: generation)
        return thumbnail
    }

    // MARK: Making

    private func generate(_ plan: ThumbnailPlan, for transcript: Transcript) async -> (Thumbnail, ThumbnailRecord)? {
        guard !Task.isCancelled else { return nil }
        let glyph = Self.glyph(for: plan, transcript: transcript)
        switch plan.input {
        case .video(let url):
            guard let image = await scoped(plan, url, { await generator.videoFrame(at: url, maxPixel: Self.maxPixel) }) else { return nil }
            return imageResult(plan, kind: .videoFrame, image: image, glyph: glyph)
        case .slidePDF, .slideImage:
            let url = Self.fileURL(of: plan)
            guard let image = await scoped(plan, url, { await generator.slide(from: plan, maxPixel: Self.maxPixel) }) else { return nil }
            return imageResult(plan, kind: plan.kind, image: image, glyph: glyph)
        case .audio(let url):
            guard let heights = await scoped(plan, url, { await generator.waveformHeights(at: url, bars: Self.barCount) }),
                !heights.isEmpty
            else { return nil }
            let segments = await resolver.segments(for: transcript)
            let slots = Self.speakerSlots(bars: heights.count, duration: transcript.duration, segments: segments, speakers: transcript.speakers)
            let bars = WaveformBars(heights: heights, speakerSlots: slots)
            let thumbnail = Thumbnail(kind: .waveform, content: .bars(bars), glyph: glyph)
            var record = ThumbnailRecord(kind: .waveform, glyph: glyph, fingerprint: plan.fingerprint)
            record.bars = heights.map { UInt8((min(1, max(0, $0)) * 255).rounded()) }
            record.slots = slots.map { UInt8(clamping: $0) }
            return (thumbnail, record)
        case .text, .glyph:
            let segments = await resolver.segments(for: transcript)
            let lines = Self.previewLines(from: segments)
            if lines.isEmpty {
                let kind = Self.glyphKind(for: transcript.source)
                var record = ThumbnailRecord(kind: kind, glyph: glyph, fingerprint: plan.fingerprint)
                record.title = transcript.title
                return (Thumbnail.glyph(kind, glyph), record)
            }
            var record = ThumbnailRecord(kind: .textPreview, glyph: glyph, fingerprint: plan.fingerprint)
            record.title = transcript.title
            record.lines = lines
            return (Thumbnail(kind: .textPreview, content: .text(title: transcript.title, lines: lines), glyph: glyph), record)
        }
    }

    private func imageResult(_ plan: ThumbnailPlan, kind: ThumbnailKind, image: CGImage, glyph: ThumbnailGlyph) -> (Thumbnail, ThumbnailRecord)? {
        guard let data = ThumbnailImageCoding.jpeg(image) else { return nil }
        var record = ThumbnailRecord(kind: kind, glyph: glyph, fingerprint: plan.fingerprint, slideCount: plan.slideCount)
        record.jpeg = data
        return (Thumbnail(kind: kind, content: .image(image), glyph: glyph, slideCount: plan.slideCount), record)
    }

    /// Runs `work` with the access a bookmarked file outside the library needs.
    private func scoped<T: Sendable>(_ plan: ThumbnailPlan, _ url: URL, _ work: () async -> T) async -> T {
        let started = plan.needsSecurityScope && url.startAccessingSecurityScopedResource()
        defer { if started { url.stopAccessingSecurityScopedResource() } }
        return await work()
    }

    private static func fileURL(of plan: ThumbnailPlan) -> URL {
        switch plan.input {
        case .slidePDF(let url), .slideImage(let url), .video(let url), .audio(let url): url
        case .text, .glyph: URL(fileURLWithPath: "/")
        }
    }

    // MARK: Reading what was kept

    static func thumbnail(from record: ThumbnailRecord, stale: Bool) -> Thumbnail? {
        switch record.kind {
        case .videoFrame, .firstSlide, .capturedSlide:
            guard let data = record.jpeg, let image = ThumbnailImageCoding.image(from: data) else { return nil }
            return Thumbnail(kind: record.kind, content: .image(image), glyph: record.glyph, slideCount: record.slideCount, isStale: stale)
        case .waveform:
            guard let bytes = record.bars, !bytes.isEmpty else { return nil }
            let heights = bytes.map { Float($0) / 255 }
            let slots = (record.slots ?? []).map { Int($0) }
            return Thumbnail(kind: .waveform, content: .bars(WaveformBars(heights: heights, speakerSlots: slots)), glyph: record.glyph, isStale: stale)
        case .textPreview:
            guard let lines = record.lines else { return nil }
            return Thumbnail(kind: .textPreview, content: .text(title: record.title ?? "", lines: lines), glyph: record.glyph, isStale: stale)
        case .liveCaptions, .dictation, .folder, .placeholder:
            return Thumbnail(kind: record.kind, content: .glyph, glyph: record.glyph, isStale: stale)
        }
    }

    // MARK: Pure helpers (tested)

    static func glyphKind(for source: TranscriptSource) -> ThumbnailKind {
        switch source {
        case .liveCaptions: .liveCaptions
        case .dictation: .dictation
        case .file, .meeting: .placeholder
        }
    }

    static func glyph(for plan: ThumbnailPlan, transcript: Transcript) -> ThumbnailGlyph {
        switch plan.input {
        case .video: return .video
        case .audio: return .audio
        case .slidePDF, .slideImage: return .document
        case .text, .glyph:
            switch transcript.source {
            case .liveCaptions: return .captions
            case .dictation: return .dictation
            case .file, .meeting: return .document
            }
        }
    }

    /// The first few lines of what was said, for a card that has no picture.
    static func previewLines(from segments: [Segment]) -> [String] {
        var lines: [String] = []
        for segment in segments.sorted(by: { $0.start < $1.start }) where !segment.isIgnored {
            let text = segment.text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }
            lines.append(text.count > previewLineLength ? String(text.prefix(previewLineLength)) + "…" : text)
            if lines.count == previewLineCount { break }
        }
        return lines
    }

    /// Which speaker colour slot each bar gets: the speaker talking in the middle of its slice, 0 when none is known.
    static func speakerSlots(bars: Int, duration: TimeInterval, segments: [Segment], speakers: [Speaker]) -> [Int] {
        guard bars > 0, duration > 0, !segments.isEmpty, !speakers.isEmpty else { return [Int](repeating: 0, count: bars) }
        var slotByID: [SpeakerID: Int] = [:]
        for (index, speaker) in speakers.enumerated() { slotByID[speaker.id] = SpeakerPalette.slot(forHex: speaker.colorHex, fallback: index) }
        let sorted = segments.filter { !$0.isIgnored }.sorted { $0.start < $1.start }
        return (0..<bars).map { index in
            let time = (Double(index) + 0.5) / Double(bars) * duration
            // Segments are in order: the last one that starts before `time` is the only one that can contain it.
            var low = 0
            var high = sorted.count
            while low < high {
                let middle = (low + high) / 2
                if sorted[middle].start <= time { low = middle + 1 } else { high = middle }
            }
            guard low > 0, sorted[low - 1].end >= time, let id = sorted[low - 1].speakerID else { return 0 }
            return slotByID[id] ?? 0
        }
    }
}
