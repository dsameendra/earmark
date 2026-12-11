import AppCore
import AppKit
import DesignSystem
import FeatureSupport
import PDFKit
import SwiftUI

/// A rendered page crossing from the renderer to the main actor (the image is not touched again by the renderer).
struct RenderedSlide: @unchecked Sendable { let image: NSImage }

/// Renders pages off the main actor: PDF pages and image files are slow to decode, and doing it in a view body froze paging
/// and the thumbnail strip. One actor owns the `PDFDocument`, so it is only ever used from one place at a time.
actor SlideRenderer {
    private let isPDF: Bool
    private let location: URL
    private let document: PDFDocument?
    private lazy var imageFileList: [URL] = {
        let urls = (try? FileManager.default.contentsOfDirectory(at: location, includingPropertiesForKeys: nil)) ?? []
        return urls.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }()
    /// Tests: how many pages were rendered, and whether any of that ran on the main thread.
    private(set) var renderCount = 0
    private(set) var renderedOnMainThread = false

    init(isPDF: Bool, location: URL) {
        self.isPDF = isPDF
        self.location = location
        document = isPDF ? PDFDocument(url: location) : nil
    }

    var pageCount: Int { isPDF ? (document?.pageCount ?? 0) : imageFileList.count }

    func render(index: Int, size: CGSize) -> RenderedSlide? {
        guard !Task.isCancelled else { return nil }  // the page was left before its turn came
        renderCount += 1
        if Thread.isMainThread { renderedOnMainThread = true }
        let image: NSImage?
        if isPDF {
            guard let page = document?.page(at: index) else { return nil }
            let box = page.bounds(for: .cropBox)
            let scale = min(size.width / max(box.width, 1), size.height / max(box.height, 1))
            image = page.thumbnail(of: CGSize(width: box.width * scale, height: box.height * scale), for: .cropBox)
        } else {
            let files = imageFileList
            image = files.indices.contains(index) ? NSImage(contentsOf: files[index]) : nil
        }
        return image.map(RenderedSlide.init)
    }

    /// The page as encoded picture bytes for a chat question: an image file as it is, a PDF page rendered at screen size.
    func pictureData(index: Int) -> Data? {
        if !isPDF {
            let files = imageFileList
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
}

/// Reads pages of an attached deck: a PDF, or a folder of numbered images. Rendering happens in `SlideRenderer`; views ask for
/// a page with `load` (from a `.task`, so leaving the page cancels it) and meanwhile show `cachedImage` or a placeholder.
@MainActor
final class SlideSource {
    let attachment: Attachment
    let renderer: SlideRenderer
    /// Known from the attachment at once, and corrected from the file by `prepare()`.
    private(set) var pageCount: Int
    /// Rendered pages keyed by page and kind (thumbnail or stage), with the size that was asked for: an aspect-fitted render is
    /// narrower than the request, so comparing against the image's own width always missed for 4:3 decks.
    private var cache: [Int: (image: NSImage, requested: CGFloat)] = [:]

    init(attachment: Attachment, location: URL) {
        self.attachment = attachment
        renderer = SlideRenderer(isPDF: attachment.kind == .pdf, location: location)
        pageCount = attachment.pageCount
    }

    /// Opens the deck in the background and settles the page count.
    func prepare() async { pageCount = await renderer.pageCount }

    func pictureData(at index: Int) async -> Data? { await renderer.pictureData(index: index) }

    private func key(_ index: Int, _ size: CGSize) -> Int { index * 2 + (size.width <= 400 ? 0 : 1) }

    /// A page already rendered for about this size, or nil: never renders.
    func cachedImage(at index: Int, size: CGSize) -> NSImage? {
        if let cached = cache[key(index, size)], cached.requested >= size.width * 0.9 { return cached.image }
        return nil
    }

    /// A rendered page no larger than `size` (points), cached per page; nil when cancelled or unreadable.
    func load(at index: Int, size: CGSize) async -> NSImage? {
        if let cached = cachedImage(at: index, size: size) { return cached }
        guard let rendered = await renderer.render(index: index, size: size), !Task.isCancelled else { return nil }
        let image = rendered.image
        cache[key(index, size)] = (image, size.width)
        // Keep memory flat for long decks: hold only the entries nearest the page being read.
        if cache.count > 24, let farthest = cache.keys.max(by: { abs($0 / 2 - index) < abs($1 / 2 - index) }) { cache[farthest] = nil }
        return image
    }

    /// Warms the pages around the one on screen so paging with the arrow keys is instant.
    func prefetch(around index: Int, size: CGSize) async {
        for neighbour in [index + 1, index - 1] where neighbour >= 0 && neighbour < pageCount {
            guard !Task.isCancelled else { return }
            _ = await load(at: neighbour, size: size)
        }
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
        let opened = SlideSource(attachment: deck, location: location)
        await opened.prepare()
        source = opened
    }
}

private struct SlideImage: View {
    let source: SlideSource
    let page: Int
    /// The largest area the slide may fill.
    let available: CGSize
    @State private var loaded: NSImage?

    private var request: CGSize { CGSize(width: available.width * 2, height: available.height * 2) }

    var body: some View {
        // A cached page shows on the first frame; otherwise an empty slide-sized placeholder holds the layout until it renders.
        content.task(id: page) { await renderPage() }
    }

    @ViewBuilder private var content: some View {
        if let image = loaded ?? source.cachedImage(at: page, size: request) {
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

    private func renderPage() async {
        loaded = await source.load(at: page, size: request)
        await source.prefetch(around: page, size: request)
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
                            SlideThumbnail(source: source, index: index)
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

/// One page's thumbnail: shown at once when cached, otherwise rendered in the background once the cell scrolls into view
/// (and cancelled if it scrolls away first).
struct SlideThumbnail: View {
    let source: SlideSource
    let index: Int
    @State private var loaded: NSImage?
    private static let size = CGSize(width: 160, height: 100)

    var body: some View {
        if let image = loaded ?? source.cachedImage(at: index, size: Self.size) {
            Image(nsImage: image).resizable().scaledToFit()
        } else {
            Color.clear.task(id: index) { loaded = await source.load(at: index, size: Self.size) }
        }
    }
}
