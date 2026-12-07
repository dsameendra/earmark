import AppCore
import DesignSystem
import FeatureSupport
import FeatureWorkspace
import SwiftUI

// MARK: - Shared meeting pieces

/// "Recording audio", "Recording audio and video" or "Transcribing only", never by colour alone.
struct MeetingStateLabel: View {
    let mode: MeetingCaptureMode
    let video: Bool

    var body: some View {
        let words = MeetingSourceText.captureState(recording: mode.recordsAudio, video: video)
        HStack(spacing: DSSpacing.xs) {
            if mode.recordsAudio {
                RecordingIndicator(label: LocalizedStringKey(words))
            } else {
                Text(words).font(DSTypography.badge)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(words)
        .accessibilityIdentifier("meetings.current.state")
    }
}

struct MeetingTimer: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            Text(Duration.seconds(max(0, context.date.timeIntervalSince(since))), format: .time(pattern: .hourMinuteSecond))
                .font(DSTypography.timestamp).foregroundStyle(DSColor.secondaryText)
        }
        .accessibilityIdentifier("meetings.current.elapsed")
    }
}

/// The ending countdown, the headphone hint and everything wrong with the running capture.
struct MeetingWarnings: View {
    let model: MeetingsModel

    var body: some View {
        ConnectionBanner(model: model)
        if let ending = model.ending, !model.waitExpired { endingNotice(ending) }
        if let hint = model.headphoneHint {
            Text(hint).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("meetings.current.headphoneHint")
        }
        ForEach(model.captureNotices.filter { $0 != stateMessage }, id: \.self) { CaptureNoticeRow(notice: $0) }
        MeetingCaptureStateRow(model: model)
        if model.videoState.problem != nil { VideoProblemRow(model: model) }
        if model.transcriptionPaused { TranscriptionPausedRow(model: model) }
        if model.captionsRunning && !model.showsLiveTranscript { CaptionTakeoverButton(model: model) }
    }

    /// The state banner says this one itself, with its actions.
    private var stateMessage: String? {
        guard let health = model.captureStatus.health else { return nil }
        return CaptureStateText.message(for: health, name: CaptureStateText.name(of: model.runningAudio))
    }

    private func endingNotice(_ ending: MeetingsModel.EndingCountdown) -> some View {
        HStack(spacing: DSSpacing.md) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let left = max(0, Int(ending.deadline.timeIntervalSince(context.date).rounded()))
                Text("Meeting ended, stopping in \(left) s").font(DSTypography.body).monospacedDigit()
            }
            Spacer(minLength: DSSpacing.sm)
            Button("Keep Recording") { Task { await model.keepRecordingAfterEnd() } }
                .accessibilityIdentifier("meetings.current.keepRecording")
        }
        .padding(DSSpacing.md)
        .background(DSColor.accentTint, in: RoundedRectangle(cornerRadius: DSRadius.medium))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.current.ending")
        .onAppear {
            let seconds = max(0, Int(ending.deadline.timeIntervalSinceNow.rounded()))
            AccessibilityNotification.Announcement("Meeting ended. Stopping in \(seconds) seconds. Keep recording to carry on.").post()
        }
    }
}

/// The computer-audio state with its actions: Retry, Switch source, Open System Settings. Stop is the screen's own.
struct MeetingCaptureStateRow: View {
    let model: MeetingsModel
    @Environment(\.openURL) private var openURL
    @State private var picker: SourcePickerModel?

    // Written out for Swift 6.3, where a private property makes the memberwise initialiser private.
    init(model: MeetingsModel) { self.model = model }

