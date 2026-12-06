import FeatureSupport
import Foundation
import Testing

@Suite("Connection resume machine (N5)")
struct ConnectionResumeTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    @Test func networkDownWhenCallEndsWaitsInsteadOfCountingDown() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.network(up: false), at: at(0))
        let effects = m.apply(.callEnded, at: at(15))
        guard case .enteredWaiting(let w)? = effects.first else { Issue.record("no wait"); return }
        #expect(w.reason == .networkDown)
        #expect(w.callEnded)
        #expect(w.deadline == at(15 + 600))
        #expect(!effects.contains { if case .beginStopCountdown = $0 { true } else { false } })
    }

    @Test func appAliveWithCallHelperIsReconnecting() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.appInCall(true), at: at(0))
        let effects = m.apply(.callEnded, at: at(10))
        guard case .enteredWaiting(let w)? = effects.first else { Issue.record("no wait"); return }
        #expect(w.reason == .appReconnecting)
    }

    @Test func realEndStartsTheUsualCountdown() {
        var m = ConnectionResumeMachine()
        #expect(m.apply(.callEnded, at: at(5)) == [.beginStopCountdown(nil)])
        #expect(!m.isWaiting)
    }

    @Test func appGoneAfterCleanEndIsARealEnd() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.appAudio(active: false), at: at(0))
        #expect(m.apply(.appPresent(false), at: at(1)).isEmpty)
        #expect(m.apply(.callEnded, at: at(15)) == [.beginStopCountdown(nil)])
    }

    @Test func crashWhileSoundWasFlowingWaitsAtOnceAndResumesOnRelaunch() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.appAudio(active: true), at: at(0))
        let lost = m.apply(.appPresent(false), at: at(0))
        guard case .enteredWaiting(let w)? = lost.first else { Issue.record("no wait"); return }
        #expect(w.reason == .appRestarting)
        // The detector's own end arrives while the app is gone: still waiting.
        _ = m.apply(.callEnded, at: at(15))
        #expect(m.isWaiting)
        let back = m.apply(.appPresent(true), at: at(30))
        #expect(back.first == .waitingChanged(m.waiting!))
        let resumed = m.apply(.callStarted, at: at(60))
        #expect(resumed == [.resumed(ConnectionGap(start: at(0), end: at(60), reason: .appRestarting))])
        #expect(!m.isWaiting)
    }

    @Test func detectorStartedForSameAppResumes() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.network(up: false), at: at(0))
        _ = m.apply(.callEnded, at: at(15))
        _ = m.apply(.network(up: true), at: at(100))
        let effects = m.apply(.callStarted, at: at(130))
        #expect(effects == [.resumed(ConnectionGap(start: at(15), end: at(130), reason: .networkDown))])
    }

    @Test func audioReturningWhileProcessAliveResumes() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.network(up: false), at: at(0))
        _ = m.apply(.callEnded, at: at(15))
        let effects = m.apply(.appAudio(active: true), at: at(50))
        guard case .resumed(let gap)? = effects.first else { Issue.record("no resume"); return }
        #expect(gap.start == at(15))
        #expect(gap.end == at(50))
    }

    @Test func appGoneWithoutKnownSoundIsNotACrash() {
        var m = ConnectionResumeMachine()
        #expect(m.apply(.appPresent(false), at: at(0)).isEmpty)
        #expect(!m.isWaiting)
    }

    @Test func audioWhileAppProcessIsGoneDoesNotResume() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.appAudio(active: true), at: at(0))
        _ = m.apply(.appPresent(false), at: at(0))
        #expect(m.apply(.appAudio(active: true), at: at(5)).isEmpty)
        #expect(m.isWaiting)
    }

    @Test func windowExpiryIsARealEndWithTheUsualCountdown() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.network(up: false), at: at(0))
        _ = m.apply(.callEnded, at: at(0))
        #expect(m.apply(.tick, at: at(599)).isEmpty)
        let effects = m.apply(.tick, at: at(600))
        #expect(effects == [.beginStopCountdown(ConnectionGap(start: at(0), end: at(600), reason: .networkDown))])
        #expect(!m.isWaiting)
    }

    @Test func windowIsConfigurableAndClamped() {
        var m = ConnectionResumeMachine(windowMinutes: 2)
        #expect(m.window == 120)
        m.windowMinutes = 1
        #expect(m.windowMinutes == 2)
        m.windowMinutes = 500
        #expect(m.windowMinutes == 60)
        var small = ConnectionResumeMachine(windowMinutes: 0)
        #expect(small.windowMinutes == 2)
        _ = small.apply(.network(up: false), at: at(0))
        _ = small.apply(.callEnded, at: at(0))
        #expect(small.waiting?.deadline == at(120))
    }

    @Test func stopAndSaveStopsAtOnceAndClosesTheGap() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.network(up: false), at: at(0))
        _ = m.apply(.callEnded, at: at(0))
        #expect(m.apply(.userStop, at: at(40)) == [.stopNow(ConnectionGap(start: at(0), end: at(40), reason: .networkDown))])
        var idle = ConnectionResumeMachine()
        #expect(idle.apply(.userStop, at: at(1)) == [.stopNow(nil)])
    }

    @Test func keepWaitingRestartsTheWindow() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.network(up: false), at: at(0))
        _ = m.apply(.callEnded, at: at(0))
        _ = m.apply(.keepWaiting, at: at(400))
        #expect(m.waiting?.deadline == at(1000))
        #expect(m.apply(.tick, at: at(900)).isEmpty)
    }

    @Test func waitMoreDuringTheStopCountdownOfAnExpiredWait() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.network(up: false), at: at(0))
        _ = m.apply(.callEnded, at: at(0))
        _ = m.apply(.tick, at: at(600))
        let effects = m.apply(.keepWaiting, at: at(610))
        guard case .reentered(let w)? = effects.first else { Issue.record("not reentered"); return }
        #expect(w.since == at(0))
        #expect(w.deadline == at(1210))
        // The user then stops: the whole gap is closed at that time.
        let stop = m.apply(.userStop, at: at(700))
        #expect(stop == [.stopNow(ConnectionGap(start: at(0), end: at(700), reason: .networkDown))])
    }

    @Test func callReturningDuringTheStopCountdownOfAnExpiredWaitResumes() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.network(up: false), at: at(0))
        _ = m.apply(.callEnded, at: at(0))
        _ = m.apply(.tick, at: at(600))
        let effects = m.apply(.callStarted, at: at(605))
        #expect(effects == [.resumed(ConnectionGap(start: at(0), end: at(605), reason: .networkDown))])
        #expect(m.apply(.callStarted, at: at(606)).isEmpty)
    }

    @Test func stopAfterExpiryStopsWithTheGapEndingAtExpiry() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.network(up: false), at: at(0))
        _ = m.apply(.callEnded, at: at(0))
        _ = m.apply(.tick, at: at(600))
        #expect(m.apply(.userStop, at: at(605)) == [.stopNow(ConnectionGap(start: at(0), end: at(600), reason: .networkDown))])
    }

    @Test func sleepWaitsAndTheSleepDoesNotUseUpTheWindow() {
        var m = ConnectionResumeMachine()
        let slept = m.apply(.willSleep, at: at(100))
        guard case .enteredWaiting(let w)? = slept.first else { Issue.record("no wait"); return }
        #expect(w.reason == .sleep)
        #expect(m.apply(.tick, at: at(100 + 7200)).isEmpty)
        _ = m.apply(.didWake, at: at(100 + 7200))
        #expect(m.waiting?.deadline == at(100 + 7200 + 600))
        #expect(m.waiting?.reason == .appReconnecting)
    }

    @Test func afterWakeAnEndedCallIsARealEnd() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.willSleep, at: at(0))
        _ = m.apply(.didWake, at: at(3600))
        let effects = m.apply(.callEnded, at: at(3620))
        #expect(effects == [.beginStopCountdown(ConnectionGap(start: at(0), end: at(3620), reason: .sleep))])
    }

    @Test func afterWakeWithNetworkStillDownKeepsWaiting() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.network(up: false), at: at(0))
        _ = m.apply(.willSleep, at: at(10))
        _ = m.apply(.didWake, at: at(500))
        let effects = m.apply(.callEnded, at: at(520))
        #expect(m.isWaiting)
        #expect(m.waiting?.reason == .networkDown)
        #expect(!effects.contains { if case .beginStopCountdown = $0 { true } else { false } })
    }

    @Test func outputDeviceChangeExplainsSilenceBriefly() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.outputDeviceChanged, at: at(0))
        guard case .enteredWaiting(let w)? = m.apply(.callEnded, at: at(10)).first else { Issue.record("no wait"); return }
        #expect(w.reason == .deviceChanged)
        // A change long ago explains nothing.
        var late = ConnectionResumeMachine()
        _ = late.apply(.outputDeviceChanged, at: at(0))
        #expect(late.apply(.callEnded, at: at(120)) == [.beginStopCountdown(nil)])
    }

    @Test func deviceChangeThenNothingElseEndsAfterTheCallEndsAgain() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.outputDeviceChanged, at: at(0))
        _ = m.apply(.callEnded, at: at(10))
        // Reported again once the explanation is stale: it really ended.
        let effects = m.apply(.callEnded, at: at(100))
        #expect(effects == [.beginStopCountdown(ConnectionGap(start: at(10), end: at(100), reason: .deviceChanged))])
    }

    @Test func flapIsNotALossAndAStartWhileConnectedChangesNothing() {
        var m = ConnectionResumeMachine()
        #expect(m.apply(.callStarted, at: at(1)).isEmpty)
        #expect(m.apply(.callEnded, at: at(20)) == [.beginStopCountdown(nil)])
        // The call came back during the countdown: the model cancels it, the machine stays connected.
        #expect(m.apply(.callStarted, at: at(25)).isEmpty)
        #expect(!m.isWaiting)
    }

    @Test func networkReturningChangesTheWordsNotTheState() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.network(up: false), at: at(0))
        _ = m.apply(.callEnded, at: at(0))
        let effects = m.apply(.network(up: true), at: at(30))
        #expect(m.waiting?.reason == .appReconnecting)
        #expect(effects.count == 1)
        #expect(m.isWaiting)
    }

    @Test func wordsNameTheAppAndTheTime() {
        #expect(ConnectionResumeText.timeLeft(466) == "7:46")
        #expect(ConnectionResumeText.gapNotePrefix == "Connection lost")
        #expect(ConnectionResumeText.isGapNote("Connection lost, 3:04 not recorded"))
        #expect(ConnectionResumeText.gapNote(184) == "Connection lost, 3:04 not recorded")
        let w = ConnectionWaiting(reason: .networkDown, since: Date(), deadline: Date(), callEnded: true, asleep: false, window: 600)
        #expect(ConnectionResumeText.detail(w, app: "Zoom").contains("Zoom"))
    }

    @Test func keepRecordingAfterTheEndOfASleepWaitClosesTheGap() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.willSleep, at: at(0))
        _ = m.apply(.didWake, at: at(3600))
        let ended = m.apply(.callEnded, at: at(3601))
        #expect(ended.contains { if case .beginStopCountdown = $0 { true } else { false } })
        let kept = m.apply(.keepRecording, at: at(3610))
        guard case .resumed(let gap)? = kept.first else { Issue.record("gap left open"); return }
        #expect(gap.end == at(3610))
        #expect(m.apply(.keepRecording, at: at(3620)).isEmpty)
    }

    @Test func callComingBackAfterAnEndedSleepWaitResumes() {
        var m = ConnectionResumeMachine()
        _ = m.apply(.willSleep, at: at(0))
        _ = m.apply(.didWake, at: at(60))
        _ = m.apply(.callEnded, at: at(61))
        let back = m.apply(.callStarted, at: at(70))
        #expect(back.contains { if case .resumed = $0 { true } else { false } })
    }

    @Test func aWakeReportsTheUnchangedAudioAgain() {
        var reporter = AppActivityReporter()
        #expect(reporter.report(running: true, audio: true, inCall: false).count == 3)
        #expect(reporter.report(running: true, audio: true, inCall: false).isEmpty)
        reporter.forget()
        #expect(reporter.report(running: true, audio: true, inCall: false).contains(.appAudio(active: true)))
    }
}
