# SCR-031: remove Sign in with ChatGPT

Status: **applied in 1.2.5 on `feature/1.2.5-claudecode`** (owner decision, 2026-12-07: not needed)
Reason: the provider was added in phase A5 (SCR-026, "Added in phase A5") and never became available: it needs OpenAI's approval and a client ID that Earmark does not have. The owner removed it completely. The providers that remain are Apple Intelligence, Claude API, OpenAI API, Claude Code and Codex.

## Change

`AppCore/AIProviders.swift`, removed (SCR-026's A5 additions):

- `AIProviderID.chatGPTPlan` (raw value `chatgpt-plan`) and `AIProviderID.usesSignIn`.
- `AIProviderIssue.needsApproval`.
- `AIProviderManaging.signIn(_:)` and `signOut(_:)`, and their default implementations.
- `AIFeatures.Flag.chatGPTPlan` and its case in `allows`.

Added:

- `AISettingsKey.removedProviderNotice` (`"intelligence.removedProviderNotice"`, a `String`): the raw name of a removed provider whose saved choice was reset, shown once in Settings, then set to an empty string.

Also in 1.2.5, not a contract change: `AIFeatures.releaseDefaults` now holds `.claudeCode` and `.codex` (GA4, GA5; Codex runs in a sandbox profile, `specs/releases/1.2.4/ai-providers.md`).

## Saved settings

- A saved route naming `chatgpt-plan` no longer decodes as `AIRoute`, so a request reads it as Apple Intelligence (the default) and never as a cloud provider.
- `EarmarkIntelligence.RemovedProviders.cleanUp` runs once at launch: it rewrites such a route to Apple Intelligence, sets `removedProviderNotice`, and deletes the Keychain items `chatgpt-plan.tokens` and `chatgpt-plan` under the AI service (none can exist in a shipped release; a test build may have made one). `AIProvidersModel.load` shows the one-time notice and clears the key. Orphaned `intelligence.consent.chatgpt-plan` and per-model keys are never read.
- Removed code: `ChatGPTSignIn.swift` (PKCE, the token exchange, `ChatGPTAuth`, `KeychainTokenStore`), `ChatGPTPlanBackend.swift`, `LoopbackCallbackReceiver.swift` (the only `NWListener`; its Network guard exception is gone), the sign-in sheet and model methods, the scripted sign-in, and their tests.
