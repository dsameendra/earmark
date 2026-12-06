import AppCore
import CoreAudio
import Foundation
import Synchronization

/// What a process tap should hear, as a value. Only ``CoreAudioTapHardware`` turns it into a `CATapDescription`.
struct TapSpec: Sendable, Equatable {
    var uuid: UUID
    /// The processes heard, or, for an exclusive tap, the processes left out.
    var processes: [UInt32]
    /// Apps left out by bundle ID, which also covers ones that start later. Only for an exclusive tap.
    var excludedBundleIDs: [String] = []
    var isExclusive: Bool
}

/// Which buffers of the aggregate's input list carry the tap, and how many buffers that list has.
struct TapBuffers: Sendable, Equatable {
    var range: Range<Int>
    var total: Int
}

/// One input stream as the HAL describes it.
struct TapStream: Sendable, Equatable {
    var channels: Int
    /// `kAudioStreamPropertyTerminalType`; 0 when it does not say.
    var terminal: UInt32 = 0

    var isMicrophone: Bool {
        let microphones: [UInt32] = [
            kAudioStreamTerminalTypeMicrophone, kAudioStreamTerminalTypeHeadsetMicrophone,
            kAudioStreamTerminalTypeReceiverMicrophone, kAudioStreamTerminalTypeLine,
        ]
        return microphones.contains(terminal)
    }
}

enum TapLayout {
    /// The tap's buffers within the aggregate's input. The device's own streams must be found again, with the same
    /// channels and terminal type, at one end, leaving streams that add up to the tap's channels and are not a
    /// microphone's. Nil when nothing or more than one arrangement fits: the order of streams is never assumed.
    static func tapBuffers(aggregate: [TapStream], device: [TapStream], tapChannels: Int) -> TapBuffers? {
        let total = aggregate.count
        let own = device.count
        guard tapChannels > 0, own > 0, total > own else { return nil }
        func isTap(_ range: Range<Int>) -> Bool {
            let rest = aggregate[range]
            let channels: Int = rest.reduce(0) { $0 + $1.channels }
            return channels == tapChannels && !rest.contains(where: \.isMicrophone)
        }
        let leading: [TapStream] = Array(aggregate.prefix(own))
        let trailing: [TapStream] = Array(aggregate.suffix(own))
        let deviceFirst: Bool = leading == device && isTap(own..<total)
        let tapFirst: Bool = trailing == device && isTap(0..<(total - own))
        if deviceFirst && !tapFirst { return TapBuffers(range: own..<total, total: total) }
        if tapFirst && !deviceFirst { return TapBuffers(range: 0..<(total - own), total: total) }
        return nil
    }
}

/// A running IOProc.
final class TapIO: @unchecked Sendable {
    let device: UInt32
    let procID: AudioDeviceIOProcID?
    init(device: UInt32, procID: AudioDeviceIOProcID? = nil) {
        self.device = device
        self.procID = procID
    }
}

enum TapNotice: Sendable, Hashable {
    case processList
    case defaultOutput
    case serviceRestarted
    /// A device's sample rate or input streams.
    case format(device: UInt32)
}

/// The Core Audio calls a process tap needs. The seam that lets the tap's logic be tested without ever creating a tap.
protocol TapHardware: Sendable {
    /// The processes the target names now, sorted: those heard, or those left out of a global tap.
    func members(of target: SystemAudioTarget) -> [UInt32]
    func isOutputRunning(_ target: SystemAudioTarget) -> Bool

    func createTap(_ spec: TapSpec) throws -> UInt32
    func destroyTap(_ tap: UInt32)
    /// Rewrites a running tap's description. Blocking, and may be refused without an error.
    func updateTap(_ tap: UInt32, _ spec: TapSpec) -> Bool
    /// The processes the tap says it has now.
    func tapProcesses(_ tap: UInt32) -> [UInt32]?
    func tapSampleRate(_ tap: UInt32) -> Double
    func tapChannels(_ tap: UInt32) -> Int

    func defaultOutput() -> (device: UInt32, uid: String)?
    func createAggregate(tap: UUID, outputUID: String?, autoStart: Bool) throws -> UInt32
    func destroyAggregate(_ device: UInt32)
    func startIO(device: UInt32, sink: AudioRenderSink, buffers: TapBuffers?) throws -> TapIO
    func stopIO(_ io: TapIO)
    func nominalSampleRate(_ device: UInt32) -> Double
    func inputChannelsPerBuffer(_ device: UInt32) -> [Int]
    /// The device's input streams, in the order of its buffers.
    func inputStreams(_ device: UInt32) -> [TapStream]
    /// Calls `handler` on every change until the returned token is released.
    func observe(_ notice: TapNotice, handler: @escaping @Sendable () -> Void) -> any Sendable
}

struct CoreAudioTapHardware: TapHardware {
    private final class Queues: Sendable {
        let io = DispatchQueue(label: "app.earmark.audio.tap-io", qos: .userInteractive)
        let notices = DispatchQueue(label: "app.earmark.audio.tap-events")
    }
    private let queues = Queues()

    func members(of target: SystemAudioTarget) -> [UInt32] {
        let own = HAL.ownProcessObject().map { [$0] } ?? []
        switch target {
        case .system: return own
        case .app, .apps: return SystemProcesses.processObjects(of: target.appBundleIDs).sorted()
        case .allExcept(let excluded): return (own + SystemProcesses.processObjects(of: excluded)).sorted()
        }
    }

    func isOutputRunning(_ target: SystemAudioTarget) -> Bool { HAL.isOutputRunning(target) }

