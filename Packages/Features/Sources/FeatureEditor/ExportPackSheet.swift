import AppCore
import DesignSystem
import Export
import FeatureSupport
import SwiftUI

/// The Export sheet (N6, layout A): what to include, formats, where it goes, and a preview of the files that will be saved.
public struct ExportPackSheet: View {
    @Bindable var model: ExportPackModel
    var onClose: () -> Void
    @State private var optionsOpen = false
    @State private var shareURL: URL?
    @FocusState private var exportFocused: Bool

    public init(model: ExportPackModel, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
    }

    public var body: some View {
        VStack(spacing: 0) {
            switch model.phase {
            case .choosing: choosing
            case .largeDeck: LargeDeckStep(model: model)
            case .missingFiles: MissingFilesStep(model: model)
            case .running: RunningStep(model: model)
            case .finished: FinishedStep(model: model, onClose: onClose)
            case .failed(let message): FailedStep(model: model, message: message, onClose: onClose)
            }
        }
        .frame(minWidth: 520, idealWidth: 620, maxWidth: 680, maxHeight: 720)
        .background(DSColor.contentBackground)
        .task { await model.start() }
        .task(id: PlanKey(choices: model.choices, name: model.nameOverride, selection: model.chatSelection)) { await model.refreshPlan() }
        // A container, so the sheet's identifier does not replace the identifiers of the buttons and texts inside it.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("export.sheet")
    }

    // MARK: Choosing

