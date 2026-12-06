# ADR-011: optional AI providers for summaries and chat

Status: **accepted 2026-12-06** (decisions in the plan; D2 changed the same day: Claude Code on a subscription is a user-switchable option). Implemented so far: the Claude and OpenAI API providers and the foundation under them (phases A0-A2), the interface (A3) and the Claude Code backend (A4, tested only against a fake executable; its live gate is open). the Codex backend and Sign in with ChatGPT (A5, tested only against fakes; Codex is `unsafe` on the installed 0.171.0 because the command tool cannot be switched off by flags, and Sign in with ChatGPT is nil-configured until OpenAI approves Earmark). Neither is in the release defaults.

## Context

Up to 1.2.3 summaries and chat use Apple's on-device model (4096 or 8192 tokens, no Sinhala), and Earmark promises that transcripts stay on the Mac. The owner asked to add the Claude API, the OpenAI API, Claude Code and Codex, chosen in Settings. Earmark is public, MIT, free, self-signed and **not sandboxed**. There is no official Anthropic Swift SDK.

## Decision

1. **Local by default.** Apple Intelligence stays the default. Other providers are opt-in, each with its own consent; automatic summaries need a further one. Audio never leaves. Transcription and translation stay on device.
2. **No fallback.** Earmark never changes provider or model by itself.
3. **One seam.** `GenerativeModel` stays. Remote and CLI providers share `PromptedModel` over a small `TextBackend`. Apple's path is unchanged.
4. **APIs over `URLSession`**, no SDK or dependency: Anthropic Messages, OpenAI Responses with `store: false`, no tools.
5. **CLIs run as the user installed them.** Never bundled, never modified; their tokens and credential files are never read; Earmark offers no sign-in for them and gives them no key. Each run has no tools, an empty directory, a minimal environment, stdin input and fail-closed parsing.
6. **A CLI ships switched on only when its gate passes** (`AIFeatures`, SCR-026). For Claude Code the owner accepts Anthropic's Commercial Terms before release; subscription sign-in is a user-switchable option with the risk stated (owner, 2026-12-06). For Codex it includes proof that shell and file tools are absent; watching for their use is not enough.
7. **Keys in the file-based login Keychain.** The data-protection Keychain needs an entitlement a self-signed app cannot realistically provision (inferred; test across a Sparkle update).
8. **Model output is untrusted.** Links and images are neutralised; sources and timestamps are computed by Earmark.
9. **Explicit input budgets**, independent of the model's window.
10. **Provenance in settings**, so no database migration.

## Policy position (as read 2026-12-05; re-read before release)

- Claude API and OpenAI API with the user's key: plainly intended use.
- Claude Code: **unclear.** [Legal and compliance](https://code.claude.com/docs/en/legal-and-compliance) forbids third parties routing requests through subscription credentials, yet also describes end users signing in to the unmodified binary in a product, with conditions. The [Agent SDK overview](https://code.claude.com/docs/en/agent-sdk/overview) disallows offering claude.ai rate limits in third-party products without approval.
- `codex exec`: **unclear.** No text found addresses a third-party app running it. [Sign in with ChatGPT](https://developers.openai.com/siwc/token-sharing-open-source) is OpenAI's documented route for open-source local apps; offering it is owner decision D4.

## Alternatives rejected

Reading CLI tokens and calling APIs directly (not allowed, unsafe); third-party SDKs, aggregators or an Earmark relay (another dependency or another party sees transcripts); bundling CLIs; an Agent SDK sidecar (needs Node or Python); Chat Completions (not recommended for new work); automatic or server-side fallback.

## Consequences

- Earmark can no longer say "100% on-device"; PROD-AC-01, the guardrail and public copy change.
- CLI and provider behaviour can change without notice; gates are repeated per supported version range, and a provider can be switched off in an update.
- A CLI child probably acts with Earmark's privacy grants (not checked). It is a gate item.
- Prompt injection is reduced, not removed.
- More to maintain: model lists, prices, API versions.