    var body: some View {
        if let health = model.captureStatus.health, case .capturing(let app, _, _) = model.captureState {
            let unknown = model.runningAudio?.isValid == false
            Group {
                if unknown {
                    HStack(spacing: DSSpacing.sm) {
                        Button("Choose the Browser") { openPicker(app) }
                            .accessibilityIdentifier("meetings.state.chooseBrowser")
                    }
                } else {
                    CaptureStateBanner(
                        health: health, name: CaptureStateText.name(of: model.runningAudio),
                        microphone: model.captureStatus.selection?.microphone ?? true, identifier: "meetings.state",
                        offered: [.openSettings, .retry, .switchSource]
                    ) { action in
                        switch action {
                        case .openSettings: openURL(model.systemAudioSettingsURL)
                        case .retry: Task { await model.retryComputerAudio() }
                        case .switchSource: openPicker(app)
                        case .stop: break
                        }
                    }
                }
            }
            .popover(isPresented: Binding(get: { picker != nil }, set: { if !$0 { picker = nil } }), arrowEdge: .bottom) {
                if let picker {
                    MeetingPickerContent(
                        model: model, picker: picker, app: app, targetBundleID: model.captureTargetBundleID, running: true
                    ) { self.picker = nil }
                }
            }
        }
    }

    private func openPicker(_ app: MeetingApp) {
        picker = model.makeSourcePicker(app, targetBundleID: model.captureTargetBundleID, running: true)
    }
}

/// What happened to the video, with the ways out. Never colour alone: a glyph and words.
struct VideoProblemRow: View {
    let model: MeetingsModel

    var body: some View {
        let state = model.videoState
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            Label(state.title, systemImage: state == .paused ? "pause.circle" : "exclamationmark.triangle")  // stock-chrome: video state glyph
                .font(DSTypography.body.weight(.medium))
            Text(state.problem ?? "").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if state.canRetry {
                // One under the other where the row is narrow (the floating controls), so neither label is cut.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DSSpacing.sm) { retryButtons }
                    VStack(alignment: .leading, spacing: DSSpacing.xs) { retryButtons }
                }
            }
        }
        .padding(DSSpacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DSColor.accentTint, in: RoundedRectangle(cornerRadius: DSRadius.medium))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.video.problem")
    }

    /// Whether the video was showing something picked, which cannot be found again as the meeting window can.
    private var wasPicked: Bool {
        if case .picked = model.videoDetail.source { return true }
        return false
    }

    @ViewBuilder private var retryButtons: some View {
        if model.canPickVideo {
            Button(MeetingVideoText.chooseAgain) { Task { await model.pickRunningVideo() } }
                .fixedSize().dsSecondaryButton()
                .accessibilityIdentifier("meetings.video.choose")
        }
        if !wasPicked {
            Button("Try the Meeting Window Again") { Task { await model.useMeetingWindow() } }
                .fixedSize().dsSecondaryButton()
                .accessibilityIdentifier("meetings.video.retry")
        } else if model.videoState != .windowClosed {
            // The same pick again: nothing else is recorded in its place.
            Button("Try Again") { Task { await model.setVideo(true) } }
                .fixedSize().dsSecondaryButton()
                .accessibilityIdentifier("meetings.video.retry")
        }
        Button("Turn Video Off") { Task { await model.setVideo(false) } }
            .fixedSize().dsSecondaryButton()
            .accessibilityIdentifier("meetings.video.turnOff")
    }
}

/// How loud one side is, as a bar and a spoken value.
struct MeetingLevelMeter: View {
    let title: String
    let value: Double
    let identifier: String
    /// Off where the controls above already name each side; the tooltip then says which meter it is.
    var showsTitle = true

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xxs) {
            if showsTitle { Text(title).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText) }
            ProgressView(value: value).progressViewStyle(.linear)
        }
        .help("\(title) level: \(Int(value * 100)) percent")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title + " level")
        .accessibilityValue("\(Int(value * 100)) percent")
        .accessibilityIdentifier(identifier)
    }
}

/// The running recording's meters. Its own view: the levels change many times a second and must not re-evaluate the
/// meeting screen. Nothing is shown while levels are unknown (nothing is being recorded).
struct MeetingLevelMeters: View {
    let model: MeetingsModel
    /// Prefix of the identifiers: `<prefix>.microphone` and `<prefix>.computer`.
    let identifier: String
    var stacked = false
    var showsTitles = true
    @State private var levels: MeetingLevels?

