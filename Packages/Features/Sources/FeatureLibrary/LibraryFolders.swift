import AppCore
import DesignSystem
import FeatureSupport
import SwiftUI

/// The folders row at the top of the Library root: compact cards that open a folder, accept dropped transcripts and carry the
/// folder actions (rename, colour, pin, delete).
struct FolderCardsRow: View {
    let model: LibraryModel
    let onNewFolder: () -> Void
    /// The height of the folder cards, measured, so the New Folder tile is exactly as tall and shares their top edge.
    @State private var cardHeight: CGFloat?

    private var newFolderOutline: some View {
        RoundedRectangle(cornerRadius: DSRadius.medium).strokeBorder(DSColor.hairline, style: StrokeStyle(lineWidth: 1, dash: [4]))
    }

    var body: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: DSSpacing.md) {
                ForEach(model.folders) { folder in
                    FolderCard(model: model, folder: folder)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
                }
                Button(action: onNewFolder) {
                    VStack(spacing: DSSpacing.xs) {
                        Image(systemName: "plus")
                            .font(DSTypography.body.weight(.semibold))
                            .foregroundStyle(DSColor.accentText)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(DSColor.accentTint))
                            .accessibilityHidden(true)
                        Text("New Folder").font(DSTypography.body.weight(.medium)).foregroundStyle(DSColor.primaryText)
                        Text("Then drag transcripts onto it").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                            .multilineTextAlignment(.center).lineLimit(2)
                    }
                    .padding(DSSpacing.md)
                    .frame(width: FolderCard.width(for: model.density))
                    .frame(height: cardHeight)
                    .overlay(newFolderOutline)
                    .contentShape(RoundedRectangle(cornerRadius: DSRadius.medium))
                }
                .buttonStyle(.dsCard(radius: DSRadius.medium))
                .accessibilityIdentifier("library.folders.new")
            }
            .padding(.horizontal, DSSpacing.lg).padding(.vertical, DSSpacing.sm)
        }
        .scrollIndicators(.hidden)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library.folders")
    }
}

struct FolderCard: View {
    let model: LibraryModel
    let folder: Folder
    @State private var isTargeted = false
    @State private var renaming = false
    @State private var name = ""
    @State private var confirmDelete = false

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: DSRadius.medium) }
    private var fill: Color { isTargeted ? DSColor.accentTint : DSColor.contentBackground }
    private var stroke: Color { isTargeted ? DSColor.accent : DSColor.hairline }

    private var count: Int { model.folderCounts[folder.id] ?? 0 }

    /// One width for the folder cards and the New Folder tile, so the row keeps its rhythm in both densities.
    static func width(for density: LibraryDensity) -> CGFloat { density == .compact ? 176 : 232 }

    private var cardWidth: CGFloat { Self.width(for: model.density) }

    private var label: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xxs) {
            FolderCollage(model: model, folder: folder, count: count)
                .padding(.bottom, DSSpacing.xs)
            HStack(spacing: DSSpacing.xs) {
                Circle().fill(SpeakerPalette.color(forSlot: folder.colorIndex)).frame(width: 9, height: 9).accessibilityHidden(true)
                Text(folder.name).font(DSTypography.body.weight(.medium)).lineLimit(1)
                if folder.isPinned {
                    Image(systemName: "pin.fill")  // stock-chrome: pin badge
                        .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).accessibilityHidden(true)
                }
            }
            Text(count == 1 ? "1 item" : "\(count) items").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
        }
        .padding(DSSpacing.md)
        .frame(width: cardWidth, alignment: .leading)
        .background(fill, in: shape)
        .overlay(shape.strokeBorder(stroke, lineWidth: 1))
        .contentShape(shape)
    }

    private var card: some View {
        Button { model.openFolder(folder.id) } label: { label }
            .buttonStyle(.dsCard(radius: DSRadius.medium))
            .draggable(WorkspaceDragState.shared.begin(WorkspaceDrag(folder: folder.id))) { label.opacity(0.9) }
            .dropDestination(for: WorkspaceDrag.self) { dropped, _ in
                guard let ids = dropped.first?.transcripts, !ids.isEmpty else { return false }
                Task { await model.move(ids, to: folder.id) }
                WorkspaceDragState.shared.end()
                return true
            } isTargeted: { inside in
                if inside, !isTargeted, case .transcripts = WorkspaceDragState.shared.kind { DSHaptics.alignment() }
                isTargeted = inside
            }
            .dsAnimation(.glide, value: isTargeted)
    }

    private var menu: some View {
        FolderMenu(model: model, folder: folder, onRename: { name = folder.name; renaming = true }, onDelete: { confirmDelete = true })
    }

    var body: some View {
        card
            .contextMenu { menu }
            .alert("Rename Folder", isPresented: $renaming) {
                TextField("Name", text: $name)
                Button("Rename") { Task { await model.renameFolder(folder.id, to: name) } }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Delete \(folder.name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete Folder", role: .destructive) { Task { await model.deleteFolder(folder.id) } }
            } message: {
                Text("Its transcripts move to the Library. Nothing else is deleted.")
            }
            .accessibilityLabel("Folder \(folder.name), \(count) items, \(model.showsThumbnails && count > 0 ? "collage thumbnail" : "folder glyph")")
            .accessibilityIdentifier("library.folder.\(folder.id)")
    }
}