    private var choosing: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: DSSpacing.lg) {
                    header
                    includeSection
                    slideAndMergeToggles
                    optionsSection
                    saveSection
                    previewSection
                }
                .padding(.horizontal, DSSpacing.xl).padding(.top, DSSpacing.xl).padding(.bottom, DSSpacing.lg)
            }
            Divider()
            footer
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Text(model.title).font(DSTypography.title).accessibilityAddTraits(.isHeader)
                Text(model.subtitle).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            }
            Spacer()
            presetsMenu
        }
    }

    private var presetsMenu: some View {
        Menu("Presets") {
            ForEach(ExportPresets.builtIn) { preset in
                Button(preset.name) { model.choices.transcript = preset.options }
            }
            Divider()
            ForEach(ExportPackModel.Preset.allCases, id: \.self) { preset in
                if let reason = model.unavailableReason(preset) {
                    Button(preset.title) {}.disabled(true)
                    Text(reason)
                } else {
                    Button(preset.title) { model.apply(preset) }
                }
            }
            if !model.isSeveral {
                Divider()
                Button("Copy Transcript as Text") { Task { await model.copyTranscript(markdown: false) } }
                Button("Copy Transcript as Markdown") { Task { await model.copyTranscript(markdown: true) } }
                if let shareURL {
                    ShareLink(item: shareURL) { Text("Share Transcript") }  // stock-chrome: system share
                } else {
                    Button("Prepare Transcript to Share") { Task { shareURL = await model.prepareShareFile() } }
                }
            }
        }
        .menuStyle(.borderedButton).fixedSize()
        .help("Use a preset, copy the transcript, or share it")
        .accessibilityIdentifier("export.presets")
    }

    private var includeSection: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            SectionCaption("What to include")
            VStack(spacing: 0) {
                ForEach(Array(ExportPackItem.allCases.enumerated()), id: \.element) { index, item in
                    ItemRow(model: model, item: item)
                    if index < ExportPackItem.allCases.count - 1 { Divider().padding(.leading, DSSpacing.md) }
                }
            }
            .dsSolidSurface(.inset, radius: DSRadius.large)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("export.items")
        }
    }

    private var slideAndMergeToggles: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            if model.isSeveral {
                CheckRow(
                    title: "Merge all transcripts into one file, in date order", isOn: $model.choices.mergeTranscripts,
                    disabledReason: model.mergeUnavailableReason, identifier: "export.merge")
            }
            if model.availability[.video]?.isAvailable == true {
                CheckRow(
                    title: "Also save captions (.srt) beside the video, not burned in", isOn: $model.choices.videoCaptions,
                    disabledReason: model.isIncluded(.video) ? nil : "Needs the Video item.", identifier: "export.videoCaptions")
            }
            CheckRow(
                title: "Combine added and captured slides into one deck, in time order", isOn: $model.choices.combineSlides,
                disabledReason: model.combineUnavailableReason, identifier: "export.combine")
        }
    }

    // MARK: Options

    private var optionsSection: some View {
        DisclosureGroup(isExpanded: $optionsOpen) {
            OptionsForm(model: model).padding(.top, DSSpacing.sm)
        } label: {
            HStack(spacing: DSSpacing.sm) {
                Text("Options").font(DSTypography.body.weight(.semibold))
                Text("Names, timestamps, language, chat details").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            }
        }
        .accessibilityIdentifier("export.options")
    }

    // MARK: Save as

    private var saveSection: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            SectionCaption("Save as")
            HStack(spacing: DSSpacing.md) {
                DSSegmentedControl(
                    selection: $model.choices.container,
                    options: [.init("Folder", value: ExportContainer.folder), .init("Zip", value: ExportContainer.zip)],
                    identifier: "export.container")
                    .frame(height: 30)
                TextField("Name", text: $model.nameOverride, prompt: Text(model.plan?.rootName ?? "Name"))
                    .dsTextField()
                    .accessibilityLabel("Name of the folder or archive")
                    .accessibilityIdentifier("export.name")
            }
        }
    }

    // MARK: Preview

    private var previewSection: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            HStack {
                SectionCaption("What will be saved")
                // The size and file count are in the footer; saying them twice only adds noise.
                Spacer()
            }
            if let error = model.planError {
                Label(error, systemImage: "exclamationmark.triangle").font(DSTypography.caption).foregroundStyle(DSColor.danger)
                    .accessibilityIdentifier("export.planError")
            } else if let plan = model.plan, !plan.isEmpty {
                PackTree(rows: plan.treeRows()).padding(DSSpacing.md).dsSolidSurface(.inset, radius: DSRadius.large)
                    .accessibilityElement(children: .contain).accessibilityIdentifier("export.preview")
                ForEach(Array(plan.missingFiles.enumerated()), id: \.offset) { _, issue in
                    if case .missingFiles(let deck, let missing, let of, _) = issue {
                        Label("\(missing) of \(of) in \(deck) can no longer be found and will be skipped.", systemImage: "exclamationmark.triangle")
                            .font(DSTypography.caption).foregroundStyle(DSColor.warning)
                    }
                }
                if let warning = model.videoWarning {
                    Label(warning, systemImage: "exclamationmark.triangle").font(DSTypography.caption).foregroundStyle(DSColor.warning)
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("export.videoWarning")
                }
            } else {
                Text(model.isLoading ? "Loading…" : "Choose at least one item to export.")
                    .font(DSTypography.body).foregroundStyle(DSColor.secondaryText).padding(DSSpacing.md)
                    .accessibilityIdentifier("export.preview")
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: DSSpacing.sm) {
            if let status = model.statusMessage {
                Text(status).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).accessibilityIdentifier("export.status")
            } else {
                Text(model.summaryLine).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).accessibilityIdentifier("export.summary")
            }
            Spacer()
            Button("Cancel", role: .cancel, action: onClose)
                .buttonStyle(.bordered).controlSize(.large).keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("export.cancel")
            Button { model.export() } label: { Label("Export", systemImage: "square.and.arrow.up") }  // stock-chrome: export glyph
                .dsProminentButton().tint(DSColor.accent).controlSize(.large)
                .keyboardShortcut(.defaultAction).disabled(!model.canExport)
                .focused($exportFocused)
                .accessibilityIdentifier("export.save")
        }
        .padding(.horizontal, DSSpacing.xl).padding(.vertical, DSSpacing.md)
        .defaultFocus($exportFocused, true)
    }
}

/// What makes the preview recompute.
private struct PlanKey: Hashable {
    var choices: ExportPackChoices
    var name: String
    var selection: Set<ChatMessageID>?
}

// MARK: - Rows

private struct ItemRow: View {
    @Bindable var model: ExportPackModel
    let item: ExportPackItem

