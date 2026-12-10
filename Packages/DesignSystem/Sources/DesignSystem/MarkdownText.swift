import SwiftUI

/// Inline Markdown (bold, italic, code, strikethrough) for one block, made safe: only an `https` link keeps its target, and nothing
/// else (no image, no other scheme) can be opened. A half-written marker is closed so a streaming answer reads the way the finished
/// one will, instead of showing stray asterisks and then jumping.
public enum MarkdownInline {
    public static func attributed(_ text: String, streaming: Bool = false) -> AttributedString {
        let source = streaming ? closingOpenMarks(text) : text
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible)
        guard var out = try? AttributedString(markdown: source, options: options) else { return AttributedString(text) }
        for run in out.runs {
            guard let url = run.link else { continue }
            if !isSafe(url) { out[run.range].link = nil }
        }
        return out
    }

    public static func isSafe(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && (url.host(percentEncoded: false)?.isEmpty == false) && url.user() == nil && url.password() == nil
    }

    /// An unfinished `**` or backtick: dropped when nothing follows it yet, otherwise closed.
    static func closingOpenMarks(_ text: String) -> String {
        var out = text
        for mark in ["**", "`"] {
            guard out.components(separatedBy: mark).count % 2 == 0 else { continue }
            if out.hasSuffix(mark) { out.removeLast(mark.count) } else { out += mark }
        }
        return out
    }
}

/// A model's answer drawn as paragraphs, lists, headings, code and quotes in the app's type and colours. Selectable as one piece.
/// Blocks are keyed by position, so the ones already drawn do not move while later ones arrive.
public struct MarkdownText: View {
    let text: String
    let isStreaming: Bool
    var foreground: Color
    @State private var pendingLink: URL?

    public init(_ text: String, isStreaming: Bool = false, foreground: Color = DSColor.primaryText) {
        self.text = text
        self.isStreaming = isStreaming
        self.foreground = foreground
    }

    public var body: some View {
        let blocks = MarkdownParser.parse(text)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { offset, block in
                row(block, isLast: offset == blocks.count - 1)
                    .padding(.top, offset == 0 ? 0 : gap(blocks[offset - 1], block))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(foreground)
        .textSelection(.enabled)
        .environment(
            \.openURL,
            OpenURLAction { url in
                guard MarkdownInline.isSafe(url) else { return .discarded }
                pendingLink = url
                return .handled
            }
        )
        .confirmationDialog(
            "Open this link?", isPresented: Binding(get: { pendingLink != nil }, set: { if !$0 { pendingLink = nil } }), presenting: pendingLink
        ) { url in
            Button("Open \(url.host(percentEncoded: false) ?? "link")") {
                NSWorkspace.shared.open(url)
                pendingLink = nil
            }
            Button("Cancel", role: .cancel) { pendingLink = nil }
        } message: { url in
            Text(verbatim: url.absoluteString)
        }
    }

    private func gap(_ before: MarkdownBlock, _ block: MarkdownBlock) -> CGFloat {
        switch (before, block) {
        case (.listItem, .listItem), (.tableRow, .tableRow): DSSpacing.xxs
        case (.heading, _): DSSpacing.xs
        default: DSSpacing.sm
        }
    }

    @ViewBuilder private func row(_ block: MarkdownBlock, isLast: Bool) -> some View {
        let streaming = isStreaming && isLast
        switch block {
        case .paragraph(let text):
            Text(MarkdownInline.attributed(text, streaming: streaming)).font(DSTypography.body)
                .fixedSize(horizontal: false, vertical: true)
        case .heading(_, let text):
            Text(MarkdownInline.attributed(text, streaming: streaming)).font(DSTypography.body.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
        case .listItem(let depth, let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: DSSpacing.xs) {
                switch marker {
                case .bullet:
                    Text(verbatim: "\u{2022}").font(DSTypography.body).frame(width: 14, alignment: .center).accessibilityHidden(true)
                case .number(let n):
                    Text(verbatim: "\(n).").font(DSTypography.body.monospacedDigit()).frame(minWidth: 20, alignment: .trailing)
                }
                Text(MarkdownInline.attributed(text, streaming: streaming)).font(DSTypography.body)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(depth) * DSSpacing.md)
            .accessibilityElement(children: .combine)
        case .code(_, let code, _):
            Text(verbatim: code).font(DSTypography.code)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(DSSpacing.sm)
                .background(DSColor.insetBackground, in: RoundedRectangle(cornerRadius: DSRadius.small))
                .accessibilityLabel(Text("Code: \(code)"))
        case .quote(let text):
            HStack(alignment: .top, spacing: DSSpacing.sm) {
                RoundedRectangle(cornerRadius: 1).fill(DSColor.hairlineStrong).frame(width: 2)
                Text(MarkdownInline.attributed(text, streaming: streaming)).font(DSTypography.body)
                    .foregroundStyle(DSColor.secondaryText).fixedSize(horizontal: false, vertical: true)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .tableRow(let cells, let isHeader):
            Text(MarkdownInline.attributed(cells.joined(separator: "   \u{00B7}   "), streaming: streaming))
                .font(isHeader ? DSTypography.body.weight(.semibold) : DSTypography.body)
                .fixedSize(horizontal: false, vertical: true)
        case .rule:
            Divider().padding(.vertical, DSSpacing.xxs)
        }
    }
}

/// The quiet label above a general-knowledge paragraph: the reader can always tell what the recording said from what was added.
public struct GeneralKnowledgeLabel: View {
    let mayBeWrong: Bool
    /// `mayBeWrong` adds a caution; the small on-device model is wrong more often than the others.
    public init(mayBeWrong: Bool = false) { self.mayBeWrong = mayBeWrong }
    public var body: some View {
        Label(
            mayBeWrong ? "General knowledge, not from this transcript. May be wrong, check it." : "General knowledge, not from this transcript",
            systemImage: "lightbulb")  // stock-chrome: general knowledge glyph
            .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            .accessibilityIdentifier("chat.generalKnowledge")
    }
}
