import AppCore
import DesignSystem
import FeatureSupport
import SwiftUI
import UniformTypeIdentifiers

// Settings > Intelligence, layout A (specs/design/1.2.4-ai-mockups): two role pickers over a provider list, with one sheet for
// consent, key entry and models. Every control is identified `settings.intelligence.*`.

/// "Summaries use" and "Chat uses", each with a line saying where text goes.
struct AIRolePickers: View {
    let ai: AIProvidersModel

    var body: some View {
        Section {
            RolePicker(ai: ai, purpose: .summaries, title: "Summaries use")
            RolePicker(ai: ai, purpose: .chat, title: "Chat uses")
            if let notice = ai.notice {
                HStack(alignment: .top, spacing: DSSpacing.sm) {
                    Image(systemName: "info.circle").accessibilityHidden(true)  // stock-chrome: notice glyph
                    Text(verbatim: notice).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("Dismiss", systemImage: "xmark") { ai.dismissNotice() }  // stock-chrome: dismiss
                        .labelStyle(.iconOnly).buttonStyle(.dsHoverIcon).accessibilityIdentifier("settings.intelligence.notice.dismiss")
                }
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settings.intelligence.notice")
            }
        } header: {
            Text("Which AI")
        } footer: {
            Text("Audio never leaves this Mac. Text leaves only for an AI you add. If the chosen AI fails, Earmark tells you and does not switch to another one.")
        }
    }
}

private struct RolePicker: View {
    let ai: AIProvidersModel
    let purpose: IntelligencePurpose
    let title: String

