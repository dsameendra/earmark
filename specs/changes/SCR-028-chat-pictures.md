# SCR-028: pictures in chat questions (a screen or a slide)

Status: **applied in 1.2.4 on `feature/1.2.4-attach`** (owner addition N2, `specs/releases/1.2.4/additions.md`)
Reason: the owner asked for an icon beside Send that attaches the recorded meeting window (or a slide) to a chat message. Amends [SCR-026](SCR-026-ai-providers.md) ("Image seam") and PROD-AC-01.

## Change

All in `AppCore/AIProviders.swift`; no database migration.

```swift
// AIProviderID
public var canReadImages: Bool { self == .claudeAPI || self == .openAIAPI }   // was false for all

// AIProviderIssue
case imageConsentNeeded      // pictures not allowed yet for this provider; nothing was sent

// New
public struct AIImageConsent: Codable, Sendable, Hashable {
    public static let currentVersion = 1
    public var provider: AIProviderID; public var version: Int; public var grantedAt: Date
}
AISettingsKey.imageConsent(_ provider: AIProviderID) -> String   // "intelligence.imageConsent.<provider>"

// AIImageAttachment: new `mediaType: String` ("image/png" default; "image/jpeg"). `png` holds the encoded bytes.
```

## Decisions

- **Picture consent is separate** from `AIConsent` and is recorded per provider. `AIConsent.currentVersion` is **not** raised (this supersedes SCR-026's note): raising it would withdraw every user's text consent, and adding a field to `AIConsent` would break decoding of stored consents. Withdrawing consent in Settings (`revokeConsent`) also withdraws picture consent.
- **Two ways a picture reaches an AI.** Claude API and OpenAI API are sent the picture itself (image input), after the user allows pictures for that provider. Apple Intelligence, Claude Code, Codex and Sign in with ChatGPT are sent only the text read from the picture with Vision on this Mac, labelled "Text read from the screen"; the picture stays on the Mac. Claude Code and Codex stay text-only because their tool lockdown cannot be proved with an image.
- **A request that cannot do either fails visibly**: no text could be read (nothing is sent), or the backend does not accept pictures (`imagesNotSupported`), or picture consent is missing (`imageConsentNeeded`). A picture is never silently dropped.
- **Limits.** Pictures are downscaled to a 1568 px long edge and encoded as JPEG (PNG only when small) under 3.5 MB so base64 stays below the Claude API's 5 MB per image limit. At most one picture per question in the interface, four in the service. Limits come from the Claude API reference and memory and were not checked against the live documentation; the OpenAI `input_image` shape is also unverified (see `OpenAIBackend`).
- **Storage.** The picture that was sent (the downscaled JPEG) and a small note (kind, label, provider, whether the picture or text was sent) are files under `Attachments/<transcript>/chat/<message>.jpg|json`. So they move with the library, count in storage, are removed on Clear chat, Clear all chats and when the transcript is purged (drafts included), and follow a meeting draft to its final transcript. Nothing about a picture or its text is logged.
- Earlier turns sent as history are text only: a picture is sent with the one question it was attached to.

## PROD-AC-01 (amendment)

"...Transcript, note and file text SHALL leave the device only for that provider" gains: "A picture the user attaches to a chat question SHALL leave the device only for a provider that reads pictures and that the user allowed pictures for. Other providers receive text read from it on the device."

## Tests

`AIProvidersTests` (flags and consent coding), `Intelligence` tests with the fake transport for both API providers, consent refusal, limits, OCR on a generated image and every other provider's text path; `Features` tests for the model, store, purge, clearing, move and storage accounting.
