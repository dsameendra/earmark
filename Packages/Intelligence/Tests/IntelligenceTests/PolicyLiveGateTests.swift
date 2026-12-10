import AppCore
import Foundation
import Testing

@testable import EarmarkIntelligence

/// The answer policy with the owner's own Claude Code and the real prompts, on a ZeRO lecture written for the tests. Each
/// `check` sends a handful of tiny prompts (five here), so it is opt-in:
///
///     EARMARK_POLICY_LIVE=claudecode swift test --no-parallel --filter PolicyLiveGate
@Suite("Answer policy with Claude Code (live)", .serialized, .enabled(if: ProcessInfo.processInfo.environment["EARMARK_POLICY_LIVE"] == "claudecode"))
struct PolicyLiveGateTests {
    @Test func theRealPromptsGiveTheLabelledAnswerShape() async throws {
        let runtime = ClaudeCodeRuntime.standard
        let executable = try #require(await ClaudeCodeLocator.locate(chosen: nil, runtime: runtime))
        let backend = ClaudeCodeBackend(executable: executable, model: nil, runtime: runtime, meter: UsageMeter())
        let model = PromptedModel(backend: backend, contextTokens: 200_000, summaryInputLimit: nil, chatInputLimit: nil)
        try await PolicyEval.check(model, name: "Claude Code", strictFormat: true)
    }
}
