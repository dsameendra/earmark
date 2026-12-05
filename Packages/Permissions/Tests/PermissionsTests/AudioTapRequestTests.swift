import AppCore
import Foundation
import os
import Testing

@testable import Permissions

/// No tap, device or prompt is ever real here.
private final class FakeTapCalls: AudioTapRequesting {
    struct State {
        var log: [String] = []
        var creates = true
        var starts = true
        var answers: [RawPermissionState] = [.granted]
    }
    let state = OSAllocatedUnfairLock(initialState: State())
    var log: [String] { state.withLock { $0.log } }

    init(_ edit: @Sendable (inout State) -> Void = { _ in }) { state.withLock(edit) }

    func createTap() -> (id: UInt32, uuid: UUID)? {
        state.withLock {
            $0.log.append("create")
            return $0.creates ? (1, UUID()) : nil
        }
    }
    func destroyTap(_ id: UInt32) { state.withLock { $0.log.append("destroy") } }
    func startIO(tap: UUID) -> (@Sendable () -> Void)? {
        let starts = state.withLock {
            $0.log.append("start")
            return $0.starts
        }
        guard starts else { return nil }
        return { [state] in state.withLock { $0.log.append("stop") } }
    }
    func preflight() -> RawPermissionState {
        state.withLock { $0.answers.count > 1 ? $0.answers.removeFirst() : $0.answers[0] }
    }
}

@Suite(.timeLimit(.minutes(1))) struct AudioTapRequestTests {
    @Test func withoutTheFlagATapIsOnlyCreatedAndDestroyed() async {
        let calls = FakeTapCalls { $0.answers = [.denied] }
        #expect(await AudioTapRequest(calls: calls, startsIO: false).run() == .granted)
        #expect(calls.log == ["create", "destroy"])
        let refused = FakeTapCalls { $0.creates = false }
        #expect(await AudioTapRequest(calls: refused, startsIO: false).run() == .denied)
    }

    @Test func startingIOWaitsForTheAnswerAndCleansUp() async {
        let calls = FakeTapCalls { $0.answers = [.notDetermined, .notDetermined, .denied] }
        #expect(await AudioTapRequest(calls: calls, startsIO: true, pollInterval: 0.001).run() == .denied)
        #expect(calls.log == ["create", "start", "stop", "destroy"])
    }

    @Test func aSuccessfulStartAloneIsNeverGranted() async {
        let calls = FakeTapCalls { $0.answers = [.indeterminate] }
        #expect(await AudioTapRequest(calls: calls, startsIO: true).run() == .indeterminate)
    }

    @Test func aStartThatFailsStillDestroysTheTapAndReportsWhatMacOSSays() async {
        let calls = FakeTapCalls {
            $0.starts = false
            $0.answers = [.notDetermined]
        }
        #expect(await AudioTapRequest(calls: calls, startsIO: true).run() == .indeterminate)
        #expect(calls.log == ["create", "start", "destroy"])
    }
}
