import AppCore
import CoreAudio
import Foundation
import os

/// The Core Audio calls behind asking for System Audio Recording, so the order of calls can be tested without any of
/// them happening.
protocol AudioTapRequesting: Sendable {
    /// A private tap of all audio; nil when macOS refuses to create it.
    func createTap() -> (id: UInt32, uuid: UUID)?
    func destroyTap(_ id: UInt32)
    /// A private device over the tap with IO running; returns how to stop it, nil when it could not start. May block
    /// while macOS asks the user.
    func startIO(tap: UUID) -> (@Sendable () -> Void)?
    /// What macOS says now, without prompting.
    func preflight() -> RawPermissionState
}

/// There is no public status API for process taps. Creating a tap is not enough to make macOS ask (reported; spike E8),
/// so the request can also start IO on it (B-11). A call that succeeds is never taken to mean "granted".
struct AudioTapRequest: Sendable {
    var calls: any AudioTapRequesting
    var startsIO: Bool
    /// The longest the request waits for the user's answer.
    var timeout: TimeInterval = 90
    var pollInterval: TimeInterval = 0.5

    func run() async -> RawPermissionState {
        guard let tap = calls.createTap() else { return .denied }
        guard startsIO else {
            calls.destroyTap(tap.id)
            return .granted
        }
        return await withCheckedContinuation { continuation in
            let pending = OSAllocatedUnfairLock<CheckedContinuation<RawPermissionState, Never>?>(initialState: continuation)
            let answer: @Sendable (RawPermissionState) -> Void = { state in
                let waiting = pending.withLock { current -> CheckedContinuation<RawPermissionState, Never>? in
                    let taken = current
                    current = nil
                    return taken
                }
                waiting?.resume(returning: state)
            }
            let calls = calls
            let (timeout, interval) = (timeout, pollInterval)
            // Its own thread: starting can block for as long as the prompt is up. It also cleans up after a timeout.
            DispatchQueue.global(qos: .userInitiated).async {
                let deadline = Date().addingTimeInterval(timeout)
                let stop = calls.startIO(tap: tap.uuid)
                if stop != nil {
                    while calls.preflight() == .notDetermined, Date() < deadline { Thread.sleep(forTimeInterval: interval) }
                }
                stop?()
                calls.destroyTap(tap.id)
                answer(Self.outcome(calls.preflight()))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { answer(Self.outcome(calls.preflight())) }
        }
    }

    private static func outcome(_ preflight: RawPermissionState) -> RawPermissionState {
        switch preflight {
        case .granted: .granted
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined, .indeterminate: .indeterminate
        }
    }
}

struct CoreAudioTapRequest: AudioTapRequesting {
    func createTap() -> (id: UInt32, uuid: UUID)? {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.name = "Earmark permission probe"
        description.isPrivate = true
        var tapID = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateProcessTap(description, &tapID) == noErr else { return nil }
        return (tapID, description.uuid)
    }

    func destroyTap(_ id: UInt32) { AudioHardwareDestroyProcessTap(id) }

    func startIO(tap: UUID) -> (@Sendable () -> Void)? {
        var dictionary: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Earmark permission probe",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tap.uuidString]],
        ]
        // The same layout as capture uses: clocked by the default output when there is one.
        if let uid = Self.defaultOutputUID() {
            dictionary[kAudioAggregateDeviceMainSubDeviceKey] = uid
            dictionary[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: uid]]
        }
        var device = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateAggregateDevice(dictionary as CFDictionary, &device) == noErr else { return nil }
        var proc: AudioDeviceIOProcID?
        let queue = DispatchQueue(label: "app.earmark.permission-probe")
        // Nothing is read: the samples are never touched.
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue) { _, _, _, _, _ in }
        guard status == noErr, let proc, AudioDeviceStart(device, proc) == noErr else {
            if let proc { AudioDeviceDestroyIOProcID(device, proc) }
            AudioHardwareDestroyAggregateDevice(device)
            return nil
        }
        let running = RunningProbe(device: device, proc: proc)
        return { running.stop() }
    }

    func preflight() -> RawPermissionState { SystemPermissionProbe.audioCapturePreflight() }

    private static func defaultOutputUID() -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
            device != kAudioObjectUnknown
        else { return nil }
        address.mSelector = kAudioDevicePropertyDeviceUID
        var uid: Unmanaged<CFString>?
        var length = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &length, &uid) == noErr else { return nil }
        return uid?.takeRetainedValue() as String?
    }
}

private final class RunningProbe: @unchecked Sendable {
    private let device: AudioObjectID
    private let proc: AudioDeviceIOProcID
    init(device: AudioObjectID, proc: AudioDeviceIOProcID) {
        self.device = device
        self.proc = proc
    }
    func stop() {
        AudioDeviceStop(device, proc)
        AudioDeviceDestroyIOProcID(device, proc)
        AudioHardwareDestroyAggregateDevice(device)
    }
}