    var body: some View {
        let layout = stacked ? AnyLayout(VStackLayout(spacing: DSSpacing.sm)) : AnyLayout(HStackLayout(spacing: DSSpacing.lg))
        layout {
            if let levels {
                if model.captureChoice.microphone {
                    MeetingLevelMeter(title: "Microphone", value: levels.microphone, identifier: identifier + ".microphone", showsTitle: showsTitles)
                }
                if model.captureChoice.computerAudio != .off {
                    MeetingLevelMeter(title: "Computer audio", value: levels.computer, identifier: identifier + ".computer", showsTitle: showsTitles)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            while !Task.isCancelled {
                levels = await model.levels()
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }
}

/// Off, the meeting window or something picked, changeable while the meeting records.
struct LiveVideoControl: View {
    let model: MeetingsModel
    /// Fixed, so the menu keeps its width whatever it shows.
    private static let fieldWidth: CGFloat = 164

    private var value: String {
        guard model.videoState.isOn else { return "Off" }
        let source = model.videoDetail.source
        return source == .off ? "Meeting window" : source.title
    }

    private var status: String? {
        if model.videoDetail.awaitsBrowser { return MeetingVideoText.awaitingBrowser }
        let state = model.videoState
        guard state != .off, state != .unavailable else { return nil }
        // A problem has its own row with the same words; saying them twice only adds noise.
        guard state.problem == nil else { return nil }
        guard state == .recording else { return state.title }
        var words = [state.title]
        // The control already names a pick; the meeting window says which window was found.
        if model.videoDetail.source == .meetingWindow, let shown = model.videoDetail.shown { words.append(shown) }
        let bytes = model.videoDetail.bytes
        if bytes > 0 { words.append(bytes.formatted(.byteCount(style: .file))) }
        return words.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xxs) {
            Text("Video").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).accessibilityHidden(true)
            DSMenuField(value: value) {
                Toggle("Off", isOn: Binding(get: { value == "Off" }, set: { _ in Task { await model.setVideo(false) } }))
                    .accessibilityIdentifier("meetings.current.video.off")
                Toggle(
                    "Meeting window",
                    isOn: Binding(get: { value == "Meeting window" }, set: { _ in Task { await model.useMeetingWindow() } })
                )
                .accessibilityIdentifier("meetings.current.video.meetingWindow")
                if model.canPickVideo {
                    Button(MeetingVideoText.chooseSource) { Task { await model.pickRunningVideo() } }
                        .accessibilityIdentifier("meetings.current.video.choose")
                }
            }
            .frame(width: Self.fieldWidth)
            .disabled(model.videoState == .unavailable || !model.isRecording)
            .accessibilityLabel("Video")
            .accessibilityValue(value)
            .accessibilityIdentifier("meetings.current.video")
            if let status {
                Text(status).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    .accessibilityIdentifier("meetings.current.video.state")
            }
            if model.videoState.isOn, model.videoDetail.source.isWholeScreen {
                Text(MeetingVideoText.wholeScreen).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    .accessibilityIdentifier("meetings.current.video.wholeScreen")
            }
        }
        .fixedSize()
    }
}

/// Says what a paused transcript means for what is kept, with the way back.
struct TranscriptionPausedRow: View {
    let model: MeetingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            Label("Transcription paused", systemImage: "pause.circle")  // stock-chrome: pause glyph
                .font(DSTypography.body.weight(.medium))
            Text(MeetingSourceText.pausedNote(recording: model.isRecording))
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            Button("Resume Transcription") { Task { await model.setTranscriptionPaused(false) } }
                .dsSecondaryButton()
                .accessibilityIdentifier("meetings.transcription.resume")
        }
        .padding(DSSpacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DSColor.accentTint, in: RoundedRectangle(cornerRadius: DSRadius.medium))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.transcription.paused")
    }
}

/// The user's own captions hold the live session, so this meeting has no live transcript until they say so.
struct CaptionTakeoverButton: View {
    let model: MeetingsModel

    var body: some View {
        Button("Stop Captions and Transcribe This Meeting") { Task { await model.stopCaptionsAndTranscribe() } }
            .accessibilityIdentifier("meetings.current.takeOverCaptions")
    }
}

