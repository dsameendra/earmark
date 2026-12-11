import AppKit
import DesignSystem
import FeatureSupport
import SwiftUI

/// Meeting videos: the full folder path (selectable), Show in Finder, a folder picker and the offer to move earlier videos.
struct MeetingVideoLocationSection: View {
    let model: MeetingVideoLocationModel
    @State private var confirmingMove = false

    var body: some View {
        Section {
            LabeledContent("Saved in") {
                Text(model.effectiveFolder?.path ?? "Earmark's own folder")
                    .textSelection(.enabled).multilineTextAlignment(.trailing)
                    .foregroundStyle(DSColor.secondaryText)
                    .lineLimit(3).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.meetings.video.path")
            }
            HStack {
                Button("Show in Finder") { model.showInFinder() }
                    .disabled(model.effectiveFolder == nil)
                    .accessibilityIdentifier("settings.meetings.video.reveal")
                Button("Choose Folder…") { Self.pickFolder { url in Task { await model.choose(url) } } }
                    .accessibilityIdentifier("settings.meetings.video.choose")
                if !model.isDefault {
                    Button("Use Default Folder") { Task { await model.useDefault() } }
                        .accessibilityIdentifier("settings.meetings.video.useDefault")
                }
            }
            if let problem = model.warning ?? model.check?.message {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(DSTypography.caption).foregroundStyle(DSColor.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.meetings.video.warning")
                Text("Until it works, new videos stay in Earmark's folder and nothing is lost.")
                    .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            }
            if let message = model.errorMessage {
                Label(message, systemImage: "xmark.octagon")
                    .font(DSTypography.caption).foregroundStyle(DSColor.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.meetings.video.error")
            }
            existingRow
        } header: {
            Text("Meeting videos")
        } footer: {
            Text("Only video recordings go to this folder, one folder per meeting. The transcript database, audio and the rest of the library stay where they are. A change affects new recordings. Earmark records into its own folder first and moves the video when the meeting is saved.")
        }
        .task { await model.load() }
        .confirmationDialog(
            "Move earlier videos?", isPresented: $confirmingMove
        ) {
            Button("Move \(model.existingCount) Videos") { model.moveExisting() }
                .accessibilityIdentifier("settings.meetings.video.confirmMove")
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Earmark will move \(MeetingCleanupModel.bytes(model.existingBytes)) to the chosen folder. You can stop at any time; each video is in one place or the other, never lost.")
        }
    }

    @ViewBuilder private var existingRow: some View {
        if model.isMoving, let progress = model.progress {
            HStack {
                ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                    .accessibilityIdentifier("settings.meetings.video.progress")
                Text("\(progress.done) of \(progress.total)").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                Button("Cancel") { model.cancelMoving() }
                    .accessibilityIdentifier("settings.meetings.video.cancelMove")
            }
        } else if model.existingCount > 0, !model.isDefault {
            LabeledContent {
                Button("Move Them…") { confirmingMove = true }
                    .disabled(!model.canMoveExisting)
                    .accessibilityIdentifier("settings.meetings.video.moveExisting")
            } label: {
                Text("\(model.existingCount) earlier videos (\(MeetingCleanupModel.bytes(model.existingBytes))) are still in Earmark's folder.")
            }
        } else if let moved = model.lastMoved {
            Text(moved == 1 ? "Moved 1 video." : "Moved \(moved) videos.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .accessibilityIdentifier("settings.meetings.video.moved")
        }
    }

    /// The system folder panel. The app is not sandboxed, so the chosen path is all that is kept.
    @MainActor static func pickFolder(_ done: @escaping @MainActor (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose where meeting videos are saved."
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in done(url) }
        }
    }
}

/// Automatic cleanup of old recordings: off by default, with the age, what goes, "Clean Up Now" and the last run.
struct MeetingCleanupSection: View {
    let model: MeetingCleanupModel

    var body: some View {
        Section {
            Toggle("Remove old meeting recordings automatically", isOn: Binding(get: { model.policy.isEnabled }, set: { model.setEnabled($0) }))
                .accessibilityIdentifier("settings.meetings.cleanup.enabled")
            CleanupAgeRow(model: model)
            Picker("What to remove", selection: Binding(get: { model.policy.scope }, set: { model.setScope($0) })) {
                Text("Video only (keep transcript, notes and slides)").tag(CleanupScope.videoOnly)
                Text("All media for the meeting (audio and video)").tag(CleanupScope.allMedia)
            }
            .pickerStyle(.radioGroup)
            .accessibilityIdentifier("settings.meetings.cleanup.scope")
            if let line = model.wouldRemoveLine {
                Text(line).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    .accessibilityIdentifier("settings.meetings.cleanup.preview")
            }
            HStack {
                Button("Clean Up Now") { model.cleanUpNow() }
                    .disabled(!model.policy.isEnabled || model.isRunning || !model.isAvailable)
                    .accessibilityIdentifier("settings.meetings.cleanup.now")
                if model.isRunning { ProgressView().controlSize(.small) }
            }
            Text(model.lastCleanupLine)
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .accessibilityIdentifier("settings.meetings.cleanup.last")
        } header: {
            Text("Clean up old recordings")
        } footer: {
            Text(
                "Off by default. Removed files go to the Trash; space comes back when you empty it. Transcripts, notes, slides, chat and summaries are never removed. Pinned meetings are kept, and so is anything being recorded, processed, exported or played. Meetings in folders are cleaned like any other. Runs when Earmark opens and then once a day, never during a meeting."
            )
        }
        .task { await model.load() }
        .sheet(isPresented: Binding(get: { model.proposal != nil }, set: { if !$0 { model.cancelProposal() } })) {
            CleanupConfirmationView(model: model)
        }
        .confirmationDialog(
            "Delete \(model.permanentOffer ?? 0) files for good?",
            isPresented: Binding(get: { model.permanentOffer != nil }, set: { if !$0 { model.declinePermanentDelete() } })
        ) {
            Button("Delete for Good", role: .destructive) { model.deletePermanently() }
                .accessibilityIdentifier("settings.meetings.cleanup.deleteForGood")
            Button("Keep Them", role: .cancel) {}
        } message: {
            Text("This disk has no Trash, so these files cannot be moved there. Deleting them cannot be undone.")
        }
    }
}

/// "Remove after" with the usual ages and a custom number of days.
private struct CleanupAgeRow: View {
    let model: MeetingCleanupModel
    private static let customTag = 0

    var body: some View {
        let selection = Binding<Int>(
            get: { model.customDaysSelected ? Self.customTag : model.policy.days },
            set: { choice in
                if choice == Self.customTag {
                    model.customDaysSelected = true
                } else {
                    model.customDaysSelected = false
                    model.setDays(choice)
                }
            })
        Picker("Remove recordings older than", selection: selection) {
            ForEach(CleanupPolicy.presetDays, id: \.self) { Text("\($0) days").tag($0) }
            Text("Custom…").tag(Self.customTag)
        }
        .accessibilityIdentifier("settings.meetings.cleanup.days")
        if model.customDaysSelected {
            Stepper(
                value: Binding(get: { model.policy.days }, set: { model.setDays($0) }), in: CleanupPolicy.customRange
            ) {
                Text("\(model.policy.days) days")
            }
            .accessibilityIdentifier("settings.meetings.cleanup.customDays")
        }
    }
}

/// The explanation shown before cleanup is switched on, or made broader: exactly what goes and a dry run of it.
struct CleanupConfirmationView: View {
    let model: MeetingCleanupModel

    var body: some View {
        let policy = model.proposal ?? model.policy
        VStack(alignment: .leading, spacing: DSSpacing.lg) {
            Text("Remove old recordings automatically?").font(DSTypography.title)
            VStack(alignment: .leading, spacing: DSSpacing.sm) {
                bullet("trash", Self.removes(policy))
                bullet("checkmark.shield", "Never removed: transcripts, notes, slides, chat and summaries. Pinned meetings are kept, and so is anything being recorded, processed, exported or played.")
                bullet("arrow.uturn.backward", "Files go to the Trash, so you can put them back until you empty it. Emptying the Trash frees the space.")
                bullet("clock", "It runs once now, then when Earmark opens and once a day, never during a meeting. You can change the age or turn it off here at any time.")
            }
            preview(policy)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.cancelProposal() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("settings.meetings.cleanup.cancel")
                Button(model.policy.isEnabled ? "Apply Change" : "Turn On Cleanup") { model.confirmProposal() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isPlanning)
                    .accessibilityIdentifier("settings.meetings.cleanup.confirm")
            }
        }
        .padding(DSSpacing.xl)
        .frame(width: 520)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.meetings.cleanup.sheet")
    }

    static func removes(_ policy: CleanupPolicy) -> String {
        switch policy.scope {
        case .videoOnly:
            "Removes only the video of each meeting recorded more than \(policy.days) days ago. The meeting's audio stays and keeps playing."
        case .allMedia:
            "Removes the audio and the video of each meeting recorded more than \(policy.days) days ago. The transcript stays, but there is nothing left to play."
        }
    }

    private func bullet(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DSSpacing.sm) {
            Image(systemName: symbol).foregroundStyle(DSColor.secondaryText).frame(width: 20)
            Text(text).font(DSTypography.body).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func preview(_ policy: CleanupPolicy) -> some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            Text("If you turn it on now").font(DSTypography.label).textCase(.uppercase).tracking(DSTypography.labelTracking)
                .foregroundStyle(DSColor.secondaryText)
            if model.isPlanning {
                HStack { ProgressView().controlSize(.small); Text("Checking your recordings…").foregroundStyle(DSColor.secondaryText) }
            } else if let plan = model.proposalPlan {
                if plan.isEmpty {
                    Text("Nothing is old enough yet.").accessibilityIdentifier("settings.meetings.cleanup.sheet.none")
                } else {
                    let files = plan.videoCount + plan.audioCount
                    Text("\(files) \(files == 1 ? "file" : "files") from \(plan.items.count) \(plan.items.count == 1 ? "meeting" : "meetings"), \(MeetingCleanupModel.bytes(plan.totalBytes)), would go to the Trash. The oldest:")
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.meetings.cleanup.sheet.summary")
                    ForEach(plan.items.prefix(5)) { item in
                        HStack {
                            Text(item.title).lineLimit(1).truncationMode(.tail)
                            Spacer()
                            Text(item.recordedAt.formatted(date: .abbreviated, time: .omitted)).foregroundStyle(DSColor.secondaryText)
                            Text(MeetingCleanupModel.bytes(item.bytes)).foregroundStyle(DSColor.secondaryText).monospacedDigit()
                        }
                        .font(DSTypography.caption)
                    }
                    if plan.items.count > 5 {
                        Text("and \(plan.items.count - 5) more").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    }
                }
                if plan.skipped(for: .pinned) > 0 {
                    Text("\(plan.skipped(for: .pinned)) pinned \(plan.skipped(for: .pinned) == 1 ? "meeting is" : "meetings are") kept.")
                        .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                }
                if plan.skipped(for: .noAudioToKeep) > 0 {
                    Text("\(plan.skipped(for: .noAudioToKeep)) with no separate audio keep their video, so they stay playable.")
                        .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                }
            }
        }
        .padding(DSSpacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DSColor.insetBackground, in: RoundedRectangle(cornerRadius: DSRadius.small))
    }
}
