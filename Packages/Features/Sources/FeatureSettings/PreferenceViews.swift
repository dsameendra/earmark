import AppCore
import AppKit
import DesignSystem
import FeatureSupport
import SwiftUI
import UniformTypeIdentifiers

struct GeneralSettingsView: View {
    let model: GeneralSettingsModel
    var checkForUpdates: (@MainActor @Sendable () -> Void)?
    var automaticUpdateChecks: (@MainActor @Sendable () -> Bool)?
    var setAutomaticUpdateChecks: (@MainActor @Sendable (Bool) -> Void)?
    @State private var checksAutomatically = false

    var body: some View {
        Form {
            Section("Startup") {
                Toggle(
                    "Launch Earmark at login",
                    isOn: Binding(get: { model.launchAtLogin }, set: { value in Task { await model.setLaunchAtLogin(value) } }))
                if let error = model.launchError { Text(error).font(DSTypography.caption).foregroundStyle(DSColor.danger) }
            }
            Section("Appearance") {
                Toggle(
                    "Show Dock icon",
                    isOn: Binding(get: { model.showDockIcon }, set: { value in Task { await model.setShowDockIcon(value) } })
                )
                .accessibilityHint("When off, Earmark lives in the menu bar only")
                Toggle("Show menu bar icon", isOn: model.showMenuBarIcon.binding)
                Toggle(
                    "Keep running in the menu bar when the window closes",
                    isOn: Binding(get: { model.keepRunning }, set: { value in Task { await model.setKeepRunning(value) } }))
            }
            Section {
                Picker(
                    "Default language",
                    selection: Binding(get: { model.languageKind }, set: { kind in Task { await model.setLanguageKind(kind) } })
                ) {
                    Text("English (default)").tag(LanguageModeKind.single)
                    Text("Auto-detect").tag(LanguageModeKind.autoDetect)
                    Text("Multilingual set").tag(LanguageModeKind.multilingual)
                }
            } header: {
                Text("Language")
            } footer: {
                Text("Choose specific languages and models in Languages.")
            }
            Section {
                Toggle("Ask before adding files", isOn: model.askBeforeAdding.binding)
                    .accessibilityIdentifier("settings.general.askBeforeAdding")
                Picker(
                    "Voice processing default",
                    selection: Binding(get: { model.voiceProcessingLevel }, set: { model.setVoiceProcessingLevel($0) })
                ) {
                    ForEach(VoiceProcessingLevel.allCases) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("settings.general.voiceProcessing")
            } header: {
                Text("Adding files")
            } footer: {
                Text(
                    "Choose the language, model and speaker options each time you add files. When off, the last choices are used. "
                        + VoiceProcessingText.explanation)
            }
            Section {
                Toggle("Show pinned items in the sidebar", isOn: model.showPinned.binding)
                    .accessibilityIdentifier("settings.general.showPinned")
                Toggle("Show folders at the top of the Library", isOn: model.showFolders.binding)
                    .accessibilityIdentifier("settings.general.showFolders")
                Picker("Group the Library by", selection: model.defaultGrouping.binding) {
                    Text("Nothing").tag("none")
                    Text("Date").tag("date")
                    Text("Folder").tag("folder")
                    Text("Type").tag("type")
                    Text("Language").tag("language")
                    Text("Tag").tag("tag")
                }
                .accessibilityIdentifier("settings.general.grouping")
            } header: {
                Text("Library and sidebar")
            } footer: {
                Text("Pin a folder or a transcript from its menu to keep it under Library in the sidebar.")
            }
            Section("Welcome") {
                Button("Show Welcome Again") { Task { await model.showWelcomeAgain() } }
                    .accessibilityIdentifier("settings.general.showWelcome")
                    .accessibilityHint("Reopens the first-run introduction")
            }
            Section("Updates") {
                Button("Check for Updates…") { checkForUpdates?() }
                    .disabled(checkForUpdates == nil).accessibilityIdentifier("settings.general.checkForUpdates")
                if setAutomaticUpdateChecks != nil {
                    Toggle(
                        "Check for updates automatically",
                        isOn: Binding(
                            get: { checksAutomatically },
                            set: {
                                checksAutomatically = $0
                                setAutomaticUpdateChecks?($0)
                            }))
                } else {
                    Text("Updates are not available for this build.").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                }
            }
            Section("Notifications") {
                Toggle("Allow notifications", isOn: model.notificationsEnabled.binding)
                Toggle("Notify when a file finishes transcribing", isOn: model.notifyJobCompleted.binding)
                    .disabled(!model.notificationsEnabled.value)
            }
        }
        .formStyle(.grouped)
        .task { await model.load() }
        .onAppear { checksAutomatically = automaticUpdateChecks?() ?? false }
    }
}

struct AudioSettingsView: View {
    let model: AudioSettingsModel
    @Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            if let gate = model.permissionGate, gate.isBlocked {
                Section {
                    PermissionGateBanner(model: gate, feature: "The microphone", identifier: "settings.audio.permission", embedded: true)
                }
            }
            Section {
                devicePicker("Microphone", pref: model.globalDevice, allowGlobal: false)
                    .disabled(model.isTestingMicrophone)
                    .accessibilityIdentifier("settings.audio.device")
                HStack {
                    ProgressView(value: Double(model.inputLevel)).frame(maxWidth: 220)
                        .accessibilityLabel("Input level").accessibilityValue("\(Int(model.inputLevel * 100)) percent")
                    Button(model.isTestingMicrophone ? "Stop test" : "Test microphone") {
                        Task {
                            if model.isTestingMicrophone { await model.stopMicrophoneTest() } else { await model.startMicrophoneTest() }
                        }
                    }
                    .disabled(!model.canTestMicrophone)
                    .accessibilityIdentifier("settings.audio.testMicrophone")
                }
                Text("Speak and watch the meter. The test listens locally, records nothing, and stops when you press Stop or leave this pane.")
                    .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                if let note = model.meterNote {
                    Text(note).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                        .accessibilityIdentifier("settings.audio.meterNote")
                }
                if let message = model.meterError {
                    Text(message).font(DSTypography.caption).foregroundStyle(DSColor.danger)
                        .accessibilityIdentifier("settings.audio.meterError")
                    if model.meterNeedsPermission, let url = model.microphoneSettingsURL {
                        Button("Open Microphone Settings") { openURL(url) }
                    }
                }
            } header: {
                Text("Input device")
            } footer: {
                Text("System default follows whichever input macOS uses, including when you plug in or switch headphones.")
            }
            Section {
                Toggle("Voice processing (echo cancellation, noise suppression)", isOn: model.voiceProcessing.binding)
                    .accessibilityIdentifier("settings.audio.voiceProcessing")
                Text(
                    "Cleans up your microphone for live captions and meetings. "
                        + "It can lower the volume of other audio while capturing. Turn it off if your voice sounds processed."
                )
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                if let warning = model.echoWarning {
                    Label { Text(warning) } icon: { DSIcon(DSSymbol.systemAudio) }
                        .font(DSTypography.caption).foregroundStyle(DSColor.warning)
                        .accessibilityIdentifier("settings.audio.echoWarning")
                }
            } header: {
                Text("Echo and noise")
            }
            Section {
                ForEach(MicrophonePreference.Feature.allCases, id: \.self) { feature in
                    VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                        devicePicker(LocalizedStringKey(feature.title), pref: pref(for: feature), allowGlobal: true)
                        Text(model.usage(for: feature)).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                            .accessibilityIdentifier("settings.audio.usage.\(feature)")
                    }
                }
            } header: {
                Text("Per-feature overrides")
            } footer: {
                Text(
                    "A feature set to \u{201C}Use global setting\u{201D} uses the microphone above. "
                        + "If a chosen device is unplugged, Earmark uses the system default and switches back when it returns.")
            }
        }
        .formStyle(.grouped)
        .task {
            await model.load()
            await model.observe()
        }
        // The banner is only on screen while blocked, so the gate is read here (it stays hidden until the first read).
        .task { await model.permissionGate?.load() }
        .onDisappear { Task { await model.stopMicrophoneTest() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            Task { await model.stopMicrophoneTest() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            // The Settings window closing does not always remove the pane; release the capture in that case too.
            if (note.object as? NSWindow)?.isKeyWindow == true { Task { await model.stopMicrophoneTest() } }
        }
    }

    private func pref(for feature: MicrophonePreference.Feature) -> Pref<String> {
        switch feature {
        case .live: model.liveDevice
        case .meetings: model.meetingsDevice
        case .dictation: model.dictationDevice
        }
    }

    private func devicePicker(_ title: LocalizedStringKey, pref: Pref<String>, allowGlobal: Bool) -> some View {
        Picker(title, selection: pref.binding) {
            Text(allowGlobal ? "Use global setting" : model.systemDefaultTitle).tag("")
            ForEach(model.inputs) { Text(model.label(for: $0)).tag($0.id) }
            if model.isMissing(pref.value) { Text(model.missingLabel(pref.value)).tag(pref.value) }
        }
    }
}