    private static func description(_ spec: TapSpec) -> CATapDescription {
        let description =
            spec.isExclusive
            ? CATapDescription(stereoGlobalTapButExcludeProcesses: spec.processes)
            : CATapDescription(stereoMixdownOfProcesses: spec.processes)
        description.uuid = spec.uuid
        description.name = "Earmark tap"
        description.muteBehavior = .unmuted
        description.isPrivate = true
        // macOS 26 symbols, kept here alone so they are easy to fence (spike E16 has not run on Xcode 26).
        description.isProcessRestoreEnabled = true
        if !spec.excludedBundleIDs.isEmpty { description.bundleIDs = spec.excludedBundleIDs }
        return description
    }

    func createTap(_ spec: TapSpec) throws -> UInt32 {
        var tap = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateProcessTap(Self.description(spec), &tap) == noErr else { throw AppError.deviceUnavailable }
        return tap
    }

    func destroyTap(_ tap: UInt32) { AudioHardwareDestroyProcessTap(tap) }

    func updateTap(_ tap: UInt32, _ spec: TapSpec) -> Bool {
        var address = HAL.address(kAudioTapPropertyDescription)
        let description = Self.description(spec)
        let size = UInt32(MemoryLayout<Unmanaged<CATapDescription>>.size)
        return withExtendedLifetime(description) {
            var value = Unmanaged.passUnretained(description)
            return AudioObjectSetPropertyData(tap, &address, 0, nil, size, &value) == noErr
        }
    }

    func tapProcesses(_ tap: UInt32) -> [UInt32]? {
        var address = HAL.address(kAudioTapPropertyDescription)
        var value: Unmanaged<CATapDescription>?
        var size = UInt32(MemoryLayout<Unmanaged<CATapDescription>?>.size)
        let status = AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &value)
        // The header does not say who releases it, so it is not released: a small leak is better than a double release.
        guard status == noErr, let description = value?.takeUnretainedValue() else { return nil }
        return description.processes.sorted()
    }

    private func format(_ tap: UInt32) -> AudioStreamBasicDescription? {
        HAL.get(tap, kAudioTapPropertyFormat, default: AudioStreamBasicDescription())
    }

    func tapSampleRate(_ tap: UInt32) -> Double { format(tap)?.mSampleRate ?? 0 }
    func tapChannels(_ tap: UInt32) -> Int { Int(format(tap)?.mChannelsPerFrame ?? 0) }

    func defaultOutput() -> (device: UInt32, uid: String)? {
        guard let output = HAL.defaultOutputID, let uid = HAL.string(output, kAudioDevicePropertyDeviceUID) else { return nil }
        return (output, uid)
    }

    func createAggregate(tap: UUID, outputUID: String?, autoStart: Bool) throws -> UInt32 {
        var dictionary: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Earmark tap aggregate",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: autoStart,
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: tap.uuidString, kAudioSubTapDriftCompensationKey: true]
            ],
        ]
        if let outputUID {
            dictionary[kAudioAggregateDeviceMainSubDeviceKey] = outputUID
            dictionary[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: outputUID]]
        }
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateAggregateDevice(dictionary as CFDictionary, &aggregate) == noErr else {
            throw AppError.deviceUnavailable
        }
        return aggregate
    }

    func destroyAggregate(_ device: UInt32) { AudioHardwareDestroyAggregateDevice(device) }

    func startIO(device: UInt32, sink: AudioRenderSink, buffers: TapBuffers?) throws -> TapIO {
        var proc: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, queues.io) { _, input, inputTime, _, _ in
            sink.deliver(audioBufferList: input, hostTime: inputTime.pointee.mHostTime, only: buffers)
        }
        guard status == noErr, let proc else { throw AppError.deviceUnavailable }
        guard AudioDeviceStart(device, proc) == noErr else {
            AudioDeviceDestroyIOProcID(device, proc)
            throw AppError.deviceUnavailable
        }
        return TapIO(device: device, procID: proc)
    }

    func stopIO(_ io: TapIO) {
        guard let proc = io.procID else { return }
        AudioDeviceStop(io.device, proc)
        AudioDeviceDestroyIOProcID(io.device, proc)
    }

    func nominalSampleRate(_ device: UInt32) -> Double {
        HAL.get(device, kAudioDevicePropertyNominalSampleRate, default: Float64(0)) ?? 0
    }

    func inputChannelsPerBuffer(_ device: UInt32) -> [Int] {
        HAL.channelsPerBuffer(device, scope: kAudioDevicePropertyScopeInput)
    }

    func inputStreams(_ device: UInt32) -> [TapStream] {
        HAL.objectIDs(device, kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeInput).map { stream in
            let format = HAL.get(stream, kAudioStreamPropertyVirtualFormat, default: AudioStreamBasicDescription())
            let terminal = HAL.get(stream, kAudioStreamPropertyTerminalType, default: UInt32(0))
            return TapStream(channels: Int(format?.mChannelsPerFrame ?? 0), terminal: terminal ?? 0)
        }
    }

    func observe(_ notice: TapNotice, handler: @escaping @Sendable () -> Void) -> any Sendable {
        let queue = queues.notices
        func listen(
            _ object: UInt32, _ selector: AudioObjectPropertySelector,
            _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
        ) -> HAL.Listener {
            HAL.Listener(object, selector, scope: scope, queue: queue, handler: handler)
        }
        switch notice {
        case .processList: return [listen(HAL.system, kAudioHardwarePropertyProcessObjectList)]
        case .defaultOutput: return [listen(HAL.system, kAudioHardwarePropertyDefaultOutputDevice)]
        case .serviceRestarted: return [listen(HAL.system, kAudioHardwarePropertyServiceRestarted)]
        case .format(let device):
            return [
                listen(device, kAudioDevicePropertyNominalSampleRate),
                listen(device, kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeInput),
            ]
        }
    }
}
