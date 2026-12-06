import AppCore
import Foundation

/// Wording for where text goes and who wrote what. Fixed sentences only: nothing here carries text from a provider, and nothing
/// says "on this Mac" unless the provider is Apple Intelligence.
extension IntelligenceCopy {
    /// "Sonnet 5.5" for `claude-sonnet-5-5`; other names are shown as they are.
    public static func modelName(_ id: String) -> String {
        guard id.hasPrefix("claude-") else { return id }
        var words = id.dropFirst("claude-".count).split(separator: "-").map(String.init)
        // A dated snapshot ends in eight digits ("20251001"); the number before it is the version.
        if let last = words.last, last.count >= 6, last.allSatisfy(\.isNumber) { words.removeLast() }
        guard let family = words.first, !family.isEmpty else { return id }
        let version = words.dropFirst().joined(separator: ".")
        let name = family.prefix(1).uppercased() + family.dropFirst()
        return version.isEmpty ? name : "\(name) \(version)"
    }

    /// "Claude API · Sonnet 5.5", or just the provider's name when there is no model.
    public static func routeName(_ route: AIRoute) -> String {
        guard let model = route.model else { return name(route.provider) }
        return "\(name(route.provider)) · \(modelName(model))"
    }

    /// The company that receives the text.
    public static func recipient(_ provider: AIProviderID) -> String {
        switch provider {
        case .apple: "Apple"
        case .claudeAPI, .claudeCode: "Anthropic"
        case .openAIAPI, .codex, .chatGPTPlan: "OpenAI"
        }
    }

    /// A short name for a label beside one answer.
    public static func shortName(_ provider: AIProviderID) -> String {
        switch provider {
        case .apple: "Apple"
        case .claudeAPI: "Claude"
        case .openAIAPI: "OpenAI"
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .chatGPTPlan: "ChatGPT plan"
        }
    }

    /// Where text goes when this provider is used (the picker's line).
    public static func destination(_ provider: AIProviderID) -> String {
        switch provider {
        case .apple: "Stays on this Mac"
        case .claudeAPI: "Sends text to Anthropic"
        case .openAIAPI: "Sends text to OpenAI"
        case .claudeCode: "Sends text to Anthropic through Claude Code"
        case .codex: "Sends text to OpenAI through Codex"
        case .chatGPTPlan: "Sends text to OpenAI with your ChatGPT sign-in"
        }
    }

    /// The same for the chat box: questions as well as transcript text.
    public static func chatDestination(_ provider: AIProviderID) -> String {
        provider.isOnDevice ? "Answers on this Mac" : "Questions and transcript text go to \(recipient(provider))"
    }

    /// Beside one answer: "Apple · on this Mac" or "Claude · Sonnet 5.5 · sent".
    public static func answerLabel(_ route: AIRoute) -> String {
        if route.provider.isOnDevice { return "Apple · on this Mac" }
        guard let model = route.model else { return "\(shortName(route.provider)) · sent" }
        return "\(shortName(route.provider)) · \(modelName(model)) · sent"
    }

    /// On the notes page and in History: "Claude API · Sonnet 5.5 · sent to Anthropic".
    public static func summaryLabel(_ route: AIRoute) -> String {
        if route.provider.isOnDevice { return "Apple Intelligence · on this Mac" }
        return "\(routeName(route)) · sent to \(recipient(route.provider))"
    }

    /// Beside Summarise while it runs.
    public static func progressLabel(_ route: AIRoute?) -> String {
        guard let route else { return "Preparing" }
        if route.provider.isOnDevice { return "On this Mac with Apple Intelligence" }
        return "With \(name(route.provider)) · text sent to \(recipient(route.provider))"
    }

    /// "about US$0.08 (estimate)", or the plan wording for a command-line tool.
    public static func estimateLine(_ estimate: AIEstimate) -> String? {
        if estimate.route.provider.usesCommandLine || estimate.route.provider.usesSignIn { return "Counts against your plan limits" }
        guard let dollars = estimate.dollars else { return "about \(estimate.inputTokens.formatted()) tokens (no price known)" }
        return "about \(price(dollars)) (estimate)"
    }

    /// US dollars to the cent, or to the tenth of a cent below one cent.
    public static func price(_ dollars: Double) -> String {
        if dollars < 0.01 { return "under US$0.01" }
        return "US$" + dollars.formatted(.number.precision(.fractionLength(2)))
    }

    /// A cost above this is confirmed first (plan section 4, D10).
    public static let confirmDollars = 0.50
}

extension IntelligenceCopy {
    /// What the consent sheet lists under "Leaves this Mac". The picture line appears only for a provider that is sent pictures
    /// (SCR-028); the others are sent text read from the picture on this Mac, which the transcript line already covers.
    public static func leavesMacLines(for provider: AIProviderID) -> [String] {
        var lines = [
            "Transcript text and speaker names",
            "Your notes and text from slides and files, when included",
            "Chat questions, earlier answers and the summary",
            "Earmark\u{2019}s instructions to the model",
        ]
        if provider.canReadImages { lines.append("A picture of the recorded window or a slide, only when you attach one") }
        return lines
    }

    /// The picture consent sheet's first line; the host is named here, where provider hosts may be written.
    public static func pictureConsentHeadline(_ provider: AIProviderID) -> String {
        let host = provider == .claudeAPI ? "api.anthropic.com" : "api.openai.com"
        return "Sends the picture to \(host) with your question"
    }

    /// What never leaves. For a provider sent pictures this is the amended list (SCR-028).
    public static func neverLeavesLine(for provider: AIProviderID) -> String {
        provider.canReadImages
            ? "Audio and video recordings. Anything outside the recorded window, such as the rest of your display. Pictures you did not attach."
            : "Audio, video, slide images and attached files themselves. Your other recordings. A screen or slide you attach to a question stays here: only the text read from it is sent."
    }

    /// Said on the consent sheet of a provider that reads pictures: this replaces what earlier versions said.
    public static func amendedConsentNote(for provider: AIProviderID) -> String? {
        provider.canReadImages
            ? "Earlier approval covered text only. The first time you attach a picture, Earmark asks again. This replaces \u{201C}slide images and attached files never leave this Mac\u{201D}."
            : nil
    }
}

extension IntelligenceCopy {
    /// A few words under a model in the model menu.
    public static func modelNote(_ id: String) -> String? {
        switch id {
        case "claude-sonnet-5-5", "gpt-6.2-sol": "Recommended"
        case "claude-haiku-5-5": "Fastest and cheapest"
        case "gpt-6-luna": "Cheapest"
        case "claude-opus-5-5", "gpt-6.2-astra": "Harder material"
        case "claude-fable-5-2": "30-day retention required"
        case "gpt-6.1-terra": "Middle"
        default: nil
        }
    }

    /// A price per million tokens: "US$2", "US$0.10".
    public static func price(_ dollars: Double, short: Bool) -> String {
        guard short else { return price(dollars) }
        let digits = dollars == dollars.rounded() ? 0 : 2
        return "US$" + dollars.formatted(.number.precision(.fractionLength(digits)))
    }
}

extension IntelligenceCopy {
    /// The host named in the consent and key sheets. Wording only: it cannot connect to anything (the one transport lives in
    /// `Intelligence`, and `NetworkGuardTests` allows host names in this file only).
    public static func host(_ provider: AIProviderID) -> String? {
        switch provider {
        case .claudeAPI: "api.anthropic.com"
        case .openAIAPI: "api.openai.com"
        case .apple, .claudeCode, .codex, .chatGPTPlan: nil
        }
    }
}