    var body: some View {
        // Read here, in this view's body, so a change made elsewhere shows at once (CLAUDE.md, 1.2.2).
        let current = ai.route(for: purpose).provider
        LabeledContent(title) {
            VStack(alignment: .trailing, spacing: DSSpacing.xxs) {
                Picker(title, selection: Binding(get: { ai.route(for: purpose).provider }, set: { ai.choose($0, for: purpose) })) {
                    ForEach(ai.providers, id: \.self) { provider in
                        Text(verbatim: label(provider, current: current)).tag(provider)
                    }
                }
                .labelsHidden().fixedSize()
                .accessibilityLabel(title)
                .accessibilityIdentifier("settings.intelligence.\(purpose.rawValue).picker")
                ProviderBadge(IntelligenceCopy.destination(current), leavesMac: !current.isOnDevice)
                    .accessibilityIdentifier("settings.intelligence.\(purpose.rawValue).destination")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.intelligence.\(purpose.rawValue)")
    }

    private func label(_ provider: AIProviderID, current: AIProviderID) -> String {
        if provider == current { return ai.title(of: purpose) }
        let name = IntelligenceCopy.name(provider)
        guard let need = ai.needs(provider) else { return name }
        return "\(name) · \(need)"
    }
}

/// The provider list.
struct AIProviderList: View {
    let ai: AIProvidersModel
    let apple: IntelligenceSettingsModel

    var body: some View {
        Section("Providers") {
            ForEach(ai.rows) { row in ProviderRow(ai: ai, apple: apple, row: row) }
        }
    }
}

struct ProviderRow: View {
    let ai: AIProvidersModel
    let apple: IntelligenceSettingsModel
    let row: AIProvidersModel.Row
    @Environment(\.openURL) private var openURL

    private var identifier: String { "settings.intelligence.provider.\(row.id)" }

    var body: some View {
        let status = ai.rowStatus(row)
        HStack(alignment: .center, spacing: DSSpacing.md) {
            Image(systemName: symbol).frame(width: 28, height: 28)  // stock-chrome: provider glyph
                .foregroundStyle(DSColor.secondaryText)
                .background(DSColor.insetBackground, in: RoundedRectangle(cornerRadius: DSRadius.small))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Text(verbatim: title).font(DSTypography.body.weight(.medium))
                Text(verbatim: subtitle).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                if !ai.isOffered(row) {
                    Text("This version of Earmark does not include it yet. There is nothing to set up.")
                        .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                        .accessibilityIdentifier("\(identifier).reason")
                }
                if case .provider(.apple) = row, !apple.availability.isAvailable || !apple.hasService {
                    Text(verbatim: apple.statusDetail).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: DSSpacing.sm)
            statusLabel(status)
            action
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder private func statusLabel(_ status: AIProvidersModel.RowStatus) -> some View {
        let tint: Color = status.tone == .good ? DSColor.success : (status.tone == .caution ? DSColor.warning : DSColor.secondaryText)
        let glyph = status.tone == .good ? "checkmark" : (status.tone == .caution ? "exclamationmark.triangle" : "minus")  // stock-chrome: status glyphs
        Label { Text(verbatim: apple.hasService || row != .provider(.apple) ? status.text : "Not available") } icon: {
            Image(systemName: glyph).imageScale(.small)  // stock-chrome: status glyph
        }
        .font(DSTypography.caption.weight(.semibold)).foregroundStyle(tint)
        .accessibilityIdentifier(row == .provider(.apple) ? "settings.intelligence.status" : "\(identifier).status")
    }

    @ViewBuilder private var action: some View {
        if row == .provider(.apple), apple.canOpenSystemSettings {
            Button("Open System Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.Siri-Settings.extension") { openURL(url) }
            }
            .controlSize(.small).accessibilityIdentifier("settings.intelligence.openSystemSettings")
        } else if let title = ai.actionTitle(row), case .provider(let provider) = row {
            Button(title) { ai.review(provider) }
                .controlSize(.small).accessibilityLabel("\(title.replacingOccurrences(of: "…", with: "")) \(IntelligenceCopy.name(provider))")
                .accessibilityIdentifier("\(identifier).manage")
        }
    }

    private var title: String {
        switch row {
        case .provider(let provider):
            switch provider {
            case .openAIAPI: "OpenAI API (ChatGPT models)"
            case .claudeCode: "Claude Code (your installation)"
            case .codex: "Codex (your installation)"
            default: IntelligenceCopy.name(provider)
            }
        }
    }

    private var subtitle: String {
        switch row {
        case .provider(let provider):
            switch provider {
            case .apple: "On this Mac · Default · Free"
            case .claudeAPI: "Anthropic · Billed to your API account"
            case .openAIAPI: "OpenAI · Billed separately from ChatGPT"
            case .claudeCode: "Anthropic · Runs the Claude Code on your Mac; text goes to Anthropic"
            case .codex: "OpenAI · Runs the Codex on your Mac; text goes to OpenAI"
            case .chatGPTPlan: "OpenAI · Uses your ChatGPT plan; text goes to OpenAI"
            }
        }
    }

    private var symbol: String {  // stock-chrome: provider glyphs
        switch row {
        case .provider(let provider):
            switch provider {
            case .apple: "laptopcomputer"
            case .claudeAPI, .openAIAPI: "cloud"
            case .claudeCode, .codex: "terminal"
            case .chatGPTPlan: "person.crop.circle"
            }
        }
    }
}

/// "Summarise automatically when a meeting finishes", with the separate permission a cloud provider needs.
struct AutomaticSummariesToggle: View {
    let ai: AIProvidersModel

    var body: some View {
        let provider = ai.route(for: .summaries).provider
        let local = provider.isOnDevice
        let blocked = local && !BackgroundGeneration.isAllowed()
        VStack(alignment: .leading, spacing: DSSpacing.xxs) {
            Toggle(isOn: Binding(get: { ai.autoSummarize.value && !blocked }, set: { ai.setAutomatic($0) })) {
                VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                    Text("Summarise automatically when a meeting finishes")
                    Text(verbatim: caption(provider, blocked: blocked)).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .disabled(blocked)
            .accessibilityIdentifier("settings.intelligence.auto")
            if blocked {
                Text(BackgroundGeneration.notAllowedNote).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    .accessibilityIdentifier("settings.intelligence.auto.memory")
            }
        }
    }

    private func caption(_ provider: AIProviderID, blocked: Bool) -> String {
        if provider.isOnDevice { return "On this Mac with Apple Intelligence." }
        let name = IntelligenceCopy.name(provider)
        if ai.automaticAllowed(for: provider) {
            if let granted = ai.status(of: provider).consent?.grantedAt {
                return "Sends each meeting to \(IntelligenceCopy.recipient(provider)). Allowed \(granted.formatted(.dateTime.day().month().year()))."
            }
            return "Sends each meeting to \(IntelligenceCopy.recipient(provider))."
        }
        return ai.autoSummarize.value ? "" : "Off. With \(name) this asks for separate permission."
    }
}

// MARK: - Sheets

/// The one sheet. Consent, then the key, replace each other in place.
struct AIProviderSheets: ViewModifier {
    let ai: AIProvidersModel

    func body(content: Content) -> some View {
        content.sheet(
            item: Binding(get: { ai.activeSheet }, set: { if $0 == nil { ai.dismissSheet() } })
        ) { sheet in
            switch sheet {
            case .consent(let pending): ConsentSheet(ai: ai, provider: pending.provider)
            case .automatic(let provider): AutomaticConsentSheet(ai: ai, provider: provider)
            case .setup(let provider):
                if provider.usesCommandLine {
                    CommandLineSheet(ai: ai, provider: provider)
                } else if provider.usesSignIn {
                    SignInSheet(ai: ai, provider: provider)
                } else {
                    KeySheet(ai: ai, provider: provider)
                }
            }
        }
    }
}

private struct SheetFrame<Content: View>: View {
    let title: String
    let identifier: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.md) {
            Text(verbatim: title).font(DSTypography.title2).accessibilityAddTraits(.isHeader)
            content
        }
        .padding(DSSpacing.xl)
        .frame(width: 460)
        .background(DSColor.contentBackground)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }
}

/// What each provider's first-use sheet says. Fixed sentences: nothing here comes from a provider.
struct ProviderDisclosure {
    let provider: AIProviderID

    var title: String { provider.usesCommandLine ? "Send text through \(IntelligenceCopy.name(provider))?" : "Send text to \(IntelligenceCopy.recipient(provider))?" }

    var destination: String {
        switch provider {
        case .claudeAPI, .openAIAPI: "Sends text to \(IntelligenceCopy.host(provider) ?? IntelligenceCopy.recipient(provider))"
        case .claudeCode: "Sends text to Anthropic, through the Claude Code on your Mac"
        case .codex: "Sends text to OpenAI, through the Codex on your Mac"
        case .chatGPTPlan: "Sends text to OpenAI with your ChatGPT sign-in"
        case .apple: IntelligenceCopy.destination(.apple)
        }
    }

    /// For the command-line tools: what the owner decided must be said plainly.
    var terms: String? {
        switch provider {
        case .claudeCode:
            "Anthropic's terms for an app that runs Claude Code on a subscription are unclear. Earmark runs the copy you installed, unchanged, and never signs you in, reads your login or passes it on. You decide whether this use suits your account. In Earmark's safety check, Claude Code did not read your global instruction file (~/.claude/CLAUDE.md) or any other setting, tool or plugin of yours when run this way. This depends on the Claude Code version, so Earmark checks the version first."
        case .codex:
            "OpenAI's terms do not say whether an app may run Codex for you. Earmark runs the copy you installed, unchanged, inside a restricted macOS sandbox: it can start no other program, read nothing in your home folder except its own sign-in file (so not your global instructions, ~/.codex/AGENTS.md, or any setting of yours), and write only to a private temporary folder. Earmark never signs you in or passes your login on, and checks the sandbox on every status check. The sandbox cannot limit which internet hosts Codex reaches. You decide whether this use suits your account."
        case .chatGPTPlan:
            "OpenAI's Sign in with ChatGPT terms apply. Earmark keeps your sign-in in your Keychain on this Mac, uses it only for requests you start (or automatic summaries you allow), and never shares it. Sign out here at any time."
        default: nil
        }
    }

    var termsTitle: String {
        switch provider {
        case .codex: "OpenAI's terms and your instructions"
        case .chatGPTPlan: "Sign in with ChatGPT"
        default: "Anthropic's terms"
        }
    }

    /// The three plain lines the sheet leads with; everything else is under Details. The command-line tools add a fourth, because
    /// their own global instruction files may travel with the text and that must not be folded away.
    var summary: [(label: String, text: String)] {
        var lines = [
            (label: "Sends", text: "Transcript text, speaker names and your notes"),
            (label: "Not sent", text: "Audio and video"),
            (label: "Cost", text: shortCost),
        ]
        if provider.usesCommandLine {
            if provider == .claudeCode {
                lines.append((label: "Also", text: "Your global instruction file was not read in Earmark's safety check. Details explain."))
            } else {
                lines.append((label: "Also", text: "Your global instruction file (AGENTS.md) may be sent with your text. Details explain."))
            }
        }
        return lines
    }

    var shortCost: String {
        switch provider {
        case .claudeAPI: "Billed to your Anthropic API account"
        case .openAIAPI: "Billed to your OpenAI API account"
        case .claudeCode: "Counts against your Claude plan"
        case .codex, .chatGPTPlan: "Counts against your ChatGPT plan"
        case .apple: "Free"
        }
    }

    var cost: String {
        switch provider {
        case .claudeAPI: "Billed to your Anthropic API account. A one-hour meeting is about US$0.08 per summary with Sonnet 5.5 (estimate)."
        case .openAIAPI: "Billed to your OpenAI API account, separately from any ChatGPT plan. A one-hour meeting is about US$0.08 per summary with gpt-6.2-sol (estimate)."
        case .claudeCode: "Counts against your Claude plan limits (a claude.ai subscription), or your API account if Claude Code is signed in that way."
        case .codex: "Counts against your ChatGPT plan limits, or your API account if Codex is signed in that way."
        case .chatGPTPlan: "Counts against your ChatGPT plan limits. Nothing is billed to an API account."
        case .apple: "Free."
        }
    }

    var afterwards: String {
        switch provider {
        case .claudeAPI: "Not used for training without your permission. Anthropic may keep some data for a time."
        case .openAIAPI: "Not used for training unless you opted in. OpenAI may keep abuse logs for up to 30 days. Earmark asks it not to store the request."
        case .claudeCode: "Your Claude account settings apply, including whether it may be used for training. Claude Code also applies any rules your organisation manages."
        case .codex, .chatGPTPlan: "Your OpenAI account settings apply, including whether it may be used for training."
        case .apple: ""
        }
    }

    var policyTitle: String {
        switch provider {
        case .claudeAPI: "Anthropic data retention policy"
        case .openAIAPI: "OpenAI data controls"
        case .claudeCode: "Claude Code data usage"
        case .codex: "Codex data usage"
        case .chatGPTPlan: "OpenAI data controls"
        case .apple: ""
        }
    }

    var policyURL: URL? {
        switch provider {
        case .claudeAPI, .claudeCode: URL(string: "https://privacy.anthropic.com")
        case .openAIAPI, .codex, .chatGPTPlan: URL(string: "https://platform.openai.com/docs/guides/your-data")
        case .apple: nil
        }
    }
}

struct ConsentSheet: View {
    let ai: AIProvidersModel
    let provider: AIProviderID
    @Environment(\.openURL) private var openURL
    @State private var detailsOpen = false
    /// Return accepts only after the details were opened once; a click on Allow always works.
    @State private var reviewed = false

    var body: some View {
        let words = ProviderDisclosure(provider: provider)
        SheetFrame(title: words.title, identifier: "settings.intelligence.consent") {
            ProviderBadge(words.destination, leavesMac: true)
            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                ForEach(words.summary, id: \.label) { line in
                    HStack(alignment: .firstTextBaseline, spacing: DSSpacing.sm) {
                        Text(verbatim: line.label).font(DSTypography.body.weight(.semibold)).frame(width: 64, alignment: .leading)
                        Text(verbatim: line.text).fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .accessibilityIdentifier("settings.intelligence.consent.summary")
            DisclosureGroup("Details", isExpanded: $detailsOpen) {
                ScrollView {
                    details(words).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 260)
            }
            // Room for the focus ring, which would otherwise run into the dialog's edge.
            .padding(.horizontal, DSSpacing.xs)
            .accessibilityIdentifier("settings.intelligence.consent.details")
            .onChange(of: detailsOpen) { _, open in if open { reviewed = true } }
            if !reviewed {
                Text("Open Details before pressing Return to allow.").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            }
            HStack {
                Spacer()
                Button("Keep Apple Intelligence") { ai.dismissSheet() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("settings.intelligence.consent.cancel")
                Button("Allow and Use") { Task { await ai.acceptConsent() } }
                    .dsProminentButton().keyboardShortcut(reviewed ? KeyboardShortcut.defaultAction : nil)
                    .accessibilityIdentifier("settings.intelligence.consent.allow")
            }
        }
    }

    private func details(_ words: ProviderDisclosure) -> some View {
        VStack(alignment: .leading, spacing: DSSpacing.md) {
            block("Leaves this Mac") {
                VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                    ForEach(IntelligenceCopy.leavesMacLines(for: provider), id: \.self) { line in
                        HStack(alignment: .firstTextBaseline, spacing: DSSpacing.sm) {
                            Text(verbatim: "\u{2022}").accessibilityHidden(true)
                            Text(verbatim: line).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            block("Never leaves this Mac") { Text(verbatim: IntelligenceCopy.neverLeavesLine(for: provider)) }
            if let note = IntelligenceCopy.amendedConsentNote(for: provider) {
                block("Pictures") { Text(verbatim: note).accessibilityIdentifier("settings.intelligence.consent.picturesNote") }
            }
            block("Includes other people") { Text("A transcript holds what others said. Check that you may share it.") }
            block("Cost") { Text(verbatim: words.cost) }
            if let terms = words.terms {
                block(words.termsTitle) { Text(verbatim: terms).accessibilityIdentifier("settings.intelligence.consent.terms") }
            }
            block("What happens to it") {
                VStack(alignment: .leading, spacing: DSSpacing.xs) {
                    Text(verbatim: words.afterwards)
                    if let url = words.policyURL {
                        Button { openURL(url) } label: { Text(verbatim: words.policyTitle).underline() }
                            .buttonStyle(.dsLink).font(DSTypography.caption)
                            .accessibilityIdentifier("settings.intelligence.consent.policy")
                    }
                }
            }
        }
    }

    private func block<Body: View>(_ title: String, @ViewBuilder _ body: () -> Body) -> some View {
        VStack(alignment: .leading, spacing: DSSpacing.xxs) {
            Text(verbatim: title).font(DSTypography.body.weight(.semibold))
            body().font(DSTypography.body)
        }
    }
}

struct AutomaticConsentSheet: View {
    let ai: AIProvidersModel
    let provider: AIProviderID

    var body: some View {
        let who = IntelligenceCopy.recipient(provider)
        VStack(alignment: .leading, spacing: DSSpacing.md) {
            Text(verbatim: "Send every finished meeting to \(who)?").font(DSTypography.headline).accessibilityAddTraits(.isHeader)
            Text(verbatim: "When a meeting ends, Earmark sends its transcript text, notes and file text to \(who) without asking each time. Audio is not sent. Each summary is billed to your \(provider.usesAPIKey ? "API account" : "plan").")
                .fixedSize(horizontal: false, vertical: true)
            Text("Tell participants their words will be processed this way.").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            HStack {
                Spacer()
                Button("Cancel") { ai.dismissSheet() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("settings.intelligence.auto.consent.cancel")
                Button("Send Automatically") { Task { await ai.acceptAutomatic() } }
                    .dsProminentButton().keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("settings.intelligence.auto.consent.allow")
            }
        }
        .padding(DSSpacing.xl).frame(width: 420).background(DSColor.contentBackground)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.intelligence.auto.consent")
    }
}

/// Key entry, test, removal and the model for each job.
struct KeySheet: View {
    let ai: AIProvidersModel
    let provider: AIProviderID
    @State private var typed = ""
    @Environment(\.openURL) private var openURL

    private var host: String { IntelligenceCopy.host(provider) ?? IntelligenceCopy.recipient(provider) }
    private var who: String { IntelligenceCopy.recipient(provider) }
    private var guideURL: URL? {
        URL(string: provider == .claudeAPI ? "https://console.anthropic.com/settings/keys" : "https://platform.openai.com/api-keys")
    }

    var body: some View {
        let test = ai.keyTests[provider]
        let stored = ai.status(of: provider).keyHint
        let hasKey = stored != nil
        SheetFrame(title: "Set up \(IntelligenceCopy.name(provider))", identifier: "settings.intelligence.key") {
            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                Text("API key").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                if hasKey && !isRejected(test) {
                    Text(verbatim: "\u{2022}\u{2022}\u{2022}\u{2022} \u{2022}\u{2022}\u{2022}\u{2022} \(stored ?? "")")
                        .padding(DSSpacing.sm).frame(maxWidth: .infinity, alignment: .leading)
                        .background(DSColor.insetBackground, in: RoundedRectangle(cornerRadius: DSRadius.small))
                        .accessibilityLabel("API key, ends \(stored ?? "")")
                        .accessibilityIdentifier("settings.intelligence.key.stored")
                } else {
                    SecureField("Paste your API key", text: $typed)
                        .textFieldStyle(.roundedBorder).disabled(test == .testing)
                        .onSubmit { testKey(typed) }
                        .accessibilityIdentifier("settings.intelligence.key.field")
                }
                statusLine(test)
            }
            Text(verbatim: "Saved in your login Keychain and sent only to \(host).").font(DSTypography.caption)
                .foregroundStyle(DSColor.secondaryText)
            if let url = guideURL {
                Button { openURL(url) } label: { Text(verbatim: "Get a key from \(who)").underline() }
                    .buttonStyle(.dsLink).font(DSTypography.caption).accessibilityIdentifier("settings.intelligence.key.guide")
            }
            if hasKey, !isRejected(test) { modelChoices }
            buttons(test: test, hasKey: hasKey)
        }
    }

    private func isRejected(_ test: AIProvidersModel.KeyTest?) -> Bool {
        if case .rejected = test { return true }
        return false
    }

    private func testKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task {
            await ai.saveKey(trimmed, for: provider)
            if ai.status(of: provider).keyHint != nil { typed = "" }
        }
    }

    @ViewBuilder private func statusLine(_ test: AIProvidersModel.KeyTest?) -> some View {
        switch test {
        case .testing?:
            HStack {
                ProgressView().controlSize(.small)
                Text(verbatim: "Testing with \(who)\u{2026}").fontWeight(.semibold)
                Spacer()
                Text("Sends no transcript text")
            }
            .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).accessibilityIdentifier("settings.intelligence.key.testing")
        case .accepted(let count)?:
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Label { Text(verbatim: "Key works. \(count) \(count == 1 ? "model" : "models") available.").fontWeight(.semibold) } icon: {
                    Image(systemName: "checkmark")  // stock-chrome: key accepted
                }
                .foregroundStyle(DSColor.success)
                Text("The test does not check your credit balance.").foregroundStyle(DSColor.secondaryText)
            }
            .font(DSTypography.caption).accessibilityElement(children: .combine).accessibilityIdentifier("settings.intelligence.key.accepted")
        case .rejected(let issue)?:
            VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                Label { Text(verbatim: rejection(issue)).fontWeight(.semibold) } icon: {
                    Image(systemName: "exclamationmark.triangle")  // stock-chrome: key rejected
                }
                .foregroundStyle(DSColor.danger)
                Text(verbatim: issue == .keyRejected ? "Check that it was copied in full and is still active. Nothing was saved." : "Nothing was saved.")
                    .foregroundStyle(DSColor.secondaryText)
            }
            .font(DSTypography.caption).accessibilityElement(children: .combine).accessibilityIdentifier("settings.intelligence.key.rejected")
        case nil:
            EmptyView()
        }
    }

    private func rejection(_ issue: AIProviderIssue) -> String {
        switch issue {
        case .keyRejected: "\(who) rejected this key."
        case .offline: "No internet connection."
        default: IntelligenceCopy.explain(issue, of: provider)
        }
    }

    private var modelChoices: some View {
        VStack(alignment: .leading, spacing: DSSpacing.xs) {
            Divider()
            ModelMenu(ai: ai, provider: provider, purpose: .summaries, title: "Summaries model")
            ModelMenu(ai: ai, provider: provider, purpose: .chat, title: "Chat model")
            Text("Prices are per million tokens, input and output. The list comes from your account; a model without a known price shows no estimate. Longer prompts can cost more.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).fixedSize(horizontal: false, vertical: true)
            Divider()
            consentRows
        }
    }

    @ViewBuilder private var consentRows: some View {
        if let consent = ai.status(of: provider).consent {
            HStack {
                Text(verbatim: "Allowed \(consent.grantedAt.formatted(.dateTime.day().month().year()))").font(DSTypography.caption)
                Spacer()
                Button("Withdraw Permission") { Task { await ai.revokeConsent(for: provider) } }
                    .controlSize(.small).accessibilityIdentifier("settings.intelligence.key.revokeConsent")
            }
            HStack {
                Text(consent.allowsAutomaticSummaries ? "Automatic summaries are allowed." : "Automatic summaries are not allowed.")
                    .font(DSTypography.caption)
                Spacer()
                if consent.allowsAutomaticSummaries {
                    Button("Stop Automatic Summaries") { Task { await ai.revokeAutomatic(for: provider) } }
                        .controlSize(.small).accessibilityIdentifier("settings.intelligence.key.revokeAuto")
                }
            }
        }
    }

    private func buttons(test: AIProvidersModel.KeyTest?, hasKey: Bool) -> some View {
        let showsStored = hasKey && !isRejected(test)
        return HStack {
            if showsStored {
                Button("Remove Key", role: .destructive) { Task { await ai.removeKey(for: provider) } }
                    .buttonStyle(.dsLink).accessibilityIdentifier("settings.intelligence.key.remove")
            }
            Spacer()
            if showsStored {
                Button("Test Again") { Task { await ai.verify(provider) } }
                    .disabled(test == .testing).accessibilityIdentifier("settings.intelligence.key.testAgain")
                Button("Done") { ai.dismissSheet() }.dsProminentButton().keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("settings.intelligence.key.done")
            } else {
                Button("Cancel") { ai.dismissSheet() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("settings.intelligence.key.cancel")
                Button("Test Key") { testKey(typed) }
                    .dsProminentButton().keyboardShortcut(.defaultAction)
                    .disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty || test == .testing)
                    .accessibilityIdentifier("settings.intelligence.key.test")
            }
        }
    }
}

/// One model per job.
private struct ModelMenu: View {
    let ai: AIProvidersModel
    let provider: AIProviderID
    let purpose: IntelligencePurpose
    let title: String

    var body: some View {
        let chosen = ai.model(of: provider, for: purpose)
        HStack {
            Text(verbatim: title)
            Spacer(minLength: DSSpacing.sm)
            Menu {
                ForEach(ai.choices(for: provider)) { model in
                    Button {
                        ai.setModel(model.id, of: provider, for: purpose)
                    } label: {
                        Text(verbatim: label(model, selected: model.id == chosen))
                    }
                }
            } label: {
                Text(verbatim: chosen.map(IntelligenceCopy.modelName) ?? "Choose a model")
            }
            .menuStyle(.button).fixedSize()
            .accessibilityLabel(title)
            .accessibilityIdentifier("settings.intelligence.model.\(purpose.rawValue)")
        }
    }

    private func label(_ model: AIModelInfo, selected: Bool) -> String {
        var text = (selected ? "\u{2713} " : "") + IntelligenceCopy.modelName(model.id)
        if let note = IntelligenceCopy.modelNote(model.id) { text += " \u{2013} \(note)" }
        if let input = model.inputPrice, let output = model.outputPrice {
            text += " \u{00B7} \(IntelligenceCopy.price(input, short: true)) / \(IntelligenceCopy.price(output, short: true))"
        }
        return text
    }
}

/// Sign in with ChatGPT: the button that opens the browser, the state, and Sign Out. Earmark never sees the password: the sign-in
/// happens on OpenAI's page in the browser, and only the tokens that come back are kept (in the Keychain).
struct SignInSheet: View {
    let ai: AIProvidersModel
    let provider: AIProviderID

    var body: some View {
        let status = ai.status(of: provider)
        let waiting = ai.signingIn == provider
        SheetFrame(title: "Sign in with ChatGPT", identifier: "settings.intelligence.signin") {
            Text(verbatim: stateText(status, waiting: waiting)).font(DSTypography.body).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("settings.intelligence.signin.state")
            if let problem = ai.signInProblems[provider] {
                Text(verbatim: IntelligenceCopy.explain(problem, of: provider)).font(DSTypography.caption).foregroundStyle(DSColor.danger)
                    .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("settings.intelligence.signin.problem")
            }
            Text("Your ChatGPT sign-in happens in your browser on OpenAI's page. Earmark never sees your password; it keeps only the sign-in token, in your Keychain.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText).fixedSize(horizontal: false, vertical: true)
            HStack {
                if status.issue == nil {
                    Button("Sign Out") { Task { await ai.signOut(provider) } }.accessibilityIdentifier("settings.intelligence.signin.signout")
                }
                Spacer()
                if status.issue == .signedOut {
                    Button(waiting ? "Waiting for the browser…" : "Sign In with ChatGPT") { Task { await ai.signIn(provider) } }
                        .dsProminentButton().disabled(waiting).accessibilityIdentifier("settings.intelligence.signin.start")
                }
                Button("Done") { ai.dismissSheet() }.keyboardShortcut(.defaultAction).accessibilityIdentifier("settings.intelligence.signin.done")
            }
        }
    }

    private func stateText(_ status: AIProviderStatus, waiting: Bool) -> String {
        if waiting { return "Finish signing in in your browser. Earmark is waiting." }
        guard let issue = status.issue else { return "Signed in with your ChatGPT plan. Summaries and chat can use it." }
        if issue == .signedOut { return "Not signed in. Choose Sign In to open your browser." }
        return IntelligenceCopy.explain(issue, of: provider)
    }
}

/// A command-line tool's sheet: where the installation is, its version and how it is signed in. Earmark never signs in for the
/// user and never reads the login; it only runs the tool the user installed.
struct CommandLineSheet: View {
    let ai: AIProvidersModel
    let provider: AIProviderID
    @State private var choosing = false

    var body: some View {
        let status = ai.status(of: provider)
        SheetFrame(title: "\(IntelligenceCopy.name(provider)) (your installation)", identifier: "settings.intelligence.cli") {
            Text(verbatim: status.issue.map { IntelligenceCopy.explain($0, of: provider) } ?? "Ready. Summaries and chat can use it.")
                .font(DSTypography.body).accessibilityIdentifier("settings.intelligence.cli.state")
            if let next = IntelligenceCopy.nextStep(status.issue, of: provider) {
                Text(verbatim: next).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("settings.intelligence.cli.next")
            }
            Grid(alignment: .leading, horizontalSpacing: DSSpacing.lg, verticalSpacing: DSSpacing.xs) {
                if let path = status.executable { row("Location", (path.path as NSString).abbreviatingWithTildeInPath) }
                if let version = status.version { row("Version", version) }
                if let account = status.account, account != .unknown {
                    row("Signed in with", signedInWith(account))
                }
                row("Limits", "Counts against your plan")
            }
            .font(DSTypography.caption)
            HStack {
                Button("Choose…") { choosing = true }.buttonStyle(.dsLink).accessibilityIdentifier("settings.intelligence.cli.choose")
                Spacer()
                Button("Check Again") { Task { await ai.refreshStatuses() } }.accessibilityIdentifier("settings.intelligence.cli.check")
                Button("Done") { ai.dismissSheet() }.dsProminentButton().keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("settings.intelligence.cli.done")
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.unixExecutable, .item]) { result in
            if case .success(let url) = result { Task { await ai.setExecutable(url, for: provider) } }
        }
    }

    private func signedInWith(_ account: AIProviderStatus.Account) -> String {
        guard account == .subscription else { return "API key" }
        if provider == .codex { return "ChatGPT plan" }
        return "claude.ai subscription"
    }

    private func row(_ name: String, _ value: String) -> some View {
        GridRow {
            Text(verbatim: name).foregroundStyle(DSColor.secondaryText)
            Text(verbatim: value)
        }
    }
}