/// Folder actions, shared by the card, the breadcrumb and the sidebar.
public struct FolderMenu: View {
    let model: LibraryModel
    let folder: Folder
    let onRename: () -> Void
    let onDelete: () -> Void

    public var body: some View {
        Button("Open", symbol: .folder) { model.openFolder(folder.id) }
        Button(folder.isPinned ? "Unpin from Sidebar" : "Pin to Sidebar", systemImage: folder.isPinned ? "pin.slash" : "pin") {
            Task { await model.togglePin(folder: folder.id) }
        }
        Button("Rename…", systemImage: "pencil", action: onRename)
        Menu("Colour", systemImage: "paintpalette") {
            ForEach(0..<SpeakerPalette.names.count, id: \.self) { index in
                Button { Task { await model.setFolderColor(folder.id, index: index) } } label: {
                    Label(SpeakerPalette.name(forSlot: index), systemImage: folder.colorIndex == index ? "checkmark.circle.fill" : "circle.fill")  // stock-chrome: colour choice
                }
            }
        }
        Divider()
        Button("Delete Folder…", systemImage: "trash", role: .destructive, action: onDelete)  // stock-chrome: destructive action
    }

    public init(model: LibraryModel, folder: Folder, onRename: @escaping () -> Void, onDelete: @escaping () -> Void) {
        self.model = model
        self.folder = folder
        self.onRename = onRename
        self.onDelete = onDelete
    }
}

/// "Library › Physics 201" with the folder actions, shown while a folder is open.
struct FolderBreadcrumb: View {
    let model: LibraryModel
    let folderID: FolderID
    @State private var renaming = false
    @State private var name = ""
    @State private var confirmDelete = false

