import AppCore
import AppKit
import DesignSystem
import SwiftUI

/// The source picker (plan 3.2, picker A): used in a popover on Live and Meetings, and in place in the menu bar panel.
public struct SourcePickerView: View {
    @Bindable private var model: SourcePickerModel
    private let onDone: () -> Void
    private let showsDone: Bool
    private let listHeight: CGFloat

    public init(model: SourcePickerModel, listHeight: CGFloat = 260, showsDone: Bool = true, onDone: @escaping () -> Void) {
        self.model = model
        self.listHeight = listHeight
        self.showsDone = showsDone
        self.onDone = onDone
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.md) {
            if model.showsMicrophone { microphone }
            computer
            if model.listsApps {
                TextField("Search apps", text: $model.search)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("sourcePicker.search")
                appList
            }
            Text(model.footer).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("sourcePicker.footer")
            if showsDone {
                HStack {
                    Spacer()
                    Button("Done", action: onDone)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.canFinish)
                        .accessibilityIdentifier("sourcePicker.done")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sourcePicker")
        .task { await model.watch() }
    }

    private var microphone: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            Toggle("Microphone", isOn: $model.microphone)
                .toggleStyle(.switch).controlSize(.small)
                .disabled(model.isRunning)
                .help(model.isRunning ? "Stop to turn the microphone on or off" : "")
                .accessibilityIdentifier("sourcePicker.microphone")
            if model.microphone {
                DSMenuField(value: model.devices.first { $0.id == model.deviceUID }?.name ?? "System Default") {
                    Picker("Microphone device", selection: $model.deviceUID) {
                        Text("System Default").tag(String?.none)
                        ForEach(model.devices) { Text($0.name).tag(String?.some($0.id)) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                }
                .disabled(model.isRunning)
                .accessibilityLabel("Microphone device")
                .accessibilityIdentifier("sourcePicker.device")
            }
        }
    }

    private var computer: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            Text("Computer audio").font(DSTypography.body.weight(.medium)).accessibilityHidden(true)
            DSMenuField(value: model.mode.title) {
                Picker("Computer audio", selection: $model.mode) {
                    ForEach(model.modes) { mode in
                        Text(mode.title).tag(mode).accessibilityIdentifier("sourcePicker.mode.\(mode.rawValue)")
                    }
                }
                .pickerStyle(.inline).labelsHidden()
            }
            .accessibilityLabel("Computer audio")
            .accessibilityValue(model.mode.title)
            .accessibilityIdentifier("sourcePicker.mode")
        }
    }

    private var appList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                ForEach(model.groups) { group in
                    Text(group.title).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.top, DSSpacing.xs)
                    ForEach(group.rows) { row in appRow(row) }
                }
                if model.groups.isEmpty {
                    Text("No apps found").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                        .accessibilityIdentifier("sourcePicker.empty")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: listHeight)
    }

    private func appRow(_ row: SourcePickerModel.Row) -> some View {
        Toggle(
            isOn: Binding(get: { model.isSelected(row.id) }, set: { model.setSelected($0, app: row.app) })
        ) {
            HStack(spacing: DSSpacing.sm) {
                AppIconView(bundleURL: row.bundleURL)
                VStack(alignment: .leading, spacing: 0) {
                    Text(row.app.name).font(DSTypography.body).foregroundStyle(row.isRunning ? DSColor.primaryText : DSColor.secondaryText)
                        .lineLimit(1)
                    if row.isBrowser { detail(AudioSourceText.allTabs) }
                    if !row.isRunning { detail("Not running") }
                }
                Spacer(minLength: DSSpacing.xs)
                if row.isPlaying { PlayingMark() }
            }
            .frame(maxWidth: .infinity, minHeight: DSLayout.minControlHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .toggleStyle(.checkbox)
        .accessibilityIdentifier("sourcePicker.app.\(row.id)")
    }

    private func detail(_ text: String) -> some View {
        Text(text).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
    }
}

/// An app's own icon, or a plain placeholder for one that is not running.
public struct AppIconView: View {
    private let bundleURL: URL?
    public init(bundleURL: URL?) { self.bundleURL = bundleURL }

    public var body: some View {
        Group {
            if let bundleURL {
                Image(nsImage: NSWorkspace.shared.icon(forFile: bundleURL.path)).resizable()
            } else {
                Image(systemName: "app.dashed").resizable().foregroundStyle(DSColor.secondaryText)  // stock-chrome: missing app icon
            }
        }
        .scaledToFit()
        .frame(width: 20, height: 20)
        .accessibilityHidden(true)
    }
}

/// Said with a shape and a word, never by colour alone.
public struct PlayingMark: View {
    public init() {}
    public var body: some View {
        HStack(spacing: DSSpacing.xxs) {
            DSIcon(.waveform)
            Text("Playing").font(DSTypography.caption)
        }
        .foregroundStyle(DSColor.secondaryText)
        .accessibilityElement(children: .combine)
    }
}