    var body: some View {
        let availability = model.availability[item] ?? .unavailable(reason: "Loading")
        let enabled = availability.isAvailable
        HStack(spacing: DSSpacing.md) {
            Toggle(
                isOn: Binding(get: { model.isIncluded(item) }, set: { model.set(item, included: $0) })
            ) { Text(ExportPackText.title(item, many: model.isSeveral)) }
                .labelsHidden().toggleStyle(.checkbox).disabled(!enabled)
                .overlay {
                    // The system draws a disabled checkbox almost invisible: an outline keeps it readable.
                    if !enabled {
                        RoundedRectangle(cornerRadius: 3).strokeBorder(DSColor.hairlineStrong).frame(width: 14, height: 14)
                    }
                }
                .accessibilityLabel(ExportPackText.title(item, many: model.isSeveral))
                .accessibilityValue(enabled ? availability.text : "Unavailable. \(availability.text)")
                .accessibilityIdentifier("export.include.\(item.rawValue)")
            Image(systemName: ExportPackText.symbol(item))  // stock-chrome: item glyph
                .foregroundStyle(DSColor.accentText).frame(width: 34, height: 34)
                .background(DSColor.contentBackground, in: RoundedRectangle(cornerRadius: DSRadius.medium))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Text(ExportPackText.title(item, many: model.isSeveral)).font(DSTypography.body.weight(.medium))
                Text(availability.text).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: DSSpacing.sm)
            if enabled {
                if item == .video {
                    Text("As recorded").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                } else {
                    FormatPicker(model: model, item: item)
                }
                Text(sizeText).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).monospacedDigit()
                    .frame(width: 64, alignment: .trailing)
            }
        }
        .padding(.horizontal, DSSpacing.md).padding(.vertical, DSSpacing.sm)
        .opacity(enabled ? 1 : 0.85)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("export.item.\(item.rawValue)")
    }

    private var sizeText: String {
        guard model.isIncluded(item), let plan = model.plan else { return "" }
        let bytes = plan.files.filter { $0.item == item }.reduce(Int64(0)) { $0 + $1.estimatedBytes }
        return bytes > 0 ? PackSize.text(bytes) : ""
    }
}

private struct FormatPicker: View {
    @Bindable var model: ExportPackModel
    let item: ExportPackItem

    var body: some View {
        Menu {
            switch item {
            case .transcript: transcriptItems
            case .notes: documentItems(PackFormatLists.notes, binding: $model.choices.notesFormat)
            case .chat: documentItems(PackFormatLists.chat, binding: $model.choices.chatFormat)
            case .slidesAdded: slideItems($model.choices.addedSlidesFormat)
            case .slidesCaptured: slideItems($model.choices.capturedSlidesFormat)
            case .video: EmptyView()
            }
        } label: {
            Text(current).foregroundStyle(DSColor.primaryText)
        }
        .menuStyle(.borderedButton).fixedSize()
        .disabled(!model.isIncluded(item))
        .accessibilityLabel("\(ExportPackText.title(item)) format")
        .accessibilityValue(current)
        .accessibilityIdentifier("export.format.\(item.rawValue)")
    }

    private var current: String {
        switch item {
        case .transcript: EditorExportModel.title(for: model.choices.transcript.format).components(separatedBy: " (").first ?? ""
        case .notes: short(ExportPackText.title(model.choices.notesFormat))
        case .chat: short(ExportPackText.title(model.choices.chatFormat))
        case .slidesAdded: ExportPackText.title(model.choices.addedSlidesFormat)
        case .slidesCaptured: ExportPackText.title(model.choices.capturedSlidesFormat)
        case .video: "As recorded"
        }
    }

    private func short(_ text: String) -> String { text.components(separatedBy: " (").first ?? text }

