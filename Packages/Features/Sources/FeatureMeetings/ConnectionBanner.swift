import AppCore
import DesignSystem
import FeatureSupport
import SwiftUI

/// N5: the meeting is waiting for its call, or the wait ran out, or the call is back. Amber while waiting and expiring,
/// green once resumed. Every state has a glyph and words, never colour alone.
struct ConnectionBanner: View {
    let model: MeetingsModel
    @Environment(\.openMeetingTranscript) private var openTranscript

    // Written out for Swift 6.3, where a private property makes the memberwise initialiser private.
    init(model: MeetingsModel) { self.model = model }

    private var appName: String {
        if case .capturing(let app, _, _) = model.captureState { return app.badgeTitle }
        return "the call"
    }

    var body: some View {
        content
            // The banner appears without any action: VoiceOver is told, once for each state.
            .onChange(of: model.bannerState) {
                let minutes = model.resumeWindowMinutes
                if let text = model.bannerState.announcement(app: appName, minutes: minutes) {
                    AccessibilityNotification.Announcement(text).post()
                }
            }
    }

    @ViewBuilder private var content: some View {
        if let waiting = model.connection {
            if model.bannerState == .woke { wokeBanner(waiting) } else { waitingBanner(waiting) }
        } else if model.waitExpired, let ending = model.ending {
            expiredBanner(ending)
        } else if let notice = model.resumeNotice {
            resumedBanner(notice)
        }
    }

    private func waitingBanner(_ waiting: ConnectionWaiting) -> some View {
        banner(
            glyph: waiting.asleep ? "moon" : "wifi.slash", tone: DSColor.warning, identifier: "meetings.connection.waiting",
            title: ConnectionResumeText.title, detail: ConnectionResumeText.detail(waiting, app: appName),
            status: { if !waiting.asleep { TimeLeft(waiting: waiting) } }
        ) {
            Button("Stop and Save") { Task { await model.stopCapture() } }
                .accessibilityIdentifier("meetings.connection.stopAndSave")
            Button("Wait \(Int(waiting.window / 60)) More Minutes") { Task { await model.keepWaitingForCall() } }
                .accessibilityIdentifier("meetings.connection.keepWaiting")
            waitTimeMenu(waiting)
        }
    }

    /// "Change Wait Time...": how long this wait lasts, counted from when the call was lost.
    private func waitTimeMenu(_ waiting: ConnectionWaiting) -> some View {
        Menu("Change Wait Time…") {
            ForEach(ConnectionResumeText.waitChoices, id: \.self) { minutes in
                Button("\(minutes) minutes") { Task { await model.changeWaitTime(minutes: minutes) } }
                    .accessibilityIdentifier("meetings.connection.waitTime.\(minutes)")
            }
        }
        .accessibilityIdentifier("meetings.connection.changeWaitTime")
    }

    private func wokeBanner(_ waiting: ConnectionWaiting) -> some View {
        banner(
            glyph: "sun.max", tone: DSColor.warning, identifier: "meetings.connection.woke", title: ConnectionResumeText.wokeTitle,
            detail: ConnectionResumeText.wokeDetail, status: { TimeLeft(waiting: waiting) }
        ) {
            Button("Stop and Save") { Task { await model.stopCapture() } }
                .accessibilityIdentifier("meetings.connection.woke.stopAndSave")
            waitTimeMenu(waiting)
        }
    }

