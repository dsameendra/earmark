import AppCore
import DesignSystem
import Foundation
import SwiftUI

/// A failed request, kept as something the interface can act on (SCR-026, plan section 4). The words are Earmark's own; nothing
/// from a provider's reply reaches them. Nothing here ever picks another provider: the buttons only offer it.
public struct AIFailure: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case offline, rateLimited, key, credit, incomplete, declined, signedOut, service
        /// Not about a provider (Apple Intelligence off, a language, a missing text): the message alone.
        case plain
    }

    public enum Action: String, Equatable, Sendable, CaseIterable {
        case retry, useApple, openSettings, openAccount, dismiss
    }

    public var kind: Kind
    public var provider: AIProviderID?
    public var title: String
    public var detail: String
    public var actions: [Action]

    /// The one action drawn prominently: the first that fixes the problem. Use Apple and Dismiss never are.
    public var primary: Action? { actions.first { $0 != .useApple && $0 != .dismiss } }

    /// What the failure of one request says and offers. `route` is who was running it. `appleCanTakeOver` is false when Apple
    /// Intelligence is unavailable or does not support the language (Sinhala): then only Retry is offered.
    public static func describing(_ error: any Error, route: AIRoute?, appleCanTakeOver: Bool, purpose: IntelligencePurpose) -> AIFailure {
        let known = error as? IntelligenceError
        var provider = route?.provider
        if case .unavailable(.provider(let named, _)) = known { provider = named }
        // Apple Intelligence's own failures, and everything else without a provider, are shown as plain messages.
        guard let provider, provider != .apple, let known else {
            return AIFailure(
                kind: .plain, provider: nil, title: IntelligenceCopy.describe(error), detail: "", actions: [.dismiss])
        }
        let name = IntelligenceCopy.name(provider)
        let who = IntelligenceCopy.recipient(provider)
        let saved = purpose == .summaries ? "The partial text was not saved as a summary." : "The partial text was not saved as an answer."
        var failure: AIFailure
        switch known {
        case .unavailable(.provider(_, let issue)):
            failure = Self.issue(issue, provider: provider, name: name, who: who)
        case .incomplete:
            failure = AIFailure(
                kind: .incomplete, provider: provider, title: "The answer stopped early",
                detail: saved, actions: [.retry, .useApple])
        case .declined:
            failure = AIFailure(
                kind: .declined, provider: provider, title: "\(IntelligenceCopy.shortName(provider)) declined this request",
                detail: "No other model was tried.", actions: [.useApple, .dismiss])
        case .cancelled:
            failure = AIFailure(kind: .plain, provider: nil, title: "Cancelled.", detail: "", actions: [.dismiss])
        case .languageNotSupported, .unavailable, .failed:
            failure = AIFailure(
                kind: .service, provider: provider, title: "\(name) could not complete the request",
                detail: "Your notes were not changed.", actions: [.retry, .useApple])
        }
        if !appleCanTakeOver { failure.actions.removeAll { $0 == .useApple } }
        if failure.actions.isEmpty { failure.actions = [.dismiss] }
        return failure
    }

    private static func issue(_ issue: AIProviderIssue, provider: AIProviderID, name: String, who: String) -> AIFailure {
        func make(_ kind: Kind, _ title: String, _ detail: String, _ actions: [Action]) -> AIFailure {
            AIFailure(kind: kind, provider: provider, title: title, detail: detail, actions: actions)
        }
        let said = IntelligenceCopy.explain(issue, of: provider)
        switch issue {
        case .offline:
            return make(.offline, said, "\(name) needs the internet. Your notes were not changed.", [.retry, .useApple])
        case .rateLimited(let retryAfter):
            var wait = retryAfter.map { "Try again in \(Int($0.rounded(.up))) seconds." } ?? "Try again later."
            // Only the API providers wait and retry on their own, and only when the service says how long to wait.
            if provider.usesAPIKey, retryAfter != nil { wait += " Earmark already retried." }
            return make(.rateLimited, "\(who) is limiting requests", wait, [.retry, .useApple])
        case .outOfCredit:
            return make(
                .credit, said, "Add credit or raise the spend limit in your \(who) account.", [.openAccount, .retry, .useApple])
        case .keyRejected, .missingKey, .keychainUnreadable:
            let detail = issue == .missingKey ? "Add it in Settings, then retry. Your notes were not changed." : "Replace it in Settings, then retry. Your notes were not changed."
            return make(.key, said, detail, [.openSettings, .useApple])
        case .consentNeeded, .automaticConsentNeeded:
            return make(.key, said, "Review it in Settings, then retry.", [.openSettings, .useApple])
        case .signedOut:
            let step = IntelligenceCopy.nextStep(issue, of: provider) ?? "Sign in from Settings, then retry."
            return make(.signedOut, said, step, [.openSettings, .useApple])
        case .notInstalled, .unsupportedVersion, .unsafe:
            // The fix and "Check Again" are in Settings, so the bar says what to do and goes there.
            return make(.signedOut, said, IntelligenceCopy.nextStep(issue, of: provider) ?? "", [.openSettings, .useApple])
        case .disabledInBuild, .needsApproval:
            // Nothing in Settings can change this, so there is no button that leads there.
            return make(.signedOut, said, "", [.useApple])
        case .modelUnavailable:
            return make(.key, said, "", [.openSettings, .useApple])
        case .imagesNotSupported:
            return make(.service, "\(name) cannot read images", "Nothing was sent. Ask without the image.", [.useApple])
        case .imageConsentNeeded:
            return make(
                .key, "Pictures have not been allowed for \(name) yet", "Nothing was sent. Attach the picture again and choose Allow Pictures and Send, or ask without it.",
                [.openSettings, .useApple])
        case .serviceError:
            return make(.service, "\(name) could not complete the request", "Your notes were not changed.", [.retry, .useApple])
        }
    }
}

