import AppCore
import DesignSystem
import FeatureSupport
import SwiftUI

/// The automatic capture block of the meeting's Slides tab: the switch, how eager it is, what it is doing, the captures as a
/// strip of thumbnails, and delete with Undo.
struct AutoSlidesPanel: View {
    let workspace: WorkspaceModel
    let auto: AutoSlideCapture
    /// Whether the meeting's video is recording now; without it nothing can be captured.
    let videoIsOn: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var ringed: AutoSlideCapture.Item.ID?

    // Written out for Swift 6.3, where a private property makes the memberwise initialiser private.
    init(workspace: WorkspaceModel, auto: AutoSlideCapture, videoIsOn: Bool) {
        self.workspace = workspace
        self.auto = auto
        self.videoIsOn = videoIsOn
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            header
            if videoIsOn {
                if auto.isOn { details } else { status("eye.slash", "Not capturing in this meeting", tint: DSColor.secondaryText) }
            } else {
                status(
                    "video.slash", "Turn on video in the Video menu above to capture slides. Slides you add yourself still work.",
                    tint: DSColor.secondaryText, id: "meetings.autoSlides.videoOff")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.autoSlides")
        // Command-Z belongs to the notes. It undoes a deletion only while the keyboard is in this panel (a capture, Delete or
        // Undo has focus); everywhere else the Undo button is the way, and it stays for \(AutoSlideCapture.undoSeconds) seconds.
        .onKeyPress(characters: CharacterSet(charactersIn: "z"), phases: .down) { press in
            guard press.modifiers == .command, auto.undoableID != nil else { return .ignored }
            auto.undo()
            return .handled
        }
        .onChange(of: auto.undoableID) {
            if auto.undoableID != nil {
                AccessibilityNotification.Announcement("Capture deleted. Undo is available for \(AutoSlideCapture.undoSeconds) seconds.").post()
            }
        }
    }

    private var header: some View {
        HStack {
            Text("Capture slides automatically").font(DSTypography.body.weight(.semibold)).foregroundStyle(DSColor.primaryText)
            Spacer()
            Toggle("Capture slides automatically", isOn: Binding(get: { auto.isOn && videoIsOn }, set: { auto.setOn($0) }))
                .labelsHidden().toggleStyle(.switch)
                .disabled(!videoIsOn)
                .accessibilityIdentifier("meetings.autoSlides.toggle")
        }
    }

    @ViewBuilder private var details: some View {
        HStack {
            Text("Sensitivity").font(DSTypography.body).foregroundStyle(DSColor.secondaryText)
            Spacer()
            DSMenuField(value: auto.sensitivity.title) {
                Picker("Sensitivity", selection: Binding(get: { auto.sensitivity }, set: { auto.setSensitivity($0) })) {
                    ForEach(SlideCaptureSensitivity.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden().pickerStyle(.inline)
            }
            .frame(width: 150)
            .accessibilityLabel("Sensitivity")
            .accessibilityValue(auto.sensitivity.title)
            .accessibilityIdentifier("meetings.autoSlides.sensitivity")
        }
        Text("\(auto.sensitivity.detail). \(SlideCaptureSensitivity.alwaysIgnored)")
            .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("meetings.autoSlides.sensitivity.detail")
        if auto.isCaptureFailing {
            failureNotice
        } else if auto.isLimitReached {
            limitNotice
        } else {
            status("eye", "Watching the meeting window", tint: DSColor.success, id: "meetings.autoSlides.status")
        }
        if auto.items.isEmpty {
            // A slide added by hand is something captured too: the empty state would contradict it.
            if workspace.deck == nil { emptyState }
        } else {
            strip
            selectedLine
        }
        if let id = auto.undoableID { undoBar(id) }
    }

    private func status(_ symbol: String, _ text: String, tint: Color, id: String = "meetings.autoSlides.note") -> some View {
        Label(text, systemImage: symbol)  // stock-chrome: status glyph
            .font(DSTypography.caption.weight(.semibold)).foregroundStyle(tint)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(id)
    }

    private var emptyState: some View {
        VStack(spacing: DSSpacing.xs) {
            Image(systemName: "eye").foregroundStyle(DSColor.secondaryText)  // stock-chrome: status glyph
            Text("Nothing captured yet").font(DSTypography.body.weight(.semibold)).foregroundStyle(DSColor.primaryText)
            Text("When the picture changes and holds still for a moment, Earmark saves it here with its time.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity).padding(DSSpacing.md)
        .overlay(RoundedRectangle(cornerRadius: DSRadius.medium).strokeBorder(DSColor.hairlineStrong, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("meetings.autoSlides.empty")
    }

    private var failureNotice: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            Label("Slides could not be saved. Automatic capture is paused.", systemImage: "exclamationmark.triangle")  // stock-chrome: notice glyph
                .font(DSTypography.body.weight(.semibold)).foregroundStyle(DSColor.primaryText)
            Text("Check that the disk has room. What you have is kept.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).fixedSize(horizontal: false, vertical: true)
            Button("Try Again") { auto.retryAfterFailure() }
                .accessibilityIdentifier("meetings.autoSlides.retry")
        }
        .padding(DSSpacing.sm)
        .background(DSColor.accentTint, in: RoundedRectangle(cornerRadius: DSRadius.medium))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.autoSlides.failure")
    }

    private var limitNotice: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            Label("\(auto.maximum) captures. Automatic capture is paused.", systemImage: "info.circle")  // stock-chrome: notice glyph
                .font(DSTypography.body.weight(.semibold)).foregroundStyle(DSColor.primaryText)
            Text("Delete some, or raise the limit in Settings, Meetings. What you have is kept.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).fixedSize(horizontal: false, vertical: true)
            Button("Open Settings") { SettingsRequest.shared.section = "meetings" }
                .accessibilityIdentifier("meetings.autoSlides.openSettings")
        }
        .padding(DSSpacing.sm)
        .background(DSColor.accentTint, in: RoundedRectangle(cornerRadius: DSRadius.medium))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.autoSlides.limit")
    }

    // MARK: Strip

    private var strip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: DSSpacing.xs) {
                    ForEach(Array(auto.items.enumerated()), id: \.element.id) { index, item in
                        tile(item, page: index).id(item.id).transition(arrival)
                    }
                }
                .padding(DSSpacing.xs)
                .animation(reduceMotion ? nil : DSMotion.glide.animation(), value: auto.items.count)
            }
            .scrollIndicators(.hidden)
            // Follows the newest, unless the reader is looking at an earlier one.
            .onChange(of: auto.newestID) {
                guard let newest = auto.newestID else { return }
                ringed = newest
                if auto.selectedID == nil || auto.selectedID == auto.items.dropLast().last?.id {
                    proxy.scrollTo(newest, anchor: .trailing)
                }
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    if ringed == newest { ringed = nil }
                }
            }
        }
        .frame(height: 74)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.autoSlides.strip")
    }

