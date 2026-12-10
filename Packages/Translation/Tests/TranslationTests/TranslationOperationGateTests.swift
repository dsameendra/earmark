import Foundation
import Testing
@testable import EarmarkTranslation

@Suite("Cancellable translation admission")
struct TranslationOperationGateTests {
    @Test func cancellingQueuedWorkReturnsPromptlyWithoutInterruptingItsOwner() async throws {
        let gate = TranslationOperationGate()
        let probe = AdmissionProbe()
        let owner = Task {
            try await gate.withLease {
                await probe.started()
                await probe.waitForRelease()
                return "owner completed"
            }
        }
        await probe.waitForStart()
        let queued = Task {
            try await gate.withLease {
                await probe.unexpectedExecution()
                return "must not run"
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        queued.cancel()
        // The owner is still blocked on its gate, so the queued request can only return by being cancelled out of the
        // queue; no wall-clock bound is needed to prove it returns without waiting for the owner.
        do { _ = try await queued.value; Issue.record("Cancelled work was admitted") }
        catch { #expect(error is CancellationError) }
        await probe.release()
        #expect(try await owner.value == "owner completed")
        #expect(await !probe.didRunUnexpectedly)
        #expect(try await gate.withLease { "next request" } == "next request")
    }

    @Test func cancellationAfterAdmissionStillReleasesTheLease() async throws {
        let gate = TranslationOperationGate()
        let probe = AdmissionProbe()
        let owner = Task {
            try await gate.withLease {
                await probe.started()
                try await Task.sleep(for: .seconds(30))
            }
        }
        await probe.waitForStart()
        owner.cancel()
        do { try await owner.value; Issue.record("Cancelled owner returned successfully") }
        catch { #expect(error is CancellationError) }
        #expect(try await gate.withLease { 42 } == 42)
    }
}

private actor AdmissionProbe {
    private var hasStarted = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var didRunUnexpectedly = false
    func started() {
        hasStarted = true
        let pending = startedWaiters
        startedWaiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
    func waitForStart() async {
        if hasStarted { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }
    func unexpectedExecution() { didRunUnexpectedly = true }
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    func waitForRelease() async {
        if released { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }
    func release() {
        released = true
        let pending = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}
