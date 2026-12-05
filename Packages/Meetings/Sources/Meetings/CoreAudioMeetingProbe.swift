import AppCore
import AppKit
import CoreAudio
import Darwin
import Foundation
import os

/// Which running apps and audio processes belong to each meeting app. Matching is by bundle-ID **prefix** so helper
/// processes (Teams `...teams2.helper`, Zoom helpers) count; the research could only confirm Zoom's main ID.
public struct MeetingAppSignature: Sendable, Equatable {
    public var app: MeetingApp
    public var bundleIDPrefixes: [String]
    /// Executable names that also show the app is running (new Teams runs as `MSTeams`; its helpers as `MSTeams ...`).
    public var executableNames: [String]
    /// Process names that exist only while a call is in progress (Zoom `CptHost`). Unverified against a live call.
    public var callHelperNames: [String]
    public init(app: MeetingApp, bundleIDPrefixes: [String], executableNames: [String] = [], callHelperNames: [String] = []) {
        self.app = app
        self.bundleIDPrefixes = bundleIDPrefixes
        self.executableNames = executableNames
        self.callHelperNames = callHelperNames
    }

    /// Zoom: `us.zoom.xos`. Teams: new client `com.microsoft.teams2`, classic `com.microsoft.teams`. Capture-only Zoom
    /// helpers (`us.zoom.CptHost`, `us.zoom.caphost`) never carry call audio so including them is harmless.
    public static let defaults: [MeetingAppSignature] = [
        MeetingAppSignature(
            app: .zoom, bundleIDPrefixes: ["us.zoom."], executableNames: ["zoom.us"], callHelperNames: ["CptHost", "caphost"]),
        MeetingAppSignature(
            app: .teams, bundleIDPrefixes: ["com.microsoft.teams"], executableNames: ["MSTeams", "Microsoft Teams"]),
        // Discord is Electron: its audio runs in `com.hnc.Discord.helper*` processes. Canary and PTB share the family ID.
        MeetingAppSignature(app: .discord, bundleIDPrefixes: ["com.hnc.Discord"], executableNames: ["Discord"]),
    ]

    public func matches(_ bundleID: String) -> Bool {
        let lower = bundleID.lowercased()
        return bundleIDPrefixes.contains { lower.hasPrefix($0.lowercased()) }
    }

    /// Whether an audio process counts for this signature. System web content (`com.apple.WebKit.*`) is shared by every
    /// app, so it counts only for the app it is attributed to; without attribution it counts for none.
    func owns(processBundleID: String, pid: Int32, attribution: any AudioProcessAttributing) -> Bool {
        guard Self.isSharedWebContent(processBundleID) else { return matches(processBundleID) }
        guard let app = attribution.appBundleID(forProcess: pid, bundleID: processBundleID) else { return false }
        return matches(app)
    }

    static func isSharedWebContent(_ bundleID: String) -> Bool { bundleID.lowercased().hasPrefix("com.apple.webkit") }

    /// Executable names match exactly or as a prefix followed by a space (helper processes are named `MSTeams Helper ...`).
    public func matchesExecutable(_ name: String) -> Bool {
        executableNames.contains { name == $0 || name.hasPrefix($0 + " ") }
    }
}

/// Attributes nothing: used when the app injects no attribution, so shared web content counts for no app.
public struct NoProcessAttribution: AudioProcessAttributing {
    public init() {}
    public func appBundleID(forProcess pid: Int32, bundleID: String) -> String? { nil }
}

/// Real probe: `NSWorkspace` running applications plus Core Audio per-process `IsRunningInput/Output` and the default
/// input device's `IsRunningSomewhere`. No Accessibility, no polling: launch/quit notifications and Core Audio property
/// listeners signal changes. Listening and reading need no TCC permission (research §4).
public final class CoreAudioMeetingProbe: MeetingProbe {
    private let signatures: [MeetingAppSignature]
    private let browsers: [BrowserSignature]
    private let context: any MeetingContextChecking
    private let attribution: any AudioProcessAttributing
    private let hub: AudioListenerHub

    public init(
        signatures: [MeetingAppSignature] = MeetingAppSignature.defaults, browsers: [BrowserSignature] = BrowserSignature.defaults,
        context: any MeetingContextChecking = NoMeetingContext(), attribution: any AudioProcessAttributing = NoProcessAttribution()
    ) {
        self.attribution = attribution
        self.signatures = signatures
        self.browsers = browsers
        self.context = context
        self.hub = AudioListenerHub()
    }

    public var canReadTitles: Bool { context.canReadTitles }

    /// The browser that has the microphone open right now (the likely carrier of a call), for choosing what to capture when
    /// the user did not pick one. Prefers a browser Earmark detects automatically.
    public static func browserUsingMicrophone(
        browsers: [BrowserSignature] = BrowserSignature.defaults, attribution: any AudioProcessAttributing = NoProcessAttribution()
    ) -> BrowserSignature? {
        let active = browsers.filter { browser in
            let signature = MeetingAppSignature(app: .browser, bundleIDPrefixes: browser.bundleIDPrefixes, executableNames: browser.executableNames)
            return snapshot(signature, attribution: attribution).micInput
        }
        return active.first(where: \.detectsAutomatically) ?? active.first
    }