    private func expiredBanner(_ ending: MeetingsModel.EndingCountdown) -> some View {
        let minutes = model.resumeWindowMinutes
        return banner(
            glyph: "clock", tone: DSColor.warning, identifier: "meetings.connection.expired",
            title: "The call did not come back",
            detail: "The \(minutes) minute wait is over. Notes, transcript and recording up to the loss are saved."
        ) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let left = max(0, Int(ending.deadline.timeIntervalSince(context.date).rounded()))
                Label("Stopping in \(left) s", systemImage: "timer")  // stock-chrome: countdown glyph
                    .font(DSTypography.caption.weight(.semibold)).monospacedDigit().foregroundStyle(DSColor.warning)
            }
            .accessibilityIdentifier("meetings.connection.expiredCountdown")
            Button("Stop Now") { Task { await model.stopCapture() } }
                .dsProminentButton()
                .accessibilityIdentifier("meetings.connection.stopNow")
            Button("Wait \(minutes) More Minutes") { Task { await model.keepWaitingForCall() } }
                .accessibilityIdentifier("meetings.connection.waitMore")
        }
    }

    private func resumedBanner(_ notice: MeetingsModel.ResumeNotice) -> some View {
        banner(
            glyph: "checkmark.circle", tone: DSColor.success, identifier: "meetings.connection.resumed",
            title: ConnectionResumeText.resumed,
            detail: "Notes, transcript and files continue. "
                + ConnectionResumeText.notRecorded(seconds: Int(notice.seconds.rounded()))
        ) {
            Button("Show the Gap") {
                if let id = model.requestGapReveal() { openTranscript?(id) }
            }
            .accessibilityIdentifier("meetings.connection.showGap")
            Button("Dismiss") { model.dismissResumeNotice() }
                .buttonStyle(.dsLink)
                .accessibilityIdentifier("meetings.connection.dismiss")
        }
    }

    private func banner<Status: View, Actions: View>(
        glyph: String, tone: Color, identifier: String, title: String, detail: String,
        @ViewBuilder status: () -> Status = { EmptyView() }, @ViewBuilder actions: () -> Actions
    ) -> some View {
        // Wide: one row. Narrow (the floating controls): the words, then the actions underneath.
        let words = VStack(alignment: .leading, spacing: DSSpacing.xs) {
            Text(title).font(DSTypography.body.weight(.semibold)).foregroundStyle(DSColor.primaryText)
            Text(detail).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            status()
        }
        let icon = Image(systemName: glyph).font(DSTypography.body).foregroundStyle(tone).accessibilityHidden(true)
        // Secondary buttons are all bordered at one size; a banner marks at most one primary action.
        let actionRow = HStack(spacing: DSSpacing.sm) { actions() }
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: DSSpacing.md) {
                icon
                words
                Spacer(minLength: DSSpacing.sm)
                actionRow
            }
            // The words wrap at a readable measure, so this layout is used whenever the actions fit under them.
            VStack(alignment: .leading, spacing: DSSpacing.sm) {
                HStack(alignment: .top, spacing: DSSpacing.sm) {
                    icon
                    words.frame(maxWidth: 520, alignment: .leading)
                }
                actionRow
            }
            VStack(alignment: .leading, spacing: DSSpacing.sm) {
                HStack(alignment: .top, spacing: DSSpacing.sm) {
                    icon
                    words
                }
                VStack(alignment: .leading, spacing: DSSpacing.sm) { actions() }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .padding(DSSpacing.md)
        .background(tone.opacity(0.12), in: RoundedRectangle(cornerRadius: DSRadius.medium))
        .overlay(RoundedRectangle(cornerRadius: DSRadius.medium).strokeBorder(tone.opacity(0.5), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
        .dsTransition(.glide)
    }
}

/// "Waiting up to 10:00  7:46" with a thin bar that runs down.
private struct TimeLeft: View {
    let waiting: ConnectionWaiting

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = waiting.remaining(at: context.date)
            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                HStack(spacing: DSSpacing.xs) {
                    Text("Waiting up to \(ConnectionResumeText.timeLeft(waiting.window))")
                        .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    Text(ConnectionResumeText.timeLeft(left)).font(DSTypography.caption.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(DSColor.warning)
                }
                ProgressView(value: waiting.window > 0 ? left / waiting.window : 0).progressViewStyle(.linear)
                    .tint(DSColor.warning).frame(width: 150)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(ConnectionResumeText.timeLeft(left)) left to wait")
        }
        .accessibilityIdentifier("meetings.connection.timeLeft")
    }
}

private struct OpenMeetingTranscriptKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable (TranscriptID) -> Void)? = nil
}

extension EnvironmentValues {
    /// Opens a meeting's transcript; set by the running meeting's screen.
    var openMeetingTranscript: (@MainActor @Sendable (TranscriptID) -> Void)? {
        get { self[OpenMeetingTranscriptKey.self] }
        set { self[OpenMeetingTranscriptKey.self] = newValue }
    }
}
