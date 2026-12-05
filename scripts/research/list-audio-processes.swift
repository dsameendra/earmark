// Spike E14 (specs/releases/1.2.4/plan.md): lists the Core Audio process objects of meeting apps and browsers with the
// evidence used to attribute each one to an app. Read-only: it creates no tap, records nothing and needs no permission.
// Only Zoom, Discord, Chrome, Safari/WebKit, Teams and FaceTime are printed; everything else is filtered out here, so
// other apps never reach a file.
//
//   swift scripts/research/list-audio-processes.swift
import AppKit
import CoreAudio
import Darwin
import Foundation

let appBundleIDs = [
    "us.zoom.", "com.hnc.discord", "com.google.chrome", "com.apple.safari", "com.microsoft.teams",
    "com.apple.facetime",
]
let callDaemons = ["com.apple.avconferenced", "com.apple.telephonyutilities", "com.apple.callservicesd"]
let appNames = ["zoom.us.app", "Discord.app", "Google Chrome.app", "Safari.app", "Microsoft Teams.app", "FaceTime.app"]

func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
}

func number<T: BinaryInteger>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T {
    var addr = address(selector)
    var value = initial
    var size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &addr, 0, nil, &size, $0) }
    return status == noErr ? value : initial
}

func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String {
    var addr = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr, let value else { return "" }
    return value.takeRetainedValue() as String
}

func processObjects() -> [AudioObjectID] {
    var addr = address(kAudioHardwarePropertyProcessObjectList)
    var size: UInt32 = 0
    let system = AudioObjectID(kAudioObjectSystemObject)
    guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

func path(_ pid: pid_t) -> String {
    var buffer = [UInt8](repeating: 0, count: 4096)
    let length = Int(proc_pidpath(pid, &buffer, UInt32(buffer.count)))
    return length > 0 ? String(decoding: buffer.prefix(length), as: UTF8.self) : ""
}

func parent(_ pid: pid_t) -> pid_t? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? pid_t(info.pbi_ppid) : nil
}

typealias Responsible = @convention(c) (pid_t) -> pid_t
let responsible: Responsible? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
    .map { unsafeBitCast($0, to: Responsible.self) }

func isListed(bundleID: String, path: String) -> Bool {
    let id = bundleID.lowercased()
    if appBundleIDs.contains(where: { id.hasPrefix($0) }) { return true }
    if callDaemons.contains(where: { id.hasPrefix($0) }) { return true }
    return appNames.contains { path.contains("/\($0)/") }
}

func tidy(_ path: String) -> String { path.replacingOccurrences(of: NSHomeDirectory(), with: "~") }

/// Names a related process only when it is on the list (or is launchd), so no other app is named.
func related(_ pid: pid_t?) -> String {
    guard let pid else { return "unknown" }
    if pid == 1 { return "1 (launchd)" }
    let app = NSRunningApplication(processIdentifier: pid)
    let location = path(pid)
    guard isListed(bundleID: app?.bundleIdentifier ?? "", path: location) else { return "\(pid) (not listed)" }
    return "\(pid) (\(app?.bundleIdentifier ?? URL(fileURLWithPath: location).lastPathComponent))"
}

let version = ProcessInfo.processInfo.operatingSystemVersionString
print("macOS \(version); responsibility symbol: \(responsible == nil ? "missing" : "present")")

print("\nListed apps running (NSWorkspace):")
for app in NSWorkspace.shared.runningApplications {
    guard let id = app.bundleIdentifier, appBundleIDs.contains(where: { id.lowercased().hasPrefix($0) }) else { continue }
    guard app.activationPolicy == .regular else { continue }
    print("- \(id) pid \(app.processIdentifier)")
}

print("\nAudio process objects:")
var withheldWebKit = 0
var others = 0
for object in processObjects() {
    let pid = number(object, kAudioProcessPropertyPID, pid_t(0))
    let bundleID = string(object, kAudioProcessPropertyBundleID)
    let location = path(pid)
    let owner = responsible.map { $0(pid) }
    let isWebKit = bundleID.lowercased().hasPrefix("com.apple.webkit")
    if isWebKit {
        // A web view belongs to its host app; only hosts on the list are shown.
        let hostPath = owner.map(path) ?? ""
        let hostID = owner.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier } ?? ""
        if !isListed(bundleID: hostID, path: hostPath) {
            withheldWebKit += 1
            continue
        }
    } else if !isListed(bundleID: bundleID, path: location) {
        others += 1
        continue
    }
    let app = NSRunningApplication(processIdentifier: pid)
    let policy: String
    switch app?.activationPolicy {
    case .regular: policy = "regular"
    case .accessory: policy = "accessory"
    case .prohibited: policy = "prohibited"
    default: policy = "none"
    }
    let input = number(object, kAudioProcessPropertyIsRunningInput, UInt32(0))
    let output = number(object, kAudioProcessPropertyIsRunningOutput, UInt32(0))
    let running = number(object, kAudioProcessPropertyIsRunning, UInt32(0))
    print("- \(bundleID.isEmpty ? "(no bundle ID)" : bundleID) pid \(pid)")
    print("  running \(running), input \(input), output \(output); NSRunningApplication: \(policy), name \(app?.localizedName ?? "-")")
    print("  path \(tidy(location))")
    print("  parent \(related(parent(pid))); responsible \(related(owner))")
}
print("\nWebKit processes of apps not on the list (host withheld): \(withheldWebKit)")
print("Other audio processes not on the list: \(others)")
