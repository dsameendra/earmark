import AppCore
import DesignSystem
import FeatureSupport
import SwiftUI

/// Symbol names for the Meetings screen, reached by the view through this seam (rule A3).
enum MeetingsSymbol {
    static let transcriptOnly = "text.bubble"
    static let recorded = DSSymbol.record
    static let stop = "stop.fill"
    static let openTranscript = DSSymbol.library
    static let policy = DSSymbol.settings
    static let detect = DSSymbol.retry
    static let error = "exclamationmark.triangle"
    static let emptyState = DSSymbol.meetings
}

/// Meetings: the home (ready card, detection choices, past meetings) and, while a meeting is captured, its own screen.
public struct MeetingsView: View {
    private let model: MeetingsModel
    private let onOpenTranscript: (TranscriptID) -> Void

    public init(model: MeetingsModel, onOpenTranscript: @escaping (TranscriptID) -> Void = { _ in }) {
        self.model = model
        self.onOpenTranscript = onOpenTranscript
    }

    public var body: some View {
        Group {
            if model.showsMeetingScreen {
                LiveMeetingView(model: model, onOpenTranscript: onOpenTranscript)
            } else {
                MeetingsHomeView(model: model, onOpenTranscript: onOpenTranscript)
            }
        }
        .dsAnimation(.glide, value: model.showsMeetingScreen)
        .background(DSColor.paper)
        .navigationTitle("Meetings")
        .toolbar { policyToolbar }
        .task { await model.load() }
    }

    @ToolbarContentBuilder private var policyToolbar: some ToolbarContent {
        // Each control is its own View so it observes the model itself: reading it inside the toolbar builder's closures is
        // not tracked. Written out (not ForEach): Swift 6.3 (Xcode 26.x) cannot resolve a ForEach of ToolbarItems here.
        ToolbarItem { DetectMeetingsButton(model: model) }
        ToolbarItem { MeetingPolicyMenu(model: model) }
    }
}

/// "Detect meetings": looks again right now and lists every live call that can be transcribed. For a missed notification,
/// a muted join, or a call Earmark does not start on its own (Meet in a tab, a Discord channel).
struct DetectMeetingsButton: View {
    let model: MeetingsModel

    var body: some View {
        Button {
            Task { await model.detect() }
        } label: {
            DSToolbarLabel(model.isDetecting ? "Detecting…" : "Detect meetings", symbol: MeetingsSymbol.detect)
        }
        .labelStyle(.titleAndIcon)
        .dsToolbarControl()
        .disabled(model.isDetecting)
        .accessibilityIdentifier("meetings.detect")
        .help("Look for meetings that are running now (Zoom, Teams, Meet, Discord, other browser calls)")
    }
}

/// One "Detection" menu for what Earmark does when a meeting starts, per app. Flat sections (no submenus) with a checkmark on
/// the current choice. Four apps do not fit as four toolbar menus.
struct MeetingPolicyMenu: View {
    let model: MeetingsModel

    var body: some View {
        let summary = MeetingApp.allCases.map { "\($0.badgeTitle) \(model.policy(for: $0).behavior.title)" }.joined(separator: ", ")
        Menu {
            // An inline picker per app: the menu draws its own checkmark on the selected behaviour.
            ForEach(MeetingApp.allCases, id: \.self) { app in
                Section(app.title) {
                    Picker(app.title, selection: Binding(get: { model.policy(for: app).behavior }, set: { model.select($0, for: app) })) {
                        ForEach(MeetingBehavior.allCases, id: \.self) { behavior in
                            Text(behavior.title)
                                .tag(behavior)
                                .accessibilityIdentifier("meetings.policy.\(app.rawValue).\(behavior.rawValue)")
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            }
        } label: {
            DSToolbarLabel("Detection", symbol: MeetingsSymbol.policy)
        }
        .labelStyle(.titleAndIcon)
        .dsToolbarControl()
        .accessibilityIdentifier("meetings.policy")
        .accessibilityValue(summary)
        .help("What Earmark does when a Zoom, Teams, Meet or Discord meeting starts")
    }
}

// MARK: - Notices

struct ConsentReminder: View {
    var detail: String?
    let onDismiss: () -> Void
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DSSpacing.md) {
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Text(MeetingConsentModel.headline).font(DSTypography.headline)
                Text(MeetingConsentModel.message).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                if let detail { Text(detail).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText) }
            }
            Spacer()
            Button(MeetingConsentModel.acknowledgeTitle, action: onDismiss).accessibilityIdentifier("meetings.consentReminder.dismiss")
        }
        .padding(DSSpacing.md)
        .background(DSColor.contentBackground, in: RoundedRectangle(cornerRadius: DSRadius.medium))
        .overlay(RoundedRectangle(cornerRadius: DSRadius.medium).stroke(DSColor.hairline))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.consentReminder")
    }
}