    var body: some View {
        let folder = model.folders.first { $0.id == folderID }
        HStack(spacing: DSSpacing.sm) {
            Button("Library") { model.openFolder(nil) }.buttonStyle(.dsLink).accessibilityIdentifier("library.breadcrumb.root")
            Image(systemName: "chevron.right").font(DSTypography.caption).foregroundStyle(DSColor.tertiaryText).accessibilityHidden(true)
            if let folder {
                Circle().fill(SpeakerPalette.color(forSlot: folder.colorIndex)).frame(width: 9, height: 9).accessibilityHidden(true)
                Text(folder.name).font(DSTypography.headline)
                Spacer()
                Button(folder.isPinned ? "Unpin" : "Pin", systemImage: folder.isPinned ? "pin.slash" : "pin") {
                    Task { await model.togglePin(folder: folder.id) }
                }
                .accessibilityIdentifier("library.folder.pin")
                Menu {
                    FolderMenu(model: model, folder: folder, onRename: { name = folder.name; renaming = true }, onDelete: { confirmDelete = true })
                } label: { Label("Folder actions", systemImage: "ellipsis.circle") }
                    .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
                    .accessibilityIdentifier("library.folder.menu")
            } else {
                Spacer()
            }
        }
        .padding(.horizontal, DSSpacing.lg).padding(.vertical, DSSpacing.sm)
        .alert("Rename Folder", isPresented: $renaming) {
            TextField("Name", text: $name)
            Button("Rename") { Task { await model.renameFolder(folderID, to: name) } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete this folder?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete Folder", role: .destructive) { Task { await model.deleteFolder(folderID) } }
        } message: {
            Text("Its transcripts move to the Library. Nothing else is deleted.")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library.breadcrumb")
    }
}

/// A collapsible group header in the Library list.
struct GroupHeader: View {
    let group: LibraryGroup
    let model: LibraryModel

    var body: some View {
        let collapsed = model.isCollapsed(group.id)
        Button { Task { await model.toggleCollapsed(group.id) } } label: {
            HStack(spacing: DSSpacing.xs) {
                Image(systemName: "chevron.right").font(DSTypography.caption.weight(.semibold)).frame(width: 12)  // stock-chrome: disclosure
                    .rotationEffect(.degrees(collapsed ? 0 : 90))
                Text(group.title).font(DSTypography.label.weight(.semibold))
                Text("\(group.items.count)").font(DSTypography.caption).foregroundStyle(DSColor.tertiaryText)
                Spacer()
            }
            .foregroundStyle(DSColor.secondaryText)
            .padding(.horizontal, DSSpacing.lg + DSSpacing.sm).padding(.vertical, DSSpacing.xs + 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(DSColor.contentBackground)
            .contentShape(Rectangle())
        }
        .buttonStyle(.dsCard(radius: 0, scales: false))
        .dsAnimation(.glide, value: collapsed)
        .accessibilityLabel("\(group.title), \(group.items.count) items, \(collapsed ? "collapsed" : "expanded")")
        .accessibilityHint("Shows or hides this group")
        .accessibilityIdentifier("library.group.\(group.id)")
    }
}


/// A folder's picture: a 2 by 2 collage of its newest items with a count, a quiet outline when it is empty, or the folder glyph
/// while thumbnails are hidden. Empty cells stay dashed so a small folder never looks broken.
struct FolderCollage: View {
    let model: LibraryModel
    let folder: Folder
    let count: Int
    @State private var items: [Transcript] = []

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if model.showsThumbnails, count > 0 {
                Grid(horizontalSpacing: DSSpacing.xs, verticalSpacing: DSSpacing.xs) {
                    ForEach(0..<2, id: \.self) { row in
                        GridRow { ForEach(0..<2, id: \.self) { column in cell(row * 2 + column) } }
                    }
                }
                .padding(DSSpacing.xs)
                Text(count == 1 ? "1 item" : "\(count) items")
                    .font(DSTypography.badge).foregroundStyle(DSColor.onAccent)
                    .padding(.horizontal, DSSpacing.sm).padding(.vertical, DSSpacing.xxs)
                    .background(DSColor.primaryText.opacity(0.78), in: Capsule())
                    .padding(DSSpacing.sm)
            } else {
                ThumbnailArt(thumbnail: Thumbnail.glyph(.folder, .folder))
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .background(DSColor.insetBackground, in: RoundedRectangle(cornerRadius: DSRadius.medium, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: DSRadius.medium, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: DSRadius.medium, style: .continuous).strokeBorder(DSColor.hairline))
        .accessibilityHidden(true)
        .accessibilityIdentifier("library.folderThumbnail.\(folder.id)")
        .task(id: "\(count)|\(model.thumbnailRevision)") { items = await model.folderPreview(folder.id) }
    }

    @ViewBuilder private func cell(_ index: Int) -> some View {
        if index < items.count {
            LibraryThumbnail(item: items[index], model: model, size: .tile)
        } else {
            RoundedRectangle(cornerRadius: DSRadius.small, style: .continuous)
                .strokeBorder(DSColor.hairline, style: StrokeStyle(lineWidth: 1, dash: [3]))
        }
    }
}