struct MeetingsSettingsView: View {
    let model: MeetingsSettingsModel
    let video: MeetingVideoLocationModel
    let cleanup: MeetingCleanupModel
    var diagnostics: MeetingDiagnosticsModel?

    var body: some View {
        Form {
            ForEach(MeetingApp.allCases, id: \.self) { app in
                MeetingAppSection(model: model, app: app)
            }
            Section {
                MeetingVideoQualityRow(model: model)
            } header: {
                Text("Video")
            }
            MeetingVideoLocationSection(model: video)
            if cleanup.isAvailable { MeetingCleanupSection(model: cleanup) }
            Section {
                AutoSlidesSettingsRows(model: model)
            } header: {
                Text("Slides from the recording")
            } footer: {
                Text("Captured pictures stay on this Mac. One goes to a cloud AI only if you attach it to a chat message.")
            }
            Section {
                ResumeWindowRow(model: model)
            } header: {
                Text("Connection loss")
            } footer: {
                Text("If the call drops, Earmark keeps the meeting and its microphone recording, and picks the same meeting up when the call returns. After this long it stops as usual.")
            }
            Section {
                Toggle("Show a one-time recording consent notice", isOn: model.consentNotice.binding)
                    .accessibilityIdentifier("settings.meetings.consent")
                LabeledContent("Audio and notes folder") {
                    Text(model.storageLocation.value.isEmpty ? (video.defaultFolder?.path ?? "Library default") : model.storageLocation.value)
                        .textSelection(.enabled).multilineTextAlignment(.trailing).foregroundStyle(DSColor.secondaryText)
                        .lineLimit(3).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.meetings.recordingsPath")
                }
            } header: {
                Text("Privacy & storage")
            } footer: {
                Text("Tell participants before recording. Recording laws vary by place.")
            }
            if let diagnostics, diagnostics.isAvailable { MeetingDiagnosticsSection(model: diagnostics) }
        }
        .formStyle(.grouped)
        .task {
            await model.load()
            await model.observe()
        }
    }
}

