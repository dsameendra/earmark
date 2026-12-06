import AppCore
import AppKit
import DesignSystem
import FeatureSupport
import SwiftUI

/// The icon left of Send. It opens a small picker: the screen (the recorded window, right now) first, then slides from the deck.
/// With nothing to attach it is dashed and disabled, and says why in words beside it.
struct AttachPictureButton: View {
    let workspace: WorkspaceModel
    @State private var isOpen = false

    private var chat: ChatModel { workspace.chat }

    var body: some View {
        let reason = workspace.attachDisabledReason
        HStack(spacing: DSSpacing.xs) {
            Button { isOpen.toggle() } label: {
                Image(systemName: chat.hasPicture ? "photo.fill" : "camera.viewfinder")  // stock-chrome: attach glyph
                    .frame(width: 20, height: 20)
                    .foregroundStyle(chat.hasPicture ? DSColor.accent : DSColor.secondaryText)
                    .overlay {
                        if reason != nil {
                            RoundedRectangle(cornerRadius: DSRadius.small)
                                .strokeBorder(DSColor.hairlineStrong, style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                                .padding(-4)
                        }
                    }
            }
            .buttonStyle(.dsHoverIcon)
            .disabled(reason != nil || chat.isAnswering)
            .help(reason ?? "Attach the screen or a slide")
            .accessibilityLabel(chat.hasPicture ? "Change the attached picture" : "Attach the screen or a slide")
            .accessibilityHint(reason ?? "Opens a list of the current screen and the slides")
            .accessibilityIdentifier("chat.attach")
            .popover(isPresented: $isOpen, arrowEdge: .top) { AttachPicker(workspace: workspace, close: { isOpen = false }) }
        }
    }
}

/// The reason nothing can be attached, beside the composer rather than only in a tooltip.
struct AttachReason: View {
    let workspace: WorkspaceModel

    var body: some View {
        if let reason = workspace.attachDisabledReason {
            Text(verbatim: reason).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, DSSpacing.md)
                .accessibilityIdentifier("chat.attach.reason")
        }
    }
}

private struct AttachPicker: View {
    let workspace: WorkspaceModel
    let close: () -> Void
    @State private var source: SlideSource?
    @State private var showsAll = false
    @State private var deckID: AttachmentID?

