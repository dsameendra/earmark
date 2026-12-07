import AppCore
import DesignSystem
import FeatureSupport
import SwiftUI
import UniformTypeIdentifiers

/// The chat of the running meeting, in the inspector beside the notes.
public struct WorkspaceChatPage: View {
    private let workspace: WorkspaceModel
    public init(workspace: WorkspaceModel) { self.workspace = workspace }
    public var body: some View { ChatView(workspace: workspace) }
}

/// Slides during a meeting: add a PDF or images (drop or choose), page them, and mark when each one came up.
public struct WorkspaceLiveSlidesPage: View {
    private let workspace: WorkspaceModel
    private let add: ([URL]) -> Bool
    private let capture: (() async -> Int?)?
    private let captureMessage: String?
    private let videoIsOn: Bool
    @State private var isCapturing = false
    @State private var isImporting = false
    @State private var isTargeted = false
    @State private var linked: String?
    /// The slide `linked` is about: the line goes when another one is shown.
    @State private var linkedPage: Int?

    /// - Parameters:
    ///   - add: takes the files in; `false` refuses them.
    ///   - capture: takes a picture of the video being recorded and returns its slide number; nil hides the button.
    ///   - captureMessage: why the last capture gave nothing.
    ///   - videoIsOn: the video is recording, so slides can be captured automatically.
    public init(
        workspace: WorkspaceModel, add: @escaping ([URL]) -> Bool, capture: (() async -> Int?)? = nil, captureMessage: String? = nil,
        videoIsOn: Bool = false
    ) {
        self.videoIsOn = videoIsOn
        self.workspace = workspace
        self.add = add
        self.capture = capture
        self.captureMessage = captureMessage
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            AutoSlidesPanel(workspace: workspace, auto: workspace.autoSlides, videoIsOn: videoIsOn)
            if let message = workspace.files.errorMessage {
                Label(message, systemImage: "exclamationmark.triangle")  // stock-chrome: error glyph
                    .font(DSTypography.caption).foregroundStyle(DSColor.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("meetings.slides.error")
            }
            if workspace.deck == nil {
                EmptyState(
                    systemImage: "doc.richtext", title: "Add slides",  // stock-chrome: files glyph
                    message: "Drop a PDF or pictures here. For PowerPoint or Keynote, export to PDF first.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SlideStageView(workspace: workspace, showsVideoSwitch: false)
            }
            if let captureMessage, capture != nil {
                Text(captureMessage).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("meetings.slides.capture.message")
            }
            // One row where it fits, else the link on its own row above the two buttons: never a button split over two lines.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: DSSpacing.sm) {
                    if workspace.deck != nil { linkRow }
                    addRow
                }
                VStack(alignment: .leading, spacing: DSSpacing.sm) {
                    if workspace.deck != nil { linkRow }
                    addRow
                }
            }
            .padding(.bottom, DSSpacing.sm)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay {
            if isTargeted { RoundedRectangle(cornerRadius: DSRadius.panel).strokeBorder(DSColor.accent, lineWidth: 2) }
        }
        .dropDestination(for: URL.self) { urls, _ -> Bool in add(urls) } isTargeted: { isTargeted = $0 }
        // Felt as the dragged files reach the target that will take them, not when they are dropped.
        .onChange(of: isTargeted) { if isTargeted { DSHaptics.alignment() } }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.pdf, .image], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { _ = add(urls) }
        }
        .onChange(of: workspace.page) { if workspace.page != linkedPage { linked = nil } }
        .onAppear { workspace.showSlides() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meetings.slides")
    }

    private var linkRow: some View {
        HStack(spacing: DSSpacing.sm) {
            Button("Slide Changes Here") { Task { await link() } }
                .dsSecondaryButton().fixedSize()
                .disabled(!workspace.hasClock())
                .help("Link the slide shown to this moment, so playback follows the deck later")
                .accessibilityIdentifier("meetings.slides.link")
            if let linked {
                Text(linked).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).lineLimit(1)
                    .accessibilityIdentifier("meetings.slides.linked")
            }
        }
    }

    private var addRow: some View {
        HStack(spacing: DSSpacing.sm) {
            Button(workspace.deck == nil ? "Add Slides…" : "Add More…") { isImporting = true }
                .dsSecondaryButton().fixedSize()
                .disabled(!workspace.files.canAdd || workspace.files.isImporting)
                .accessibilityIdentifier("meetings.slides.add")
            if let capture {
                Button("Capture Slide") { Task { await take(capture) } }
                    .dsSecondaryButton().fixedSize()
                    .disabled(!workspace.files.canAdd || isCapturing)
                    .help("Add what the recorded window shows now as a slide")
                    .accessibilityIdentifier("meetings.slides.capture")
            }
            if workspace.files.isImporting || isCapturing { ProgressView().controlSize(.small) }
        }
    }

    private func take(_ capture: () async -> Int?) async {
        isCapturing = true
        defer { isCapturing = false }
        if let number = await capture() {
            linkedPage = number - 1
            linked = "Captured as slide \(number)"
        }
    }

    private func link() async {
        guard let time = workspace.currentTime() else { return }
        let page = workspace.page
        await workspace.linkCurrentSlide()
        linkedPage = page
        linked = "Slide \(page + 1) linked at \(NotesModel.timestamp(time).trimmingCharacters(in: CharacterSet(charactersIn: "[]")))"
    }
}

