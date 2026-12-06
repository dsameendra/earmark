import AppCore
import Foundation

/// The capture states of a computer-audio source (plan 3.3 and 4.3). Pure: time and facts come in as values.
///
/// The thresholds are provisional until spikes E10 and E11.
struct TapHealthMonitor: Sendable {
    struct Thresholds: Sendable, Equatable {
        var quietAtStart: Duration = .seconds(3)
        var quietAfterAudio: Duration = .seconds(10)
        /// Something is playing and no callback arrived for this long.
        var stalled: Duration = .seconds(5)
        /// Something is playing and only zeros arrived for this long.
        var zeros: Duration = .seconds(10)
        var rebuildCooldown: Duration = .seconds(30)
    }

    /// What is true since the last step.
    struct Sample: Sendable, Equatable {
        var hasProcesses = true
        var outputRunning = false
        var sawSignal = false
        var sawCallbacks = false
        /// macOS says System Audio Recording is denied.
        var denied = false
    }

    struct Verdict: Sendable, Equatable {
        /// The new state, when it changed.
        var change: AudioSourceHealth?
        var rebuild = false
    }

    var thresholds = Thresholds()
    private(set) var state: AudioSourceHealth?
    private var since: Duration?
    private var lastSignal: Duration?
    /// Sound has arrived at some time, whatever the app did since: permission is then not in doubt.
    private var everHeard = false
    private var lastCallback: Duration = .zero
    private var zeroSince: Duration?
    private var triedForZeros = false
    private var lastRebuild: Duration?

    /// Written out: with private stored properties, Swift 6.3 keeps the memberwise initialiser private to this file.
    init(thresholds: Thresholds = Thresholds()) { self.thresholds = thresholds }

    mutating func step(_ sample: Sample, at now: Duration) -> Verdict {
        if since == nil {
            since = now
            lastCallback = now
        }
        if sample.sawCallbacks { lastCallback = now }
        if !sample.hasProcesses {
            zeroSince = nil
            // The next run of the app gets its own fresh tap if it stays silent.
            triedForZeros = false
            lastCallback = now
            since = now
            lastSignal = nil
            return move(to: .waitingForApp)
        }
        if sample.sawSignal {
            lastSignal = now
            everHeard = true
            zeroSince = nil
            triedForZeros = false
            return move(to: .running)
        }
        if sample.denied { return move(to: .permissionSuspected) }
        var rebuild = false
        if sample.outputRunning {
            if now - lastCallback >= thresholds.stalled {
                var verdict = move(to: .reconnecting)
                verdict.rebuild = mayRebuild(at: now)
                return verdict
            }
            let start = zeroSince ?? now
            zeroSince = start
            if now - start >= thresholds.zeros {
                if !triedForZeros {
                    if mayRebuild(at: now) {
                        rebuild = true
                        triedForZeros = true
                        zeroSince = now
                    }
                } else if !everHeard {
                    // Still nothing after a fresh tap, and nothing ever arrived.
                    return move(to: .permissionSuspected)
                }
            }
        } else {
            zeroSince = nil
            lastCallback = now  // nothing has to arrive while nothing plays
        }
        var verdict = Verdict()
        let quietAfter = lastSignal == nil ? thresholds.quietAtStart : thresholds.quietAfterAudio
        let silentFor: Duration = now - (lastSignal ?? since ?? now)
        let left = state == .waitingForApp || state == .reconnecting
        if state != .permissionSuspected, left || silentFor >= quietAfter { verdict = move(to: .quiet) }
        verdict.rebuild = rebuild
        return verdict
    }

    /// The capture was built again (or recovered): it has until the thresholds to deliver, and the state is said anew.
    mutating func restarted(at now: Duration) {
        lastCallback = now
        zeroSince = nil
        state = nil
        since = now
    }

    private mutating func mayRebuild(at now: Duration) -> Bool {
        if let lastRebuild, now - lastRebuild < thresholds.rebuildCooldown { return false }
        lastRebuild = now
        return true
    }

    private mutating func move(to next: AudioSourceHealth) -> Verdict {
        guard state != next else { return Verdict() }
        state = next
        return Verdict(change: next)
    }
}