    @ViewBuilder private var transcriptItems: some View {
        let groups: [(String, [ExportFormat])] = [
            ("Documents", [.txt, .markdown, .docx, .pdf, .html]), ("Data", [.json, .csv]),
            ("Subtitles", [.srt, .vtt, .ass, .sbv, .ttml, .lrc]),
        ]
        ForEach(groups, id: \.0) { group in
            Section(group.0) {
                ForEach(group.1, id: \.self) { format in
                    Button {
                        model.choices.transcript.format = format
                    } label: {
                        if model.choices.transcript.format == format {
                            Label(EditorExportModel.title(for: format), systemImage: "checkmark")  // stock-chrome: menu checkmark
                        } else {
                            Text(EditorExportModel.title(for: format))
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func documentItems(_ formats: [ExportDocumentFormat], binding: Binding<ExportDocumentFormat>) -> some View {
        ForEach(formats, id: \.self) { format in
            Button {
                binding.wrappedValue = format
            } label: {
                if binding.wrappedValue == format {
                    Label(ExportPackText.title(format), systemImage: "checkmark")  // stock-chrome: menu checkmark
                } else {
                    Text(ExportPackText.title(format))
                }
            }
        }
    }

    @ViewBuilder private func slideItems(_ binding: Binding<ExportSlideFormat>) -> some View {
        ForEach(ExportSlideFormat.allCases, id: \.self) { format in
            Button {
                binding.wrappedValue = format
            } label: {
                if binding.wrappedValue == format {
                    Label(ExportPackText.title(format), systemImage: "checkmark")  // stock-chrome: menu checkmark
                } else {
                    Text(ExportPackText.title(format))
                }
            }
        }
    }
}

enum PackFormatLists {
    static let notes: [ExportDocumentFormat] = [.markdown, .txt, .docx, .pdf]
    static let chat: [ExportDocumentFormat] = [.markdown, .txt, .docx, .pdf, .json]
}

private struct CheckRow: View {
    let title: String
    @Binding var isOn: Bool
    let disabledReason: String?
    let identifier: String

    var body: some View {
        let disabled = disabledReason != nil
        VStack(alignment: .leading, spacing: DSSpacing.xxs) {
            Toggle(title, isOn: $isOn).toggleStyle(.checkbox).disabled(disabled)
            if let disabledReason {
                Text(disabledReason).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).padding(.leading, 22)
            }
        }
        .accessibilityIdentifier(identifier)
    }
}

// MARK: - Options

private struct OptionsForm: View {
    @Bindable var model: ExportPackModel

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.md) {
            Toggle("Speaker names", isOn: $model.choices.transcript.includeSpeakers).accessibilityIdentifier("export.speakers")
            Picker("Timestamps", selection: timestampBinding) {
                Text("None").tag(0)
                Text("Per segment").tag(1)
                Text("Per paragraph").tag(2)
                Text("Every 30 seconds").tag(3)
            }
            .accessibilityIdentifier("export.timestamps")
            languageRows
            Toggle("Group into paragraphs", isOn: $model.choices.transcript.paragraphGrouping).accessibilityIdentifier("export.paragraphs")
            Toggle("Include ignored segments", isOn: $model.choices.transcript.includeIgnored).accessibilityIdentifier("export.ignored")
            Divider()
            Toggle("Chat: show sources and times", isOn: $model.choices.chatShowSources).accessibilityIdentifier("export.chatSources")
            Toggle("Chat: name the AI that answered", isOn: $model.choices.chatNameAI).accessibilityIdentifier("export.chatAI")
            Toggle("Chat: include pictures attached to questions", isOn: $model.choices.chatIncludePictures)
                .accessibilityIdentifier("export.chatPictures")
            chatMessages
        }
        .padding(DSSpacing.lg).dsSolidSurface(.inset, radius: DSRadius.large)
    }

    @ViewBuilder private var languageRows: some View {
        let languages = model.translationLanguages
        Picker("Language", selection: translationBinding) {
            Text("Original").tag(TranslationExportMode.none)
            if !languages.isEmpty {
                Text("Translated").tag(TranslationExportMode.replace)
                Text("Bilingual").tag(TranslationExportMode.bilingual)
            }
        }
        .accessibilityIdentifier("export.language")
        if model.choices.transcript.translation != .none {
            Picker("Translation language", selection: $model.choices.transcript.translationLanguage) {
                ForEach(languages, id: \.self) { Text(LanguageSelectorModel.name(of: $0)).tag(LanguageCode?.some($0)) }
            }
            .accessibilityIdentifier("export.translationLanguage")
        } else if languages.isEmpty {
            Text("No translations yet, so the transcript is exported in its original language.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
        }
    }

    @ViewBuilder private var chatMessages: some View {
        let messages = model.chatMessages
        if !model.isSeveral, !messages.isEmpty {
            Picker(
                "Chat messages",
                selection: Binding(
                    get: { model.chatSelection == nil },
                    set: { all in model.chatSelection = all ? nil : Set(messages.map(\.message.id)) })
            ) {
                Text("All \(messages.count)").tag(true)
                Text("Choose…").tag(false)
            }
            .accessibilityIdentifier("export.chatScope")
            if let selected = model.chatSelection {
                VStack(alignment: .leading, spacing: DSSpacing.xs) {
                    ForEach(messages, id: \.message.id) { entry in
                        Toggle(
                            isOn: Binding(
                                get: { selected.contains(entry.message.id) },
                                set: { on in
                                    var next = model.chatSelection ?? []
                                    if on { next.insert(entry.message.id) } else { next.remove(entry.message.id) }
                                    model.chatSelection = next
                                })
                        ) {
                            Text("\(entry.message.role == .user ? "You" : "AI"): \(entry.message.text)").lineLimit(1)
                        }
                        .toggleStyle(.checkbox)
                        .accessibilityIdentifier("export.chatMessage.\(entry.message.id.description)")
                    }
                }
                .padding(.leading, DSSpacing.lg)
            }
        }
    }

    private var translationBinding: Binding<TranslationExportMode> {
        Binding(
            get: { model.choices.transcript.translation },
            set: { mode in
                model.choices.transcript.translation = mode
                if mode != .none, model.choices.transcript.translationLanguage == nil {
                    model.choices.transcript.translationLanguage = model.translationLanguages.first
                }
            })
    }

    private var timestampBinding: Binding<Int> {
        Binding(
            get: {
                switch model.choices.transcript.timestamps {
                case .none: 0
                case .perSegment: 1
                case .perParagraph: 2
                case .everyNSeconds: 3
                }
            },
            set: {
                model.choices.transcript.timestamps =
                    switch $0 {
                    case 0: .none
                    case 1: .perSegment
                    case 2: .perParagraph
                    default: .everyNSeconds(30)
                    }
            })
    }
}

// MARK: - Preview tree

private struct PackTree: View {
    let rows: [PackTreeRow]

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            ForEach(rows) { row in
                HStack(spacing: DSSpacing.sm) {
                    Image(systemName: symbol(row))  // stock-chrome: file glyph
                        .foregroundStyle(row.isFolder ? DSColor.accentText : DSColor.secondaryText).frame(width: 16)
                    Text(row.name).font(DSTypography.body.weight(row.isRoot || row.isFolder ? .medium : .regular)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: DSSpacing.sm)
                    Text(row.isRoot ? "about \(PackSize.text(row.bytes))" : PackSize.text(row.bytes))
                        .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).monospacedDigit()
                }
                .padding(.leading, CGFloat(row.depth) * DSSpacing.lg)
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func symbol(_ row: PackTreeRow) -> String {
        if row.isArchive { return "archivebox" }
        if row.isFolder { return "folder" }
        return row.isSummary ? "ellipsis" : "doc"
    }
}

// MARK: - Steps after choosing

private struct StepFrame<Content: View, Footer: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: DSSpacing.lg) {
                VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                    Text(title).font(DSTypography.title).accessibilityAddTraits(.isHeader)
                    Text(subtitle).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                }
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(DSSpacing.xl)
            Divider()
            HStack(spacing: DSSpacing.sm) { footer }.padding(.horizontal, DSSpacing.xl).padding(.vertical, DSSpacing.md)
        }
    }
}

