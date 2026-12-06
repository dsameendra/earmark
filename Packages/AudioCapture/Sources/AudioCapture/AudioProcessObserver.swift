import AppKit
import CoreAudio
import Foundation

/// Says when the apps and what they play may have changed: the audio process list, each process starting or stopping its
/// output, and apps launching or quitting. Listening needs no permission and creates no tap.
final class AudioProcessObserver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.earmark.audio.apps")
    private let changed: @Sendable () -> Void
    // Everything below is touched on `queue` only.
    private var list: HAL.Listener?
    private var outputs: [AudioObjectID: HAL.Listener] = [:]
    private var tokens: [NSObjectProtocol] = []

    static func changes() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let observer = AudioProcessObserver { continuation.yield() }
        continuation.onTermination = { _ in observer.stop() }
        observer.start()
        return stream
    }

    private init(changed: @escaping @Sendable () -> Void) { self.changed = changed }

    private func start() {
        queue.sync {
            list = HAL.Listener(HAL.system, kAudioHardwarePropertyProcessObjectList, queue: queue) { [weak self] in
                self?.followProcesses()
                self?.changed()
            }
            followProcesses()
            let center = NSWorkspace.shared.notificationCenter
            let report = changed
            tokens = [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification].map {
                center.addObserver(forName: $0, object: nil, queue: nil) { _ in report() }
            }
        }
    }

    private func followProcesses() {
        let now = Set(HAL.objectIDs(HAL.system, kAudioHardwarePropertyProcessObjectList))
        outputs = outputs.filter { now.contains($0.key) }
        for process in now where outputs[process] == nil {
            let report = changed
            outputs[process] = HAL.Listener(process, kAudioProcessPropertyIsRunningOutput, queue: queue) { report() }
        }
    }

    private func stop() {
        queue.async { [self] in
            list = nil
            outputs = [:]
            for token in tokens { NSWorkspace.shared.notificationCenter.removeObserver(token) }
            tokens = []
        }
    }
}
