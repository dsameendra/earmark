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
        case .serviceError(let code): "\(name) could not complete the request (\(code))."
        }
    }

    private static func rateLimit(_ name: String, _ retryAfter: TimeInterval?) -> String {
        guard let retryAfter else { return "\(name) is limiting requests. Try again later." }
        return "\(name) is limiting requests. Try again in \(Int(retryAfter.rounded(.up))) s."
    }

    public static func languageNotSupported(_ code: String) -> String {
        let name = Locale.current.localizedString(forLanguageCode: code) ?? code
        return "Apple's on-device model cannot work with \(name) yet. You can still write notes, attach slides and use the transcript as normal."
    }
}
