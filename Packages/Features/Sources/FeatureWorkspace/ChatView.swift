import AppCore
import AppKit
import DesignSystem
import FeatureSupport
import SwiftUI

/// The Chat tab: questions about this recording, answered from its transcript, notes, summary and files, with sources.
struct ChatView: View {
    let workspace: WorkspaceModel
    @FocusState private var inputFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirmClear = false
    @State private var showsObsidianSheet = false
    @State private var obsidian: ObsidianExportModel

    init(workspace: WorkspaceModel) {
        self.workspace = workspace
        _obsidian = State(initialValue: ObsidianExportModel(workspace: workspace, kind: .chat))
    }

    private var chat: ChatModel { workspace.chat }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            providerStrip
            if let reason = workspace.chatUnavailableReason() {
                VStack(spacing: DSSpacing.sm) {
                    EmptyState(systemImage: "sparkles", title: "Chat is not available")  // stock-chrome: AI glyph
                    // Verbatim: a provider's model name must never be read as Markdown.
                    Text(verbatim: reason).font(DSTypography.body).foregroundStyle(DSColor.secondaryText)
                        .multilineTextAlignment(.center).padding(.horizontal, DSSpacing.lg)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("chat.unavailable")
            } else {
                conversation
                if workspace.isLive && !chat.messages.isEmpty { quickActions }
                composer
                Text(verbatim: footer)
                    .font(DSTypography.caption).foregroundStyle(DSColor.tertiaryText)
                    .padding(.horizontal, DSSpacing.md).padding(.bottom, DSSpacing.sm)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(DSColor.contentBackground)
        .clipShape(RoundedRectangle(cornerRadius: DSRadius.panel))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.page")
        .onAppear { workspace.bindChat() }
        .sheet(isPresented: $showsObsidianSheet) {
            ObsidianExportSheet(model: obsidian, notes: "", canIncludeTranscript: false) { showsObsidianSheet = false }
        }
        .confirmationDialog("Clear this conversation?", isPresented: $confirmClear) {
            Button("Clear Conversation", role: .destructive) { Task { await chat.clear() } }
        } message: {
            Text("The questions and answers for this recording are deleted. Your notes and summary are not affected.")
        }
    }

    private var footer: String {
        let reads = workspace.isLive ? "what has been said so far" : "the transcript, notes and files"
        let route = workspace.chatRoute
        if route.provider.isOnDevice { return "Answered on this Mac from \(reads). Check important details at the sources." }
        let by = IntelligenceCopy.name(route.provider)
        return "Answered by \(by) from \(reads). Sources are found by Earmark on this Mac. Chat history is saved on this Mac. Check important details at the sources."
    }

    /// Which AI answers, and whether the question leaves the Mac. The icon and the words change together.
    private var providerStrip: some View {
        let route = workspace.chatRoute
        return VStack(alignment: .leading, spacing: DSSpacing.xxs) {
            Text(verbatim: IntelligenceCopy.routeName(route.model == nil ? AIRoute(provider: route.provider, model: nil) : route))
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).lineLimit(1)
                .accessibilityIdentifier("chat.provider")
            ProviderBadge(IntelligenceCopy.chatDestination(route.provider), leavesMac: !route.provider.isOnDevice)
                .accessibilityIdentifier("chat.destination")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DSSpacing.md).padding(.vertical, DSSpacing.xs)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.providerStrip")
        .task { await workspace.refreshProviders() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await workspace.refreshProviders() }
        }
    }

    private var header: some View {
        // The meeting screen's inspector is narrow: the labels give way before anything is cut off.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DSSpacing.sm) {
                scopeMenu
                Spacer(minLength: DSSpacing.sm)
                reach
                saveChatButton.labelStyle(.titleAndIcon)
                clearButton.labelStyle(.titleAndIcon)
            }
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                HStack(spacing: DSSpacing.sm) {
                    scopeMenu
                    Spacer(minLength: DSSpacing.xs)
                    saveChatButton.labelStyle(.iconOnly)
                    clearButton.labelStyle(.iconOnly)
                }
                reach
            }
        }
        .padding(.horizontal, DSSpacing.md).padding(.vertical, DSSpacing.sm)
    }

    @ViewBuilder private var reach: some View {
        if workspace.isLive, let upTo = chat.answeredUpTo {
            Text("Up to \(clock(upTo)) of the live transcript").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .lineLimit(1)
                .accessibilityIdentifier("chat.reach")
        }
    }

    private var hasAnswers: Bool { chat.messages.contains { $0.role == .assistant } }

    private var saveChatButton: some View {
        Button("Save to Obsidian", systemImage: "arrow.down.doc") { openObsidian(saving: nil) }  // stock-chrome: save to Obsidian glyph
            .buttonStyle(.dsHoverIcon).disabled(!hasAnswers)
            .help("Save this conversation to your Obsidian vault")
            .accessibilityIdentifier("chat.saveToObsidian")
    }

    /// Opens the save sheet for one answer, or for the whole conversation when `answer` is nil.
    private func openObsidian(saving answer: ChatMessage?) {
        let turns = ObsidianChatTurn.turns(
            from: chat.messages, route: { chat.route(of: $0) }, fallbackOnDevice: workspace.chatRoute.provider.isOnDevice)
        guard !turns.isEmpty else { return }
        obsidian.configureChat(turns: turns, answerID: answer?.id)
        showsObsidianSheet = true
    }

    private var clearButton: some View {
        Button("Clear", systemImage: "trash") { confirmClear = true }  // stock-chrome: clear chat
            .buttonStyle(.dsHoverIcon).disabled(chat.messages.isEmpty && !chat.isAnswering)
            .help("Clear this conversation")
            .accessibilityIdentifier("chat.clear")
    }

    private var quickActions: some View {
        WrapRow {
            ForEach(ChatModel.quickActions, id: \.id) { action in
                Button(action.question) { chat.ask(action.question) }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(chat.isAnswering)
                    .accessibilityIdentifier("chat.quick.\(action.id)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DSSpacing.md).padding(.top, DSSpacing.xs)
    }

    private var scopeMenu: some View {
        Menu {
            Picker("Answer from", selection: Binding(get: { chat.scope }, set: { chat.scope = $0 })) {
                Text("Everything (transcript, notes, files)").tag(ChatScope.everything)
                Text("Summary and notes only").tag(ChatScope.summaryAndNotes)
            }
            .pickerStyle(.inline)
        } label: {
            Label(chat.scope == .everything ? "Sources: Everything" : "Sources: Summary and notes", systemImage: "text.book.closed")  // stock-chrome: sources glyph
        }
        .menuStyle(.borderlessButton).fixedSize()
        .accessibilityIdentifier("chat.scope")
        .help("Choose what answers may use")
    }

    private var conversation: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: DSSpacing.md) {
                    if chat.messages.isEmpty && !chat.isAnswering { starter }
                    ForEach(chat.messages) { message in
                        if let notice = chat.switchNotice(before: message) { SwitchNotice(text: notice) }
                        Bubble(
                            message: message, route: chat.route(of: message), workspace: workspace, note: chat.pictureNotes[message.id],
                            onSaveToObsidian: { openObsidian(saving: message) }
                        ).id(message.id)
                            .dsTransition(.settle)
                    }
                    if chat.isAnswering { StreamingAnswer(chat: chat, proxy: proxy).id("answering").transition(.opacity) }
                    if let failure = chat.failure {
                        AIFailureBar(failure, identifier: "chat.error") { action in
                            switch action {
                            case .retry: chat.retry()
                            case .useApple: chat.retry(using: .apple)
                            default: chat.dismissError()
                            }
                        }
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .dsAnimation(.settle, value: chat.messages.count)
                .dsAnimation(.glide, value: chat.isAnswering)
                .padding(DSSpacing.md)
            }
            .onChange(of: chat.messages.count) { withAnimation(reduceMotion ? nil : DSMotion.glide.animation()) { proxy.scrollTo("end") } }
        }
        .accessibilityIdentifier("chat.conversation")
    }

    private var starter: some View {
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            Text(workspace.isLive ? "Ask about what has been said so far." : "Ask anything about this recording.")
                .font(DSTypography.headline)
            Text("Answers come from the transcript, your notes and attached files first. When they do not say, you get a short answer from general knowledge, clearly labelled.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            WrapRow {
                ForEach(suggestions, id: \.self) { suggestion in
                    Button(suggestion) { chat.ask(suggestion) }
                        .buttonStyle(.bordered).controlSize(.small)
                        .accessibilityIdentifier("chat.suggestion")
                }
            }
        }
        .padding(.vertical, DSSpacing.md)
    }

    private var suggestions: [String] {
        ChatModel.suggestions(for: workspace.source, hasFiles: !workspace.files.attachments.isEmpty, isLive: workspace.isLive)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            PicturePreviewChip(chat: chat)
            HStack(alignment: .bottom, spacing: DSSpacing.sm) {
                @Bindable var chat = chat
                TextField(workspace.isLive ? "Ask about the meeting so far…" : "Ask about this recording…", text: $chat.draft, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...4).focused($inputFocused)
                    .onSubmit { chat.send() }
                    .padding(DSSpacing.sm)
                    .background(DSColor.paper, in: RoundedRectangle(cornerRadius: DSRadius.medium))
                    // Without an edge the field is the same tone as the panel in dark mode.
                    .overlay(RoundedRectangle(cornerRadius: DSRadius.medium).strokeBorder(DSColor.hairlineStrong))
                    .accessibilityIdentifier("chat.input")
                AttachPictureButton(workspace: workspace)
                Button("Send", systemImage: "arrow.up") { chat.send() }  // stock-chrome: send glyph
                    .labelStyle(.iconOnly).dsProminentButton().buttonBorderShape(.circle)
                    .disabled(!chat.canSend).keyboardShortcut(.return, modifiers: .command)
                    .accessibilityIdentifier("chat.send")
            }
            AttachReason(workspace: workspace)
        }
        .padding(DSSpacing.md)
        .sheet(item: Binding(get: { chat.pictureConsentFor.map(PictureConsentRequest.init) }, set: { if $0 == nil { chat.cancelPictureConsent() } })) { request in
            PictureConsentSheet(chat: chat, provider: request.provider)
        }
    }

    private func clock(_ time: TimeInterval) -> String { NotesModel.timestamp(time).trimmingCharacters(in: CharacterSet(charactersIn: "[]")) }
}