private struct Notice: View {
    let bold: String
    let text: String
    var body: some View {
        Label {
            Text("**\(bold)** \(text)").font(DSTypography.body)
        } icon: {
            Image(systemName: "exclamationmark.triangle")  // stock-chrome: warning
        }
        .foregroundStyle(DSColor.warning)
        .padding(DSSpacing.md).frame(maxWidth: .infinity, alignment: .leading)
        .background(DSColor.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: DSRadius.medium))
        .overlay(RoundedRectangle(cornerRadius: DSRadius.medium).strokeBorder(DSColor.warning.opacity(0.5)))
    }
}

private struct LargeDeckStep: View {
    @Bindable var model: ExportPackModel
    @State private var pick: ExportLargeDeckChoice?

    var body: some View {
        let issue = model.plan?.largeDeck.first
        let choices = Self.choices(for: issue)
        let selected = pick ?? choices.first ?? .keepFull
        StepFrame(title: "Large deck", subtitle: model.subtitle) {
            if case .largeDeck(_, let slides, let bytes, _) = issue {
                Notice(bold: "This is a large deck.", text: "\(slides) slides would make a PDF of about \(PackSize.text(bytes)).")
            }
            if case .largeDeck(_, _, _, false) = issue {
                Text("These slides are PDF pages, which are kept as they are so their text stays sharp, so there is no smaller version.")
                    .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            }
            VStack(spacing: 0) {
                ForEach(choices, id: \.self) { choice in
                    Button { pick = choice } label: {
                        HStack(spacing: DSSpacing.md) {
                            Image(systemName: selected == choice ? "largecircle.fill.circle" : "circle")  // stock-chrome: radio
                                .foregroundStyle(selected == choice ? DSColor.accent : DSColor.secondaryText)
                            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                                Text(ExportPackText.title(choice)).font(DSTypography.body.weight(.medium))
                                if choice == .reduce { Text("Recommended. Text stays sharp.").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText) }
                            }
                            Spacer()
                        }
                        .padding(DSSpacing.md).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected == choice ? .isSelected : [])
                    .accessibilityIdentifier("export.largeDeck.\(choice.rawValue)")
                }
            }
            .dsSolidSurface(.inset, radius: DSRadius.large)
        } footer: {
            Spacer()
            Button("Cancel", role: .cancel) { model.backToChoices() }.buttonStyle(.bordered).controlSize(.large)
                .keyboardShortcut(.cancelAction).accessibilityIdentifier("export.largeDeck.cancel")
            Button("Continue") { model.chooseLargeDeck(selected) }.dsProminentButton().tint(DSColor.accent).controlSize(.large)
                .keyboardShortcut(.defaultAction).accessibilityIdentifier("export.largeDeck.continue")
        }
    }

    /// What can be chosen: Reduce only when some slides are pictures that it can scale down.
    static func choices(for issue: PackIssue?) -> [ExportLargeDeckChoice] {
        if case .largeDeck(_, _, _, false) = issue { return ExportLargeDeckChoice.allCases.filter { $0 != .reduce } }
        return ExportLargeDeckChoice.allCases
    }
}

