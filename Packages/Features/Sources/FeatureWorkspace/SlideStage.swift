import AppCore
import AppKit
import DesignSystem
import FeatureSupport
import PDFKit
import SwiftUI

/// Reads pages of an attached deck: a PDF, or a folder of numbered images.
@MainActor
final class SlideSource {
    let attachment: Attachment
    private let location: URL
    private var document: PDFDocument?
    /// Rendered pages keyed by page and kind (thumbnail or stage), with the size that was asked for: an aspect-fitted render is
    /// narrower than the request, so comparing against the image's own width always missed for 4:3 decks.
    private var cache: [Int: (image: NSImage, requested: CGFloat)] = [:]
    private lazy var imageFileList: [URL] = {
        let urls = (try? FileManager.default.contentsOfDirectory(at: location, includingPropertiesForKeys: nil)) ?? []
        return urls.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }()

    init(attachment: Attachment, location: URL) {
        self.attachment = attachment
        self.location = location
        if attachment.kind == .pdf { document = PDFDocument(url: location) }
    }

    var pageCount: Int { attachment.kind == .pdf ? (document?.pageCount ?? 0) : imageFiles.count }

    private var imageFiles: [URL] { imageFileList }

    /// The page as encoded picture bytes for a chat question: an image file as it is, a PDF page rendered at screen size.
    func pictureData(at index: Int) -> Data? {
        if attachment.kind != .pdf {
            let files = imageFiles
            return files.indices.contains(index) ? try? Data(contentsOf: files[index]) : nil
        }
        guard let page = document?.page(at: index) else { return nil }
        let box = page.bounds(for: .cropBox)
        guard box.width > 0, box.height > 0 else { return nil }
        let scale = min(2.0, 1568 / max(box.width, box.height))
        let image = page.thumbnail(of: CGSize(width: box.width * scale, height: box.height * scale), for: .cropBox)
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .png, properties: [:])
    }

    /// A rendered page no larger than `size` (points), cached per page.
    func image(at index: Int, size: CGSize) -> NSImage? {
        let isThumbnail = size.width <= 400
        let key = index * 2 + (isThumbnail ? 0 : 1)
        if let cached = cache[key], cached.requested >= size.width * 0.9 { return cached.image }
        let image: NSImage?
        if attachment.kind == .pdf {
            guard let page = document?.page(at: index) else { return nil }
            let box = page.bounds(for: .cropBox)
            let scale = min(size.width / max(box.width, 1), size.height / max(box.height, 1))
            image = page.thumbnail(of: CGSize(width: box.width * scale, height: box.height * scale), for: .cropBox)
        } else {
            let files = imageFiles
            image = files.indices.contains(index) ? NSImage(contentsOf: files[index]) : nil
        }
        if let image {
            cache[key] = (image, size.width)
            // Keep memory flat for long decks: hold only the entries nearest the page being read.
            if cache.count > 24, let farthest = cache.keys.max(by: { abs($0 / 2 - index) < abs($1 / 2 - index) }) { cache[farthest] = nil }
        }
        return image
    }
}

/// The player area when it shows slides: the slide, a thumbnail strip, paging with the arrow keys, and "Slide changes here".
struct SlideStageView: View {
    let workspace: WorkspaceModel
    let showsVideoSwitch: Bool
    @State private var source: SlideSource?
    @State private var confirmClearTimings = false

    private static let controlsHeight: CGFloat = 36
    private static let thumbsHeight: CGFloat = 62
    /// Shorter than this, the thumbnails give their room to the slide (the arrows and arrow keys still page).
    private static let thumbsMinStageHeight: CGFloat = 340