private struct PictureConsentRequest: Identifiable {
    let provider: AIProviderID
    var id: String { provider.rawValue }
}

private struct Bubble: View {
    let message: ChatMessage
    let route: AIRoute?
    let workspace: WorkspaceModel
    let note: ChatPictureNote?
    let onSaveToObsidian: () -> Void

    var body: some View {
        let isUser = message.role == .user
        VStack(alignment: isUser ? .trailing : .leading, spacing: DSSpacing.xs) {
            if isUser, let note { SentPicture(chat: workspace.chat, message: message, note: note) }
            if isUser {
                Text(message.text)
                    .font(DSTypography.body).textSelection(.enabled)
                    .foregroundStyle(DSColor.onAccent)
                    .padding(.horizontal, DSSpacing.md).padding(.vertical, DSSpacing.sm)
                    .background(DSColor.accent, in: RoundedRectangle(cornerRadius: DSRadius.medium))
            } else {
                AnswerBody(text: message.text, isStreaming: false, onDevice: route?.provider.isOnDevice ?? workspace.chatRoute.provider.isOnDevice)
                    .padding(.horizontal, DSSpacing.md).padding(.vertical, DSSpacing.sm)
                    .background(DSColor.paper, in: RoundedRectangle(cornerRadius: DSRadius.medium))
                    .contextMenu {
                        Button("Copy") { AnswerCopy.copy(message.text, markdown: false) }
                        Button("Copy as Markdown") { AnswerCopy.copy(message.text, markdown: true) }
                        Divider()
                        Button("Save to Obsidian…", action: onSaveToObsidian)
                    }
            }
            if !message.sources.isEmpty {
                WrapRow {
                    ForEach(message.sources) { source in
                        Button { workspace.open(source) } label: { Label(source.label, systemImage: Self.symbol(source.kind)) }
                            .buttonStyle(.bordered).controlSize(.mini)
                            .help("Go to \(source.label)")
                            .accessibilityLabel("Source \(source.label)")
                            .accessibilityIdentifier("chat.source")
                    }
                }
            }
            if !isUser {
                HStack(spacing: DSSpacing.sm) {
                    if let route {
                        ProviderBadge(IntelligenceCopy.answerLabel(route), leavesMac: !route.provider.isOnDevice)
                            .accessibilityIdentifier("chat.message.provider")
                    }
                    Button("Copy", systemImage: "doc.on.doc") { AnswerCopy.copy(message.text, markdown: false) }  // stock-chrome: copy glyph
                        .labelStyle(.iconOnly).buttonStyle(.dsHoverIcon).controlSize(.small)
                        .help("Copy this answer as plain text")
                        .accessibilityIdentifier("chat.message.copy")
                    Button("Save to Obsidian", systemImage: "arrow.down.doc", action: onSaveToObsidian)  // stock-chrome: save to Obsidian glyph
                        .labelStyle(.iconOnly).buttonStyle(.dsHoverIcon).controlSize(.small)
                        .help("Save this answer to your Obsidian vault")
                        .accessibilityIdentifier("chat.message.saveToObsidian")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(isUser ? "chat.message.user" : "chat.message.assistant")
    }

    static func symbol(_ kind: ChatSource.Kind) -> String {  // stock-chrome: source glyphs
        switch kind {
        case .transcript: "clock"
        case .page: "doc.richtext"
        case .notes, .summary: "note.text"
        }
    }
}

/// Wraps its children onto as many lines as needed.
struct WrapRow<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        FlowLayout(spacing: DSSpacing.xs) { content() }
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrange(width: bounds.width, subviews: subviews)
        for (index, origin) in result.origins.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, origins: [CGPoint]) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x + size.width > width, x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowHeight), origins)
    }
}