    /// Every browser's state. Window titles are read only for a browser that has the microphone open, so an idle browser
    /// costs nothing.
    public func browserReadings() async -> [BrowserReading] {
        var readings: [BrowserReading] = []
        for browser in browsers {
            let signature = MeetingAppSignature(app: .browser, bundleIDPrefixes: browser.bundleIDPrefixes, executableNames: browser.executableNames)
            let activity = Self.snapshot(signature, attribution: attribution)
            guard activity.isAppRunning else { continue }
            var meetOpen = false
            if activity.micInput, context.canReadTitles {
                let titles = await context.windowTitles(bundleIDPrefixes: browser.bundleIDPrefixes)
                meetOpen = titles.contains(where: MeetTitle.isMeetCall)
            }
            readings.append(
                BrowserReading(
                    browser: browser, isRunning: true, micInput: activity.micInput, audioOutput: activity.audioOutput,
                    deviceMicInUse: activity.deviceMicInUse, meetWindowOpen: meetOpen))
        }
        return readings
    }

    public func activity(for app: MeetingApp) async -> AppAudioActivity {
        if app == .browser { return .inactive }  // never detected on its own
        if app == .meet {
            // Meet is a browser tab: only a browser that has the microphone open AND a Meet window counts.
            let readings = await browserReadings().filter { $0.browser.detectsAutomatically }
            if let call = readings.first(where: { $0.micInput && $0.meetWindowOpen }) {
                return AppAudioActivity(isAppRunning: true, micInput: true, audioOutput: call.audioOutput, deviceMicInUse: call.deviceMicInUse)
            }
            return readings.isEmpty ? .inactive : AppAudioActivity(isAppRunning: true)
        }
        guard let signature = signatures.first(where: { $0.app == app }) else { return .inactive }
        return Self.snapshot(signature, attribution: attribution)
    }

    public func changes() -> AsyncStream<Void> { hub.changes() }

    public func activeAudioProcesses() async -> [AudioProcessActivity] {
        CoreAudioReads.processObjects().compactMap { process in
            guard let bundle = CoreAudioReads.string(process, selector: kAudioProcessPropertyBundleID) else { return nil }
            let input = CoreAudioReads.uint32(process, selector: kAudioProcessPropertyIsRunningInput) == 1
            let output = CoreAudioReads.uint32(process, selector: kAudioProcessPropertyIsRunningOutput) == 1
            return input || output ? AudioProcessActivity(bundleID: bundle, input: input, output: output) : nil
        }
    }

    // MARK: Reading

    static func snapshot(_ signature: MeetingAppSignature, attribution: any AudioProcessAttributing) -> AppAudioActivity {
        var running = NSWorkspace.shared.runningApplications.contains { app in
            if let id = app.bundleIdentifier, !MeetingAppSignature.isSharedWebContent(id), signature.matches(id) { return true }
            return app.executableURL.map { signature.matchesExecutable($0.lastPathComponent) } ?? false
        }
        var input = false
        var output = false
        var sawAudioProcess = false
        for process in CoreAudioReads.processObjects() {
            guard let bundle = CoreAudioReads.string(process, selector: kAudioProcessPropertyBundleID) else { continue }
            let pid = Int32(bitPattern: CoreAudioReads.uint32(process, selector: kAudioProcessPropertyPID) ?? 0)
            guard signature.owns(processBundleID: bundle, pid: pid, attribution: attribution) else { continue }
            sawAudioProcess = true
            if CoreAudioReads.uint32(process, selector: kAudioProcessPropertyIsRunningInput) == 1 { input = true }
            if CoreAudioReads.uint32(process, selector: kAudioProcessPropertyIsRunningOutput) == 1 { output = true }
        }
        // An audio process owned by the app proves it is running even when NSWorkspace does not list a helper.
        if sawAudioProcess { running = true }
        guard running else { return .inactive }
        let helper = !signature.callHelperNames.isEmpty && ProcessNames.anyRunning(signature.callHelperNames)
        return AppAudioActivity(
            isAppRunning: true, micInput: input, audioOutput: output, deviceMicInUse: CoreAudioReads.defaultInputRunning(),
            helperPresent: helper)
    }
}

/// Running-process lookup by name through libproc (no permission needed for the user's own processes).
enum ProcessNames {
    static func anyRunning(
        _ names: [String], pids: () -> [pid_t] = ProcessNames.systemPIDs, nameOf: (pid_t) -> String? = ProcessNames.systemName
    ) -> Bool {
        for pid in pids() where pid > 0 {
            if let name = nameOf(pid), names.contains(name) { return true }
        }
        return false
    }