    var body: some View {
        // The slide, its controls and the thumbnails form one block, centred in the column, so the controls sit right under the
        // slide whatever the column's shape.
        GeometryReader { proxy in
            let showsThumbnails = proxy.size.height >= Self.thumbsMinStageHeight
            let chrome = Self.controlsHeight + (showsThumbnails ? Self.thumbsHeight + DSSpacing.md * 3 : DSSpacing.md * 2)
            let available = CGSize(
                width: max(120, proxy.size.width - DSSpacing.md * 2), height: max(80, proxy.size.height - chrome))
            VStack(spacing: DSSpacing.sm) {
                if let source, workspace.page < source.pageCount {
                    SlideImage(source: source, page: workspace.page, available: available)
                        .id(workspace.page)
                        .transition(.opacity)
                } else {
                    ProgressView().frame(width: available.width, height: available.height)
                }
                controls.frame(height: Self.controlsHeight)
                if showsThumbnails, let source { ThumbnailStrip(source: source, workspace: workspace).clipShape(RoundedRectangle(cornerRadius: DSRadius.small)) }
            }
            .padding(.horizontal, DSSpacing.md)
            .frame(width: proxy.size.width, height: proxy.size.height)
            .dsAnimation(.glide, value: workspace.page)
        }
        .background(DSColor.paper)
        .clipShape(RoundedRectangle(cornerRadius: DSRadius.panel))
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { workspace.previous(); return .handled }
        .onKeyPress(.rightArrow) { workspace.next(); return .handled }
        // A captured slide adds a page to the same deck, so the page count is part of what is loaded.
        .task(id: "\(workspace.deck?.id.description ?? "")/\(workspace.deck?.pageCount ?? 0)") { await loadSource() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Slides")
        .accessibilityIdentifier("slides.stage")
        .confirmationDialog("Clear all slide timings?", isPresented: $confirmClearTimings) {
            Button("Clear Timings", role: .destructive) { Task { await workspace.clearLinks() } }
        } message: {
            Text("Playback will stop following the slides. The slides themselves are kept.")
        }
    }

    private var controls: some View {
        HStack(spacing: DSSpacing.sm) {
            if workspace.files.slideDecks.count > 1 {
                Menu(workspace.deck?.title ?? "Deck") {
                    ForEach(workspace.files.slideDecks) { deck in Button(deck.title) { Task { await workspace.select(deck: deck) } } }
                }
                .menuStyle(.borderlessButton).fixedSize()
            }
            Text("Slide \(workspace.page + 1) of \(workspace.deck?.pageCount ?? 0)")
                .font(DSTypography.caption).monospacedDigit().foregroundStyle(DSColor.secondaryText)
                .lineLimit(1).fixedSize()
                .accessibilityIdentifier("slides.position")
            Spacer()
            Button("Previous slide", systemImage: "chevron.left") { workspace.previous() }  // stock-chrome: slide paging
                .labelStyle(.iconOnly).buttonStyle(.dsHoverIcon).disabled(workspace.page == 0).accessibilityIdentifier("slides.previous")
            Button("Next slide", systemImage: "chevron.right") { workspace.next() }  // stock-chrome: slide paging
                .labelStyle(.iconOnly).buttonStyle(.dsHoverIcon)
                .disabled(workspace.page >= (workspace.deck?.pageCount ?? 1) - 1).accessibilityIdentifier("slides.next")
            Menu {
                Button("Slide Changes Here") { Task { await workspace.linkCurrentSlide() } }
                    .disabled(!workspace.hasClock())
                Toggle("Follow the recording", isOn: Binding(get: { workspace.followsPlayback }, set: { workspace.followsPlayback = $0 }))
                    .disabled(workspace.links.isEmpty)
                Divider()
                Button("Clear Slide Timings…", role: .destructive) { confirmClearTimings = true }.disabled(workspace.links.isEmpty)
            } label: { Label("Timing", systemImage: "timer") }  // stock-chrome: slide timing
                .menuStyle(.borderlessButton).fixedSize()
                .help("Link slides to moments in the recording so playback follows the deck")
                .accessibilityIdentifier("slides.timing")
        }
    }

    private func loadSource() async {
        guard let deck = workspace.deck, let location = await workspace.files.location(of: deck) else {
            source = nil
            return
        }
        source = SlideSource(attachment: deck, location: location)
    }
}

private struct SlideImage: View {
    let source: SlideSource
    let page: Int
    /// The largest area the slide may fill.
    let available: CGSize

    var body: some View {
        if let image = source.image(at: page, size: CGSize(width: available.width * 2, height: available.height * 2)) {
            let ratio = max(image.size.width, 1) / max(image.size.height, 1)
            let width = min(available.width, available.height * ratio)
            Image(nsImage: image).resizable().interpolation(.high)
                .frame(width: width, height: width / ratio)
                .overlay(Rectangle().strokeBorder(DSColor.hairline, lineWidth: 1))
                .shadow(color: DSColor.shadow.opacity(0.2), radius: 8, y: 2)
                .accessibilityLabel("Slide \(page + 1)")
        } else {
            Color.clear.frame(width: available.width, height: available.height)
        }
    }
}

private struct ThumbnailStrip: View {
    let source: SlideSource
    let workspace: WorkspaceModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: DSSpacing.xs) {
                    ForEach(0..<source.pageCount, id: \.self) { index in
                        Button { workspace.goTo(page: index) } label: {
                            Group {
                                if let image = source.image(at: index, size: CGSize(width: 160, height: 100)) {
                                    Image(nsImage: image).resizable().scaledToFit()
                                } else {
                                    Color.clear
                                }
                            }
                            .frame(width: 72, height: 46)
                            .padding(2)
                            .background(DSColor.contentBackground, in: RoundedRectangle(cornerRadius: DSRadius.small))
                            .overlay(RoundedRectangle(cornerRadius: DSRadius.small).strokeBorder(index == workspace.page ? DSColor.accent : DSColor.hairline, lineWidth: index == workspace.page ? 2 : 1))
                        }
                        .buttonStyle(.plain)
                        .help("Slide \(index + 1)")
                        .id(index)
                        .accessibilityLabel("Slide \(index + 1)")
                        .accessibilityAddTraits(index == workspace.page ? .isSelected : [])
                        .accessibilityIdentifier("slides.thumb.\(index)")
                    }
                }
                .padding(DSSpacing.xs)
            }
            .scrollIndicators(.hidden)
            .background(DSColor.solidChrome)
            .onChange(of: workspace.page) { withAnimation(reduceMotion ? nil : DSMotion.glide.animation()) { proxy.scrollTo(workspace.page, anchor: .center) } }
        }
        .frame(height: 62)
    }
}