    private var screenReason: String? { workspace.screenUnavailableReason() }
    private var decks: [Attachment] { workspace.attachableDecks }
    private var deck: Attachment? { decks.first { $0.id == deckID } ?? decks.first }

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            Button {
                close()
                Task { await workspace.attachScreen() }
            } label: {
                HStack(spacing: DSSpacing.sm) {
                    Image(systemName: "macwindow").frame(width: 20)  // stock-chrome: screen glyph
                    VStack(alignment: .leading, spacing: 0) {
                        Text(workspace.isLive ? "Current screen" : "Current frame").font(DSTypography.body)
                        Text(verbatim: screenReason ?? (workspace.isLive ? "The recorded window, right now" : "At the playhead, from the recording"))
                            .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(DSSpacing.sm)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(screenReason != nil)
            .accessibilityIdentifier("chat.attach.screen")
            if let deck {
                Divider()
                HStack {
                    Text("SLIDES").font(DSTypography.label).tracking(DSTypography.labelTracking).foregroundStyle(DSColor.secondaryText)
                    Spacer()
                    if decks.count > 1 {
                        Menu(deck.title) {
                            ForEach(decks) { item in Button(item.title) { deckID = item.id; showsAll = false } }
                        }
                        .menuStyle(.borderlessButton).fixedSize().accessibilityIdentifier("chat.attach.deck")
                    }
                }
                if let source {
                    thumbnails(source: source, deck: deck)
                }
            }
            Text("Only the recorded window is used, never your whole display.")
                .font(DSTypography.caption).foregroundStyle(DSColor.tertiaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(DSSpacing.md)
        .frame(width: 300)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.attach.picker")
        .task(id: "\(deck?.id.description ?? "")/\(deck?.pageCount ?? 0)") {
            guard let deck, let location = await workspace.files.location(of: deck) else { source = nil; return }
            source = SlideSource(attachment: deck, location: location)
        }
    }

    @ViewBuilder private func thumbnails(source: SlideSource, deck: Attachment) -> some View {
        let count = source.pageCount
        let shown = showsAll ? count : min(3, count)
        let columns = [GridItem(.adaptive(minimum: 80), spacing: DSSpacing.xs)]
        ScrollView {
            LazyVGrid(columns: columns, spacing: DSSpacing.xs) {
                ForEach(0..<shown, id: \.self) { index in
                    Button {
                        close()
                        Task { await workspace.attachSlide(of: deck, page: index) }
                    } label: {
                        Group {
                            if let image = source.image(at: index, size: CGSize(width: 160, height: 100)) {
                                Image(nsImage: image).resizable().scaledToFit()
                            } else {
                                Color.clear
                            }
                        }
                        .frame(height: 46).frame(maxWidth: .infinity)
                        .padding(2)
                        .background(DSColor.contentBackground, in: RoundedRectangle(cornerRadius: DSRadius.small))
                        .overlay(RoundedRectangle(cornerRadius: DSRadius.small).strokeBorder(DSColor.hairline))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Slide \(index + 1)")
                    .accessibilityIdentifier("chat.attach.slide.\(index)")
                }
            }
        }
        .frame(maxHeight: showsAll ? 200 : 64)
        if count > 3 {
            Button(showsAll ? "Show fewer" : "Choose from the deck…") { showsAll.toggle() }
                .buttonStyle(.dsLink).font(DSTypography.caption)
                .accessibilityIdentifier("chat.attach.more")
            Text("\(count) slides").font(DSTypography.caption).foregroundStyle(DSColor.tertiaryText)
        }
    }
}

/// The picture waiting beside the question: a preview, where it goes, and a remove button. Send is the only way it leaves.
struct PicturePreviewChip: View {
    let chat: ChatModel

    var body: some View {
        if let picture = chat.picture {
            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                HStack(spacing: DSSpacing.sm) {
                    PictureThumbnail(data: picture.png, width: 64, height: 40)
                    VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                        Text(verbatim: picture.label).font(DSTypography.caption.weight(.semibold)).lineLimit(1)
                        ProviderBadge(
                            IntelligenceCopy.pictureDestination(chat.chatRoute.provider), leavesMac: !chat.chatRoute.provider.isOnDevice,
                            style: .line)
                            .accessibilityIdentifier("chat.picture.destination")
                    }
                    Spacer(minLength: 0)
                    Button("Remove Picture", systemImage: "xmark.circle.fill") { chat.removePicture() }  // stock-chrome: remove glyph
                        .labelStyle(.iconOnly).buttonStyle(.dsHoverIcon)
                        .help("Remove the picture")
                        .accessibilityIdentifier("chat.picture.remove")
                }
                if let advice = IntelligenceCopy.pictureAdvice(chat.chatRoute.provider) {
                    Text(verbatim: advice).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("chat.picture.advice")
                }
            }
            .padding(DSSpacing.sm)
            .background(DSColor.paper, in: RoundedRectangle(cornerRadius: DSRadius.medium))
            .overlay(RoundedRectangle(cornerRadius: DSRadius.medium).strokeBorder(DSColor.accent.opacity(0.5)))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Attached picture, \(picture.label)")
            .accessibilityIdentifier("chat.picture.chip")
        }
        if let notice = chat.pictureNotice {
            Text(verbatim: notice).font(DSTypography.caption).foregroundStyle(DSColor.danger)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("chat.picture.notice")
        }
    }
}

struct PictureThumbnail: View {
    let data: Data
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        Group {
            if let image = NSImage(data: data) {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Color.clear
            }
        }
        .frame(width: width, height: height)
        .background(DSColor.contentBackground)
        .clipShape(RoundedRectangle(cornerRadius: DSRadius.small))
        .overlay(RoundedRectangle(cornerRadius: DSRadius.small).strokeBorder(DSColor.hairline))
        .accessibilityHidden(true)
    }
}

/// What a sent question shows: the picture, and where it went.
struct SentPicture: View {
    let chat: ChatModel
    let message: ChatMessage
    let note: ChatPictureNote
    @State private var data: Data?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .trailing, spacing: DSSpacing.xxs) {
            if let data {
                PictureThumbnail(data: data, width: 120, height: 75)
            } else if loaded {
                Text("Picture removed").font(DSTypography.caption).foregroundStyle(DSColor.tertiaryText)
                    .accessibilityIdentifier("chat.picture.removed")
            }
            ProviderBadge(IntelligenceCopy.pictureSentLabel(note), leavesMac: note.sent && !note.provider.isOnDevice)
                .accessibilityIdentifier("chat.picture.sent")
        }
        .task(id: message.id) {
            data = await chat.pictureData(of: message)
            loaded = true
        }
    }
}

/// "Send this picture to Anthropic?" The first time a picture would leave for a provider; a picture is never sent before it.
struct PictureConsentSheet: View {
    let chat: ChatModel
    let provider: AIProviderID

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.md) {
            Text(verbatim: IntelligenceCopy.pictureConsentTitle(provider)).font(DSTypography.headline)
            Text(verbatim: IntelligenceCopy.pictureConsentHeadline(provider)).font(DSTypography.body.weight(.semibold))
            Text(verbatim: IntelligenceCopy.pictureConsentBody).font(DSTypography.body).foregroundStyle(DSColor.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let picture = chat.picture {
                HStack(spacing: DSSpacing.sm) {
                    PictureThumbnail(data: picture.png, width: 96, height: 60)
                    Text(verbatim: picture.label).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                }
            }
            HStack {
                Button("Cancel") { chat.cancelPictureConsent() }
                    .keyboardShortcut(.cancelAction).accessibilityIdentifier("chat.pictureConsent.cancel")
                Spacer()
                Button("Send Text Only") { chat.answerPictureConsent(allow: false) }
                    .accessibilityIdentifier("chat.pictureConsent.textOnly")
                Button("Allow Pictures and Send") { chat.answerPictureConsent(allow: true) }
                    .keyboardShortcut(.defaultAction).dsProminentButton()
                    .accessibilityIdentifier("chat.pictureConsent.allow")
            }
        }
        .padding(DSSpacing.lg)
        .frame(width: 400)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.pictureConsent")
    }
}