private struct MissingFilesStep: View {
    @Bindable var model: ExportPackModel

    var body: some View {
        let issues = model.plan?.missingFiles ?? []
        StepFrame(title: "Some files are missing", subtitle: model.subtitle) {
            Notice(bold: "Some attached files can no longer be found.", text: "The rest are fine.")
            VStack(alignment: .leading, spacing: DSSpacing.sm) {
                ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                    if case .missingFiles(let deck, let missing, let of, let names) = issue {
                        VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                            Text(deck).font(DSTypography.body.weight(.medium))
                            Text("\(missing) of \(of) moved or deleted. \(names.joined(separator: "; "))")
                                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                        }
                    }
                }
            }
            .padding(DSSpacing.md).frame(maxWidth: .infinity, alignment: .leading).dsSolidSurface(.inset, radius: DSRadius.large)
            Text("Export what is here, or relink the missing files on the Files tab first.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
        } footer: {
            Text("Skipping \(skipCount(issues)) item\(skipCount(issues) == 1 ? "" : "s")").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            Spacer()
            Button("Cancel", role: .cancel) { model.backToChoices() }.buttonStyle(.bordered).controlSize(.large)
                .keyboardShortcut(.cancelAction).accessibilityIdentifier("export.missing.cancel")
            Button("Export the Rest") { model.acceptMissingFiles() }.dsProminentButton().tint(DSColor.accent).controlSize(.large)
                .keyboardShortcut(.defaultAction).accessibilityIdentifier("export.missing.continue")
        }
    }

    private func skipCount(_ issues: [PackIssue]) -> Int {
        issues.reduce(0) { sum, issue in
            if case .missingFiles(_, let missing, _, _) = issue { sum + missing } else { sum }
        }
    }
}