/// The Video / Slides switch. Shown only once a slide deck is attached.
/// The notes page on its own, for the running meeting screen (the transcript page has it as a tab).
public struct WorkspaceNotesPage: View {
    private let workspace: WorkspaceModel
    public init(workspace: WorkspaceModel) { self.workspace = workspace }
    public var body: some View { NotesView(workspace: workspace) }
}

public struct WorkspaceStageSwitch: View {
    private let workspace: WorkspaceModel
    private let mediaTitle: String
    /// - Parameter mediaTitle: what the non-slides side is called: "Video", "Audio", or "Hide slides" when there is no recording.
    public init(workspace: WorkspaceModel, mediaTitle: String) {
        self.workspace = workspace
        self.mediaTitle = mediaTitle
    }

    public var body: some View {
        if workspace.deck != nil {
            DSSegmentedControl(
                selection: Binding(get: { workspace.stage }, set: { $0 == .slides ? workspace.showSlides() : workspace.showVideo() }),
                options: [.init(mediaTitle, value: WorkspaceModel.Stage.video), .init("Slides", value: WorkspaceModel.Stage.slides)],
                identifier: "stage.switch")
                .frame(height: 30)
                .help("Show the slides instead of the video")
                .transition(.opacity)
        }
    }
}

/// The tabs above the transcript page: Transcript, Notes, Chat, Files, with the Video / Slides switch and a live badge.
public struct WorkspaceTabBar: View {
    private let workspace: WorkspaceModel
    private let mediaTitle: String
    private let showsStageSwitch: Bool

    /// - Parameter showsStageSwitch: `false` in the two-column layout, where the Video / Slides switch sits above the stage.
    public init(workspace: WorkspaceModel, mediaTitle: String, showsStageSwitch: Bool = true) {
        self.workspace = workspace
        self.mediaTitle = mediaTitle
        self.showsStageSwitch = showsStageSwitch
    }

    public var body: some View {
        HStack(spacing: DSSpacing.md) {
            DSSegmentedControl(
                selection: Binding(get: { workspace.tab }, set: { workspace.tab = $0 }),
                options: WorkspaceModel.Tab.allCases.map { .init(title(for: $0), value: $0) }, identifier: "workspace.tabs")
                .frame(height: 30)
            if workspace.isLive {
                Label("Live", systemImage: "circle.fill")  // stock-chrome: live badge dot
                    .labelStyle(.titleAndIcon).font(DSTypography.caption.weight(.semibold)).foregroundStyle(DSColor.recordingText)
                    .accessibilityLabel("This meeting is being transcribed now")
                    .accessibilityIdentifier("workspace.live")
            }
            Spacer(minLength: DSSpacing.sm)
            if showsStageSwitch { WorkspaceStageSwitch(workspace: workspace, mediaTitle: mediaTitle) }
        }
        .padding(.horizontal, DSSpacing.md).padding(.top, DSSpacing.xxs).padding(.bottom, DSSpacing.sm)
        .background(DSColor.paper)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace.tabBar")
    }

    private func title(for tab: WorkspaceModel.Tab) -> String {
        switch tab {
        case .files where !workspace.files.attachments.isEmpty: "Files · \(workspace.files.attachments.count)"
        default: tab.title
        }
    }
}

/// The content of the Notes, Chat and Files tabs (the Transcript tab stays the editor's own list).
public struct WorkspaceTabContent: View {
    private let workspace: WorkspaceModel
    public init(workspace: WorkspaceModel) { self.workspace = workspace }

    public var body: some View {
        Group {
            switch workspace.tab {
            case .transcript: EmptyView()
            case .notes: NotesView(workspace: workspace)
            case .chat: ChatView(workspace: workspace)
            case .files: FilesView(workspace: workspace)
            }
        }
        .padding(.horizontal, DSSpacing.md)
        .padding(.bottom, DSSpacing.xs)
    }
}

