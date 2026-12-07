import AppCore
import DesignSystem
import SwiftUI

/// Filter menus: source, language, date, duration, speakers, tags and folder (LIB-AC-01, SCR-001).
struct LibraryFilterBar: View {
    @Bindable var model: LibraryModel
    let onNewFolder: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            chips
            if model.filters.isActive {
                Button("Clear Filters", systemImage: "xmark.circle") { model.filters = LibraryFilters() }
                    .buttonStyle(.borderless).padding(.trailing, DSSpacing.lg)
                    .accessibilityIdentifier("library.filters.clear")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Filters")
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DSSpacing.sm) {
                sourceMenu
                languageMenu
                dateMenu
                durationMenu
                speakerMenu
                tagMenu
                folderMenu
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .padding(.horizontal, DSSpacing.lg)
            .padding(.vertical, DSSpacing.sm)
        }
        .mask(
            HStack(spacing: 0) {
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: DSSpacing.lg)
            })
    }

    private func toggle<T: Hashable>(_ value: T, in keyPath: WritableKeyPath<LibraryFilters, Set<T>>) -> Binding<Bool> {
        Binding(
            get: { model.filters[keyPath: keyPath].contains(value) },
            set: { on in
                if on { model.filters[keyPath: keyPath].insert(value) } else { model.filters[keyPath: keyPath].remove(value) }
            })
    }

    private func menuLabel(_ title: String, count: Int) -> some View {
        chip(count > 0 ? "\(title) (\(count))" : title, active: count > 0)
    }

    /// A filter: a hairline capsule with the title and a chevron; an ember tint and accent text while it filters.
    private func chip(_ title: String, active: Bool) -> some View {
        HStack(spacing: DSSpacing.xs) {
            Text(title).font(DSTypography.caption.weight(active ? .semibold : .regular)).lineLimit(1)
            Image(systemName: "chevron.down").font(DSTypography.caption)  // stock-chrome: disclosure indicator
        }
        .foregroundStyle(active ? DSColor.accentText : DSColor.primaryText)
        .padding(.horizontal, DSSpacing.sm).padding(.vertical, DSSpacing.xs)
        .background(Capsule().fill(active ? DSColor.accentTint : Color.clear))
        .overlay(Capsule().strokeBorder(active ? DSColor.accentText.opacity(0.5) : DSColor.hairlineStrong))
        .contentShape(Capsule())
    }

    private var sourceMenu: some View {
        Menu {
            ForEach(TranscriptSource.allCases, id: \.self) { source in
                Toggle(Self.name(of: source), isOn: toggle(source, in: \.sources))
            }
        } label: {
            menuLabel("Source", count: model.filters.sources.count)
        }
    }

    private var languageMenu: some View {
        Menu {
            ForEach(model.availableLanguages, id: \.self) { code in
                Toggle(Locale.current.localizedString(forLanguageCode: code.rawValue) ?? code.rawValue, isOn: toggle(code, in: \.languages))
            }
            if model.availableLanguages.isEmpty { Text("No languages yet") }
        } label: {
            menuLabel("Language", count: model.filters.languages.count)
        }
    }

    private var dateMenu: some View {
        Menu {
            Picker("Date", selection: $model.filters.date) {
                ForEach(DatePreset.allCases) { Text($0.title).tag($0) }
            }
        } label: {
            chip(model.filters.date == .any ? "Date" : model.filters.date.title, active: model.filters.date != .any)
        }
    }

    private var durationMenu: some View {
        Menu {
            Picker("Duration", selection: $model.filters.duration) {
                ForEach(DurationPreset.allCases) { Text($0.title).tag($0) }
            }
        } label: {
            chip(model.filters.duration == .any ? "Duration" : model.filters.duration.title, active: model.filters.duration != .any)
        }
    }

    private var speakerMenu: some View {
        Menu {
            ForEach(model.availableSpeakers, id: \.self) { name in Toggle(name, isOn: toggle(name, in: \.speakerNames)) }
            if model.availableSpeakers.isEmpty { Text("No named speakers yet") }
        } label: {
            menuLabel("Speakers", count: model.filters.speakerNames.count)
        }
    }

    private var tagMenu: some View {
        Menu {
            ForEach(model.availableTags, id: \.self) { tag in Toggle(tag, isOn: toggle(tag, in: \.tags)) }
            if model.availableTags.isEmpty { Text("No tags yet") }
        } label: {
            menuLabel("Tags", count: model.filters.tags.count)
        }
    }

    private var folderMenu: some View {
        Menu {
            Picker("Folder", selection: $model.filters.folderID) {
                Text("All Folders").tag(FolderID?.none)
                ForEach(model.folders) { Text($0.name).tag(FolderID?.some($0.id)) }
            }
            Divider()
            Button("New Folder…", systemImage: "folder.badge.plus", action: onNewFolder)
            if let id = model.filters.folderID {
                Button("Delete This Folder", systemImage: "folder.badge.minus", role: .destructive) {
                    Task { await model.deleteFolder(id) }
                }
            }
        } label: {
            chip(model.folderName(for: model.filters.folderID) ?? "Folder", active: model.filters.folderID != nil)
        }
    }

    private static func name(of source: TranscriptSource) -> String {
        switch source {
        case .file: "File"
        case .meeting: "Meeting"
        case .liveCaptions: "Live captions"
        case .dictation: "Dictation"
        }
    }
}