private struct RunningStep: View {
    @Bindable var model: ExportPackModel

    var body: some View {
        let progress = model.progress
        StepFrame(title: "Exporting", subtitle: "\(model.subtitle.isEmpty ? "" : model.subtitle + " · ")\(model.plan?.files.count ?? 0) files") {
            ProgressView(value: progress?.fraction ?? 0).tint(DSColor.accent)
                .accessibilityLabel("Export progress")
                .accessibilityValue("\(Int((progress?.fraction ?? 0) * 100)) percent")
                .accessibilityIdentifier("export.progress")
            if let progress {
                Text(progress.detail ?? "Preparing \(progress.path)").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    .accessibilityIdentifier("export.progressDetail")
            }
            Text("Everything is prepared on this Mac. You can keep using Earmark; nothing is sent anywhere.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
        } footer: {
            if let progress { Text("Step \(progress.step) of \(progress.stepCount)").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText) }
            Spacer()
            Button("Cancel Export", systemImage: "xmark") { model.cancel() }  // stock-chrome: cancel
                .buttonStyle(.bordered).controlSize(.large).keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("export.cancelRun")
        }
    }
}

private struct FinishedStep: View {
    @Bindable var model: ExportPackModel
    var onClose: () -> Void

    var body: some View {
        let result = model.result
        let partial = result?.isPartial == true
        StepFrame(title: partial ? "Finished with a gap" : "Export finished", subtitle: model.subtitle) {
            if let result {
                if partial {
                    Notice(bold: "Saved \(result.files.count) files.", text: "\(result.skipped.count) item\(result.skipped.count == 1 ? " is" : "s are") incomplete.")
                    VStack(alignment: .leading, spacing: DSSpacing.xs) {
                        ForEach(Array(result.skipped.enumerated()), id: \.offset) { _, skip in
                            Text("\(skip.path): \(skip.reason)").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                        }
                    }
                } else {
                    VStack(spacing: DSSpacing.sm) {
                        Image(systemName: "checkmark.circle").font(DSTypography.title1).foregroundStyle(DSColor.success)  // stock-chrome: success
                            .accessibilityHidden(true)
                        Text("Saved \(result.files.count) file\(result.files.count == 1 ? "" : "s"), \(PackSize.text(result.bytes))")
                            .font(DSTypography.headline)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .combine).accessibilityIdentifier("export.success")
                }
                Label(result.location.deletingLastPathComponent().lastPathComponent + " / " + result.location.lastPathComponent, systemImage: "folder")  // stock-chrome: folder
                    .font(DSTypography.body).lineLimit(1).truncationMode(.middle)
                    .padding(DSSpacing.md).frame(maxWidth: .infinity, alignment: .leading).dsSolidSurface(.inset, radius: DSRadius.medium)
                    .accessibilityIdentifier("export.location")
            }
        } footer: {
            Text("Nothing left this Mac.").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            Spacer()
            Button("Done", action: onClose).buttonStyle(.bordered).controlSize(.large).keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("export.done")
            Button { model.showInFinder() } label: { Label("Show in Finder", systemImage: "folder") }  // stock-chrome: Finder
                .dsProminentButton().tint(DSColor.accent).controlSize(.large).keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("export.showInFinder")
        }
    }
}

private struct FailedStep: View {
    @Bindable var model: ExportPackModel
    let message: String
    var onClose: () -> Void

    var body: some View {
        StepFrame(title: "Could not export", subtitle: model.subtitle) {
            Notice(bold: "The export stopped.", text: message).accessibilityIdentifier("export.failure")
        } footer: {
            Text("No files saved").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            Spacer()
            Button("Cancel", role: .cancel, action: onClose).buttonStyle(.bordered).controlSize(.large).keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("export.failure.cancel")
            Button { model.backToChoices() } label: { Label("Try Again", systemImage: "arrow.clockwise") }  // stock-chrome: retry
                .dsProminentButton().tint(DSColor.accent).controlSize(.large).keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("export.failure.retry")
        }
    }
}
