import AppCore
import DesignSystem
import FeatureSupport
import SwiftUI

/// The call the hero card is about, most urgent first.
enum MeetingHero: Equatable {
    case current(CurrentMeeting)
    case banner(DetectedMeeting)
    case candidate(LiveMeetingCandidate)
    case none

    @MainActor static func pick(_ model: MeetingsModel) -> MeetingHero {
        let current = model.currentMeeting
        if let current, current.phase != .detected { return .current(current) }
        if let banner = model.bannerDetections.first { return .banner(banner) }
        if let current { return .current(current) }
        if let candidate = model.availableNow.first { return .candidate(candidate) }
        return .none
    }
}

/// Meetings home: the ready call, what happens when a meeting starts, and the past meetings.
struct MeetingsHomeView: View {
    let model: MeetingsModel
    let onOpenTranscript: (TranscriptID) -> Void
    @State private var width: CGFloat = 900

    var body: some View {
        VStack(spacing: 0) {
            PermissionGateBanner(model: model.permissionGate, feature: "Meeting capture", identifier: "meetings.permissions")
                .padding(.bottom, model.permissionGate.isBlocked ? DSSpacing.md : 0)
            ScrollView {
                MeetingsHomeContent(model: model, width: width, onOpenTranscript: onOpenTranscript)
                    .padding(DSSpacing.lg)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(DSSpacing.lg)
        .dsSolidSurface(.sheet, radius: DSRadius.panel)
        .dsPanelInset()
    }
}

/// Everything that scrolls on the home. Separate so it can be drawn without a window.
struct MeetingsHomeContent: View {
    let model: MeetingsModel
    let width: CGFloat
    let onOpenTranscript: (TranscriptID) -> Void

    private var isWide: Bool { width >= 860 }

    var body: some View {
        let hero = MeetingHero.pick(model)
        VStack(alignment: .leading, spacing: DSSpacing.lg) {
            MeetingMessages(model: model)
            if isWide {
                HStack(alignment: .top, spacing: DSSpacing.lg) {
                    heroColumn(hero)
                    DetectionChoices(model: model, columns: 1).frame(minWidth: 220, idealWidth: 260, maxWidth: 260)
                }
            } else {
                heroColumn(hero)
                DetectionChoices(model: model, columns: 2)
            }
            past
        }
        .dsAnimation(.settle, value: model.bannerDetections.map(\.id))
        .dsAnimation(.glide, value: model.pendingRecording != nil)
        .dsAnimation(.glide, value: model.currentMeeting != nil)
    }

    private func heroColumn(_ hero: MeetingHero) -> some View {
        VStack(alignment: .leading, spacing: DSSpacing.md) {
            MeetingHeroCard(model: model, hero: hero, onOpenTranscript: onOpenTranscript)
            OtherCalls(model: model, hero: hero)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var past: some View {
        if model.isLoading {
            VStack(alignment: .leading, spacing: DSSpacing.md) {
                ForEach(0..<4, id: \.self) { _ in Skeleton(height: 26) }
            }
        } else if let message = model.errorMessage {
            ErrorState(message: message) { Task { await model.load() } }
                .frame(minHeight: 200)
        } else if model.rows.isEmpty {
            EmptyState(
                systemImage: MeetingsSymbol.emptyState.systemImageName, title: "No meetings yet",
                message: "Zoom, Microsoft Teams, Google Meet and Discord meetings that Earmark transcribes or records appear here. You choose what happens.")
                .frame(maxWidth: .infinity, minHeight: 220)
        } else {
            VStack(alignment: .leading, spacing: DSSpacing.md) {
                SectionCaption("Earlier")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: DSSpacing.md, alignment: .top)], alignment: .leading, spacing: DSSpacing.md) {
                    ForEach(model.rows) { row in
                        MeetingCard(model: model, row: row, progress: model.processingProgress(for: row)) { open(row) }
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("meetings.list")
            }
        }
    }

    private func open(_ row: MeetingRowInfo) {
        if row.isInProgress && model.isCapturing {
            model.showMeetingScreen()
        } else if let id = row.meeting.transcriptID {
            onOpenTranscript(id)
        }
    }
}

/// Consent (before and after), and anything that went wrong.
struct MeetingMessages: View {
    let model: MeetingsModel

    var body: some View {
        if let pending = model.pendingRecording {
            RecordingConsentNotice(
                onAcknowledge: { Task { await model.confirmConsent() } }, onCancel: { model.cancelConsent() },
                detail: model.videoChoice(for: pending.app).isOn
                    ? MeetingSourceText.videoConsentNote(model.videoChoice(for: pending.app)) : nil
            )
            .accessibilityHint("Acknowledge to start recording \(pending.app.title)")
        }
        if model.consentReminder != nil {
            ConsentReminder(detail: model.consentReminderDetail) { model.dismissConsentReminder() }
        }
        if let message = model.actionError { ErrorBanner(message: message) { model.dismissError() } }
    }
}

// MARK: - Hero

struct MeetingHeroCard: View {
    let model: MeetingsModel
    let hero: MeetingHero
    let onOpenTranscript: (TranscriptID) -> Void
    @Environment(\.exportTranscripts) private var exportTranscripts

    var body: some View {
        switch hero {
        case .banner(let detection):
            card(identifier: "meetings.banner.\(detection.app.rawValue)", label: "\(detection.app.occurrenceName) detected") {
                heading("\(detection.app.title) is ready", app: detection.app) {
                    Text("Started \(detection.startedAt, style: .relative) ago · nothing is recorded until you choose")
                }
                setup(detection.app, target: nil)
                actions {
                    Button("Dismiss") { Task { await model.dismissDetection(detection.app) } }
                        .dsSecondaryButton()
                        .accessibilityIdentifier("meetings.banner.\(detection.app.rawValue).dismiss")
                    Button("Transcribe") { Task { await model.startCapture(detection.app, mode: .transcribeOnly) } }
                        .dsSecondaryButton()
                        .accessibilityIdentifier("meetings.banner.\(detection.app.rawValue).transcribe")
                        .disabled(!model.sourceChoice(for: detection.app).isValid)
                    recordButton("meetings.banner.\(detection.app.rawValue).record", app: detection.app) {
                        await model.startCapture(detection.app, mode: .transcribeAndRecord)
                    }
                }
            }
        case .candidate(let item):
            card(identifier: "meetings.available.\(item.id)", label: "\(item.label), available to transcribe") {
                heading("\(item.label) is ready", app: item.app) { Text("\(item.detail) · nothing is recorded until you choose") }
                setup(item.app, target: item.targetBundleID)
                actions {
                    Button("Transcribe") { Task { await model.startCapture(item, mode: .transcribeOnly) } }
                        .dsSecondaryButton()
                        .accessibilityIdentifier("meetings.available.\(item.id).transcribe")
                        .disabled(!model.sourceChoice(for: item.app).isValid)
                    recordButton("meetings.available.\(item.id).record", app: item.app) {
                        await model.startCapture(item, mode: .transcribeAndRecord)
                    }
                }
            }
        case .current(let current):
            card(identifier: "meetings.current", label: "Current meeting") { currentContent(current) }
        case .none:
            idle
        }
    }

    @ViewBuilder private func currentContent(_ current: CurrentMeeting) -> some View {
        switch current.phase {
        case .detected:
            heading("\(current.app.title) is ready", app: current.app) { Text("Detected, not capturing") }
            setup(current.app, target: nil)
            actions {
                if let id = model.finishedTranscriptID {
                    Button("Open Last Transcript", symbol: MeetingsSymbol.openTranscript) { onOpenTranscript(id) }
                        .accessibilityIdentifier("meetings.current.openTranscript")
                    Button("Export…", systemImage: "square.and.arrow.up") { exportTranscripts([id]) }  // stock-chrome: export glyph
                        .accessibilityIdentifier("meetings.current.export")
                }
                Button("Transcribe") { Task { await model.startCapture(current.app, mode: .transcribeOnly) } }
                    .accessibilityIdentifier("meetings.current.transcribe")
                    .disabled(!model.sourceChoice(for: current.app).isValid)
                recordButton("meetings.current.record", app: current.app) { await model.startCapture(current.app, mode: .transcribeAndRecord) }
            }
        case .starting, .stopping:
            heading(current.app.occurrenceName, app: current.app) {
                Text(current.phase == .starting ? "Starting…" : "Finishing…")
            }
            HStack(spacing: DSSpacing.md) {
                ProgressView().controlSize(.small)
                if current.phase == .starting {
                    Button("Stop", systemImage: MeetingsSymbol.stop) { Task { await model.stopCapture() } }
                        .accessibilityIdentifier("meetings.current.stopStarting")
                }
            }
        case .failed(let message):
            heading(current.app.occurrenceName, app: current.app) { Text(message).foregroundStyle(DSColor.danger) }
            ForEach(model.captureNotices, id: \.self) { CaptureNoticeRow(notice: $0) }
            actions {
                if model.captionsRunning { CaptionTakeoverButton(model: model) }
                Button("Dismiss") { model.dismissError() }.accessibilityIdentifier("meetings.current.dismissFailure")
            }
        case .capturing(let mode, let since):
            heading(model.meetingTitle.isEmpty ? current.app.occurrenceName : model.meetingTitle, app: current.app) {
                HStack(spacing: DSSpacing.sm) {
                    MeetingStateLabel(mode: mode, video: model.isRecordingVideo)
                    MeetingTimer(since: since)
                }
            }
            MeetingWarnings(model: model)
            actions {
                if model.liveDraftID != nil {
                    Button("Transcript View", symbol: MeetingsSymbol.openTranscript) {
                        if let id = model.liveDraftID { onOpenTranscript(id) }
                    }
                    .accessibilityIdentifier("meetings.current.workspace")
                }
                Button("Back to Meeting") { model.showMeetingScreen() }
                    .accessibilityIdentifier("meetings.current.back")
                Button("Stop", systemImage: MeetingsSymbol.stop) { Task { await model.stopCapture() } }
                    .dsProminentButton().tint(DSColor.recording)
                    .accessibilityIdentifier("meetings.current.stop")
            }
        }
    }

    private var idle: some View {
        card(identifier: "meetings.hero.idle", label: "No meeting running") {
            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                Text("No meeting running").font(DSTypography.title2).accessibilityAddTraits(.isHeader)
                Text("When a call starts it appears here. A call that is already running is found automatically.")
                    .font(DSTypography.body).foregroundStyle(DSColor.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let id = model.finishedTranscriptID {
                Button("Open Last Transcript", symbol: MeetingsSymbol.openTranscript) { onOpenTranscript(id) }
                    .accessibilityIdentifier("meetings.current.openTranscript")
                Button("Export…", systemImage: "square.and.arrow.up") { exportTranscripts([id]) }  // stock-chrome: export glyph
                    .accessibilityIdentifier("meetings.idle.export")
            }
        }
    }

    private func card<Content: View>(identifier: String, label: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: DSSpacing.md) { content() }
            .padding(DSSpacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .dsSolidSurface(.inset, radius: DSRadius.card)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(label)
            .accessibilityIdentifier(identifier)
    }

    private func heading<Subtitle: View>(_ title: String, app: MeetingApp, @ViewBuilder subtitle: () -> Subtitle) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DSSpacing.md) {
            DSIcon(app.symbol).font(DSTypography.title2).frame(width: 28)
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Text(title).font(DSTypography.title2).lineLimit(2).accessibilityAddTraits(.isHeader)
                subtitle().font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            }
        }
    }

    @ViewBuilder private func setup(_ app: MeetingApp, target: String?) -> some View {
        TextField(
            "Meeting name (optional)", text: Binding(get: { model.plannedTitle(for: app) }, set: { model.planTitle($0, for: app) })
        )
        .dsTextField()
        .accessibilityIdentifier("meetings.ready.title")
        MeetingSourceControls(model: model, app: app, targetBundleID: target)
        if model.overlayEnabled != nil { OverlayToggle(model: model, identifier: "meetings.ready.overlay") }
    }

    private func actions<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: DSSpacing.sm) {
            content()
        }
    }

    private func recordButton(
        _ identifier: String, app: MeetingApp, _ action: @escaping @MainActor () async -> Void
    ) -> some View {
        Button("Transcribe and Record") { Task { await action() } }
            .dsProminentButton().tint(DSColor.recording)
            .disabled(!model.sourceChoice(for: app).isValid)
            .accessibilityIdentifier(identifier)
    }
}