/// The floating caption overlay. Hiding it never stops transcription or recording.
/// The label of a switch in a stack of switches: one minimum width, so the switches line up in a column.
struct SwitchLabel: View {
    private let title: String
    init(_ title: String) { self.title = title }
    var body: some View { Text(title).frame(minWidth: 128, alignment: .leading) }
}

struct OverlayToggle: View {
    let model: MeetingsModel
    let identifier: String

    var body: some View {
        Toggle(
            isOn: Binding(get: { model.overlayEnabled ?? false }, set: { value in Task { await model.setOverlay(value) } })
        ) { SwitchLabel("Floating overlay") }
        .toggleStyle(.switch).controlSize(.small)
        .disabled(model.overlayEnabled == nil)
        .help(model.overlayEnabled == nil ? "The floating overlay is not available here" : "Captions over other windows")
        .accessibilityIdentifier(identifier)
    }
}

// MARK: - Running meeting screen

/// The running meeting: name, timer and Stop on top, notes in the middle, transcript, chat and slides beside them.
struct LiveMeetingView: View {
    let model: MeetingsModel
    let onOpenTranscript: (TranscriptID) -> Void
    /// Remembered across launches and windows (1.2.4 N1).
    @AppStorage(MeetingPanelWidth.storageKey) private var panelWidth = Double(MeetingPanelWidth.defaultWidth)
    @State private var rowWidth: CGFloat = 1000

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.md) {
            if let current = model.currentMeeting {
                LiveMeetingHeader(
                    model: model, current: current,
                    openTranscript: { Task { await openTranscript() } }, stop: { Task { await model.stopCapture() } })
                MeetingMessages(model: model)
                LiveMeetingSources(model: model, current: current)
                MeetingWarnings(model: model)
                HStack(alignment: .top, spacing: 0) {
                    MeetingNotesColumn(model: model)
                        .frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)
                    MeetingPanelDivider(storedWidth: $panelWidth, container: rowWidth, label: "\(model.inspectorTab.title) panel")
                        .frame(maxHeight: .infinity)
                    MeetingInspector(model: model)
                        .frame(width: inspectorWidth)
                        .frame(maxHeight: .infinity)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rowWidth = $0 }
                .frame(minHeight: 280, maxHeight: .infinity)
            }
        }
        .padding(DSSpacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Slides can be dropped anywhere on the meeting, and a PDF never reaches the window's "transcribe this file" drop.
        .dropDestination(for: URL.self) { urls, _ -> Bool in model.addSlides(urls) }
        .accessibilityElement(children: .contain)
        .environment(\.openMeetingTranscript, { [onOpenTranscript] id in onOpenTranscript(id) })
        .accessibilityLabel("Current meeting")
        .accessibilityIdentifier("meetings.current")
    }

    /// The panel's width: the remembered one, kept inside its limits for this window. Notes keep 420 points while the
    /// window allows it; in a narrow window the panel gives way to its 300 point minimum and the notes shrink after.
    private var inspectorWidth: CGFloat {
        MeetingPanelWidth.resolve(stored: panelWidth, container: rowWidth, gap: DSSpacing.md)
    }

    private func openTranscript() async {
        await model.workspace?.notes.flush()
        if let id = model.liveDraftID { onOpenTranscript(id) }
    }
}

