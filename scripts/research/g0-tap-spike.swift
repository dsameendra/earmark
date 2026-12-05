// Gate G0 spikes (plan 1.2.4, section 6): E1, E3, E7, E11 and E12. Run it through scripts/research/g0-tap-spike.sh.
//
//   list                      processes connected to Core Audio. No tap, no recording, no prompt.
//   tones <directory>         writes 440 Hz and 1000 Hz test files. No recording.
//   capture --record [...]    CREATES A PROCESS TAP AND RECORDS computer audio. Only numbers are printed; no audio is
//                             kept or written anywhere.
//
// capture options:
//   --bundle <id>     an app to include (repeatable); its "<id>." helpers are included too
//   --pid <n>         a process to include by PID (repeatable), for web content that no bundle ID names
//   --exclude         tap everything except the chosen processes
//   --bundle-ids      also give the bundle IDs to the tap itself (macOS 26 `bundleIDs`)
//   --restore         set `isProcessRestoreEnabled`
//   --follow update|rebuild|off   when the matching processes change (default off)
//   --tap-only        aggregate without the output device (default: with it, as Earmark does today)
//   --seconds <n>     how long (default 60)
//   --no-start        E8: create the tap, aggregate and IOProc but never start them
//
// This is a spike tool, not product code: the audio callback takes a lock, and matching by bundle ID prefix is good
// enough to choose test processes, not to attribute them.
import AVFoundation
import CoreAudio
import Foundation
import os

setvbuf(stdout, nil, _IOLBF, 0)

let system = AudioObjectID(kAudioObjectSystemObject)

func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
}

func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ fallback: T) -> T {
    var where_ = address(selector)
    var value = fallback
    var size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &where_, 0, nil, &size, $0) }
    return status == noErr ? value : fallback
}

func text(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
    var where_ = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(object, &where_, 0, nil, &size, &value) == noErr else { return "" }
    return value?.takeRetainedValue() as String? ?? ""
}

struct Process_ {
    var object: AudioObjectID
    var pid: pid_t
    var bundleID: String
    var playing: Bool
    var usingInput: Bool
}

func processes() -> [Process_] {
    var where_ = address(kAudioHardwarePropertyProcessObjectList)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &where_, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(system, &where_, 0, nil, &size, &ids) == noErr else { return [] }
    return ids.map {
        Process_(
            object: $0, pid: read($0, kAudioProcessPropertyPID, pid_t(0)), bundleID: text($0, kAudioProcessPropertyBundleID),
            playing: read($0, kAudioProcessPropertyIsRunningOutput, UInt32(0)) != 0,
            usingInput: read($0, kAudioProcessPropertyIsRunningInput, UInt32(0)) != 0)
    }
}

func fail(_ message: String) -> Never {
    print("error: \(message)")
    exit(1)
}

// MARK: - Tones

func writeTone(_ frequency: Double, to url: URL) throws {
    let rate = 48_000.0
    guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * 300))
    else { fail("no audio format") }
    buffer.frameLength = buffer.frameCapacity
    let samples = buffer.floatChannelData![0]
    let step: Double = 2.0 * Double.pi * frequency / rate
    for index in 0..<Int(buffer.frameLength) {
        samples[index] = Float(0.2 * sin(step * Double(index)))
    }
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    try file.write(from: buffer)
}

// MARK: - Measuring

struct Goertzel {
    var s1 = 0.0
    var s2 = 0.0
    mutating func add(_ sample: Double, _ coefficient: Double) {
        let s0 = sample + coefficient * s1 - s2
        s2 = s1
        s1 = s0
    }
    /// Amplitude of the tone in the window, 0...1.
    func amplitude(_ coefficient: Double, _ count: Int) -> Double {
        guard count > 0 else { return 0 }
        let first: Double = s1 * s1
        let second: Double = s2 * s2
        let cross: Double = coefficient * s1 * s2
        let power: Double = max(0, first + second - cross)
        return 2 * power.squareRoot() / Double(count)
    }
}

struct Window {
    var callbacks = 0
    var frames = 0
    var buffers = 0
    var peak = 0.0
    /// Peak of every buffer but the tap's: anything here means a device input rides along (E5).
    var otherPeak = 0.0
    var low = Goertzel()
    var high = Goertzel()
    var lastCallback = 0.0
    var longestGap = 0.0
    var everHeard = false
    var firstSound: Double?
}

func decibels(_ value: Double) -> String {
    value > 0 ? String(format: "%6.1f", 20 * log10(value)) : "  -inf"
}

func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

// MARK: - Capture