/// The bar shown where a request failed: what happened, and Retry, "Use Apple instead", Open Intelligence
/// Settings or Open Account Page as the case allows. It sets no provider on its own.
public struct AIFailureBar: View {
    private let failure: AIFailure
    private let identifier: String
    private let perform: (AIFailure.Action) -> Void
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openURL) private var openURL

    public init(_ failure: AIFailure, identifier: String, perform: @escaping (AIFailure.Action) -> Void) {
        self.failure = failure
        self.identifier = identifier
        self.perform = perform
    }

    private var symbol: String {  // stock-chrome: error glyphs
        switch failure.kind {
        case .offline: "wifi.slash"
        case .rateLimited: "clock"
        case .key: "key"
        case .signedOut: "terminal"
        default: "exclamationmark.triangle"
        }
    }

    public var body: some View {
        HStack(alignment: .top, spacing: DSSpacing.sm) {
            Image(systemName: symbol).foregroundStyle(DSColor.danger).accessibilityHidden(true)  // stock-chrome: error glyph
            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                Text(verbatim: failure.title).font(DSTypography.body.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                if !failure.detail.isEmpty {
                    Text(verbatim: failure.detail).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ActionFlow(spacing: DSSpacing.xs) {
                    ForEach(failure.actions.filter { $0 != .dismiss }, id: \.self) { action in button(for: action) }
                }
                .padding(.top, DSSpacing.xxs)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button("Dismiss", systemImage: "xmark") { perform(.dismiss) }  // stock-chrome: dismiss
                .labelStyle(.iconOnly).buttonStyle(.dsHoverIcon).help("Dismiss")
                .accessibilityIdentifier("\(identifier).dismiss")
        }
        .padding(DSSpacing.md)
        .background(DSColor.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: DSRadius.medium))
        .overlay(RoundedRectangle(cornerRadius: DSRadius.medium).strokeBorder(DSColor.danger.opacity(0.5), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    /// Opening Settings or the account page is the bar's own job; the rest is the caller's.
    private func handle(_ action: AIFailure.Action) {
        switch action {
        case .openSettings:
            SettingsRequest.shared.section = "intelligence"
            openSettings()
        case .openAccount:
            if let provider = failure.provider, let url = Self.accountURL(provider) { openURL(url) }
        default:
            perform(action)
        }
    }

    static func accountURL(_ provider: AIProviderID) -> URL? {
        switch provider {
        case .claudeAPI, .claudeCode: URL(string: "https://console.anthropic.com/settings/billing")
        case .openAIAPI, .codex: URL(string: "https://platform.openai.com/settings/organization/billing/overview")
        case .apple, .chatGPTPlan: nil
        }
    }

    /// Only the failure's primary action is prominent; the others are plain bordered buttons.
    @ViewBuilder private func actionButton(_ title: String, _ action: AIFailure.Action, id: String) -> some View {
        if failure.primary == action {
            Button(title) { handle(action) }.dsProminentButton().controlSize(.small).accessibilityIdentifier(id)
        } else {
            Button(title) { handle(action) }.buttonStyle(.bordered).controlSize(.small).accessibilityIdentifier(id)
        }
    }

    @ViewBuilder private func button(for action: AIFailure.Action) -> some View {
        let id = "\(identifier).\(action.rawValue)"
        switch action {
        case .retry:
            actionButton("Retry", action, id: id)
        case .openSettings:
            actionButton("Open Intelligence Settings", action, id: id)
        case .openAccount:
            actionButton("Open Account Page", action, id: id)
        case .useApple:
            Button("Use Apple instead") { handle(action) }.buttonStyle(.bordered).controlSize(.small)
                .accessibilityIdentifier(id)
        case .dismiss:
            EmptyView()
        }
    }
}

/// "Stays on this Mac" or "Sends text to Anthropic": the icon and the words both change, never the colour alone.
public struct ProviderBadge: View {
    public enum Style: Sendable { case line, chip }

    private let text: String
    private let leavesMac: Bool
    private let style: Style

    public init(_ text: String, leavesMac: Bool, style: Style = .line) {
        self.text = text
        self.leavesMac = leavesMac
        self.style = style
    }

    private var tint: Color { leavesMac ? DSColor.warning : DSColor.success }

    public var body: some View {
        HStack(spacing: DSSpacing.xs) {
            Image(systemName: leavesMac ? "arrow.up" : "laptopcomputer").imageScale(.small).accessibilityHidden(true)  // stock-chrome: leaves or stays glyph
            Text(verbatim: text).lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
        .font(DSTypography.caption.weight(.semibold))
        .foregroundStyle(tint)
        .padding(.horizontal, style == .chip ? DSSpacing.sm : 0)
        .padding(.vertical, style == .chip ? DSSpacing.xxs : 0)
        .background { if style == .chip { Capsule().strokeBorder(DSColor.hairline) } }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: (leavesMac ? "Leaves this Mac. " : "Stays on this Mac. ") + text))
    }
}

/// Buttons that wrap onto another line when the bar is narrow (the meeting inspector).
private struct ActionFlow: Layout {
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
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widest: CGFloat = 0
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
            widest = max(widest, x - spacing)
        }
        return (CGSize(width: widest, height: y + rowHeight), origins)
    }
}
