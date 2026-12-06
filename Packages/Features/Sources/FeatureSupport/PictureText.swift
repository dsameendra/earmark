import AppCore
import Foundation

/// Wording for a screen or slide attached to a chat question (SCR-028). Fixed sentences: nothing here carries text from a provider
/// or from a picture.
extension IntelligenceCopy {
    public static let readTextTitle = "Text read from the screen"

    /// The line on the preview chip: where the picture, or the text read from it, goes.
    public static func pictureDestination(_ provider: AIProviderID) -> String {
        if provider.canReadImages { return "This picture goes to \(recipient(provider))" }
        if provider.isOnDevice { return "\(readTextTitle) · stays on this Mac" }
        return "\(readTextTitle) goes to \(recipient(provider)) · the picture stays here"
    }

    /// Said under the chip when the provider cannot see pictures: what will be sent instead.
    public static func pictureAdvice(_ provider: AIProviderID) -> String? {
        if provider.canReadImages { return nil }
        if provider.isOnDevice {
            return "Apple Intelligence cannot see pictures. Earmark reads the text in this image on this Mac and gives the model that text. The picture does not leave this Mac."
        }
        return "\(name(provider)) is sent the text read from this picture, not the picture. The text is read on this Mac and the picture stays here."
    }

    /// Under a question that carried a picture, after the answer started.
    public static func pictureSentLabel(_ note: ChatPictureNote) -> String {
        guard note.sent else { return "\(note.label) · not sent" }
        let route = AIRoute(provider: note.provider, model: note.model)
        switch note.delivery {
        case .picture:
            return "\(routeName(route)) · picture sent to \(recipient(note.provider))"
        case .text where note.provider.isOnDevice:
            return "\(readTextTitle) · on this Mac · picture not sent"
        case .text:
            return "\(readTextTitle) sent to \(recipient(note.provider)). The picture stayed here."
        }
    }

    /// The question of the sheet that asks before the first picture goes to a provider.
    public static func pictureConsentTitle(_ provider: AIProviderID) -> String { "Send this picture to \(recipient(provider))?" }

    public static func pictureConsentHeadline(_ provider: AIProviderID) -> String {
        let host = provider == .claudeAPI ? "api.anthropic.com" : "api.openai.com"
        return "Sends the picture to \(host) with your question"
    }

    public static let pictureConsentBody =
        "Earmark sends the recorded window as it looks now, only this once. The picture is saved with this chat on this Mac and deleted when the transcript is. Change this later in Settings, Intelligence."
}
