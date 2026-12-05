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
            // Four in a row, else two and two: never three and one, and never so narrow that "Same as Settings" is cut.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: DSSpacing.sm) {
                    Group {
                        microphoneField
                        computerAudioField
                        videoField
                        languageField
                    }
                    .frame(minWidth: Self.fieldWidth, maxWidth: .infinity, alignment: .leading)
                }
                Grid(alignment: .topLeading, horizontalSpacing: DSSpacing.sm, verticalSpacing: DSSpacing.sm) {
                    GridRow {
                        microphoneField
                        computerAudioField
                    }
                    GridRow {
                        videoField
                        languageField
                    }
                }
            }
            note(
                MeetingSourceText.note(
                    model.sourceChoice(for: app), app: app, targetBundleID: targetBundleID,
                    followsChoice: model.transcriptFollowsChoice))
                .accessibilityIdentifier("meetings.sources.note")
            if model.sourceChoice(for: app).captionLanguage != nil {
                note("This language is also used for the transcript made after you stop.")
            }
            if model.policy(for: app).recordVideo {
                note(MeetingSourceText.videoOnNote(model.videoQuality))
                if let free = model.recordingFreeBytes {
                    note(model.videoQuality.roomNote(freeBytes: free))
                        .accessibilityIdentifier("meetings.sources.video.freeSpace")
                }
            }
        }
    }

    /// Wide enough for the longest standard value, "Same as Settings".
    private static let fieldWidth: CGFloat = 164

    private var microphoneField: some View { SourceField(title: "Microphone") { microphone } }
    private var computerAudioField: some View {
        SourceField(title: "Computer audio") { ComputerAudioControl(model: model, app: app, targetBundleID: targetBundleID) }
    }
    private var videoField: some View { SourceField(title: "Video") { video } }
    private var languageField: some View { SourceField(title: "Caption language") { language } }

    private func note(_ text: String) -> some View {
        Text(text).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Not a device: the microphone left out of this app's captures.
    private static let microphoneOff = "earmark.off"

    private var microphoneSelection: Binding<String> {
        Binding(
            get: { model.sourceChoice(for: app).microphone ? model.microphoneUID : Self.microphoneOff },
            set: { value in
                let on = value != Self.microphoneOff
                model.chooseMicrophoneOn(on, for: app)
                if on { model.chooseMicrophone(value) }
            })
    }

    private var microphone: some View {
        let shown = model.sourceChoice(for: app).microphone ? model.microphoneName : "Off"
        return DSMenuField(value: shown) {
            Picker("Microphone", selection: microphoneSelection) {
                Text("Off").tag(Self.microphoneOff).accessibilityIdentifier("meetings.sources.microphone.off")
                Text(model.globalMicrophoneTitle).tag("").accessibilityIdentifier("meetings.sources.microphone.global")
                ForEach(model.microphones) { device in
                    Text(device.name).tag(device.id).accessibilityIdentifier("meetings.sources.microphone.\(device.id)")
                }
            }
            .pickerStyle(.inline).labelsHidden()
        }
        .accessibilityLabel("Microphone")
        .accessibilityValue(shown)
        .accessibilityIdentifier("meetings.sources.microphone")
    }

    private var language: some View {
        let chosen = model.sourceChoice(for: app).captionLanguage
        let shown = chosen.map { TranscriptionLanguageChoice(mode: $0).title } ?? "Same as Settings"
        return DSMenuField(value: shown) {
            Picker(
                "Caption language",
                selection: Binding(get: { model.sourceChoice(for: app).captionLanguage }, set: { model.chooseCaptionLanguage($0, for: app) })
            ) {
                Text("Same as Settings").tag(LanguageMode?.none)
                    .accessibilityIdentifier("meetings.sources.language.settings")
                ForEach(model.languageChoices) { choice in
                    Text(choice.title).tag(LanguageMode?.some(choice.mode))
                        .accessibilityIdentifier("meetings.sources.language.\(choice.id)")
                }
            }
            .pickerStyle(.inline).labelsHidden()
        }
        .accessibilityLabel("Caption language")
        .accessibilityValue(shown)
        .accessibilityIdentifier("meetings.sources.language")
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
            .frame(maxWidth: .infinity, minHeight: DSMenuField<EmptyView>.height, alignment: .leading)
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
            choice(.off, "Off")
            Divider()
            Text(
                MeetingSourceText.note(
                    model.sourceChoice(for: app), app: app, targetBundleID: targetBundleID,
                    followsChoice: model.transcriptFollowsChoice))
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
