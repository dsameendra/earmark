import Foundation

/// Why a meeting is "waiting to resume" (owner addition N5).
public enum ConnectionLossReason: String, Sendable, Equatable, CaseIterable, Codable {
    /// The network is down.
    case networkDown
    /// The network is fine and the app is still running, but its audio is silent: it is reconnecting.
    case appReconnecting
    /// The app quit or crashed while the call was live, and is expected to come back.
    case appRestarting
    /// The Mac went to sleep.
    case sleep
    /// The audio output changed and the app's sound stopped with it.
    case deviceChanged
}

/// One stretch of a meeting during which the call was away. Times are wall-clock dates.
public struct ConnectionGap: Sendable, Equatable, Codable {
    public var start: Date
    public var end: Date?
    public var reason: ConnectionLossReason
    public init(start: Date, end: Date? = nil, reason: ConnectionLossReason) {
        self.start = start
        self.end = end
        self.reason = reason
    }
    public func duration(at now: Date) -> TimeInterval { max(0, (end ?? now).timeIntervalSince(start)) }
}

/// What the meeting is waiting for, shown in the banner.
public struct ConnectionWaiting: Sendable, Equatable {
    public var reason: ConnectionLossReason
    /// What started the wait; the words may change later, the gap keeps this.
    public let origin: ConnectionLossReason
    public var since: Date
    /// The wait ends here (not counted while the Mac sleeps).
    public var deadline: Date
    /// The call was also reported over; a real end is only decided when the wait runs out or the facts say so.
    public var callEnded: Bool
    public var asleep: Bool
    /// The Mac has woken since it slept: the banner says so while it checks the call.
    public var justWoke = false
    /// The window this wait was given, so Keep waiting adds the same again.
    public var window: TimeInterval
    /// What was left when the Mac went to sleep.
    var remainingAtSleep: TimeInterval?

    public init(
        reason: ConnectionLossReason, since: Date, deadline: Date, callEnded: Bool = false, asleep: Bool = false,
        window: TimeInterval
    ) {
        self.reason = reason
        origin = reason
        self.since = since
        self.deadline = deadline
        self.callEnded = callEnded
        self.asleep = asleep
        self.window = window
    }

    public func remaining(at now: Date) -> TimeInterval { max(0, deadline.timeIntervalSince(now)) }
}

/// Pure decision code for N5: tells a lost connection from the end of a meeting. No clocks, tasks or system calls: the
/// caller passes the time with every input and carries out the effects.
public struct ConnectionResumeMachine: Sendable, Equatable {
    public static let defaultWindowMinutes = 10
    public static let windowMinutes = 2...60
    /// A change of output device this recent explains silence from the app.
    static let deviceChangeExplains: TimeInterval = 20
    /// What a changed wait leaves at least.
    static let shortestRemaining: TimeInterval = 60

    public enum State: Sendable, Equatable {
        case connected
        case waiting(ConnectionWaiting)
    }

    public enum Input: Sendable, Equatable {
        /// Network reachability changed.
        case network(up: Bool)
        /// The meeting app's process appeared or went away.
        case appPresent(Bool)
        /// The app's own microphone or output stream is running.
        case appAudio(active: Bool)
        /// A call-only helper of the app is running (Zoom `CptHost`): the app still thinks it is in a call.
        case appInCall(Bool)
        /// The detector reported the call over, after its grace.
        case callEnded
        /// The detector reported the same app's call started.
        case callStarted
        case willSleep
        case didWake
        case outputDeviceChanged
        /// "Keep waiting", or "Wait 10 more minutes" while the stop countdown of an expired wait runs.
        case keepWaiting
        /// "Stop and Save".
        case userStop
        /// "Keep recording" while the stop countdown of a lost call runs: the gap closes and the meeting goes on.
        case keepRecording
        /// "Change Wait Time": this wait lasts this many minutes from when it began (2...60).
        case changeWait(minutes: Int)
        /// The time moved on: expires the wait when its deadline has passed.
        case tick
    }