/// The answer while it streams. It reads the growing text itself, so each token re-evaluates only this bubble, not the whole conversation.
private struct StreamingAnswer: View {
    let chat: ChatModel
    let proxy: ScrollViewProxy

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            if chat.partial.isEmpty {
                HStack(spacing: DSSpacing.xs) {
                    ProgressView().controlSize(.small)
                    Text(chat.isWaitingForTranscription ? "Waiting for the transcript to catch up…" : "Reading the transcript…")
                        .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                AnswerBody(text: chat.partial, isStreaming: true, onDevice: chat.chatRoute.provider.isOnDevice)
            }
            Button("Stop") { chat.stop() }.controlSize(.small).accessibilityIdentifier("chat.stop")
        }
        .padding(DSSpacing.md)
        .background(DSColor.paper, in: RoundedRectangle(cornerRadius: DSRadius.medium))
        .accessibilityIdentifier("chat.answering")
        .onChange(of: chat.partial) { proxy.scrollTo("end") }
    }
}

/// "Changed to Claude API. Earlier messages are sent too." between two answers by different providers.
private struct SwitchNotice: View {
    let text: String

    var body: some View {
        HStack(spacing: DSSpacing.sm) {
            Rectangle().fill(DSColor.hairline).frame(height: 1)
            Text(verbatim: text).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).fixedSize(horizontal: false, vertical: true)
            Rectangle().fill(DSColor.hairline).frame(height: 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat.switchNotice")
    }
}

/// An answer drawn as Markdown. A paragraph that starts "From general knowledge:" is shown under a quiet label instead, so what the
/// recording said is never mistaken for what was added. Earmark's source chips never include it.
struct AnswerBody: View {
    static let generalMarker = "From general knowledge:"
    let text: String
    let isStreaming: Bool
    /// Apple Intelligence answers on this Mac; its general knowledge is labelled "may be wrong".
    var onDevice = false

    var body: some View {
        let parts = AnswerSections.split(text, marker: Self.generalMarker)
        VStack(alignment: .leading, spacing: DSSpacing.sm) {
            if !parts.grounded.isEmpty || parts.general == nil {
                MarkdownText(parts.grounded, isStreaming: isStreaming && parts.general == nil)
            }
            if let general = parts.general {
                if !parts.grounded.isEmpty { Divider() }
                GeneralKnowledgeLabel(mayBeWrong: onDevice)
                if !general.isEmpty { MarkdownText(general, isStreaming: isStreaming) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}

enum AnswerCopy {
    /// Plain text by default; Markdown is the answer as written (links and images are already removed from it).
    static func copy(_ text: String, markdown: Bool) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(markdown ? text : MarkdownParser.plainText(text), forType: .string)
    }
}