struct LiveMeetingHeader: View {
    let model: MeetingsModel
    let current: CurrentMeeting
    let openTranscript: () -> Void
    let stop: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DSSpacing.md) {
                back
                MeetingTitleField(model: model, app: current.app).frame(minWidth: 160, maxWidth: 360)
                Spacer(minLength: DSSpacing.sm)
                state
                actions
            }
            VStack(alignment: .leading, spacing: DSSpacing.sm) {
                HStack(spacing: DSSpacing.md) {
                    back
                    MeetingTitleField(model: model, app: current.app)
                }
                HStack(spacing: DSSpacing.md) {
                    state
                    Spacer(minLength: DSSpacing.sm)
                    actions
                }
            }
        }
    }

    private var back: some View {
        Button { model.leaveMeetingScreen() } label: {
            Image(systemName: "chevron.backward").frame(width: 22, height: 22)  // stock-chrome: back chevron
        }
        .buttonStyle(.dsHoverIcon)
        .help("Back to Meetings. The meeting keeps running.")
        .accessibilityLabel("Back to Meetings")
        .accessibilityIdentifier("meetings.current.home")
    }

    @ViewBuilder private var state: some View {
        switch current.phase {
        case .capturing(let mode, let since):
            HStack(spacing: DSSpacing.sm) {
                MeetingStateLabel(mode: mode, video: model.isRecordingVideo)
                MeetingTimer(since: since)
            }
            .fixedSize()
        case .stopping:
            HStack(spacing: DSSpacing.sm) {
                ProgressView().controlSize(.small)
                Text("Finishing…").font(DSTypography.caption)
            }
        case .detected, .starting, .failed:
            EmptyView()
        }
    }

    private var actions: some View {
        HStack(spacing: DSSpacing.sm) {
            if case .capturing = current.phase {
                Button("Bookmark", systemImage: "bookmark") { Task { await model.bookmark() } }  // stock-chrome: bookmark glyph
                    .labelStyle(.iconOnly)
                    .help("Bookmark this moment")
                    .accessibilityIdentifier("meetings.current.bookmark")
                if model.liveDraftID != nil {
                    Button("Transcript View", symbol: MeetingsSymbol.openTranscript, action: openTranscript)
                        .help("The full transcript while the meeting runs")
                        .accessibilityIdentifier("meetings.current.workspace")
                }
                Button("Stop", systemImage: MeetingsSymbol.stop, action: stop)
                    .dsProminentButton().tint(DSColor.recording)
                    .accessibilityIdentifier("meetings.current.stop")
            }
        }
        .fixedSize()
    }
}

/// The meeting's name. Saved on Return and when the field loses focus; Escape puts the old name back.
struct MeetingTitleField: View {
    let model: MeetingsModel
    let app: MeetingApp
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(app.occurrenceName, text: Binding(get: { model.titleDraft }, set: { model.titleDraft = $0 }))
            .textFieldStyle(.roundedBorder)
            .font(DSTypography.headline)
            .focused($isFocused)
            .disabled(!model.isCapturing)
            .onSubmit { model.rename(model.titleDraft) }
            .onExitCommand {
                model.titleDraft = model.meetingTitle
                isFocused = false
            }
            .onChange(of: isFocused) { if !isFocused { model.rename(model.titleDraft) } }
            .onDisappear { model.rename(model.titleDraft) }
            .accessibilityLabel("Meeting name")
            .accessibilityIdentifier("meetings.current.title")
    }
}

/// What is being heard and recorded, and the two caption switches. Sources are chosen before the start.
struct LiveMeetingSources: View {
    let model: MeetingsModel
    let current: CurrentMeeting

    private var records: Bool {
        if case .capturing(let mode, _) = current.phase { return mode.recordsAudio }
        return false
    }