    public enum Effect: Sendable, Equatable {
        /// The meeting is waiting now: keep everything open, pad the gap, pause video.
        case enteredWaiting(ConnectionWaiting)
        /// Only the words or the time left changed.
        case waitingChanged(ConnectionWaiting)
        /// The call returned: the same meeting goes on. The gap is closed.
        case resumed(ConnectionGap)
        /// The wait is over (or the call really ended): the usual stop countdown. The gap is closed here.
        case beginStopCountdown(ConnectionGap?)
        /// Stop and save at once; the gap, if one was open, ends now.
        case stopNow(ConnectionGap?)
        /// Waiting again after the wait ran out and the user asked for more.
        case reentered(ConnectionWaiting)
    }

    public private(set) var state: State = .connected
    /// Minutes of waiting; clamped to 2...60.
    public var windowMinutes: Int {
        didSet { windowMinutes = Self.windowMinutes.clamped(windowMinutes) }
    }
    public private(set) var networkUp = true
    public private(set) var appPresent = true
    /// False until a signal says otherwise: a crash is only believed when sound was known to be flowing.
    public private(set) var appAudioActive = false
    public private(set) var appInCall = false
    private var asleep = false
    private var deviceChangedAt: Date?
    /// The gap of a wait that ran out and whose stop countdown is running.
    private struct Expired: Sendable, Equatable {
        var gap: ConnectionGap
        var waiting: ConnectionWaiting
    }
    private var expired: Expired?

    public init(windowMinutes: Int = ConnectionResumeMachine.defaultWindowMinutes) {
        self.windowMinutes = Self.windowMinutes.clamped(windowMinutes)
    }

    public var window: TimeInterval { TimeInterval(windowMinutes) * 60 }
    public var waiting: ConnectionWaiting? {
        if case .waiting(let value) = state { return value }
        return nil
    }
    public var isWaiting: Bool { waiting != nil }

    /// What the facts say about the call right now: nil means nothing explains an ended call, so it ended.
    func explanation(at now: Date) -> ConnectionLossReason? {
        if asleep { return .sleep }
        if !networkUp { return .networkDown }
        if appPresent, appInCall { return .appReconnecting }
        if let changed = deviceChangedAt, now.timeIntervalSince(changed) <= Self.deviceChangeExplains { return .deviceChanged }
        return nil
    }

    public mutating func apply(_ input: Input, at now: Date) -> [Effect] {
        switch input {
        case .network(let up):
            networkUp = up
            return refresh(at: now)
        case .appInCall(let value):
            appInCall = value
            return refresh(at: now)
        case .appPresent(let present):
            return appPresence(present, at: now)
        case .appAudio(let active):
            appAudioActive = active
            guard active, appPresent, let current = waiting, !current.asleep else { return [] }
            // Sound after the call was reported over is not the call: the app's own stream can outlive it. Only a call
            // helper still running, or the detector saying the call started, brings it back.
            guard !current.callEnded || appInCall else { return [] }
            return resume(at: now)
        case .outputDeviceChanged:
            deviceChangedAt = now
            return []
        case .callEnded:
            return callEnded(at: now)
        case .callStarted:
            if isWaiting { return resume(at: now) }
            // The wait had run out and the stop countdown was running: the call is back after all.
            guard let kept = expired else { return [] }
            expired = nil
            var gap = kept.gap
            gap.end = now
            return [.resumed(gap)]
        case .willSleep:
            return sleeping(at: now)
        case .didWake:
            return woke(at: now)
        case .keepWaiting:
            return keepWaiting(at: now)
        case .userStop:
            return stopping(at: now)
        case .keepRecording:
            return keptRecording(at: now)
        case .changeWait(let minutes):
            return changingWait(minutes: minutes, at: now)
        case .tick:
            return tick(at: now)
        }
    }

    // MARK: Transitions

    private mutating func appPresence(_ present: Bool, at now: Date) -> [Effect] {
        let was = appPresent
        appPresent = present
        if !present { appInCall = false }
        if !present, was, waiting == nil {
            // Gone while sound was still flowing (or a call helper still ran): a crash, not a goodbye.
            if appAudioActive || appInCall { return enter(.appRestarting, callEnded: false, at: now) }
            return []
        }
        if present, !was { return refresh(at: now) }
        return []
    }

    private mutating func callEnded(at now: Date) -> [Effect] {
        guard var current = waiting else {
            if let reason = explanation(at: now) { return enter(reason, callEnded: true, at: now) }
            return [.beginStopCountdown(nil)]
        }
        current.callEnded = true
        // A sleep or an output change explains silence only for a moment: once awake and nothing else is wrong, it ended.
        let finished = !current.asleep && (current.origin == .sleep || current.origin == .deviceChanged)
        if finished, explanation(at: now) == nil { return finish(current, at: now) }
        state = .waiting(current)
        return [.waitingChanged(current)]
    }