    /// `proc_listallpids` returns the NUMBER of pids written, not bytes (unlike `proc_listpids`); treating it as bytes
    /// scanned only the first quarter of the table and missed recently spawned helpers such as Zoom's `CptHost`.
    static func systemPIDs() -> [pid_t] {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 64)
        let written = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard written > 0 else { return [] }
        return Array(pids.prefix(Int(written)))
    }

    static func systemName(_ pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 256)
        let length = Int(proc_name(pid, &buffer, UInt32(buffer.count)))
        return length > 0 ? String(decoding: buffer.prefix(length), as: UTF8.self) : nil
    }
}

enum CoreAudioReads {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress
    {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func processObjects() -> [AudioObjectID] {
        var addr = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func uint32(_ object: AudioObjectID, selector: AudioObjectPropertySelector) -> UInt32? {
        var addr = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    static func string(_ object: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func defaultInputDevice() -> AudioObjectID? {
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &device) == noErr, device != kAudioObjectUnknown else { return nil }
        return device
    }

    static func defaultInputRunning() -> Bool {
        guard let device = defaultInputDevice() else { return false }
        return uint32(device, selector: kAudioDevicePropertyDeviceIsRunningSomewhere) == 1
    }
}

/// Owns the Core Audio property listeners and workspace observers. Listeners are re-attached to per-process objects
/// whenever the process list changes. Everything is torn down when the last `changes()` stream terminates.
final class AudioListenerHub: @unchecked Sendable {
    private struct Registration {
        let object: AudioObjectID
        var address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }

    private let queue = DispatchQueue(label: "lk.dumindu.earmark.meetings.probe")
    private let lock = OSAllocatedUnfairLock()
    private var continuations: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var registrations: [Registration] = []
    private var processRegistrations: [AudioObjectID: [Registration]] = [:]
    private var inputDeviceRegistration: Registration?
    private var observers: [any NSObjectProtocol] = []

    func changes() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            let first = lock.withLock { () -> Bool in
                continuations[id] = continuation
                return continuations.count == 1
            }
            continuation.onTermination = { [weak self] _ in self?.remove(id) }
            if first { queue.async { self.attach() } }
        }
    }

    private func remove(_ id: UUID) {
        let last = lock.withLock { () -> Bool in
            continuations.removeValue(forKey: id)
            return continuations.isEmpty
        }
        if last { queue.async { self.detach() } }
    }

    private func notify() {
        let targets = lock.withLock { Array(continuations.values) }
        for target in targets { target.yield(()) }
    }

    // Must run on `queue`.
    private func attach() {
        let relist = makeBlock { [weak self] in
            self?.syncProcessListeners()
            self?.syncInputDeviceListener()
            self?.notify()
        }
        add(CoreAudioReads.system, CoreAudioReads.address(kAudioHardwarePropertyProcessObjectList), relist, into: &registrations)
        let defaultInput = makeBlock { [weak self] in
            self?.syncInputDeviceListener()
            self?.notify()
        }
        add(CoreAudioReads.system, CoreAudioReads.address(kAudioHardwarePropertyDefaultInputDevice), defaultInput, into: &registrations)
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in self?.notify() })
        }
        syncProcessListeners()
        syncInputDeviceListener()
        notify()
    }

    private func detach() {
        for r in registrations { remove(r) }
        registrations = []
        for list in processRegistrations.values { for r in list { remove(r) } }
        processRegistrations = [:]
        if let r = inputDeviceRegistration { remove(r) }
        inputDeviceRegistration = nil
        for o in observers { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        observers = []
    }

    private func syncProcessListeners() {
        let current = Set(CoreAudioReads.processObjects())
        for (object, list) in processRegistrations where !current.contains(object) {
            for r in list { remove(r) }
            processRegistrations[object] = nil
        }
        for object in current where processRegistrations[object] == nil {
            var list: [Registration] = []
            for selector in [kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput] {
                add(object, CoreAudioReads.address(selector), makeBlock { [weak self] in self?.notify() }, into: &list)
            }
            processRegistrations[object] = list
        }
    }

    private func syncInputDeviceListener() {
        if let r = inputDeviceRegistration { remove(r) }
        inputDeviceRegistration = nil
        guard let device = CoreAudioReads.defaultInputDevice() else { return }
        var list: [Registration] = []
        add(
            device, CoreAudioReads.address(kAudioDevicePropertyDeviceIsRunningSomewhere), makeBlock { [weak self] in self?.notify() },
            into: &list)
        inputDeviceRegistration = list.first
    }

    private func makeBlock(_ body: @escaping @Sendable () -> Void) -> AudioObjectPropertyListenerBlock {
        { _, _ in body() }
    }

    private func add(
        _ object: AudioObjectID, _ address: AudioObjectPropertyAddress, _ block: @escaping AudioObjectPropertyListenerBlock,
        into list: inout [Registration]
    ) {
        var addr = address
        if AudioObjectAddPropertyListenerBlock(object, &addr, queue, block) == noErr {
            list.append(Registration(object: object, address: address, block: block))
        }
    }

    private func remove(_ registration: Registration) {
        var addr = registration.address
        AudioObjectRemovePropertyListenerBlock(registration.object, &addr, queue, registration.block)
    }
}
