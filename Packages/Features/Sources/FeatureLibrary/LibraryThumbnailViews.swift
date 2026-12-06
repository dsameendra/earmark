import AppCore
import DesignSystem
import FeatureSupport
import SwiftUI

/// The picture a thumbnail shows, drawn from its data so light, dark and Increase Contrast need no separate files.
struct ThumbnailArt: View {
    let thumbnail: Thumbnail
    /// A small tile (list row, folder collage): no real text, thinner details.
    var isSmall = false

    var body: some View {
        switch thumbnail.content {
        case .image(let image):
            ImageArt(image: image, fits: thumbnail.kind != .videoFrame)
        case .bars(let bars):
            WaveformArt(bars: bars, isSmall: isSmall)
        case .text(let title, let lines):
            TextArt(title: title, lines: lines, isSmall: isSmall)
        case .glyph:
            GlyphArt(glyph: thumbnail.glyph, kind: thumbnail.kind, isSmall: isSmall)
        }
    }
}

private struct ImageArt: View {
    let image: CGImage
    let fits: Bool

    var body: some View {
        ZStack {
            if fits { DSColor.insetBackground }
            Image(decorative: image, scale: 1)
                .resizable()
                .aspectRatio(contentMode: fits ? .fit : .fill)
        }
        .clipped()
    }
}

private struct WaveformArt: View {
    let bars: WaveformBars
    let isSmall: Bool

    var body: some View {
        Canvas { context, size in
            let count = bars.heights.count
            guard count > 0 else { return }
            let pitch = size.width / CGFloat(count)
            let width = max(1, pitch * 0.58)
            for index in 0..<count {
                let height = max(size.height * 0.06, CGFloat(bars.heights[index]) * size.height * 0.86)
                let slot = index < bars.speakerSlots.count ? bars.speakerSlots[index] : 0
                let rect = CGRect(x: CGFloat(index) * pitch + (pitch - width) / 2, y: (size.height - height) / 2, width: width, height: height)
                context.fill(Path(roundedRect: rect, cornerRadius: width / 2), with: .color(SpeakerPalette.color(forSlot: slot)))
            }
        }
        .padding(.horizontal, isSmall ? DSSpacing.xxs : DSSpacing.md)
        .padding(.vertical, isSmall ? DSSpacing.xxs : DSSpacing.lg)
        .background(DSColor.insetBackground)
    }
}

private struct TextArt: View {
    let title: String
    let lines: [String]
    let isSmall: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: isSmall ? 2 : DSSpacing.sm) {
            if isSmall {
                RoundedRectangle(cornerRadius: 1).fill(DSColor.primaryText.opacity(0.7)).frame(width: 26, height: 3)
            } else {
                Text(title).font(DSTypography.title).foregroundStyle(DSColor.primaryText).lineLimit(1).minimumScaleFactor(0.6)
                    .padding(.bottom, DSSpacing.xs)
            }
            ForEach(Array(lines.prefix(isSmall ? 4 : 5).enumerated()), id: \.offset) { _, line in
                GeometryReader { proxy in
                    // The width follows the line's own length, so each page looks like its own text.
                    let fraction = min(1, max(0.35, Double(line.count) / 70))
                    RoundedRectangle(cornerRadius: 2).fill(DSColor.secondaryText.opacity(0.35))
                        .frame(width: proxy.size.width * fraction)
                }
                .frame(height: isSmall ? 2 : 5)
            }
            Spacer(minLength: 0)
        }
        .padding(isSmall ? DSSpacing.xs : DSSpacing.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DSColor.contentBackground)
    }
}

private struct GlyphArt: View {
    let glyph: ThumbnailGlyph
    let kind: ThumbnailKind
    let isSmall: Bool

    private var warm: Bool { kind == .liveCaptions || kind == .dictation }

    @ViewBuilder private var symbol: some View {
        switch glyph {
        case .video: DSIcon(.video).dsSymbolStyle(.monochrome)
        case .audio: DSIcon(.waveform).dsSymbolStyle(.monochrome)
        case .captions: DSIcon(.liveCaptions).dsSymbolStyle(.monochrome)
        case .dictation: DSIcon(.dictation).dsSymbolStyle(.monochrome)
        case .folder: DSIcon(.folder).dsSymbolStyle(.monochrome)
        case .document: Image(systemName: "doc")  // stock-chrome: file glyph, no custom symbol
        }
    }

