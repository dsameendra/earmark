import AppCore
import DesignSystem
import FeatureSupport
import SwiftUI

/// The source control ("Mic + Zoom") and its picker. Its own view: toolbar closures are not observation-tracked.
struct LiveSourceButton: View {
    @Bindable var model: LiveModel

    var body: some View {
        Button {
            if model.picker == nil { model.openSourcePicker() } else { model.picker = nil }
        } label: {
            DSToolbarLabel(LocalizedStringKey(model.sourceSummary), systemImage: DSSymbol.waveform.systemImageName)
        }
        .labelStyle(.titleAndIcon)
        .dsToolbarControl()
        .help("Choose what is captured")
        .accessibilityLabel("Source")
        .accessibilityValue(model.sourceSummary)
        .accessibilityIdentifier("live.source")
        .popover(isPresented: Binding(get: { model.picker != nil }, set: { if !$0 { model.picker = nil } }), arrowEdge: .bottom) {
            if let picker = model.picker {
                SourcePickerView(model: picker) { Task { await model.finishSourcePicker() } }
                    .padding(DSSpacing.md)
                    .frame(width: 320)
            }
        }
    }
}

/// While a meeting owns the session: hiding captions here never stops it.
struct HideCaptionsButton: View {
    let model: LiveModel

    var body: some View {
        let hidden = model.captionsHidden
        Button {
            Task { await model.setCaptionsHidden(!hidden) }
        } label: {
            DSToolbarLabel(hidden ? "Show captions" : "Hide captions", systemImage: "rectangle.bottomthird.inset.filled")
        }
        .labelStyle(.titleAndIcon)
        .dsToolbarControl()
        .help("The meeting carries on either way")
        .accessibilityIdentifier("live.hideCaptions")
    }
}

/// "Starting…", and the capture states that need attention, above the captions. Quiet is only in the Sources card.
struct LiveStateArea: View {
    let model: LiveModel
    @Environment(\.openURL) private var openURL

    // Written out for Swift 6.3, where a private property makes the memberwise initialiser private.
    init(model: LiveModel) { self.model = model }

    var body: some View {
        if model.state == .starting {
            HStack(spacing: DSSpacing.sm) {
                ProgressView().controlSize(.small)
                Text("Starting…").font(DSTypography.body)
                Spacer()
                Button("Stop") { Task { await model.stop() } }.accessibilityIdentifier("live.state.starting.stop")
            }
            .padding([.horizontal, .top], DSSpacing.lg)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("live.state.starting")
        } else if let health = model.captureHealth, health != .quiet {
            CaptureStateBanner(
                health: health, name: model.captureName, microphone: model.shownSelection.microphone, identifier: "live.state"
            ) { action in
                switch action {
                case .openSettings: openURL(model.permissionGate.settingsURL(for: .systemAudioRecording))
                case .retry: Task { await model.retryComputerAudio() }
                case .switchSource: model.openSourcePicker()
                case .stop: Task { await model.stop() }
                }
            }
            .padding([.horizontal, .top], DSSpacing.lg)
        }
    }
}

/// The side panel's Sources: each part, a meter per track while running, and each chosen app.
struct LiveSourcesCard: View {
    let model: LiveModel

    var body: some View {
        let selection = model.shownSelection
        let device = model.devices.first { $0.id == model.deviceUID }?.name ?? "System Default"
        row("Microphone", value: selection.microphone ? device : "Off", identifier: "live.sources.microphone")
        if model.isRunning, selection.microphone { LiveTrackMeter(model: model, computer: false) }
        row("Computer audio", value: AudioSourceText.computerName(selection.computerAudio), identifier: "live.sources.computer")
        if model.isRunning, selection.computerAudio != nil { LiveTrackMeter(model: model, computer: true) }
        ForEach(selection.computerAudio?.apps ?? []) { app in
            appRow(app, excluded: selection.computerAudio?.mode == .allExcept)
        }
        if let health = model.captureHealth, let message = CaptureStateText.message(for: health, name: model.captureName) {
            Text(message).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("live.sources.state")
        }
        Button("Change source…") { model.openSourcePicker() }
            .accessibilityIdentifier("live.sources.change")
    }

    private func row(_ title: String, value: String, identifier: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DSSpacing.sm) {
            Text(title).font(DSTypography.body)
            Spacer(minLength: DSSpacing.sm)
            Text(value).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }

    private func appRow(_ app: CapturedApp, excluded: Bool) -> some View {
        let info = model.audioApps.first { $0.bundleID == app.bundleID }
        let name = AudioSourceText.name(of: app)
        return HStack(spacing: DSSpacing.sm) {
            AppIconView(bundleURL: info?.bundleURL)
            Text(name).font(DSTypography.body).lineLimit(1)
            Spacer(minLength: DSSpacing.xs)
            if excluded {
                note("Left out")
            } else if info?.isPlaying == true {
                PlayingMark()
            } else if info?.isRunning == true {
                note("\(name) is quiet")
            } else {
                note("Not running")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("live.sources.app.\(app.bundleID)")
    }

    private func note(_ text: String) -> some View {
        Text(text).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
    }
}

/// A meter in its own view: levels change many times a second.
private struct LiveTrackMeter: View {
    let model: LiveModel
    let computer: Bool

    var body: some View {
        let level = (computer ? model.trackLevels.computer : model.trackLevels.microphone) ?? 0
        LevelMeter(level: level)
            .accessibilityLabel(computer ? "Computer audio level" : "Microphone level")
            .accessibilityValue("\(Int(level * 100)) percent")
            .accessibilityIdentifier(computer ? "live.levelMeter.computer" : "live.levelMeter.microphone")
    }
}