// MARK: - Other live calls

/// Calls that are not the hero, and what Detect meetings saw when it found nothing.
struct OtherCalls: View {
    let model: MeetingsModel
    let hero: MeetingHero

    private var banners: [DetectedMeeting] {
        model.bannerDetections.filter { hero != .banner($0) }
    }

    private var candidates: [LiveMeetingCandidate] {
        model.availableNow.filter { hero != .candidate($0) }
    }

    /// A detected call that has neither a banner nor the hero.
    private var detected: CurrentMeeting? {
        guard let current = model.currentMeeting, current.phase == .detected, hero != .current(current) else { return nil }
        return current
    }

    private var foundNothing: Bool { model.detectFoundNothing && model.available.isEmpty }

    var body: some View {
        let hasBrowser = model.availableNow.contains { $0.app == .meet || $0.app == .browser }
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            ForEach(banners) { OtherDetectionRow(model: model, detection: $0) }
            if let detected { OtherDetectedRow(model: model, current: detected) }
            ForEach(candidates) { AvailableRow(model: model, item: $0) }
            if hasBrowser {
                Text("A browser call captures all audio from that browser, including other tabs. Your microphone is recorded separately.")
                    .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("meetings.available.browserNote")
            }
            if model.needsAccessibilityForMeet && !model.availableNow.isEmpty { AccessibilityHint() }
            if foundNothing {
                HStack(alignment: .top, spacing: DSSpacing.sm) {
                    NothingFound(model: model)
                    Button("Dismiss") { model.dismissDetectResult() }.accessibilityIdentifier("meetings.available.dismiss")
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.available")
    }
}

struct OtherDetectionRow: View {
    let model: MeetingsModel
    let detection: DetectedMeeting

    var body: some View {
        let app = detection.app
        CallRow(model: model, app: app, title: "\(app.occurrenceName) detected", detail: "Nothing is recorded until you choose") {
            Button("Dismiss") { Task { await model.dismissDetection(app) } }
                .accessibilityIdentifier("meetings.banner.\(app.rawValue).dismiss")
            Button("Transcribe") { Task { await model.startCapture(app, mode: .transcribeOnly) } }
                .accessibilityIdentifier("meetings.banner.\(app.rawValue).transcribe")
                .disabled(!model.sourceChoice(for: app).isValid)
            Button("Transcribe and Record") { Task { await model.startCapture(app, mode: .transcribeAndRecord) } }
                .accessibilityIdentifier("meetings.banner.\(app.rawValue).record")
                .disabled(!model.sourceChoice(for: app).isValid)
        }
        .accessibilityLabel("\(app.occurrenceName) detected")
        .accessibilityIdentifier("meetings.banner.\(app.rawValue)")
    }
}

struct OtherDetectedRow: View {
    let model: MeetingsModel
    let current: CurrentMeeting

    var body: some View {
        CallRow(model: model, app: current.app, title: current.app.occurrenceName, detail: "Detected, not capturing") {
            Button("Transcribe") { Task { await model.startCapture(current.app, mode: .transcribeOnly) } }
                .accessibilityIdentifier("meetings.current.transcribe")
                .disabled(!model.sourceChoice(for: current.app).isValid)
            Button("Transcribe and Record") { Task { await model.startCapture(current.app, mode: .transcribeAndRecord) } }
                .accessibilityIdentifier("meetings.current.record")
                .disabled(!model.sourceChoice(for: current.app).isValid)
        }
        .accessibilityLabel("Current meeting")
        .accessibilityIdentifier("meetings.current")
    }
}

/// One other call: what it is, and its actions (below the name when the row is narrow).
struct CallRow<Actions: View>: View {
    let model: MeetingsModel
    let app: MeetingApp
    let title: String
    let detail: String
    @ViewBuilder let actions: Actions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DSSpacing.md) {
                name
                Spacer(minLength: DSSpacing.sm)
                actions
            }
            VStack(alignment: .leading, spacing: DSSpacing.sm) {
                name
                HStack(spacing: DSSpacing.sm) { actions }
            }
        }
        .padding(DSSpacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dsSolidSurface(.inset, radius: DSRadius.medium)
        .accessibilityElement(children: .contain)
    }