    /// The facts changed while waiting: the words may follow them.
    private mutating func refresh(at now: Date) -> [Effect] {
        guard var current = waiting else { return [] }
        let next: ConnectionLossReason
        if asleep {
            next = .sleep
        } else if !networkUp {
            next = .networkDown
        } else if current.reason == .appRestarting, !appPresent {
            next = .appRestarting
        } else {
            next = .appReconnecting
        }
        guard next != current.reason else { return [] }
        current.reason = next
        state = .waiting(current)
        return [.waitingChanged(current)]
    }

    private mutating func enter(_ reason: ConnectionLossReason, callEnded: Bool, at now: Date) -> [Effect] {
        let value = ConnectionWaiting(
            reason: reason, since: now, deadline: now.addingTimeInterval(window), callEnded: callEnded, asleep: asleep, window: window)
        state = .waiting(value)
        expired = nil
        return [.enteredWaiting(value)]
    }

    private mutating func resume(at now: Date) -> [Effect] {
        guard let current = waiting else { return [] }
        state = .connected
        appAudioActive = true
        let gap = ConnectionGap(start: current.since, end: now, reason: current.origin)
        return [.resumed(gap)]
    }

    private mutating func finish(_ current: ConnectionWaiting, at now: Date) -> [Effect] {
        state = .connected
        let gap = ConnectionGap(start: current.since, end: now, reason: current.origin)
        // The stop countdown runs now: "Keep recording", "Wait more" or the call coming back all find the gap here.
        expired = Expired(gap: gap, waiting: current)
        return [.beginStopCountdown(gap)]
    }

    /// The user keeps the meeting although the call is gone: whatever gap was left open ends now.
    private mutating func keptRecording(at now: Date) -> [Effect] {
        if let current = waiting {
            state = .connected
            return [.resumed(ConnectionGap(start: current.since, end: now, reason: current.origin))]
        }
        guard let kept = expired else { return [] }
        expired = nil
        var gap = kept.gap
        gap.end = now
        return [.resumed(gap)]
    }

    private mutating func sleeping(at now: Date) -> [Effect] {
        asleep = true
        guard var current = waiting else { return enter(.sleep, callEnded: false, at: now) }
        current.asleep = true
        current.justWoke = false
        current.remainingAtSleep = current.remaining(at: now)
        current.reason = .sleep
        state = .waiting(current)
        return [.waitingChanged(current)]
    }

    private mutating func woke(at now: Date) -> [Effect] {
        asleep = false
        guard var current = waiting, current.asleep else { return [] }
        current.asleep = false
        current.justWoke = true
        // Time asleep is not time waited.
        let left = current.remainingAtSleep ?? current.window
        current.deadline = now.addingTimeInterval(left)
        current.remainingAtSleep = nil
        current.reason = networkUp ? .appReconnecting : .networkDown
        // The wait started by the sleep itself has the whole window; the sleep time never counts against any wait.
        state = .waiting(current)
        return [.waitingChanged(current)]
    }

    private mutating func keepWaiting(at now: Date) -> [Effect] {
        if var current = waiting {
            current.deadline = now.addingTimeInterval(current.window)
            current.remainingAtSleep = current.asleep ? current.window : nil
            state = .waiting(current)
            return [.waitingChanged(current)]
        }
        guard let kept = expired else { return [] }
        expired = nil
        var current = kept.waiting
        current.since = kept.gap.start
        current.deadline = now.addingTimeInterval(window)
        current.window = window
        state = .waiting(current)
        return [.reentered(current)]
    }

    /// The wait now lasts `minutes` from its start. A shorter wait than the time already spent still gets a minute, so
    /// the choice never ends the meeting at once.
    private mutating func changingWait(minutes: Int, at now: Date) -> [Effect] {
        windowMinutes = minutes
        guard var current = waiting else { return [] }
        current.window = window
        if current.asleep {
            current.remainingAtSleep = window
        } else {
            current.deadline = max(current.since.addingTimeInterval(window), now.addingTimeInterval(Self.shortestRemaining))
        }
        state = .waiting(current)
        return [.waitingChanged(current)]
    }