struct Options {
    var bundles: [String] = []
    var pids: Set<pid_t> = []
    var exclude = false
    var useBundleIDs = false
    var restore = false
    var follow = "off"
    var tapOnly = false
    var seconds = 60
    var noStart = false
}

final class Tap {
    let options: Options
    let window = OSAllocatedUnfairLock(initialState: Window())
    private var description: CATapDescription?
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "g0.io", qos: .userInteractive)
    private(set) var objects: [AudioObjectID] = []

    init(_ options: Options) { self.options = options }

    func matching() -> [AudioObjectID] {
        processes().filter { process in
            if options.pids.contains(process.pid) { return true }
            return options.bundles.contains { process.bundleID == $0 || process.bundleID.hasPrefix($0 + ".") }
        }.map(\.object).sorted()
    }

    func start() {
        objects = matching()
        let made =
            options.exclude
            ? CATapDescription(monoGlobalTapButExcludeProcesses: objects)
            : CATapDescription(monoMixdownOfProcesses: objects)
        made.uuid = UUID()
        made.name = "Earmark G0 spike"
        made.isPrivate = true
        made.muteBehavior = .unmuted
        if options.useBundleIDs { made.bundleIDs = options.bundles }
        made.isProcessRestoreEnabled = options.restore
        description = made
        var created = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(made, &created)
        guard status == noErr else {
            print("create tap failed: \(status)")
            return
        }
        tap = created
        let format = read(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription())
        var dictionary: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Earmark G0 spike aggregate",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: made.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
            ],
        ]
        if !options.tapOnly {
            let output = read(system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
            let uid = text(output, kAudioDevicePropertyDeviceUID)
            dictionary[kAudioAggregateDeviceMainSubDeviceKey] = uid
            dictionary[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: uid]]
        }
        var device = AudioObjectID(kAudioObjectUnknown)
        let made_ = AudioHardwareCreateAggregateDevice(dictionary as CFDictionary, &device)
        guard made_ == noErr else {
            print("create aggregate failed: \(made_)")
            return
        }
        aggregate = device
        let rate = format.mSampleRate > 0 ? format.mSampleRate : 48_000
        let low: Double = 2 * cos(2 * Double.pi * 440 / rate)
        let high: Double = 2 * cos(2 * Double.pi * 1000 / rate)
        let window = window
        var id: AudioDeviceIOProcID?
        let registered = AudioDeviceCreateIOProcIDWithBlock(&id, aggregate, queue) { _, input, _, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let time = now()
            window.withLock { state in
                state.callbacks += 1
                state.buffers = list.count
                if state.lastCallback > 0 { state.longestGap = max(state.longestGap, time - state.lastCallback) }
                state.lastCallback = time
                for (index, buffer) in list.enumerated() {
                    guard let data = buffer.mData else { continue }
                    let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                    let samples = data.assumingMemoryBound(to: Float.self)
                    let isTap = index == list.count - 1
                    for position in 0..<count {
                        let value = Double(samples[position])
                        if isTap {
                            state.peak = max(state.peak, abs(value))
                            state.low.add(value, low)
                            state.high.add(value, high)
                        } else {
                            state.otherPeak = max(state.otherPeak, abs(value))
                        }
                    }
                    if isTap {
                        state.frames += count
                        if !state.everHeard, state.peak > 0 {
                            state.everHeard = true
                            state.firstSound = time
                        }
                    }
                }
            }
        }
        guard registered == noErr, let id else {
            print("create IOProc failed: \(registered)")
            return
        }
        proc = id
        if options.noStart {
            print("created and not started: rate \(rate), processes \(objects.count)")
            return
        }
        let started = AudioDeviceStart(aggregate, id)
        print("started: status \(started), rate \(rate), processes \(objects.count)")
    }

    /// E1: change the process list of the running tap. Runs aside with a limit, so a stall is reported, not hung on.
    func update(_ next: [AudioObjectID]) {
        guard let description else { return }
        objects = next
        description.processes = next
        let done = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock(initialState: OSStatus(0))
        let target = tap
        var reference = Unmanaged.passUnretained(description).toOpaque()
        let bits = UInt(bitPattern: reference)
        DispatchQueue.global().async {
            var where_ = address(kAudioTapPropertyDescription)
            reference = UnsafeMutableRawPointer(bitPattern: bits)!
            let status = AudioObjectSetPropertyData(
                target, &where_, 0, nil, UInt32(MemoryLayout<UnsafeMutableRawPointer>.size), &reference)
            result.withLock { $0 = status }
            done.signal()
        }
        if done.wait(timeout: .now() + 2) == .timedOut {
            print("update: TIMED OUT after 2 s")
        } else {
            print("update: status \(result.withLock { $0 }), processes \(next.count)")
        }
    }

    func stop() {
        if let proc, aggregate != kAudioObjectUnknown {
            AudioDeviceStop(aggregate, proc)
            AudioDeviceDestroyIOProcID(aggregate, proc)
        }
        proc = nil
        if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate) }
        aggregate = AudioObjectID(kAudioObjectUnknown)
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        tap = AudioObjectID(kAudioObjectUnknown)
    }

    func report(second: Int, since started: Double) {
        let low: Double
        let high: Double
        let state = window.withLock { current -> Window in
            let copy = current
            current.callbacks = 0
            current.frames = 0
            current.peak = 0
            current.otherPeak = 0
            current.low = Goertzel()
            current.high = Goertzel()
            current.longestGap = 0
            return copy
        }
        let rate = read(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription()).mSampleRate
        let actual = rate > 0 ? rate : 48_000
        low = state.low.amplitude(2 * cos(2 * Double.pi * 440 / actual), state.frames)
        high = state.high.amplitude(2 * cos(2 * Double.pi * 1000 / actual), state.frames)
        let playing = processes().filter { objects.contains($0.object) && $0.playing }.count
        let first = state.firstSound.map { String(format: "%.1f s", $0 - started) } ?? "never"
        let gap = String(format: "%.0f", state.longestGap * 1000)
        print(
            "t=\(second) callbacks=\(state.callbacks) buffers=\(state.buffers) peak=\(decibels(state.peak)) "
                + "440=\(decibels(low)) 1000=\(decibels(high)) other=\(decibels(state.otherPeak)) "
                + "gapMs=\(gap) matched=\(objects.count) playing=\(playing) firstSound=\(first)")
    }
}