    private var name: some View {
        HStack(spacing: DSSpacing.md) {
            DSIcon(app.symbol)
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Text(title).font(DSTypography.body.weight(.medium))
                Text(detail).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                RecordsLine(model: model, app: app, targetBundleID: nil, identifier: "meetings.records.\(app.rawValue)")
            }
        }
    }
}

// MARK: - Detection choices

/// What Earmark does when each app's meeting starts, visible and changeable on the screen.
struct DetectionChoices: View {
    let model: MeetingsModel
    let columns: Int

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            SectionCaption("When a meeting starts")
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: DSSpacing.sm), count: columns), spacing: DSSpacing.sm) {
                ForEach(MeetingApp.allCases, id: \.self) { DetectionChoice(model: model, app: $0) }
            }
        }
        .padding(DSSpacing.lg)
        .dsSolidSurface(.inset, radius: DSRadius.card)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.detection")
    }
}

struct DetectionChoice: View {
    let model: MeetingsModel
    let app: MeetingApp

    var body: some View {
        let title = model.policy(for: app).behavior.title
        SourceField(title: app.title) {
            DSMenuField(value: title) {
                Picker(app.title, selection: Binding(get: { model.policy(for: app).behavior }, set: { model.select($0, for: app) })) {
                    ForEach(MeetingBehavior.allCases, id: \.self) { behavior in
                        Text(behavior.title).tag(behavior)
                            .accessibilityIdentifier("meetings.detection.\(app.rawValue).\(behavior.rawValue)")
                    }
                }
                .pickerStyle(.inline).labelsHidden()
            }
            .accessibilityLabel(app.title)
            .accessibilityValue(title)
            .accessibilityIdentifier("meetings.detection.\(app.rawValue)")
        }
    }
}