struct ErrorBanner: View {
    let message: String
    let onDismiss: () -> Void
    var body: some View {
        HStack(spacing: DSSpacing.md) {
            Image(systemName: MeetingsSymbol.error).foregroundStyle(DSColor.danger).accessibilityHidden(true)
            Text(message).font(DSTypography.body)
            Spacer()
            Button("Dismiss", action: onDismiss).accessibilityIdentifier("meetings.error.dismiss")
        }
        .padding(DSSpacing.md)
        .background(DSColor.danger.opacity(0.12), in: RoundedRectangle(cornerRadius: DSRadius.medium))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.error")
    }
}

// MARK: - Capture notices

struct CaptureNoticeRow: View {
    let notice: String

    var body: some View {
        if MeetingNotice.isNeutral(notice) {
            Label(notice, systemImage: notice == MeetingNotice.microphoneChanged ? "mic" : "info.circle")  // stock-chrome: state glyph
                .font(DSTypography.caption)
                .foregroundStyle(DSColor.secondaryText)
                .accessibilityIdentifier("meetings.current.notice")
        } else {
            Label(notice, systemImage: "exclamationmark.triangle")  // stock-chrome: warning glyph
                .font(DSTypography.caption)
                .foregroundStyle(DSColor.danger)
                .accessibilityIdentifier("meetings.current.notice")
        }
    }
}

// MARK: - Live transcript

struct LiveTranscriptView: View {
    let lines: [CaptionLine]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: DSSpacing.sm) {
                    if lines.isEmpty {
                        Text("Listening for speech…").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    }
                    ForEach(lines) { line in
                        LiveLineRow(line: line).id(line.id)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 80, maxHeight: .infinity)
            .onChange(of: lines.last?.id) { if let id = lines.last?.id { proxy.scrollTo(id, anchor: .bottom) } }
        }
        .accessibilityIdentifier("meetings.liveTranscript")
    }
}

struct LiveLineRow: View {
    let line: CaptionLine

    var body: some View {
        let speaker = LiveSpeakerDisplay(line: line)
        HStack(alignment: .firstTextBaseline, spacing: DSSpacing.sm) {
            if speaker.isVisible {
                SpeakerChip(name: speaker.name, slot: speaker.slot)
                    .opacity(speaker.isProvisional ? 0.8 : 1)
                    .help(speaker.isProvisional ? "Provisional label. It may change when the meeting is finalized." : "")
                    .accessibilityValue(speaker.isProvisional ? "provisional" : "")
            }
            Text(line.text).font(DSTypography.body).foregroundStyle(line.isVolatile ? DSColor.secondaryText : DSColor.primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview("Meetings - empty") { MeetingsView(model: MeetingsModel(services: .preview())).frame(width: 760, height: 460) }

#Preview("Meetings - list") {
    MeetingsView(model: MeetingsModel(services: .preview(meetings: [Meeting(app: .zoom, startedAt: Date())]))).frame(
        width: 760, height: 460)
}

// MARK: - Other live calls

struct AvailableRow: View {
    let model: MeetingsModel
    let item: LiveMeetingCandidate

    var body: some View {
        let busy = model.captureState.isActive || !model.sourceChoice(for: item.app).isValid
        HStack(spacing: DSSpacing.md) {
            DSIcon(item.app.symbol)
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Text(item.label).font(DSTypography.body.weight(.medium))
                Text(item.detail).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                RecordsLine(model: model, app: item.app, targetBundleID: item.targetBundleID, identifier: "meetings.records.\(item.id)")
            }
            Spacer()
            Button("Transcribe") { Task { await model.startCapture(item, mode: .transcribeOnly) } }
                .disabled(busy)
                .accessibilityIdentifier("meetings.available.\(item.id).transcribe")
            Button("Transcribe and Record") { Task { await model.startCapture(item, mode: .transcribeAndRecord) } }
                .dsProminentButton().tint(DSColor.recording)
                .disabled(busy)
                .accessibilityIdentifier("meetings.available.\(item.id).record")
        }
        .padding(DSSpacing.md)
        .background(DSColor.contentBackground, in: RoundedRectangle(cornerRadius: DSRadius.medium))
        .overlay(RoundedRectangle(cornerRadius: DSRadius.medium).stroke(DSColor.hairline))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(item.label), available to transcribe")
        .accessibilityIdentifier("meetings.available.\(item.id)")
    }
}

struct NothingFound: View {
    let model: MeetingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            Text("No meeting found").font(DSTypography.body.weight(.medium))
            Text("Earmark looked at Zoom, Teams, Discord and your browsers. Join the call first, then try again.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            ForEach(model.scanNotes, id: \.self) { note in
                Text(note).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            }
        }
        .padding(DSSpacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DSColor.contentBackground, in: RoundedRectangle(cornerRadius: DSRadius.medium))
        .overlay(RoundedRectangle(cornerRadius: DSRadius.medium).stroke(DSColor.hairline))
        .accessibilityIdentifier("meetings.available.nothing")
    }
}

/// Shown when a browser call is listed as a plain "Browser call" because window titles cannot be read.
struct AccessibilityHint: View {
    var body: some View {
        HStack(spacing: DSSpacing.sm) {
            Text("To recognise Google Meet calls, allow Earmark in Accessibility.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                Link("Open Accessibility settings", destination: url).font(DSTypography.caption)
                    .accessibilityIdentifier("meetings.available.accessibility")
            }
        }
    }
}