    private mutating func stopping(at now: Date) -> [Effect] {
        if let current = waiting {
            state = .connected
            return [.stopNow(ConnectionGap(start: current.since, end: now, reason: current.origin))]
        }
        if let kept = expired {
            expired = nil
            var gap = kept.gap
            gap.end = gap.end ?? now
            return [.stopNow(gap)]
        }
        return [.stopNow(nil)]
    }

    private mutating func tick(at now: Date) -> [Effect] {
        guard let current = waiting, !current.asleep, now >= current.deadline else { return [] }
        state = .connected
        let gap = ConnectionGap(start: current.since, end: now, reason: current.origin)
        expired = Expired(gap: gap, waiting: current)
        return [.beginStopCountdown(gap)]
    }
}

extension ClosedRange where Bound == Int {
    fileprivate func clamped(_ value: Int) -> Int { Swift.min(Swift.max(value, lowerBound), upperBound) }
}

/// The words of the waiting banner and notifications, one place so every surface says the same thing.
public enum ConnectionResumeText {
    /// Notes that start like this mark a gap; the Meetings package writes them (`RecordingManifest.gapNotePrefix`).
    public static let gapNotePrefix = "Connection lost"
    public static func isGapNote(_ note: String) -> Bool { note.hasPrefix(gapNotePrefix) }
    public static let title = "Connection lost, waiting to resume"
    public static func app(_ name: String) -> String { name }

    public static func detail(_ waiting: ConnectionWaiting, app: String) -> String {
        switch waiting.reason {
        case .networkDown, .appReconnecting, .deviceChanged:
            "Earmark is keeping this meeting. When \(app) is back it carries on here with the same notes and transcript. Your microphone is still recording."
        case .appRestarting:
            "\(app) closed during the call. Earmark is keeping this meeting and waits for \(app) to come back. Your microphone is still recording."
        case .sleep:
            "Your Mac went to sleep. The sleep gap is kept as silence. If \(app) has ended, Earmark stops after the usual countdown."
        }
    }

    public static func timeLeft(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded(.up))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// "3:04 was not recorded."
    public static func notRecorded(seconds: Int) -> String { "\(timeLeft(TimeInterval(seconds))) was not recorded." }
    public static func waitingFor(_ app: String) -> String { "Waiting for \(app)" }
    public static let wokeTitle = "Your Mac woke up. Checking the call."
    public static let wokeDetail =
        "The sleep gap is kept as silence. If the call has ended, Earmark stops after the usual countdown."
    /// The choices of "Change Wait Time".
    public static let waitChoices = [5, 10, 15, 30, 60]
    public static let resumed = "Back in the call. Same meeting resumed."
    public static func gapNote(_ seconds: TimeInterval) -> String { "Connection lost, \(timeLeft(seconds)) not recorded" }
    public static func menuBar(_ app: String) -> String { "Connection lost: waiting to resume \(app)" }
    public static func expired(minutes: Int, seconds: Int) -> String {
        "The call did not come back. Stopping in \(seconds) s. The \(minutes) minute wait is over."
    }
}

/// What the connection banner shows, and what VoiceOver is told when it changes (the banner appears without any action).
public enum ConnectionBannerState: Sendable, Equatable {
    case hidden
    case waiting(ConnectionLossReason, asleep: Bool)
    /// The Mac woke from sleep and Earmark is checking the call.
    case woke
    case expired
    case resumed

    /// The sentence to announce, nil when nothing should be said.
    public func announcement(app: String, minutes: Int) -> String? {
        switch self {
        case .hidden: nil
        case .waiting(let reason, let asleep):
            asleep
                ? "Your Mac went to sleep. Earmark is keeping this meeting."
                : "Connection lost. Earmark is keeping this meeting and waits up to \(minutes) minutes for \(app). \(Self.reasonWords(reason))"
        case .woke: "Your Mac woke up. Checking the call."
        case .expired: "The call did not come back. Stopping soon. Stop Now or wait more."
        case .resumed: "Back in the call. Same meeting resumed."
        }
    }

    private static func reasonWords(_ reason: ConnectionLossReason) -> String {
        switch reason {
        case .networkDown: "The network is down."
        case .appReconnecting: "The call is reconnecting."
        case .appRestarting: "The app closed and may come back."
        case .sleep: "The Mac went to sleep."
        case .deviceChanged: "The sound device changed."
        }
    }
}