// MARK: - Past meetings

struct MeetingCard: View {
    let model: MeetingsModel
    let row: MeetingRowInfo
    /// Set while the meeting is being processed after it ended.
    let progress: Double?
    let onOpen: () -> Void
    @State private var thumbnail: CGImage?
    @State private var videoFile: (url: URL, bytes: Int64)?
    @State private var confirmsAttach = false
    private var canOpen: Bool { row.meeting.transcriptID != nil || row.isInProgress }
    private var hasVideo: Bool { row.meeting.recording?.tracks.contains { $0.role == .video } ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            card
            footer
                .padding(.horizontal, DSSpacing.sm).padding(.bottom, DSSpacing.sm)
                .frame(maxWidth: .infinity, minHeight: Self.footerHeight, maxHeight: Self.footerHeight, alignment: .leading)
        }
        // The footer slot (progress bar, Attach Video link or nothing) always takes the same height, so every card in a row
        // has the same height whatever it shows.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .dsSolidSurface(.inset, radius: DSRadius.large)
    }

    static let footerHeight: CGFloat = 36

    @ViewBuilder private var footer: some View {
        if let progress {
            ProgressView(value: min(max(progress, 0), 1)) {
                Text("Processing…").font(DSTypography.caption)
            }
            .accessibilityIdentifier("meetings.row.\(row.id).processing")
        } else if row.hasSilentVideo {
            attachVideo
        } else {
            Color.clear.accessibilityHidden(true)
        }
    }

    private var attachVideo: some View {
        Button(model.attachingVideo == row.id ? "Adding video…" : "Attach Video") { confirmsAttach = true }
            .buttonStyle(.dsLink).font(DSTypography.caption)
            .disabled(model.attachingVideo != nil)
            .accessibilityLabel("Attach video to \(row.title)")
            .accessibilityIdentifier("meetings.row.\(row.id).attachVideo")
            .confirmationDialog("Attach the video to this transcript?", isPresented: $confirmsAttach) {
                Button("Attach Video") { Task { await model.attachVideo(row) } }
                    .accessibilityIdentifier("meetings.attachVideo.confirm")
                Button("Cancel", role: .cancel) {}
                    .accessibilityIdentifier("meetings.attachVideo.cancel")
            } message: {
                Text("Sync is approximate: the video's start time may not have been saved, so picture and sound can be out of step.")
            }
    }

    @ViewBuilder private var card: some View {
        if canOpen {
            Button(action: onOpen) { content }
                .buttonStyle(.dsCard(radius: DSRadius.large))
                .help("Open transcript")
                .accessibilityIdentifier("meetings.row.\(row.id).open")
        } else {
            content
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("meetings.row.\(row.id)")
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            picture
                .frame(maxWidth: .infinity, minHeight: 84, maxHeight: 84)
                .background(DSColor.contentBackground, in: RoundedRectangle(cornerRadius: DSRadius.medium))
                .clipShape(RoundedRectangle(cornerRadius: DSRadius.medium))
                .overlay(RoundedRectangle(cornerRadius: DSRadius.medium).stroke(DSColor.hairline))
                .accessibilityHidden(true)
            Text(row.title).font(DSTypography.body.weight(.medium)).lineLimit(1)
            HStack(spacing: DSSpacing.xs) {
                Text(row.meeting.startedAt, format: .dateTime.month().day().hour().minute())
                if let duration = row.duration, duration > 0 {
                    Text("·")
                    Text(Duration.seconds(duration), format: .time(pattern: .hourMinuteSecond))
                }
            }
            .font(DSTypography.timestamp).foregroundStyle(DSColor.secondaryText).lineLimit(1)
            // Two lines are always reserved, so the cards in a row keep one height.
            Text(details).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).lineLimit(2, reservesSpace: true)
        }
        .padding(DSSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        // Not while processing: the joined movie is still being written.
        .task(id: progress == nil ? row.videoPath : nil) {
            thumbnail = progress == nil ? await model.thumbnail(for: row) : nil
            videoFile = progress == nil ? await model.videoFile(for: row) : nil
        }
        .contextMenu {
            if let videoFile {
                Button(
                    "Show Video in Finder (\(ByteCountFormatter.string(fromByteCount: videoFile.bytes, countStyle: .file)))",
                    symbol: .folder
                ) {
                    NSWorkspace.shared.activateFileViewerSelecting([videoFile.url])
                }
                .accessibilityIdentifier("meetings.row.\(row.id).revealVideo")
            }
        }
    }

    @ViewBuilder private var picture: some View {
        if let thumbnail {
            Color.clear
                .overlay { Image(decorative: thumbnail, scale: 1).resizable().scaledToFill() }
                .clipped()
        } else {
            glyph
        }
    }

    private var details: String {
        var parts = [row.meeting.app.badgeTitle]
        if let count = row.speakerCount, count > 0 { parts.append(count == 1 ? "1 speaker" : "\(count) speakers") }
        parts.append(row.capturesDescription)
        return parts.joined(separator: " · ")
    }

    /// A glyph for what was kept, when there is no video picture.
    @ViewBuilder private var glyph: some View {
        if hasVideo {
            Image(systemName: "video")  // stock-chrome: video glyph
                .font(DSTypography.title2).foregroundStyle(DSColor.secondaryText)
        } else {
            DSIcon(row.isRecorded ? MeetingsSymbol.recorded : nil, orStock: MeetingsSymbol.transcriptOnly).dsSymbolStyle(.monochrome)
                .font(DSTypography.title2)
                .foregroundStyle(row.isRecorded ? DSColor.recording : DSColor.secondaryText)
        }
    }
}