    /// As started, not as the ready card says now.
    private var choice: MeetingSourceChoice { model.captureChoice }

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: DSSpacing.xl) {
                    sources
                    Spacer(minLength: DSSpacing.sm)
                    captions
                }
                VStack(alignment: .leading, spacing: DSSpacing.sm) {
                    sources
                    captions
                }
            }
            if records { MeetingLevelMeters(model: model, identifier: "meetings.current.level", showsTitles: false).frame(maxWidth: 420) }
            // A readable measure: one line across the whole window is too long to follow.
            Text(note).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 640, alignment: .leading)
        }
        .padding(DSSpacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dsSolidSurface(.sheet, radius: DSRadius.large)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.current.sources")
    }

    private var sources: some View {
        HStack(alignment: .top, spacing: DSSpacing.xl) {
            SourceField(title: "Microphone") {
                SourceValueField(value: choice.microphone ? model.microphoneName : "Off")
                    .help("The microphone is chosen before the meeting starts")
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("meetings.current.source.microphone")
            }
            .frame(width: 180)
            if canChangeSource {
                SourceField(title: "Computer audio") {
                    ComputerAudioControl(
                        model: model, app: current.app, targetBundleID: model.captureTargetBundleID, running: true,
                        identifier: "meetings.current.source.computer")
                }
                .frame(maxWidth: 220)
            } else {
                fact("Computer audio", computerAudio, id: "computer")
            }
            LiveVideoControl(model: model)
        }
    }

    private var onlyApp: String? {
        guard model.transcriptFollowsChoice else { return nil }
        return MeetingSourceText.onlyHeard(model.runningAudio)
    }

    /// The choice as the meeting hears it now, which a change mid-meeting moves away from how it started.
    private var heardChoice: MeetingSourceChoice {
        var now = choice
        if let heard = model.runningAudio, heard.isValid { now.choose(heard, meetingApps: []) }
        return now
    }

    /// There is a computer track, and (for a transcribe-only meeting) a transcript that follows the choice.
    private var canChangeSource: Bool {
        model.runningAudio != nil && (records || model.transcriptFollowsChoice)
    }

    private var computerAudio: String {
        MeetingSourceText.runningComputerAudio(
            model.captureStatus.selection, choice: choice, app: current.app, targetBundleID: model.captureTargetBundleID)
    }

    private var note: String {
        let heard =
            records
            ? MeetingSourceText.note(
                heardChoice, app: current.app, targetBundleID: model.captureTargetBundleID,
                followsChoice: model.transcriptFollowsChoice)
            : MeetingSourceText.transcribeOnlyNote(heardChoice, onlyApp: onlyApp)
        guard records else { return heard }
        let sources = heard + " Turning microphone or computer audio on or off needs a stop and start; video can change at any time."
        guard model.videoState.isOn else { return sources }
        return sources + " " + MeetingSourceText.videoConsentNote(model.videoDetail.source)
    }

    private var captions: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            Toggle(
                isOn: Binding(get: { model.showsTranscriptPanel }, set: { model.setShowsTranscriptPanel($0) })
            ) { SwitchLabel("Show transcript") }
            .toggleStyle(.switch).controlSize(.small)
            .accessibilityIdentifier("meetings.current.showTranscript")
            if model.canPauseTranscription && !model.transcriptionPaused {
                Button("Pause Transcription") { Task { await model.setTranscriptionPaused(true) } }
                    .controlSize(.small)
                    .help("The recording carries on")
                    .accessibilityIdentifier("meetings.current.pauseTranscription")
            }
            OverlayToggle(model: model, identifier: "meetings.current.overlay")
            Toggle(isOn: Binding(get: { model.companionEnabled }, set: { model.setCompanion($0) })) { SwitchLabel("Floating controls") }
                .toggleStyle(.switch).controlSize(.small)
                .help("A small panel with Stop and a quick note, shown while Earmark is not in front")
                .accessibilityIdentifier("meetings.current.companion")
            if model.companionEnabled {
                Text("May appear if you share your screen.").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    .accessibilityIdentifier("meetings.current.companionWarning")
            }
        }
    }

    private func fact(_ title: String, _ value: String, id: String) -> some View {
        VStack(alignment: .leading, spacing: DSSpacing.xxs) {
            Text(title).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            Text(value).font(DSTypography.body.weight(.medium)).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("meetings.current.source.\(id)")
    }
}

/// The notes of the running meeting's transcript, the same page the transcript view shows.
struct MeetingNotesColumn: View {
    let model: MeetingsModel

