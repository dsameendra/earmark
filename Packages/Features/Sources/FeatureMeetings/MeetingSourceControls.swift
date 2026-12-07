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
            if model.videoChoice(for: app).isOn {
                note(MeetingSourceText.videoOnNote(model.videoChoice(for: app), quality: model.videoQuality))
                    .accessibilityIdentifier("meetings.sources.video.note")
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
        let choice = model.videoChoice(for: app)
        return DSMenuField(value: choice.title) {
            Toggle("Off", isOn: Binding(get: { model.videoChoice(for: app) == .off }, set: { _ in model.chooseVideo(false, for: app) }))
                .accessibilityIdentifier("meetings.sources.video.off")
            Toggle(
                "Meeting window",
                isOn: Binding(
                    get: { model.videoChoice(for: app) == .meetingWindow }, set: { _ in model.chooseVideo(true, for: app) })
            )
            .accessibilityIdentifier("meetings.sources.video.meetingWindow")
            if case .picked(let pick) = choice {
                Toggle(pick.label, isOn: .constant(true))
                    .accessibilityIdentifier("meetings.sources.video.picked")
            }
            if model.canPickVideo {
                Button(MeetingVideoText.chooseSource) { Task { await model.pickVideo(for: app) } }
                    .accessibilityIdentifier("meetings.sources.video.choose")
            }
            Divider()
            Picker("Quality", selection: Binding(get: { model.videoQuality }, set: { model.chooseVideoQuality($0) })) {
                ForEach(MeetingVideoQuality.allCases, id: \.self) { quality in
                    Text(quality.title).tag(quality).accessibilityIdentifier("meetings.sources.video.quality.\(quality.rawValue)")
                }
            }
            .pickerStyle(.inline)
        }
        .accessibilityLabel("Video")
        .accessibilityValue(choice.title)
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

/// A source that cannot change while the meeting runs, in the field style of the controls beside it (without the chevron).
struct SourceValueField: View {
    let value: String

    var body: some View {
        Text(value).font(DSTypography.body).foregroundStyle(DSColor.primaryText).lineLimit(1).truncationMode(.tail)
            .padding(.horizontal, DSSpacing.md)
            .frame(maxWidth: .infinity, minHeight: DSMenuField<EmptyView>.height, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: DSRadius.medium).fill(DSColor.contentBackground).opacity(0.5))
            .overlay(RoundedRectangle(cornerRadius: DSRadius.medium).strokeBorder(DSColor.hairline))
    }
}

/// The computer-audio control: a button that opens the source picker.
struct ComputerAudioControl: View {
    let model: MeetingsModel
    let app: MeetingApp
    let targetBundleID: String?
    /// The running meeting: the change applies to it alone.
    var running = false
    var identifier = "meetings.sources.computer"
    @State private var picker: SourcePickerModel?

    // Written out so Swift 6.3 never sees a memberwise initialiser narrowed by the private property.
    init(
        model: MeetingsModel, app: MeetingApp, targetBundleID: String?, running: Bool = false,
        identifier: String = "meetings.sources.computer"
    ) {
        self.model = model
        self.app = app
        self.targetBundleID = targetBundleID
        self.running = running
        self.identifier = identifier
    }

    private var name: String {
        if running { return AudioSourceText.computerName(model.runningAudio) }
        return MeetingSourceText.computerAudioName(model.sourceChoice(for: app), app: app, targetBundleID: targetBundleID)
    }

    var body: some View {
        Button {
            picker = picker == nil ? model.makeSourcePicker(app, targetBundleID: targetBundleID, running: running) : nil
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
        .accessibilityIdentifier(identifier)
        .popover(isPresented: Binding(get: { picker != nil }, set: { if !$0 { picker = nil } }), arrowEdge: .bottom) {
            if let picker {
                MeetingPickerContent(model: model, picker: picker, app: app, targetBundleID: targetBundleID, running: running) {
                    self.picker = nil
                }
            }
        }
    }
}

/// The popover's content: the shared picker, with what the choice means for a meeting.
struct MeetingPickerContent: View {
    let model: MeetingsModel
    let picker: SourcePickerModel
    let app: MeetingApp
    let targetBundleID: String?
    let running: Bool
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            SourcePickerView(model: picker) {
                dismiss()
                Task { await model.finishSourcePicker(picker, app: app, targetBundleID: targetBundleID, running: running) }
            }
            Text(footnote).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DSSpacing.md)
        .frame(width: 320, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.sources.computer.picker")
    }

    private var footnote: String {
        if running { return "Applies to this meeting only. Recording and live transcript switch together; any gap is kept as silence." }
        guard model.transcriptFollowsChoice else { return "The live transcript hears all computer audio." }
        return "Recording and live transcript use the same audio."
    }
}

/// "Records: Google Chrome" on a call that has no source controls of its own, with the way to change it.
struct RecordsLine: View {
    let model: MeetingsModel
    let app: MeetingApp
    let targetBundleID: String?
    let identifier: String
    @State private var picker: SourcePickerModel?

    init(model: MeetingsModel, app: MeetingApp, targetBundleID: String?, identifier: String) {
        self.model = model
        self.app = app
        self.targetBundleID = targetBundleID
        self.identifier = identifier
    }

    var body: some View {
        HStack(spacing: DSSpacing.xs) {
            Text(MeetingSourceText.records(model.sourceChoice(for: app), app: app, targetBundleID: targetBundleID))
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .accessibilityIdentifier(identifier)
            Button("Change") {
                picker = picker == nil ? model.makeSourcePicker(app, targetBundleID: targetBundleID, running: false) : nil
            }
            .buttonStyle(.link).font(DSTypography.caption)
            .accessibilityLabel("Change the computer audio for \(app.title)")
            .accessibilityIdentifier(identifier + ".change")
            .popover(isPresented: Binding(get: { picker != nil }, set: { if !$0 { picker = nil } }), arrowEdge: .bottom) {
                if let picker {
                    MeetingPickerContent(model: model, picker: picker, app: app, targetBundleID: targetBundleID, running: false) {
                        self.picker = nil
                    }
                }
            }
        }
    }
}