/// How long a meeting waits for its call to come back (N5).
private struct ResumeWindowRow: View {
    let model: MeetingsSettingsModel

    var body: some View {
        Picker("Wait for the call to return", selection: model.resumeMinutes.binding) {
            ForEach(Self.choices(including: model.resumeMinutes.value), id: \.self) { Text("\($0) minutes").tag($0) }
        }
        .accessibilityIdentifier("settings.meetings.resumeMinutes")
    }

    static func choices(including stored: Int) -> [Int] {
        let range = ConnectionResumeMachine.windowMinutes
        let clamped = Swift.min(Swift.max(stored, range.lowerBound), range.upperBound)
        return Array(Set([2, 5, 10, 15, 30, 60, clamped])).sorted()
    }
}

/// Automatic slide capture: on or off, how eager, and the most per meeting. Its own view so the rows follow the choices.
private struct AutoSlidesSettingsRows: View {
    let model: MeetingsSettingsModel

    var body: some View {
        Toggle("Capture slides automatically", isOn: model.autoSlides.binding)
            .accessibilityIdentifier("settings.meetings.autoSlides")
        Text("While video is recorded, Earmark saves a slide when the picture changes and holds still. It ignores the cursor, speaker highlights and gallery tiles.")
            .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
        Picker("Sensitivity", selection: model.autoSlidesSensitivity.binding) {
            ForEach(SlideCaptureSensitivity.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .disabled(!model.autoSlides.value)
        .accessibilityIdentifier("settings.meetings.autoSlides.sensitivity")
        Text("Low saves only new slides. High also saves smaller changes.")
            .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
        Picker("Most captures in one meeting", selection: model.autoSlidesMaximum.binding) {
            ForEach(Self.maximums(including: model.autoSlidesMaximum.value), id: \.self) { Text("\($0)").tag($0) }
        }
        .disabled(!model.autoSlides.value)
        .accessibilityIdentifier("settings.meetings.autoSlides.maximum")
        Text("Capture pauses at the limit. Nothing is deleted.")
            .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
    }

    /// The offered limits, plus a stored value that is not one of them.
    static func maximums(including stored: Int) -> [Int] {
        Array(Set([25, 50, 100, 200, 500, stored])).sorted()
    }
}

/// Its own view so the estimate follows the choice.
private struct MeetingVideoQualityRow: View {
    let model: MeetingsSettingsModel

    var body: some View {
        Picker("Quality", selection: model.videoQuality.binding) {
            ForEach(MeetingVideoQuality.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .accessibilityIdentifier("settings.meetings.videoQuality")
        Text(model.videoQuality.value.estimate + ". A still screen usually comes in lower. Applies to video started from now on.")
            .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            .accessibilityIdentifier("settings.meetings.videoEstimate")
    }
}

/// One app's audio sources: microphone, computer audio and, for several apps, which ones.
private struct MeetingSourceRows: View {
    let model: MeetingsSettingsModel
    let app: MeetingApp
    @State private var picker: SourcePickerModel?

    // Written out for Swift 6.3, where a private property makes the memberwise initialiser private.
    init(model: MeetingsSettingsModel, app: MeetingApp) {
        self.model = model
        self.app = app
    }

    var body: some View {
        let choice = model.sourceChoice(for: app)
        let id = app.rawValue
        Toggle(
            "Microphone",
            isOn: Binding(get: { choice.microphone }, set: { value in model.applySource(app) { $0.microphone = value } })
        )
        .accessibilityLabel("Microphone for \(app.title)")
        .accessibilityIdentifier("settings.meetings.\(id).microphone")
        LabeledContent("Computer audio") {
            HStack(spacing: DSSpacing.sm) {
                Text(model.computerAudioName(for: app)).foregroundStyle(DSColor.secondaryText)
                    .accessibilityIdentifier("settings.meetings.\(id).computer.value")
                Button("Choose…") { picker = model.makeSourcePicker(for: app) }
                    .accessibilityLabel("Choose the computer audio for \(app.title)")
                    .accessibilityIdentifier("settings.meetings.\(id).computer")
                    .popover(isPresented: Binding(get: { picker != nil }, set: { if !$0 { picker = nil } }), arrowEdge: .bottom) {
                        if let picker { popover(picker) }
                    }
            }
        }
        if app.isBrowserCall {
            Text("Captures all of that browser, including other tabs.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
        }
        if !choice.isValid {
            Text("Choose a microphone or computer audio")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .accessibilityIdentifier("settings.meetings.\(id).invalid")
        }
    }

    private func popover(_ shown: SourcePickerModel) -> some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            SourcePickerView(model: shown) {
                picker = nil
                Task { await model.finishSourcePicker(shown, for: app) }
            }
            Button(app.isBrowserCall ? "Use the browser in the call" : "Use the meeting app") {
                picker = nil
                model.useMeetingApp(for: app)
            }
            .accessibilityIdentifier("settings.meetings.\(app.rawValue).computer.meetingApp")
        }
        .padding(DSSpacing.md)
        .frame(width: 320)
    }
}

/// One meeting app's settings. It is its own view so it reads the policy in its own body and redraws when it changes.
private struct MeetingAppSection: View {
    let model: MeetingsSettingsModel
    let app: MeetingApp
    @State private var keyword = ""

    var body: some View {
        let policy = model.policy(for: app)
        let id = app.rawValue
        Section(app.title) {
            Picker(
                "When a meeting starts",
                selection: Binding(get: { policy.behavior }, set: { value in model.apply(app) { $0.behavior = value } })
            ) {
                ForEach(MeetingBehavior.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .accessibilityIdentifier("settings.meetings.\(id).behavior")
            Stepper(
                "After the call ends, wait \(Int(policy.autoStopGraceSeconds)) seconds, then count down to stop",
                value: Binding(get: { policy.autoStopGraceSeconds }, set: { value in model.apply(app) { $0.autoStopGraceSeconds = value } }),
                in: 0...300, step: 5
            )
            .accessibilityIdentifier("settings.meetings.\(id).grace")
            MeetingSourceRows(model: model, app: app)
            Toggle("Record video automatically", isOn: Binding(get: { policy.recordVideo }, set: { value in model.apply(app) { $0.recordVideo = value } }))
                .accessibilityLabel("Record video for \(app.title)")
                .accessibilityIdentifier("settings.meetings.\(id).recordVideo")
            Text(MeetingVideoText.automaticCost)
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .accessibilityIdentifier("settings.meetings.\(id).videoCost")
            quietHours(policy)
            exclusions(policy)
        }
    }

    private func quietHours(_ policy: MeetingPolicy) -> some View {
        let range = policy.quietHours
        let id = app.rawValue
        return VStack(alignment: .leading) {
            Toggle(
                "Quiet hours (no automatic recording)",
                isOn: Binding(get: { range != nil }, set: { on in model.apply(app) { $0.quietHours = on ? 22...24 : nil } })
            )
            .accessibilityLabel("Quiet hours for \(app.title)")
            .accessibilityIdentifier("settings.meetings.\(id).quietHours")
            if let range {
                HStack {
                    Stepper(
                        "From \(range.lowerBound):00",
                        value: Binding(
                            get: { range.lowerBound },
                            set: { value in model.apply(app) { $0.quietHours = value...max(value, range.upperBound) } }), in: 0...23)
                    Stepper(
                        "To \(range.upperBound):00",
                        value: Binding(
                            get: { range.upperBound },
                            set: { value in model.apply(app) { $0.quietHours = min(range.lowerBound, value)...value } }), in: 0...24)
                }
            }
        }
    }

    private func exclusions(_ policy: MeetingPolicy) -> some View {
        let id = app.rawValue
        return VStack(alignment: .leading) {
            HStack {
                TextField("Exclude meetings whose title contains…", text: $keyword)
                    .onSubmit { add() }
                    .accessibilityIdentifier("settings.meetings.\(id).keyword")
                Button("Add") { add() }.disabled(keyword.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("settings.meetings.\(id).addKeyword")
            }
            ForEach(policy.excludedKeywords, id: \.self) { word in
                HStack {
                    Text(word)
                    Spacer()
                    Button("Remove", systemImage: "minus.circle") { model.apply(app) { $0.excludedKeywords.removeAll { $0 == word } } }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("Remove \u{201C}\(word)\u{201D}")
                }
            }
        }
    }

    private func add() {
        let word = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        keyword = ""
        guard !word.isEmpty else { return }
        model.apply(app) { policy in
            if !policy.excludedKeywords.contains(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) { policy.excludedKeywords.append(word) }
        }
    }
}

/// Renders a caption preset over a sample backdrop (live preview while editing).
struct CaptionPreview: View {
    let preset: CaptionPreset

    var body: some View {
        let text = Color(hex: preset.textColorHex)
        VStack(alignment: preset.alignment == .leading ? .leading : (preset.alignment == .trailing ? .trailing : .center)) {
            Text("Hello, this is how your captions will look.")
            if preset.visibleLines > 1 { Text("A second line appears here as people keep speaking.") }
        }
        .font(.system(size: min(preset.fontSize, 40), weight: Font.Weight(preset.fontWeight)))
        .foregroundStyle(text)
        .shadow(color: preset.textOutline ? .black : .clear, radius: preset.textOutline ? 2 : 0)
        .multilineTextAlignment(preset.alignment == .leading ? .leading : (preset.alignment == .trailing ? .trailing : .center))
        .padding(DSSpacing.lg)
        .frame(maxWidth: .infinity)
        .background {
            switch preset.background {
            case .liquidGlass:
                RoundedRectangle(cornerRadius: preset.cornerRadius).fill(.ultraThinMaterial).opacity(preset.backgroundOpacity)
            case .solid: RoundedRectangle(cornerRadius: preset.cornerRadius).fill(Color.black.opacity(preset.backgroundOpacity))
            case .none: Color.clear
            }
        }
        .padding(DSSpacing.lg)
        .background(LinearGradient(colors: [.indigo.opacity(0.5), .teal.opacity(0.4)], startPoint: .topLeading, endPoint: .bottomTrailing))
        .clipShape(RoundedRectangle(cornerRadius: DSRadius.medium))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Caption preview, \(preset.name)")
    }
}

extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        self.init(
            red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}

extension Font.Weight {
    /// Maps a 0...1 weight (AppKit-style, 0.4 ≈ medium) onto SwiftUI's weights.
    init(_ value: Double) {
        switch value {
        case ..<0.1: self = .light
        case ..<0.3: self = .regular
        case ..<0.5: self = .medium
        case ..<0.65: self = .semibold
        default: self = .bold
        }
    }
}

struct LiveCaptionsSettingsView: View {
    let model: CaptionPresetsModel
    let placement: OverlayPlacementSettingsModel

    var body: some View {
        @Bindable var model = model
        Form {
            OverlayPlacementSection(model: placement)
            Section("Presets") {
                Picker("Preset", selection: Binding(get: { model.draft.id }, set: { id in Task { await model.select(id) } })) {
                    ForEach(model.presets) { Text($0.isBuiltIn ? "\($0.name) (built in)" : $0.name).tag($0.id) }
                }
                HStack {
                    Button("New preset") { Task { await model.newPreset() } }
                    Button("Duplicate") { Task { await model.duplicateDraft() } }
                    Button("Delete", role: .destructive) { Task { await model.deleteDraft() } }.disabled(!model.isDraftEditable)
                }
                CaptionPreview(preset: model.draft)
            }
            Section {
                TextField("Name", text: $model.draft.name).disabled(!model.isDraftEditable)
                Slider(value: $model.draft.fontSize, in: 12...72) { Text("Font size \(Int(model.draft.fontSize)) pt") }
                Stepper("Visible lines: \(model.draft.visibleLines)", value: $model.draft.visibleLines, in: 1...6)
                Picker("Background", selection: $model.draft.background) {
                    Text("Liquid Glass").tag(CaptionPreset.Background.liquidGlass)
                    Text("Solid").tag(CaptionPreset.Background.solid)
                    Text("None").tag(CaptionPreset.Background.none)
                }
                Slider(value: $model.draft.backgroundOpacity, in: 0...1) { Text("Background opacity") }
                Picker("Alignment", selection: $model.draft.alignment) {
                    Text("Left").tag(CaptionPreset.Alignment.leading)
                    Text("Center").tag(CaptionPreset.Alignment.center)
                    Text("Right").tag(CaptionPreset.Alignment.trailing)
                }
                Toggle("Text outline", isOn: $model.draft.textOutline)
                Toggle("Speaker labels", isOn: $model.draft.showSpeakerLabels)
                Toggle("Language badge", isOn: $model.draft.showLanguageBadge)
                Toggle("Show translation", isOn: $model.draft.showTranslation)
            } header: {
                Text("Appearance")
            } footer: {
                if !model.isDraftEditable { Text("Built-in presets can't be changed. Duplicate one to customise it.") }
            }
            .disabled(!model.isDraftEditable)
            .onChange(of: model.draft) { _, _ in Task { await model.saveDraft() } }
        }
        .formStyle(.grouped)
        .task {
            await model.load()
            await placement.load()
        }
        .onDisappear { Task { await placement.hideTestCaption() } }
    }
}

struct DictationSettingsView: View {
    let model: DictationSettingsModel

    var body: some View {
        Form {
            if let gate = model.permissionGate, gate.isBlocked {
                Section {
                    PermissionGateBanner(model: gate, feature: "Dictation", identifier: "settings.dictation.permission", embedded: true)
                }
            }
            Section {
                Picker("Hotkey behavior", selection: model.mode.binding) {
                    Text("Push to talk").tag(HotkeyMode.pushToTalk)
                    Text("Toggle").tag(HotkeyMode.toggle)
                }
                Picker("Insert text by", selection: model.insertion.binding) {
                    Text("Pasting").tag(TextInsertionMethod.pasteboardPaste)
                    Text("Accessibility typing").tag(TextInsertionMethod.accessibility)
                }
            } footer: {
                Text("Set the hotkey in Keyboard Shortcuts.")
            }
            Section("Cleanup") {
                Toggle("Remove filler words (um, uh)", isOn: model.removeFillers.binding)
                Toggle("Add punctuation and capitalisation", isOn: model.autoPunctuate.binding)
                Toggle("Translate before inserting", isOn: model.translateBeforeInsert.binding)
            }
            Section("History") {
                Stepper("Keep the last \(model.historySize.value) dictations", value: model.historySize.binding, in: 0...500, step: 10)
            }
        }
        .formStyle(.grouped)
        .task { await model.load() }
        .task { await model.permissionGate?.load() }
    }
}

struct AppearanceSettingsView: View {
    let model: AppearanceSettingsModel

    var body: some View {
        Form {
            Section("Text") {
                Slider(value: model.fontSize.binding, in: 11...28, step: 1) { Text("Font size \(Int(model.fontSize.value)) pt") }
                Slider(value: model.lineSpacing.binding, in: 0...16, step: 1) { Text("Line spacing \(Int(model.lineSpacing.value)) pt") }
                Text("Sample transcript text appears like this.")
                    .font(.system(size: model.fontSize.value)).lineSpacing(model.lineSpacing.value)
            }
            Section("Show") {
                Toggle("Timestamps", isOn: model.showTimestamps.binding)
                Toggle("Language badges", isOn: model.showLanguageBadges.binding)
                Toggle("Ignored segments (dimmed)", isOn: model.showIgnored.binding)
            }
        }
        .formStyle(.grouped)
        .task { await model.load() }
    }
}

struct TranslationSettingsView: View {
    /// Common translation targets by their display name, plus a previously typed code that is not in the list.
    private static func targetChoices(including stored: String) -> [(code: String, name: String)] {
        let codes = [
            "ar", "bn", "zh", "cs", "da", "nl", "en", "fi", "fr", "de", "el", "he", "hi", "hu", "id", "it", "ja", "ko", "ms", "no",
            "fa", "pl", "pt", "ro", "ru", "si", "es", "sv", "ta", "th", "tr", "uk", "ur", "vi",
        ]
        var all = codes
        if !stored.isEmpty, !codes.contains(stored) { all.append(stored) }
        let locale = Locale.current
        return all.map { code in (code, locale.localizedString(forLanguageCode: code) ?? code) }
            .sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
    }

    let model: TranslationSettingsModel
    let models: ModelManagerModel

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Defaults") {
                    Picker("Default target language", selection: model.targetLanguage.binding) {
                        Text("Ask each time").tag("")
                        ForEach(Self.targetChoices(including: model.targetLanguage.value), id: \.code) { choice in
                            Text(choice.name).tag(choice.code)
                        }
                    }
                    .help("The language translations default to. Choose Ask each time to pick it whenever you translate.")
                    .accessibilityIdentifier("settings.translation.target")
                    Picker("Engine", selection: model.engine.binding) {
                        ForEach(model.engineChoices) { choice in Text(choice.title).tag(choice.id).disabled(choice.isUnavailable) }
                    }.accessibilityIdentifier("settings.translation.engine")
                    Toggle("Allow non-commercial models (CC-BY-NC)", isOn: model.allowNonCommercial.binding)
                    Toggle("Keep translation as a parallel track", isOn: model.parallelTrack.binding)
                }
            }
            .formStyle(.grouped).scrollDisabled(true).fixedSize(horizontal: false, vertical: true)
            ModelsSettingsView(model: models, kinds: [.translation])
        }
        .task { await model.load() }
    }
}

struct ExportDefaultsView: View {
    let model: ExportDefaultsModel
    let obsidian: ObsidianSettingsModel
    @State private var presetName = ""

    var body: some View {
        let options = model.defaultOptions.value
        Form {
            Section("Defaults") {
                Picker("Format", selection: Binding(get: { options.format }, set: { value in model.mutateOptions { $0.format = value } })) {
                    ForEach(ExportFormat.allCases, id: \.self) { Text($0.rawValue.uppercased()).tag($0) }
                }
                Toggle(
                    "Include speakers",
                    isOn: Binding(get: { options.includeSpeakers }, set: { value in model.mutateOptions { $0.includeSpeakers = value } }))
                Toggle(
                    "Merge same speaker",
                    isOn: Binding(get: { options.mergeSameSpeaker }, set: { value in model.mutateOptions { $0.mergeSameSpeaker = value } }))
                Toggle(
                    "Include ignored segments",
                    isOn: Binding(get: { options.includeIgnored }, set: { value in model.mutateOptions { $0.includeIgnored = value } }))
            }
            Section("Export sheet") {
                Toggle("Remember my last export choices", isOn: model.rememberPack.binding)
                    .accessibilityIdentifier("settings.export.remember")
                Text("The sheet opens the way you left it. Names and places are never remembered.")
                    .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                if let remembered = model.rememberedPack, model.rememberPack.value {
                    LabeledContent("Included") { Text(ExportPackText.includedSummary(remembered)).multilineTextAlignment(.trailing) }
                        .accessibilityIdentifier("settings.export.rememberedIncluded")
                    LabeledContent("Formats") { Text(ExportPackText.formatsSummary(remembered)) }
                    LabeledContent("Several files") { Text(remembered.container == .zip ? "Zip" : "Folder") }
                }
                Button("Reset to Defaults") { Task { await model.forgetRememberedPack() } }
                    .disabled(model.rememberedPack == nil).accessibilityIdentifier("settings.export.resetRemembered")
            }
            Section("Presets") {
                ForEach(model.presets) { preset in
                    HStack {
                        Text(preset.name)
                        Text(preset.options.format.rawValue.uppercased()).font(DSTypography.badge).foregroundStyle(DSColor.secondaryText)
                        Spacer()
                        Button("Use") { Task { await model.apply(preset) } }
                        Button("Delete", systemImage: "minus.circle") { Task { await model.delete(preset.id) } }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
                HStack {
                    TextField("Save current defaults as…", text: $presetName)
                    Button("Save") {
                        let name = presetName
                        presetName = ""
                        Task { await model.saveCurrentAsPreset(named: name) }
                    }
                    .disabled(presetName.isEmpty)
                }
                if let message = model.errorMessage { Text(message).foregroundStyle(DSColor.danger) }
            }
            ObsidianSettingsSection(model: obsidian)
        }
        .formStyle(.grouped)
        .task { await model.load() }
    }
}

struct StorageSettingsView: View {
    let model: StorageSettingsModel
    @State private var choosingFolder = false

    var body: some View {
        Form {
            Section("Storage used") {
                if let usage = model.breakdown {
                    LabeledContent("Library", value: ModelFormat.bytes(usage.library))
                        .accessibilityIdentifier("settings.storage.library")
                    LabeledContent("Models", value: ModelFormat.bytes(usage.models))
                        .accessibilityIdentifier("settings.storage.models")
                    LabeledContent("Recordings", value: ModelFormat.bytes(usage.recordings))
                        .accessibilityIdentifier("settings.storage.recordings")
                    LabeledContent("Caches", value: ModelFormat.bytes(usage.caches))
                        .accessibilityIdentifier("settings.storage.caches")
                    LabeledContent("Total") { Text(ModelFormat.bytes(usage.total)).fontWeight(.semibold) }
                        .accessibilityIdentifier("settings.storage.total")
                } else {
                    LabeledContent("Measuring") { ProgressView().controlSize(.small) }
                }
            }
            Section("Library") {
                LabeledContent("Location") {
                    Text(model.isDefaultLocation ? "Default (Application Support)" : model.libraryLocation.value)
                        .foregroundStyle(DSColor.secondaryText).lineLimit(1).truncationMode(.middle)
                        .accessibilityIdentifier("settings.storage.location")
                }
                HStack {
                    Button("Change…") { choosingFolder = true }
                        .disabled(model.isMoving)
                        .accessibilityIdentifier("settings.storage.change")
                    if !model.isDefaultLocation {
                        Button("Use Default Location") { Task { await model.proposeDefaultLocation() } }
                            .disabled(model.isMoving)
                            .accessibilityIdentifier("settings.storage.useDefault")
                    }
                    if model.isMoving { ProgressView().controlSize(.small) }
                }
                Text("Copied media, attached files and meeting recordings move with the library. The transcript database stays in Application Support.")
                    .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                if let message = model.errorMessage {
                    Label(message, systemImage: "exclamationmark.triangle").font(DSTypography.caption).foregroundStyle(DSColor.danger)
                        .accessibilityIdentifier("settings.storage.error")
                }
                if let notice = model.movedNotice {
                    Text(notice).font(DSTypography.caption).accessibilityIdentifier("settings.storage.movedNotice")
                }
            }
            if model.hasThumbnails { thumbnailsSection }
            Section("Recently Deleted") {
                Picker("Keep deleted items for", selection: model.retentionDays.binding) {
                    ForEach(StorageSettingsModel.retentionChoices, id: \.self) { Text("\($0) days").tag($0) }
                }
                Button("Remove expired items now") { Task { await model.purgeExpiredNow() } }
                if let purged = model.lastPurged { Text("Removed \(purged) items.").font(DSTypography.caption) }
            }
            Section("Caches") {
                Button("Clear caches") { Task { await model.clearCaches() } }
                if let freed = model.lastFreedBytes { Text("Freed \(ModelFormat.bytes(freed)).").font(DSTypography.caption) }
            }
        }
        .formStyle(.grouped)
        .task {
            await model.load()
            await model.refreshThumbnailBytes()
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            Task { await model.proposeLocation(url) }
        }
        .confirmationDialog(
            "Move the library?",
            isPresented: Binding(get: { model.pendingMove != nil }, set: { if !$0 { model.cancelMove() } }),
            presenting: model.pendingMove
        ) { pending in
            Button("Move Library") { Task { await model.confirmMove(pending) } }
                .accessibilityIdentifier("settings.storage.confirmMove")
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text(
                "Earmark will move \(ModelFormat.bytes(pending.plan.bytes)) to \(pending.plan.destination.path). Don't quit Earmark or record a meeting until it finishes."
            )
        }
    }
}

extension StorageSettingsView {
    /// Thumbnails: on or off, the size of a recording's picture, what they take on disk, and Clear thumbnails.
    var thumbnailsSection: some View {
        Section("Thumbnails") {
            Toggle(
                "Show thumbnails",
                isOn: Binding(
                    get: { model.showThumbnails.value },
                    set: { on in
                        model.showThumbnails.update(on)
                        Task { await model.setShowThumbnails(on) }
                    })
            )
                .accessibilityIdentifier("settings.thumbnails.show")
            Text("Turn off before sharing your screen. Cards show a type glyph instead, nothing is made while it is off, and the pictures already saved are removed.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            Picker("Grid size", selection: model.thumbnailGridSize.binding) {
                Text("Comfortable").tag("comfortable")
                Text("Compact").tag("compact")
            }
            .accessibilityIdentifier("settings.thumbnails.gridSize")
            Picker("Recordings with slides", selection: model.prefersVideoFrame.binding) {
                Text("First slide").tag(false)
                Text("Video frame").tag(true)
            }
            .accessibilityIdentifier("settings.thumbnails.slides")
            LabeledContent("Thumbnail storage") {
                Text("\(ModelFormat.bytes(model.thumbnailBytes ?? 0)) used, limit \(ModelFormat.bytes(model.thumbnailLimit))")
                    .foregroundStyle(DSColor.secondaryText)
                    .accessibilityIdentifier("settings.thumbnails.size")
            }
            Button("Clear thumbnails") { Task { await model.clearThumbnails() } }
                .accessibilityIdentifier("settings.thumbnails.clear")
            Text("Kept on this Mac only. Removed with the transcript and when the library is moved. Made again when missing.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
        }
    }
}

struct PrivacySettingsView: View {
    let model: PermissionsSettingsModel
    var voiceProfiles: VoiceProfilesModel?
    @Environment(\.openURL) private var openURL

    var body: some View {
        Form {
            if let voiceProfiles, voiceProfiles.isAvailable { VoiceProfilesSection(model: voiceProfiles) }
            Section {
                ForEach(PermissionKind.allCases, id: \.self) { kind in
                    PermissionRow(
                        state: model.rowState(kind),
                        onRequest: {
                            Task {
                                let wasDenied = model.status(kind) == .denied
                                await model.request(kind)
                                if wasDenied, model.status(kind) != .granted { openURL(model.settingsURL(for: kind)) }
                            }
                        },
                        onOpenSettings: { openURL(model.settingsURL(for: kind)) },
                        onRecheck: { Task { await model.recheck(kind) } })
                }
            } header: {
                Text("Earmark asks for access only when a feature needs it.")
            } footer: {
                Text(
                    "Denied permissions never block the rest of the app. "
                        + "Network access is limited to model downloads and updates you choose."
                )
            }
        }
        .formStyle(.grouped)
        .task {
            await model.load()
            await model.observe()
        }
        // The user may have changed a switch in System Settings while Earmark was in the background.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.load() }
        }
    }
}
