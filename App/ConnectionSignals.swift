import AppCore
import AppKit
import CoreAudio
import FeatureSupport
import Foundation
import Meetings
import Network
import os

/// The facts that tell a lost connection from the end of a call (N5): network reachability, the app's process and audio,
/// sleep and wake, and the default output device. Nothing here reads audio or the network's traffic.
struct SystemConnectionSignals: ConnectionSignaling {
    let probe: any MeetingProbe

    func signals(for app: MeetingApp) -> AsyncStream<ConnectionSignal> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in continuation.yield(.network(up: path.status == .satisfied)) }
            monitor.start(queue: DispatchQueue(label: "earmark.connection.path"))

            let reporter = OSAllocatedUnfairLock(initialState: AppActivityReporter())
            let probe = probe
            let report: @Sendable (AppAudioActivity) -> Void = { now in
                let signals = reporter.withLock {
                    $0.report(running: now.isAppRunning, audio: now.micInput || now.audioOutput, inCall: now.helperPresent)
                }
                for signal in signals { continuation.yield(signal) }
            }
            let center = NSWorkspace.shared.notificationCenter
            let observers = ObserverBox(
                [
                    center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { _ in
                        continuation.yield(.willSleep)
                    },
                    center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { _ in
                        continuation.yield(.didWake)
                        // Flags that stayed the same across the sleep are still news: look again and say everything.
                        Task {
                            reporter.withLock { $0.forget() }
                            report(await probe.activity(for: app))
                        }
                    },
                ])
            let output = DefaultOutputWatcher { continuation.yield(.outputDeviceChanged) }

            let follower = Task {
                report(await probe.activity(for: app))
                for await _ in probe.changes() {
                    if Task.isCancelled { return }
                    report(await probe.activity(for: app))
                }
            }
            continuation.onTermination = { _ in
                monitor.cancel()
                for token in observers.tokens { center.removeObserver(token) }
                output.stop()
                follower.cancel()
            }
        }
    }
}

private final class ObserverBox: @unchecked Sendable {
    let tokens: [NSObjectProtocol]
    init(_ tokens: [NSObjectProtocol]) { self.tokens = tokens }
}

/// Calls `onChange` whenever the system's default output device changes.
private final class DefaultOutputWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "earmark.connection.output")
    private let block: AudioObjectPropertyListenerBlock
    private var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    init(onChange: @escaping @Sendable () -> Void) {
        block = { _, _ in onChange() }
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
    }

    func stop() {
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
    }
}
