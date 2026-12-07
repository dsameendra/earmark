import AppCore
import Foundation

/// Plain-language wording for what summaries and chat need. Never carries provider response text.
public enum IntelligenceCopy {
    public static func explain(_ reason: IntelligenceAvailability.Reason) -> String {
        switch reason {
        case .deviceNotEligible: "This Mac does not support Apple Intelligence, so summaries and chat are not available. Notes, folders and slides still work."
        case .notEnabled: "Turn on Apple Intelligence in System Settings to summarise and chat. Notes, folders and slides work without it."
        case .modelNotReady: "macOS is still preparing Apple Intelligence. Summaries and chat will be available when it finishes."
        case .osTooOld: "Summaries and chat need macOS 26 with Apple Intelligence."
        case .other(let text): "Apple Intelligence is not available right now (\(text))."
        case .provider(let provider, let issue): explain(issue, of: provider)
        }
    }

    public static func name(_ provider: AIProviderID) -> String {
        switch provider {
        case .apple: "Apple Intelligence"
        case .claudeAPI: "Claude API"
        case .openAIAPI: "OpenAI API"
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        }
    }

    public static func explain(_ issue: AIProviderIssue, of provider: AIProviderID) -> String {
        let name = name(provider)
        return switch issue {
        case .disabledInBuild: "\(name) is not available in this version of Earmark."
        case .consentNeeded: "Review what is sent to \(name) before using it."
        case .automaticConsentNeeded: "Automatic summaries with \(name) have not been allowed."
        case .missingKey: "Add your key for \(name)."
        case .keyRejected: "The \(name) key was not accepted."
        case .keychainUnreadable: "Earmark could not read the \(name) key. Enter it again."
        case .notInstalled: "\(name) is not installed."
        case .unsupportedVersion(let found): "This version of \(name) (\(found)) is not supported."
        case .signedOut: "\(name) is signed out."
        case .unsafe: "\(name) did something Earmark does not allow, so it was stopped."
        case .offline: "No internet connection."
        case .outOfCredit: "The \(name) account has no credit."
        case .rateLimited(let retryAfter): rateLimit(name, retryAfter)
        case .modelUnavailable(let model): "The model \(model) is not available. Choose another model."
        case .imagesNotSupported: "\(name) cannot read images, so nothing was sent."
        case .imageConsentNeeded: "Sending pictures to \(name) has not been allowed yet, so nothing was sent."
        case .serviceError(let code): "\(name) could not complete the request (\(code))."
        }
    }

    /// What to do about a command-line tool's problem. Earmark does not do it for the user.
    public static func nextStep(_ issue: AIProviderIssue?, of provider: AIProviderID) -> String? {
        switch provider {
        case .claudeCode: claudeCodeNextStep(issue)
        case .codex: codexNextStep(issue)
        default: nil
        }
    }

    private static func claudeCodeNextStep(_ issue: AIProviderIssue?) -> String? {
        switch issue {
        case .notInstalled?: "Install Claude Code, then choose Check Again. If it is somewhere unusual, choose its location."
        case .signedOut?: "Sign in yourself: run \"claude auth login\" in Terminal, then choose Check Again. Earmark never signs in for you."
        case .unsupportedVersion?: "Update Claude Code (\"claude update\" in Terminal), then choose Check Again."
        case .unsafe?: "Earmark stopped it because it tried to do more than write text. Check its configuration and managed settings."
        case nil: "Earmark runs your own copy with every tool, plugin and setting switched off, and never reads or passes on your login. Your global instruction file (~/.claude/CLAUDE.md) was not loaded in Earmark's safety check."
        default: nil
        }
    }

    /// Shown once after a saved choice of the removed "Sign in with ChatGPT" was reset.
    public static let removedProviderNotice = "Sign in with ChatGPT is no longer part of Earmark. Your choice was reset to Apple Intelligence; nothing was sent anywhere. You can choose another provider here."

    private static func codexNextStep(_ issue: AIProviderIssue?) -> String? {
        switch issue {
        case .notInstalled?: "Install Codex, then choose Check Again. If it is somewhere unusual, choose its location."
        case .signedOut?: "Sign in yourself: run \"codex login\" in Terminal, then choose Check Again. Earmark never signs in for you."
        case .unsupportedVersion?: "Update Codex (\"codex update\" in Terminal), then choose Check Again."
        case .unsafe?:
            "Earmark could not confirm that its safety sandbox holds for this copy of Codex (or that its other tools are off), so it will not send anything through it. A script wrapper or a newer version may not work."
        case nil: "Earmark runs your own copy in a restricted sandbox with its tools and your settings switched off, and never reads or passes on your login. If it says you are signed out after you signed in, run \"codex\" once in Terminal, then choose Check Again."
        default: nil
        }
    }

    private static func rateLimit(_ name: String, _ retryAfter: TimeInterval?) -> String {
        guard let retryAfter else { return "\(name) is limiting requests. Try again later." }
        return "\(name) is limiting requests. Try again in \(Int(retryAfter.rounded(.up))) s."
    }

    /// What to tell the user about a failed request. Never includes text from a provider.
    public static func describe(_ error: any Error) -> String {
        guard let known = error as? IntelligenceError else { return "The request could not be completed." }
        switch known {
        case .unavailable(let reason): return explain(reason)
        case .languageNotSupported(let code): return languageNotSupported(code)
        case .cancelled: return "Cancelled."
        case .declined: return "The model declined to process this text."
        case .incomplete: return "The answer was incomplete, so it was not saved."
        case .failed(let message): return message
        }
    }

    /// A short, fixed code for logs: provider and kind only, never a message.
    public static func logCode(_ error: IntelligenceError) -> String {
        switch error {
        case .unavailable(.provider(let provider, let issue)): "\(provider.rawValue) \(issueName(issue))"
        case .unavailable: "apple unavailable"
        case .languageNotSupported: "language not supported"
        case .cancelled: "cancelled"
        case .declined: "declined"
        case .incomplete: "incomplete"
        case .failed: "failed"
        }
    }

    private static func issueName(_ issue: AIProviderIssue) -> String {
        switch issue {
        case .disabledInBuild: "disabledInBuild"
        case .consentNeeded: "consentNeeded"
        case .automaticConsentNeeded: "automaticConsentNeeded"
        case .missingKey: "missingKey"
        case .keyRejected: "keyRejected"
        case .keychainUnreadable: "keychainUnreadable"
        case .notInstalled: "notInstalled"
        case .unsupportedVersion: "unsupportedVersion"
        case .signedOut: "signedOut"
        case .unsafe: "unsafe"
        case .offline: "offline"
        case .outOfCredit: "outOfCredit"
        case .rateLimited: "rateLimited"
        case .modelUnavailable: "modelUnavailable"
        case .imagesNotSupported: "imagesNotSupported"
        case .imageConsentNeeded: "imageConsentNeeded"
        case .serviceError(let code): "serviceError \(code)"
        }
    }

    public static func languageNotSupported(_ code: String) -> String {
        let name = Locale.current.localizedString(forLanguageCode: code) ?? code
        return "Apple's on-device model cannot work with \(name) yet. You can still write notes, attach slides and use the transcript as normal."
    }
}