    var body: some View {
        Group {
            if let workspace = model.workspace {
                WorkspaceNotesPage(workspace: workspace)
                    // The transcript view may have changed the page meanwhile.
                    .task { await workspace.notes.reloadIfClean() }
                    .onDisappear { Task { await workspace.notes.flush() } }
            } else if model.liveDraftID == nil {
                EmptyState(
                    systemImage: "note.text", title: "No notes for this meeting yet",
                    message: "Notes belong to the live transcript, and this meeting has none.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("meetings.current.noNotes")
            } else {
                Color.clear
            }
        }
        .dsSolidSurface(.sheet, radius: DSRadius.panel)
    }
}

/// Transcript, Chat and Slides beside the notes, from the same models the transcript view uses.
struct MeetingInspector: View {
    let model: MeetingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            DSSegmentedControl(
                selection: Binding(get: { model.inspectorTab }, set: { model.inspectorTab = $0 }),
                options: MeetingInspectorTab.allCases.map { .init($0.title, value: $0) }, identifier: "meetings.inspector.tabs")
                .frame(height: 30)
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(DSSpacing.sm)
        .dsSolidSurface(.sheet, radius: DSRadius.panel)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.current.inspector")
    }

    @ViewBuilder private var content: some View {
        switch model.inspectorTab {
        case .transcript: transcript
        case .chat:
            if let workspace = model.workspace {
                WorkspaceChatPage(workspace: workspace)
            } else {
                unavailable("Chat")
            }
        case .slides:
            if let workspace = model.workspace {
                WorkspaceLiveSlidesPage(
                    workspace: workspace, add: { model.addSlides($0) },
                    capture: model.canCaptureSlide ? { await model.captureSlide() } : nil,
                    captureMessage: model.captureSlideMessage, videoIsOn: model.videoState == .recording)
            } else {
                unavailable("Slides")
            }
        }
    }

    @ViewBuilder private var transcript: some View {
        if !model.showsTranscriptPanel {
            note("The transcript is hidden. Transcription carries on.")
        } else if model.showsLiveTranscript {
            LiveTranscriptView(lines: model.lines)
        } else {
            note("This meeting has no live transcript.")
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .padding(DSSpacing.xs)
            .accessibilityIdentifier("meetings.inspector.note")
    }

    private func unavailable(_ name: String) -> some View {
        note("\(name) belongs to the live transcript, and this meeting has none.")
    }
}

// MARK: - Back to the meeting

/// Shown under the transcript view while a meeting runs: what is happening, the way back, and Stop.
public struct MeetingReturnBar: View {
    private let model: MeetingsModel
    private let onReturn: () -> Void

    public init(model: MeetingsModel, onReturn: @escaping () -> Void) {
        self.model = model
        self.onReturn = onReturn
    }

    public var body: some View {
        if case .capturing(_, let mode, let since) = model.captureState {
            VStack(alignment: .leading, spacing: DSSpacing.sm) {
                MeetingWarnings(model: model)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: DSSpacing.md) {
                        state(mode, since)
                        Spacer(minLength: DSSpacing.sm)
                        controls
                    }
                    VStack(alignment: .leading, spacing: DSSpacing.sm) {
                        state(mode, since)
                        controls
                    }
                }
            }
            .padding(DSSpacing.md)
            .dsSolidSurface(.sheet, radius: DSRadius.large)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("meetings.return")
        }
    }

    private func state(_ mode: MeetingCaptureMode, _ since: Date) -> some View {
        VStack(alignment: .leading, spacing: DSSpacing.xxs) {
            HStack(spacing: DSSpacing.sm) {
                MeetingStateLabel(mode: mode, video: model.isRecordingVideo)
                MeetingTimer(since: since)
            }
            if let workspace = model.workspace { AutoSlidesChip(workspace: workspace, videoIsOn: model.videoState == .recording) }
        }
    }

    private var controls: some View {
        HStack(spacing: DSSpacing.md) {
            Toggle(
                "Show transcript",
                isOn: Binding(get: { model.showsTranscriptPanel }, set: { model.setShowsTranscriptPanel($0) })
            )
            .toggleStyle(.switch).controlSize(.small)
            .accessibilityIdentifier("meetings.return.showTranscript")
            OverlayToggle(model: model, identifier: "meetings.return.overlay")
            Button("Back to Meeting", action: onReturn).accessibilityIdentifier("meetings.return.back")
            Button("Stop", systemImage: MeetingsSymbol.stop) { Task { await model.stopCapture() } }
                .dsProminentButton().tint(DSColor.recording)
                .accessibilityIdentifier("meetings.return.stop")
        }
    }
}
