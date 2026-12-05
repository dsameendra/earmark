// glass-layer: floater (the optional floating meeting controls: the one glass surface of their own window)
import AppKit
import DesignSystem
import FeatureSupport
import Observation
import SwiftUI

// The optional companion: a small panel over other apps while a meeting is captured. It deviates from the HIG Panels
// guidance on purpose (shown while the app is inactive, with a field to type in), as the caption panel does. It is not
// hidden from screen sharing, and nothing here claims so; it is off until the user turns it on.

/// Never main, and key only when the note field needs it, so the meeting app keeps focus.
private final class CompanionPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Shows and hides the companion as the meeting, the setting and the front app change.
@MainActor
public final class MeetingCompanionController {
    private let model: MeetingsModel
    private var panel: NSPanel?
    private var observers: [any NSObjectProtocol] = []

    public init(model: MeetingsModel) {
        self.model = model
        let center = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.update() }
                })
        }
        follow()
    }

    static func shows(enabled: Bool, capturing: Bool, appActive: Bool, closed: Bool) -> Bool {
        enabled && capturing && !appActive && !closed
    }

    private func follow() {
        withObservationTracking {
            _ = (model.companionEnabled, model.isCapturing, model.isCompanionClosed)
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.update()
                self?.follow()
            }
        }
    }

    private func update() {
        let wanted = Self.shows(
            enabled: model.companionEnabled, capturing: model.isCapturing, appActive: NSApplication.shared.isActive,
            closed: model.isCompanionClosed)
        if wanted, panel == nil {
            show()
        } else if !wanted, let shown = panel {
            // Released, so its level polling stops with it.
            shown.orderOut(nil)
            shown.contentViewController = nil
            panel = nil
        }
    }

    private func show() {
        let panel = CompanionPanel(
            contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        let content = NSHostingController(rootView: CompanionView(model: model))
        content.sizingOptions = .preferredContentSize
        panel.contentViewController = content
        panel.setContentSize(content.view.fittingSize)
        if !panel.setFrameUsingName("EarmarkCompanion"), let screen = NSScreen.main {
            let visible = screen.visibleFrame
            panel.setFrameTopLeftPoint(NSPoint(x: visible.maxX - panel.frame.width - 20, y: visible.maxY - 20))
        }
        panel.setFrameAutosaveName("EarmarkCompanion")
        panel.orderFrontRegardless()
        self.panel = panel
    }
}

/// Timer, levels, captions, video state, bookmark, a quick note, Stop and Open.
struct CompanionView: View {
    let model: MeetingsModel
    @State private var levels: MeetingLevels?

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            header
            state
            if let levels {
                meter("Microphone", levels.microphone, id: "companion.level.microphone")
                meter("Computer audio", levels.computer, id: "companion.level.computer")
            }
            MeetingWarnings(model: model)
            Divider()
            Toggle(
                "Show transcript",
                isOn: Binding(get: { model.showsTranscriptPanel }, set: { model.setShowsTranscriptPanel($0) })
            )
            .toggleStyle(.switch).controlSize(.small)
            .accessibilityIdentifier("companion.showTranscript")
            OverlayToggle(model: model, identifier: "companion.overlay")
            note
            actions
        }
        .padding(DSSpacing.md)
        .frame(width: 280)
        .dsGlass(.regular, radius: DSRadius.panel)
        .task {
            while !Task.isCancelled {
                levels = await model.levels()
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Earmark meeting controls")
        .accessibilityIdentifier("companion")
    }

    private var header: some View {
        HStack(spacing: DSSpacing.sm) {
            Text(model.meetingTitle.isEmpty ? model.currentMeeting?.app.occurrenceName ?? "Meeting" : model.meetingTitle)
                .font(DSTypography.headline).lineLimit(1)
            Spacer(minLength: DSSpacing.xs)
            if case .capturing(_, _, let since) = model.captureState { MeetingTimer(since: since) }
            Button("Close", systemImage: "xmark") { model.closeCompanion() }  // stock-chrome: close glyph
                .labelStyle(.iconOnly).buttonStyle(.dsHoverIcon)
                .help("Close for this meeting")
                .accessibilityIdentifier("companion.close")
        }
    }

    private var state: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xxs) {
            if case .capturing(_, let mode, _) = model.captureState {
                MeetingStateLabel(mode: mode, video: model.isRecordingVideo)
            }
            if model.videoState != .off && model.videoState != .unavailable {
                Label(model.videoState.title, systemImage: "video")  // stock-chrome: video glyph
                    .font(DSTypography.caption)
                    .accessibilityIdentifier("companion.video")
            }
        }
    }

    private func meter(_ title: String, _ value: Double, id: String) -> some View {
        VStack(alignment: .leading, spacing: DSSpacing.xxs) {
            Text(title).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            ProgressView(value: value).progressViewStyle(.linear)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title + " level")
        .accessibilityValue("\(Int(value * 100)) percent")
        .accessibilityIdentifier(id)
    }

    @ViewBuilder private var note: some View {
        if model.workspace != nil {
            TextField(
                "Quick note, then Return",
                text: Binding(get: { model.quickNoteDraft }, set: { model.quickNoteDraft = $0 })
            )
            .textFieldStyle(.roundedBorder)
            .onSubmit { Task { await model.saveQuickNote() } }
            .accessibilityIdentifier("companion.note")
        }
    }

    private var actions: some View {
        HStack(spacing: DSSpacing.sm) {
            Button("Open Earmark") { open() }.accessibilityIdentifier("companion.open")
            Spacer(minLength: DSSpacing.xs)
            Button("Bookmark", systemImage: "bookmark") { Task { await model.bookmark() } }  // stock-chrome: bookmark glyph
                .labelStyle(.iconOnly).help("Bookmark this moment")
                .accessibilityIdentifier("companion.bookmark")
            Button("Stop", systemImage: MeetingsSymbol.stop) { Task { await model.stopCapture() } }
                .buttonStyle(.borderedProminent).tint(DSColor.recording)  // no glass inside the glass panel
                .accessibilityIdentifier("companion.stop")
        }
    }

    private func open() {
        model.showMeetingScreen()
        model.navigate?()
        NSApplication.shared.activate()
    }
}