    var body: some View {
        VStack(spacing: DSSpacing.sm) {
            symbol
                .foregroundStyle(warm ? DSColor.accent : DSColor.tertiaryText)
                .font(isSmall ? DSTypography.caption : DSTypography.title)
                .padding(isSmall ? 0 : DSSpacing.md)
                .background(warm && !isSmall ? AnyShapeStyle(DSColor.contentBackground) : AnyShapeStyle(.clear), in: Circle())
            if warm && !isSmall {
                Capsule().fill(DSColor.accent.opacity(0.3)).frame(width: 64, height: 4)
                Capsule().fill(DSColor.accent.opacity(0.3)).frame(width: 44, height: 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(warm ? DSColor.accentTint : DSColor.insetBackground)
    }
}

/// A quiet fill with a slow highlight; still under Reduce Motion and Increase Contrast.
struct ThumbnailPlaceholder: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var sweep = false

    var body: some View {
        let still = reduceMotion || contrast == .increased
        GeometryReader { proxy in
            ZStack {
                DSColor.insetBackground
                if !still {
                    LinearGradient(
                        colors: [.clear, DSColor.primaryText.opacity(0.08), .clear], startPoint: .leading, endPoint: .trailing
                    )
                    .frame(width: proxy.size.width * 0.5)
                    .offset(x: sweep ? proxy.size.width : -proxy.size.width)
                    .animation(.linear(duration: 1.6).repeatForever(autoreverses: false), value: sweep)
                }
            }
            .clipped()
        }
        .onAppear { sweep = true }
        .accessibilityHidden(true)
    }
}

/// The thumbnail of one transcript: reads memory at once, otherwise shows the placeholder and asks the model, which makes it off
/// the main thread. Leaving the screen cancels the request. Hidden from VoiceOver: the card's label names its kind.
struct LibraryThumbnail: View {
    enum Size { case card, row, tile }

    let item: Transcript
    let model: LibraryModel
    var size: Size = .card
    @State private var thumbnail: Thumbnail?

    init(item: Transcript, model: LibraryModel, size: Size = .card) {
        self.item = item
        self.model = model
        self.size = size
        _thumbnail = State(initialValue: model.cachedThumbnail(for: item))
    }

    private var shown: Thumbnail? {
        model.showsThumbnails ? thumbnail : Thumbnail.glyph(.placeholder, model.glyph(for: item))
    }

    private var isMissing: Bool { model.mediaStates[item.id] == .missing || thumbnail?.isStale == true }

    var body: some View {
        // The frame comes from an empty shape, so the art inside can never change the card's size.
        Color.clear
            .overlay {
                ZStack {
                    ThumbnailPlaceholder().opacity(shown == nil ? 1 : 0)
                    if let shown {
                        ThumbnailArt(thumbnail: shown, isSmall: size != .card)
                            .opacity(isMissing ? 0.45 : 1)
                            .transition(.opacity)
                    }
                }
            }
        .clipShape(RoundedRectangle(cornerRadius: size == .card ? DSRadius.medium : DSRadius.small, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: size == .card ? DSRadius.medium : DSRadius.small, style: .continuous).strokeBorder(DSColor.hairline))
        .overlay(alignment: .bottomLeading) { chip }
        .dsAnimation(.glide, value: shown != nil)
        .task(id: model.thumbnailTaskID(for: item)) {
            guard model.showsThumbnails else { return }
            let made = await model.loadThumbnail(for: item)
            guard !Task.isCancelled, let made else { return }
            thumbnail = made
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private var chip: some View {
        if size == .card, let thumbnail = shown, let text = Self.chipText(thumbnail) {
            Text(text)
                .font(DSTypography.badge).foregroundStyle(DSColor.onAccent)
                .padding(.horizontal, DSSpacing.sm).padding(.vertical, DSSpacing.xxs)
                .background(DSColor.primaryText.opacity(0.78), in: Capsule())
                .padding(DSSpacing.sm)
        }
    }

    static func chipText(_ thumbnail: Thumbnail) -> String? {
        guard let count = thumbnail.slideCount, count > 0 else { return nil }
        return thumbnail.kind == .capturedSlide ? "Captured \(count)" : "1 / \(count)"
    }
}
