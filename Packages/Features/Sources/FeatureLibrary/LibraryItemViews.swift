import AppCore
import DesignSystem
import FeatureSupport
import SwiftUI

private func durationText(_ seconds: TimeInterval) -> String {
    Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
}

/// Compact metadata shared by row and card: source icon, languages, speakers, tags, missing-media and retention badges.
private struct ItemBadges: View {
    let item: Transcript
    let model: LibraryModel
    /// The grid card shows only what is not already in its text lines or on the picture (no speaker count, tags or days left).
    var forCard = false

    var body: some View {
        HStack(spacing: DSSpacing.xs) {
            ForEach(item.languages.sorted(), id: \.self) { LanguageBadge($0) }
            if !forCard, !item.speakers.isEmpty {
                Label("\(item.speakers.count)", symbol: .speaker).font(DSTypography.caption)
                    .foregroundStyle(DSColor.secondaryText)
                    .accessibilityLabel("\(item.speakers.count) speakers")
            }
            if !forCard { ForEach(item.tags.prefix(3), id: \.self) { StatusPill(LocalizedStringKey($0), systemImage: "tag") } }
            if model.inProgressIDs.contains(item.id) {
                StatusPill("Transcribing", symbol: .waveform, tone: .info)
            }
            if model.mediaStates[item.id] == .missing {
                StatusPill("Media missing", systemImage: "exclamationmark.triangle", tone: .warning)
            }
            if !forCard, let days = model.daysRemaining(for: item) {
                StatusPill("\(days) days left", systemImage: "clock", tone: days <= 3 ? .warning : .neutral)
            }
        }
    }
}

/// The one layout rule for a grid card, so every tile in a row has the same height whatever it holds: the picture is 16:9 of the
/// card width, the title is one line, and the text block always has the same number of line slots. A search snippet takes the
/// place of the date and source lines; the badge row is reserved even when empty (Comfortable only).
enum LibraryTileLayout {
    /// Lines of secondary text under the title: date and source (Comfortable) or one (Compact). A snippet fills the same slots.
    static func detailLineSlots(compact: Bool) -> Int { compact ? 1 : 2 }
    /// Whether the badge row is part of the tile even when it has nothing to show.
    static func reservesBadgeRow(compact: Bool) -> Bool { !compact }
    /// Height of the reserved badge row.
    static let badgeRowHeight: CGFloat = 22
    /// The number of text lines a tile always has, title included.
    static func textLineSlots(compact: Bool) -> Int { 1 + detailLineSlots(compact: compact) }
}

private func sourceSymbol(_ source: TranscriptSource) -> DSSymbol {
    switch source {
    case .file: .library
    case .meeting: .meetings
    case .liveCaptions: .liveCaptions
    case .dictation: .dictation
    }
}

private func sourceName(_ source: TranscriptSource) -> String {
    switch source {
    case .file: "File"
    case .meeting: "Meeting"
    case .liveCaptions: "Live captions"
    case .dictation: "Dictation"
    }
}

/// List row.
struct LibraryRow: View {
    @Environment(\.shellLayout) private var layout
    let item: Transcript
    let model: LibraryModel

    var body: some View {
        HStack(spacing: DSSpacing.md) {
            LibraryThumbnail(item: item, model: model, size: .row)
                .frame(width: 64, height: 40)
                .accessibilityIdentifier("library.thumbnail.\(item.id)")
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Text(item.title).lineLimit(1).foregroundStyle(DSColor.primaryText)
                if let hit = model.snippets[item.id] {
                    Text("\(durationText(hit.time))  \(hit.snippet)")
                        .font(DSTypography.caption)
                        .foregroundStyle(DSColor.secondaryText)
                        .lineLimit(2)
                } else {
                    Text(sourceName(item.source)).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                }
                HStack(spacing: DSSpacing.xs) {
                    if model.mediaStates[item.id] == .missing {
                        Label("Media missing", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(DSColor.warning)
                    }
                    ForEach(item.tags.prefix(2), id: \.self) { Text($0).foregroundStyle(DSColor.secondaryText) }
                }
                .font(DSTypography.caption)
            }
            Spacer(minLength: DSSpacing.sm)
            Text(item.createdAt, format: .dateTime.month(.abbreviated).day())
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).frame(width: 70, alignment: .leading)
            Text(durationText(item.duration)).font(DSTypography.timestamp).foregroundStyle(DSColor.secondaryText)
                .frame(width: 64, alignment: .trailing)
            if !layout.droppedLibraryColumns.contains("Language") {
                Text(item.languages.sorted().map { $0.rawValue.uppercased() }.joined(separator: " · "))
                    .font(DSTypography.badge).foregroundStyle(DSColor.secondaryText).lineLimit(1).frame(width: 80)
            }
            if !layout.droppedLibraryColumns.contains("Speakers") {
                HStack(spacing: 3) {
                    ForEach(Array(item.speakers.prefix(3).enumerated()), id: \.element.id) { index, speaker in
                        Circle().fill(SpeakerPalette.color(forSlot: SpeakerPalette.slot(forHex: speaker.colorHex, fallback: index))).frame(width: 8, height: 8)
                    }
                    if item.speakers.isEmpty {
                        Text("None").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    } else {
                        Text("\(item.speakers.count)").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    }
                }.frame(width: 80, alignment: .leading)
                    .accessibilityLabel("\(item.speakers.count) speakers")
            }
            if let days = model.daysRemaining(for: item) {
                Text("\(days) days left").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                Button("Restore") { Task { await model.restore([item.id]) } }.buttonStyle(.borderless)
            }
        }
        .padding(.vertical, DSSpacing.xxs)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var accessibilityText: String {
        var parts = [item.title, sourceName(item.source), durationText(item.duration)]
        parts.insert(model.thumbnailKindName(for: item), at: 1)
        if let hit = model.snippets[item.id] { parts.append("match: \(hit.snippet)") }
        if model.mediaStates[item.id] == .missing { parts.append("media missing") }
        if let days = model.daysRemaining(for: item) { parts.append("\(days) days left") }
        return parts.joined(separator: ", ")
    }
}