    private var arrival: AnyTransition {
        reduceMotion ? .identity : .opacity.combined(with: .offset(x: 8))
    }

    @ViewBuilder private func tile(_ item: AutoSlideCapture.Item, page: Int) -> some View {
        let selected = item.id == auto.selectedID
        let isNew = item.id == ringed
        VStack(spacing: DSSpacing.xxs) {
            if item.removed {
                Text("Removed").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    .frame(width: 72, height: 46)
                    .overlay(
                        RoundedRectangle(cornerRadius: DSRadius.small)
                            .strokeBorder(DSColor.hairlineStrong, style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
            } else {
                Button { show(item, page: page) } label: {
                    Group {
                        if let image = item.thumbnail {
                            Image(decorative: image, scale: 1).resizable().scaledToFit()
                        } else {
                            Color.clear
                        }
                    }
                    .frame(width: 72, height: 46)
                    .padding(2)
                    .background(DSColor.contentBackground, in: RoundedRectangle(cornerRadius: DSRadius.small))
                    .overlay(
                        RoundedRectangle(cornerRadius: DSRadius.small)
                            .strokeBorder(selected || isNew ? DSColor.accent : DSColor.hairline, lineWidth: selected || isNew ? 2 : 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label(of: item))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("meetings.autoSlides.thumb.\(page)")
            }
            Label(AutoSlideCapture.clock(item.time), systemImage: "clock")  // stock-chrome: time glyph
                .font(DSTypography.timestamp).foregroundStyle(DSColor.secondaryText)
                .labelStyle(.titleAndIcon).opacity(item.removed || item.time == nil ? 0 : 1)
        }
    }

    private func label(of item: AutoSlideCapture.Item) -> String {
        item.time.map { "Slide captured automatically at \(AutoSlideCapture.clock($0))" } ?? "Slide captured automatically"
    }

    private func show(_ item: AutoSlideCapture.Item, page: Int) {
        auto.selectedID = item.id
        guard let deck = workspace.autoDeck else { return }
        Task {
            await workspace.select(deck: deck)
            workspace.goTo(page: page)
            workspace.showSlides()
        }
    }

    // MARK: Selected capture, Undo

    @ViewBuilder private var selectedLine: some View {
        if let item = auto.items.first(where: { $0.id == auto.selectedID && !$0.removed }) {
            HStack {
                Text(item.time.map { "Captured at \(AutoSlideCapture.clock($0)), automatically" } ?? "Captured automatically")
                    .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    .accessibilityIdentifier("meetings.autoSlides.selected")
                Spacer()
                Button("Delete", systemImage: "trash") { auto.remove(item.id) }  // stock-chrome: delete glyph
                    .foregroundStyle(DSColor.accentText)
                    .help("Delete this capture. Undo is offered for \(AutoSlideCapture.undoSeconds) seconds.")
                    .accessibilityIdentifier("meetings.autoSlides.delete")
            }
        } else {
            Text("\(auto.count) captured automatically")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .accessibilityIdentifier("meetings.autoSlides.count")
        }
    }

    private func undoBar(_ id: AutoSlideCapture.Item.ID) -> some View {
        let time = auto.items.first { $0.id == id }?.time
        return HStack {
            Text(time.map { "Capture at \(AutoSlideCapture.clock($0)) deleted" } ?? "Capture deleted")
                .font(DSTypography.body).foregroundStyle(DSColor.paper)
            Spacer()
            Button("Undo", systemImage: "arrow.uturn.backward") { auto.undo() }  // stock-chrome: undo glyph
                .buttonStyle(.plain)
                .foregroundStyle(DSColor.primaryText)
                .padding(.horizontal, DSSpacing.sm).padding(.vertical, DSSpacing.xs)
                .background(DSColor.paper, in: Capsule())
                .accessibilityIdentifier("meetings.autoSlides.undo")
        }
        .padding(.horizontal, DSSpacing.md).padding(.vertical, DSSpacing.sm)
        .background(DSColor.primaryText, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.autoSlides.undoBar")
    }
}

/// "Capturing slides: 3" in the meeting's header, only while automatic capture is watching.
public struct AutoSlidesChip: View {
    private let auto: AutoSlideCapture
    private let videoIsOn: Bool
    /// The newest capture's picture, shown beside the count for a moment so a capture visibly lands.
    @State private var landed: CGImage?

    public init(workspace: WorkspaceModel, videoIsOn: Bool) {
        auto = workspace.autoSlides
        self.videoIsOn = videoIsOn
    }

    public var body: some View {
        HStack(spacing: DSSpacing.xs) {
            if let landed {
                Image(decorative: landed, scale: 1).resizable().scaledToFit()
                    .frame(width: 28, height: 18)
                    .overlay(RoundedRectangle(cornerRadius: DSRadius.small).strokeBorder(DSColor.accent, lineWidth: 1))
                    .accessibilityHidden(true)
                    .dsTransition(.glide)
            }
            chip
        }
        .dsAnimation(.glide, value: landed == nil)
        // Said to VoiceOver as it happens; no sound and no haptic.
        .onChange(of: auto.newestID) {
            if let text = auto.announcement { AccessibilityNotification.Announcement(text).post() }
            guard let newest = auto.newestID, let picture = auto.items.last(where: { $0.id == newest })?.thumbnail else { return }
            landed = picture
            Task {
                try? await Task.sleep(for: .seconds(3))
                if auto.newestID == newest { landed = nil }
            }
        }
    }

    @ViewBuilder private var chip: some View {
        if videoIsOn && auto.isOn {
            Label(auto.isLimitReached ? "Slide capture paused: \(auto.count)" : "Capturing slides: \(auto.count)", systemImage: "eye")  // stock-chrome: status glyph
                .font(DSTypography.badge).foregroundStyle(auto.isLimitReached ? DSColor.warning : DSColor.success)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(auto.isLimitReached ? "Slide capture paused, \(auto.count) captured" : "Capturing slides, \(auto.count) captured")
                .accessibilityIdentifier("meetings.autoSlides.chip")
        }
    }
}