/// The slide viewer shown in the player area while the stage is on Slides.
public struct WorkspaceSlideStage: View {
    private let workspace: WorkspaceModel
    public init(workspace: WorkspaceModel) { self.workspace = workspace }
    public var body: some View { SlideStageView(workspace: workspace, showsVideoSwitch: false) }
}

/// The toolbar's Summarise button: opens Notes with the options sheet. It is the page's primary action (the orange prominent
/// button) until a summary exists; after that it is an ordinary button that offers to summarise again.
public struct WorkspaceSummarizeButton: View {
    private let workspace: WorkspaceModel
    private let iconOnly: Bool
    @State private var showsSheet = false
    /// - Parameter iconOnly: in a narrow window the button keeps its place as an icon, so it is never pushed into the overflow.
    public init(workspace: WorkspaceModel, iconOnly: Bool = false) {
        self.workspace = workspace
        self.iconOnly = iconOnly
    }

    public var body: some View {
        let reason = workspace.summarizeUnavailableReason()
        let again = workspace.notes.summarizedAt != nil
        Group {
            if again {
                button(again: true, reason: reason)
            } else {
                button(again: false, reason: reason).dsProminentButton().tint(DSColor.accent)
            }
        }
        .sheet(isPresented: $showsSheet) { SummarizeSheet(workspace: workspace) { showsSheet = false } }
    }

    private func button(again: Bool, reason: String?) -> some View {
        Button {
            workspace.tab = .notes
            showsSheet = true
        } label: {
            DSToolbarLabel(again ? "Summarise again" : "Summarise", systemImage: "sparkles", iconOnly: iconOnly)
        }
        .labelStyle(iconOnly ? AnyLabelStyle.iconOnly : AnyLabelStyle.titleAndIcon)
        .dsToolbarControl()
        .disabled(reason != nil || workspace.notes.isSummarizing)
        .help(reason ?? "Write a summary of this recording into the notes")
        .accessibilityIdentifier("editor.summarize")
    }
}

/// Shown after the final transcript replaced a live draft that was open.
public struct WorkspaceFinalizingBanner: View {
    private let workspace: WorkspaceModel
    public init(workspace: WorkspaceModel) { self.workspace = workspace }

    public var body: some View {
        if workspace.isFinalizing && !workspace.isLive {
            HStack(spacing: DSSpacing.sm) {
                ProgressView().controlSize(.small)
                Text("The full transcript is being prepared. Summarise will be available when it is ready.").font(DSTypography.caption)
                Spacer()
            }
            .padding(.horizontal, DSSpacing.md).padding(.vertical, DSSpacing.xs).background(DSColor.solidChrome)
            .accessibilityIdentifier("workspace.finalizing")
        }
    }
}

/// Says what could not be done when a meeting's transcript was made, and where the notes are.
public struct WorkspaceNoticeBanner: View {
    private let workspace: WorkspaceModel
    public init(workspace: WorkspaceModel) { self.workspace = workspace }

    public var body: some View {
        if let notice = workspace.notice {
            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                if notice.notesLeftOn != nil {
                    message("Notes, files and chat could not be moved here. They are still on the live draft in the Library.")
                }
                if let missing = notice.missingAudio {
                    message(missing)
                }
                if notice.videoNotAttached {
                    message("All or part of the video could not be added. Its file is kept with the recording.")
                }
                HStack(spacing: DSSpacing.md) {
                    if notice.notesLeftOn != nil {
                        Button("Open Live Draft") { workspace.openDraft() }
                            .accessibilityIdentifier("workspace.notice.openDraft")
                    }
                    Button("Dismiss") { Task { await workspace.dismissNotice() } }
                        .accessibilityIdentifier("workspace.notice.dismiss")
                }
                .buttonStyle(.dsLink).font(DSTypography.caption)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, DSSpacing.md).padding(.vertical, DSSpacing.xs).background(DSColor.solidChrome)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("workspace.notice")
        }
    }

    private func message(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")  // stock-chrome: warning glyph
            .font(DSTypography.caption).foregroundStyle(DSColor.danger).fixedSize(horizontal: false, vertical: true)
    }
}

/// Picks the icon-only or the title-and-icon label style at run time (the two styles are different types).
private struct AnyLabelStyle: LabelStyle {
    let iconOnly: Bool
    static let iconOnly = AnyLabelStyle(iconOnly: true)
    static let titleAndIcon = AnyLabelStyle(iconOnly: false)

    func makeBody(configuration: Configuration) -> some View {
        if iconOnly { configuration.icon } else { Label(configuration).labelStyle(.titleAndIcon) }
    }
}