/// Grid card: the thumbnail, then the title and details. Compact drops to two lines.
struct LibraryCard: View {
    let item: Transcript
    let model: LibraryModel
    let isSelected: Bool

    private var isCompact: Bool { model.density == .compact }

    private var detailLine: String {
        let when = item.createdAt.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        let day = item.createdAt.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
        return isCompact ? "\(day) · \(durationText(item.duration))" : "\(when) · \(durationText(item.duration))"
    }

    private var sourceLine: String {
        let count = item.speakers.count
        guard count > 0 else { return sourceName(item.source) }
        return "\(sourceName(item.source)) · \(count) \(count == 1 ? "speaker" : "speakers")"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            LibraryThumbnail(item: item, model: model, size: .card)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay(alignment: .bottom) { deletedBar }
                .accessibilityIdentifier("library.thumbnail.\(item.id)")
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Text(item.title).font(DSTypography.headline).lineLimit(1)
                if let hit = model.snippets[item.id] {
                    Text(hit.snippet).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                        .lineLimit(LibraryTileLayout.detailLineSlots(compact: isCompact), reservesSpace: true)
                } else {
                    Text(detailLine).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).lineLimit(1)
                    if !isCompact { Text(sourceLine).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).lineLimit(1) }
                }
            }
            .padding(.horizontal, DSSpacing.xs)
            if LibraryTileLayout.reservesBadgeRow(compact: isCompact) {
                ItemBadges(item: item, model: model, forCard: true)
                    .padding(.horizontal, DSSpacing.xs)
                    .frame(maxWidth: .infinity, minHeight: LibraryTileLayout.badgeRowHeight, maxHeight: LibraryTileLayout.badgeRowHeight, alignment: .leading)
                    .clipped()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(DSSpacing.sm)
        .dsSolidSurface(.inset, radius: DSRadius.card, selected: isSelected)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(model.cardAccessibilityLabel(for: item, duration: durationText(item.duration), source: sourceName(item.source)))
    }

    /// In Recently Deleted: days left and a Restore button on the picture.
    @ViewBuilder private var deletedBar: some View {
        if let days = model.daysRemaining(for: item) {
            HStack {
                StatusPill("\(days) days left", systemImage: "clock", tone: days <= 3 ? .warning : .neutral)
                Spacer()
                Button("Restore", systemImage: "arrow.uturn.backward") { Task { await model.restore([item.id]) } }
                    .buttonStyle(.dsLink)
                    .accessibilityIdentifier("library.restore.\(item.id)")
            }
            .padding(DSSpacing.sm)
        }
    }
}

/// Column labels follow the same responsive rules as each row.
struct LibraryColumnsHeader: View {
    @Environment(\.shellLayout) private var layout
    var isSelecting = false
    var body: some View {
        HStack(spacing: DSSpacing.md) {
            if isSelecting { Color.clear.frame(width: 22, height: 1) }
            // Starts where the row's title starts: after the 64 pt thumbnail and its gap.
            SectionCaption("Title").frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 64 + DSSpacing.md)
            SectionCaption("Date").frame(width: 70, alignment: .leading)
            SectionCaption("Length").frame(width: 64, alignment: .trailing)
            if !layout.droppedLibraryColumns.contains("Language") { SectionCaption("Language").frame(width: 80) }
            if !layout.droppedLibraryColumns.contains("Speakers") { SectionCaption("Speakers").frame(width: 80, alignment: .leading) }
        }
        .padding(.horizontal, DSSpacing.md + DSSpacing.sm).padding(.vertical, DSSpacing.sm)  // the row button's own insets
        .overlay(alignment: .bottom) { Divider() }
        .dsAnimation(.glide, value: isSelecting)
        .accessibilityHidden(true)
    }
}


/// The round checkmark shown in Select mode (list rows and grid cards).
struct SelectionMark: View {
    let selected: Bool

    var body: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")  // stock-chrome: selection mark
            .font(DSTypography.body).imageScale(.large)
            .symbolRenderingMode(.palette)
            .foregroundStyle(selected ? DSColor.onAccent : DSColor.tertiaryText, selected ? DSColor.accent : DSColor.tertiaryText)
            .frame(width: 22)
            .contentTransition(.symbolEffect(.replace))
            .accessibilityHidden(true)
    }
}

/// A list row as a button: a hover wash, the selected tint, and a soft press. A single click activates it.
struct LibraryRowButtonStyle: ButtonStyle {
    let selected: Bool
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: DSRadius.medium, style: .continuous)
        let wash: Color = selected ? DSColor.accentTint : (configuration.isPressed ? DSColor.primaryText.opacity(0.09) : (hovering ? DSColor.primaryText.opacity(0.05) : .clear))
        return configuration.label
            .padding(.horizontal, DSSpacing.md)
            .background(wash, in: shape)
            .padding(.horizontal, DSSpacing.sm)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .dsAnimation(.glide, value: hovering)
            .dsAnimation(.glide, value: selected)
    }
}

/// A grid card as a button: lifts slightly on hover, presses in.
struct LibraryCardButtonStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : (hovering ? 1.012 : 1))
            .shadow(color: DSColor.shadow.opacity(hovering ? 0.16 : 0), radius: hovering ? 10 : 0, y: hovering ? 4 : 0)
            .onHover { hovering = $0 }
            .dsAnimation(.glide, value: hovering)
            .dsAnimation(.glide, value: configuration.isPressed)
    }
}
