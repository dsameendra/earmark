import AppCore
import AppKit
import DesignSystem
import Export
import FeatureSupport
import SwiftUI

/// Speaker list: rename, colour, merge, add (EDIT-AC-08).
struct SpeakersPanel: View {
    let model: TranscriptEditorModel
    @State private var newName = ""

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.md) {
            Text("Speakers").font(DSTypography.headline)
            if model.speakers.isEmpty {
                Text("No speakers yet. Add one below, or run Identify speakers from Re-transcribe.")
                    .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            }
            if model.speakers.count > 4 {
                // Long lists scroll instead of growing; the range keeps the area roomy without a fixed height.
                ScrollView { speakerRows.padding(.vertical, DSSpacing.xxs) }.frame(minHeight: 200, idealHeight: 320, maxHeight: 360)
            } else {
                speakerRows
            }
            if let message = model.voiceProfileError {
                Text(message).font(DSTypography.caption).foregroundStyle(DSColor.danger).accessibilityIdentifier(
                    "editor.speakers.voiceError")
            }
            Divider()
            HStack {
                TextField("New speaker", text: $newName).textFieldStyle(.roundedBorder).onSubmit(add)
                    .accessibilityIdentifier("editor.speakers.newName")
                Button("Add", action: add).disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("editor.speakers.add")
            }
        }
        .padding(DSSpacing.lg)
        .frame(minWidth: 380, idealWidth: 400)
        // A speaker typed into "New speaker" but not yet added is added when the popover closes instead of being lost.
        .onDisappear { if !newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { add() } }
    }

    private var speakerRows: some View {
        VStack(alignment: .leading, spacing: DSSpacing.md) {
            ForEach(model.speakers) { speaker in
                SpeakerRow(model: model, speaker: speaker)
            }
        }
    }

    private func add() {
        model.addSpeaker(named: newName)
        newName = ""
    }
}

struct SpeakerRow: View {
    let model: TranscriptEditorModel
    let speaker: Speaker
    @State private var name = ""
    @FocusState private var nameFocused: Bool

    /// Saves the typed name. Called on Return, when the field loses focus and when the popover closes, so clicking outside
    /// the popover never discards a rename. An empty name reverts to the current one.
    private func commitName() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            name = speaker.name
        } else if trimmed != speaker.name {
            model.renameSpeaker(speaker.id, to: trimmed)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            HStack {
                Circle().fill(EditorColors.color(model.color(for: speaker.id))).frame(width: 10, height: 10)
                TextField("Name", text: $name).textFieldStyle(.roundedBorder)
                    .focused($nameFocused)
                    .onSubmit { commitName() }
                    .onChange(of: nameFocused) { _, focused in if !focused { commitName() } }
                    .accessibilityIdentifier("editor.speaker.\(speaker.id).name")
                Text("\(model.segmentCount(for: speaker.id))").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    .help("Segments by this speaker").accessibilityLabel("\(model.segmentCount(for: speaker.id)) segments")
                Menu("Merge") {
                    ForEach(model.speakers.filter { $0.id != speaker.id }) { other in
                        Button("Into \(other.name)") { model.mergeSpeaker(speaker.id, into: other.id) }
                            .accessibilityIdentifier("editor.speaker.\(speaker.id).mergeInto.\(other.id)")
                    }
                }
                .menuStyle(.borderlessButton).fixedSize().disabled(model.speakers.count < 2)
                .help(model.speakers.count < 2 ? "Add another speaker to merge into" : "Merge this speaker into another")
                .accessibilityIdentifier("editor.speaker.\(speaker.id).merge")
                if model.voiceProfiles != nil { voiceProfileControl }
            }
            HStack(spacing: DSSpacing.xs) {
                ForEach(SpeakerColors.paletteHexes, id: \.self) { hex in
                    Button {
                        model.setSpeakerColor(speaker.id, hex: hex)
                    } label: {
                        Circle().fill(EditorColors.color(.hex(hex, fallbackSlot: 0))).frame(width: 16, height: 16)
                            .overlay { if speaker.colorHex.uppercased() == hex { Circle().stroke(DSColor.primaryText, lineWidth: 2) } }
                            .padding(DSSpacing.xs + 2)  // a 28 pt hit target around the 16 pt swatch
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain).help("Use this colour")
                    .accessibilityLabel("Colour \(hex)")
                    .accessibilityAddTraits(speaker.colorHex.uppercased() == hex ? .isSelected : [])
                    .accessibilityIdentifier("editor.speaker.\(speaker.id).color.\(hex)")
                }
            }
            .padding(.leading, 18)
        }
        .onAppear { name = speaker.name }
        .onDisappear { commitName() }
        .onChange(of: speaker.name) { if !nameFocused { name = speaker.name } }
    }

    /// Save or delete the speaker's local voice profile (embedding and name only, DIA-AC-13).
    @ViewBuilder private var voiceProfileControl: some View {
        if speaker.voiceProfileID != nil {
            Button("Forget Voice") { Task { await model.removeVoiceProfile(for: speaker.id) } }
                .buttonStyle(.borderless).help("Delete this speaker's stored voice profile")
                .accessibilityIdentifier("editor.speaker.\(speaker.id).forgetVoice")
        } else {
            Button("Save Voice") { Task { await model.saveVoiceProfile(for: speaker.id) } }
                .buttonStyle(.borderless).disabled(!model.canSaveVoiceProfiles)
                .help("Remember this voice on this Mac to label the speaker automatically next time")
                .accessibilityIdentifier("editor.speaker.\(speaker.id).saveVoice")
        }
    }
}