// MARK: - Main

var arguments = Array(CommandLine.arguments.dropFirst())
let mode = arguments.isEmpty ? "list" : arguments.removeFirst()

switch mode {
case "list":
    for process in processes().sorted(by: { $0.bundleID < $1.bundleID }) {
        print("pid=\(process.pid) playing=\(process.playing) input=\(process.usingInput) \(process.bundleID)")
    }
case "tones":
    guard let folder = arguments.first else { fail("tones needs a directory") }
    let directory = URL(fileURLWithPath: folder, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for frequency in [440.0, 1000.0] {
        let url = directory.appendingPathComponent("tone-\(Int(frequency))hz.wav")
        try writeTone(frequency, to: url)
        print(url.path)
    }
case "capture":
    guard arguments.contains("--record") else {
        fail("capture records computer audio and may show a permission prompt. Add --record to do it.")
    }
    var options = Options()
    var index = 0
    func value() -> String {
        index += 1
        guard index < arguments.count else { fail("missing value after \(arguments[index - 1])") }
        return arguments[index]
    }
    while index < arguments.count {
        switch arguments[index] {
        case "--record": break
        case "--bundle": options.bundles.append(value())
        case "--pid":
            // Never 0: that would match every process whose PID could not be read.
            guard let pid = pid_t(value()), pid > 0 else { fail("--pid needs a process ID") }
            options.pids.insert(pid)
        case "--exclude": options.exclude = true
        case "--bundle-ids": options.useBundleIDs = true
        case "--restore": options.restore = true
        case "--follow": options.follow = value()
        case "--tap-only": options.tapOnly = true
        case "--seconds": options.seconds = Int(value()) ?? 60
        case "--no-start": options.noStart = true
        default: fail("unknown option \(arguments[index])")
        }
        index += 1
    }
    guard ["off", "update", "rebuild"].contains(options.follow) else { fail("--follow is off, update or rebuild") }
    let tap = Tap(options)
    let started = now()
    tap.start()
    var second = 0
    var tick = 0
    while second < options.seconds {
        Thread.sleep(forTimeInterval: 0.2)
        tick += 1
        if options.follow != "off" {
            let next = tap.matching()
            if next != tap.objects {
                print("process set changed at \(String(format: "%.1f", now() - started)) s: \(tap.objects.count) -> \(next.count)")
                if options.follow == "update" {
                    tap.update(next)
                } else {
                    tap.stop()
                    tap.start()
                }
            }
        }
        if tick % 5 == 0 {
            second += 1
            tap.report(second: second, since: started)
        }
    }
    tap.stop()
    print("stopped")
default:
    fail("unknown mode \(mode): list, tones <directory> or capture --record")
}
