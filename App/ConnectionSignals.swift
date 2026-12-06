import AppCore
import AppKit
import CoreAudio
import FeatureSupport
import Foundation
import Meetings
import Network

/// The facts that tell a lost connection from the end of a call (N5): network reachability, the app's process and audio,
/// sleep and wake, and the default output device. Nothing here reads audio or the network's traffic.
struct SystemConnectionSignals: ConnectionSignaling {
    let probe: any MeetingProbe

    func signals(for app: MeetingApp) -> AsyncStream<ConnectionSignal> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { path in continuation.yield(.network(up: path.status == .satisfied)) }
            monitor.start(queue: DispatchQueue(label: "earmark.connection.path"))

            let center = NSWorkspace.shared.notificationCenter
            let observers = ObserverBox(
                [
                    center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { _ in
                        continuation.yield(.willSleep)
                    },
                    center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { _ in
                        continuation.yield(.didWake)
                    },
                ])
            let output = DefaultOutputWatcher { continuation.yield(.outputDeviceChanged) }

            let probe = probe
            let follower = Task {
                var last: AppAudioActivity?
                func report(_ now: AppAudioActivity) {
                    if last?.isAppRunning != now.isAppRunning { continuation.yield(.appPresent(now.isAppRunning)) }
                    let audio = now.micInput || now.audioOutput
                    if last.map({ $0.micInput || $0.audioOutput }) != audio { continuation.yield(.appAudio(active: audio)) }
                    if last?.helperPresent != now.helperPresent { continuation.yield(.appInCall(now.helperPresent)) }
                    last = now
                }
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
