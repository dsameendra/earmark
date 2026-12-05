import AppCore
import DesignSystem
import FeatureSupport
import SwiftUI

/// Microphone, Computer audio and Video for the next capture of one app.
struct MeetingSourceControls: View {
    let model: MeetingsModel
    let app: MeetingApp
    let targetBundleID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: DSSpacing.sm)], alignment: .leading, spacing: DSSpacing.sm) {
                SourceField(title: "Microphone") { microphone }
                SourceField(title: "Computer audio") { ComputerAudioControl(model: model, app: app, targetBundleID: targetBundleID) }
                SourceField(title: "Video") { video }
            }
            note(MeetingSourceText.computerAudioNote(model.sourceChoice(for: app).computerAudio, app: app, targetBundleID: targetBundleID))
            if model.policy(for: app).recordVideo {
                note(MeetingSourceText.videoOnNote(model.videoQuality))
                if let free = model.recordingFreeBytes {
                    note(model.videoQuality.roomNote(freeBytes: free))
                        .accessibilityIdentifier("meetings.sources.video.freeSpace")
                }
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var microphone: some View {
        DSMenuField(value: model.microphoneName) {
            Picker("Microphone", selection: Binding(get: { model.microphoneUID }, set: { model.chooseMicrophone($0) })) {
                Text(model.globalMicrophoneTitle).tag("").accessibilityIdentifier("meetings.sources.microphone.global")
                ForEach(model.microphones) { device in
                    Text(device.name).tag(device.id).accessibilityIdentifier("meetings.sources.microphone.\(device.id)")
                }
            }
            .pickerStyle(.inline).labelsHidden()
        }
        .accessibilityLabel("Microphone")
        .accessibilityValue(model.microphoneName)
        .accessibilityIdentifier("meetings.sources.microphone")
    }

    private var video: some View {
        let on = model.policy(for: app).recordVideo
        return DSMenuField(value: on ? "Meeting window" : "Off") {
            Picker("Video", selection: Binding(get: { model.policy(for: app).recordVideo }, set: { model.chooseVideo($0, for: app) })) {
                Text("Off").tag(false).accessibilityIdentifier("meetings.sources.video.off")
                Text("Meeting window").tag(true).accessibilityIdentifier("meetings.sources.video.meetingWindow")
            }
            .pickerStyle(.inline).labelsHidden()
            Picker("Quality", selection: Binding(get: { model.videoQuality }, set: { model.chooseVideoQuality($0) })) {
                ForEach(MeetingVideoQuality.allCases, id: \.self) { quality in
                    Text(quality.title).tag(quality).accessibilityIdentifier("meetings.sources.video.quality.\(quality.rawValue)")
                }
            }
            .pickerStyle(.inline)
        }
        .accessibilityLabel("Video")
        .accessibilityValue(on ? "Meeting window" : "Off")
        .accessibilityIdentifier("meetings.sources.video")
    }
}

/// A small caption above a control.
struct SourceField<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xxs) {
            Text(title).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).accessibilityHidden(true)
            content
        }
    }
}

/// The source picker in a popover: the meeting app (default) or all apps.
struct ComputerAudioControl: View {
    let model: MeetingsModel
    let app: MeetingApp
    let targetBundleID: String?
    @State private var isPresented = false

    private var selected: MeetingSourceChoice.ComputerAudio { model.sourceChoice(for: app).computerAudio }

    var body: some View {
        let name = MeetingSourceText.computerAudioName(selected, app: app, targetBundleID: targetBundleID)
        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: DSSpacing.sm) {
                Text(name).font(DSTypography.body).foregroundStyle(DSColor.primaryText).lineLimit(1)
                Spacer(minLength: DSSpacing.xs)
                Image(systemName: "chevron.up.chevron.down")  // stock-chrome: disclosure indicator
                    .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            }
            .padding(.horizontal, DSSpacing.md)
            .frame(maxWidth: .infinity, minHeight: DSLayout.prominentControlHeight, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: DSRadius.medium).fill(DSColor.contentBackground))
            .overlay(RoundedRectangle(cornerRadius: DSRadius.medium).strokeBorder(DSColor.hairline))
            .contentShape(RoundedRectangle(cornerRadius: DSRadius.medium))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Computer audio")
        .accessibilityValue(name)
        .accessibilityIdentifier("meetings.sources.computer")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            ComputerAudioChoices(model: model, app: app, targetBundleID: targetBundleID) { isPresented = false }
        }
    }
}

/// "Records: Google Chrome" on a call that has no source controls of its own, with the way to change it.
struct RecordsLine: View {
    let model: MeetingsModel
    let app: MeetingApp
    let targetBundleID: String?
    let identifier: String
    @State private var isPresented = false

    var body: some View {
        HStack(spacing: DSSpacing.xs) {
            Text(MeetingSourceText.records(model.sourceChoice(for: app), app: app, targetBundleID: targetBundleID))
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .accessibilityIdentifier(identifier)
            Button("Change") { isPresented.toggle() }
                .buttonStyle(.link).font(DSTypography.caption)
                .accessibilityLabel("Change the computer audio for \(app.title)")
                .accessibilityIdentifier(identifier + ".change")
                .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                    ComputerAudioChoices(model: model, app: app, targetBundleID: targetBundleID) { isPresented = false }
                }
        }
    }
}

/// The popover's content: what the next capture of this app hears.
struct ComputerAudioChoices: View {
    let model: MeetingsModel
    let app: MeetingApp
    let targetBundleID: String?
    let dismiss: () -> Void

    private var selected: MeetingSourceChoice.ComputerAudio { model.sourceChoice(for: app).computerAudio }

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            Text("Computer audio").font(DSTypography.headline).accessibilityAddTraits(.isHeader)
            choice(.meetingApp, MeetingSourceText.meetingAppName(app, targetBundleID: targetBundleID))
            choice(.allApps, "All apps")
            Divider()
            Text(MeetingSourceText.computerAudioNote(selected, app: app, targetBundleID: targetBundleID))
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DSSpacing.md)
        .frame(width: 280, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.sources.computer.picker")
    }

    private func choice(_ value: MeetingSourceChoice.ComputerAudio, _ title: String) -> some View {
        Button {
            model.chooseComputerAudio(value, for: app)
            dismiss()
        } label: {
            HStack(spacing: DSSpacing.sm) {
                Image(systemName: selected == value ? "largecircle.fill.circle" : "circle")  // stock-chrome: radio indicator
                    .foregroundStyle(selected == value ? DSColor.accent : DSColor.secondaryText)
                Text(title).font(DSTypography.body)
                Spacer(minLength: 0)
            }
            .frame(minHeight: DSLayout.minControlHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.dsHover(shape: .rounded(DSRadius.small)))
        .accessibilityAddTraits(selected == value ? .isSelected : [])
        .accessibilityIdentifier("meetings.sources.computer.\(value.rawValue)")
    }
}