/// Bookmarks and highlights with editable notes; click to jump (EDIT-AC-13).
struct BookmarksPanel: View {
    let model: TranscriptEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.md) {
            HStack {
                Text("Bookmarks & Highlights").font(DSTypography.headline).lineLimit(1)
                Spacer(minLength: DSSpacing.sm)
                Button {
                    model.addBookmark()
                } label: {
                    Label("Add Bookmark", symbol: .earmark)
                }
            }
            if model.bookmarks.isEmpty && model.highlights.isEmpty {
                VStack(spacing: DSSpacing.xs) {
                    Text("Nothing marked yet").font(DSTypography.headline)
                    Text("Add a bookmark at the playhead, or right-click a word or segment to bookmark or highlight it.")
                        .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 160)
                .accessibilityIdentifier("editor.bookmarks.empty")
            } else {
            List {
                ForEach(model.bookmarks) { bookmark in
                    NoteRow(
                        icon: ConnectionResumeText.isGapNote(bookmark.note) ? "wifi.slash" : "bookmark.fill", time: bookmark.time, note: bookmark.note,
                        onOpen: { model.go(to: bookmark) }, onNote: { model.updateBookmark(bookmark.id, note: $0) },
                        onDelete: { model.removeBookmark(bookmark.id) })
                }
                ForEach(model.highlights) { highlight in
                    NoteRow(
                        icon: "highlighter", time: highlight.time, note: highlight.note,
                        onOpen: {
                            model.playback.seek(to: highlight.time)
                            model.reveal(highlight.segmentID)
                        }, onNote: { model.updateHighlight(highlight.id, note: $0) }, onDelete: { model.removeHighlight(highlight.id) })
                }
            }
            .frame(minHeight: 160)
            }
        }
        .padding(DSSpacing.lg)
        .frame(minWidth: 360, idealWidth: 360, minHeight: 280, idealHeight: 320, maxHeight: 480, alignment: .top)
    }
}

struct NoteRow: View {
    let icon: String
    let time: TimeInterval
    let note: String
    var onOpen: () -> Void
    var onNote: (String) -> Void
    var onDelete: () -> Void
    @State private var text = ""
    @FocusState private var noteFocused: Bool

    /// Saves the typed note when it changed. Called on Return, when the field loses focus and when the popover closes, so
    /// clicking outside the popover never discards an edit.
    private func commitNote() {
        guard text != note else { return }
        onNote(text)
    }

    var body: some View {
        HStack {
            Button(action: onOpen) {
                Label(TimeFormat.clock(time), systemImage: icon).font(DSTypography.timestamp)
            }
            .buttonStyle(.borderless)
            TextField("Note", text: $text, prompt: Text("Add a note")).textFieldStyle(.plain)
                .focused($noteFocused)
                .onSubmit { commitNote() }
                .onChange(of: noteFocused) { _, focused in if !focused { commitNote() } }
            Button(role: .destructive, action: onDelete) {
                Image(systemName: "trash")  // stock-chrome: destructive action
            }.buttonStyle(.dsHoverIcon).help("Delete")
                .accessibilityLabel("Delete")
        }
        .onAppear { text = note }
        .onDisappear { commitNote() }
        .onChange(of: note) { if !noteFocused { text = note } }
    }
}

/// Font, size, spacing, density, toggles; global default or this transcript only (EDIT-AC-14).
struct ViewOptionsPanel: View {
    let model: TranscriptEditorModel
    static let families: [String?] = [nil, "New York", "Helvetica Neue", "Georgia", "Menlo"]

    private var availableFamilies: [String?] {
        guard let chosen = model.options.fontFamily, !Self.families.contains(chosen) else { return Self.families }
        return Self.families + [chosen]
    }

    var body: some View {
        let options = model.options
        Form {
            Picker("Layout", selection: binding(\.layout)) {
                ForEach(TranscriptLayoutMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Picker("Font", selection: binding(\.fontFamily)) {
                ForEach(availableFamilies, id: \.self) { Text($0 ?? "System").tag($0) }
            }
            LabeledContent("Size \(Int(options.fontSize)) pt") {
                Slider(value: binding(\.fontSize), in: ViewOptions.fontSizeRange, step: 1)
            }
            LabeledContent("Line spacing \(Int(options.lineSpacing)) pt") {
                Slider(value: binding(\.lineSpacing), in: ViewOptions.lineSpacingRange, step: 1)
            }
            Picker("Density", selection: binding(\.density)) {
                ForEach(TranscriptDensity.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Toggle("Timestamps", isOn: binding(\.showTimestamps))
            Toggle("Speakers", isOn: binding(\.showSpeakers))
            Toggle("Language badges", isOn: binding(\.showLanguageBadges))
            Toggle("Underline low-confidence words", isOn: binding(\.underlineLowConfidence))
            Divider()
            Toggle(
                "Customize for this transcript only",
                isOn: Binding(get: { model.customizesThisTranscript }, set: { model.setCustomizesThisTranscript($0) }))
            Text(model.customizesThisTranscript ? "Changes apply to this transcript." : "Changes apply to all transcripts.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(minWidth: 360, idealWidth: 360)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func binding<V>(_ keyPath: WritableKeyPath<ViewOptions, V>) -> Binding<V> {
        Binding(get: { model.options[keyPath: keyPath] }, set: { value in model.updateOptions { $0[keyPath: keyPath] = value } })
    }
}

/// Keeps a tall popover panel inside the window: the panel takes its natural height up to `maxHeight`, then scrolls.
struct PopoverScroll<Content: View>: View {
    var maxHeight: CGFloat = 520
    @ViewBuilder var content: Content
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: contentHeight > 0 ? min(contentHeight, maxHeight) : nil)
    }
}
