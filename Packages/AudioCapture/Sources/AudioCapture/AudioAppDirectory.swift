import AppCore
import AppKit
import CoreAudio
import Darwin
import Foundation

/// The running system as the resolver sees it. Reading needs no permission and creates no tap.
enum SystemProcesses {
    private typealias ResponsibleFunction = @convention(c) (pid_t) -> pid_t

    /// `responsibility_get_pid_responsible_for_pid` is private (ADR-010), so it is looked up at run time and
    /// never linked; without it only web content of other apps goes unattributed.
    private static let responsibleFunction: ResponsibleFunction? = {
        let anyImage = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
        guard let symbol = dlsym(anyImage, "responsibility_get_pid_responsible_for_pid") else {
            AppLog.logger("audioApps").notice("The responsible-process call is unavailable")
            return nil
        }
        return unsafeBitCast(symbol, to: ResponsibleFunction.self)
    }()

    static func executablePath(_ pid: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = Int(proc_pidpath(pid, &buffer, UInt32(buffer.count)))
        return length > 0 ? String(decoding: buffer.prefix(length), as: UTF8.self) : nil
    }

    static func parent(_ pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? Int32(info.pbi_ppid) : nil
    }

    static func applications() -> [RunningAppInfo] {
        NSWorkspace.shared.runningApplications.map {
            RunningAppInfo(
                pid: $0.processIdentifier, bundleID: $0.bundleIdentifier ?? "", name: $0.localizedName ?? "",
                bundlePath: $0.bundleURL?.path, isRegular: $0.activationPolicy == .regular)
        }
    }

    static func inspection() -> ProcessInspection {
        var responsible: (@Sendable (Int32) -> Int32?)?
        if responsibleFunction != nil { responsible = { responsibleFunction?($0) } }
        return ProcessInspection(
            applications: applications(), executablePath: { executablePath($0) }, parent: { parent($0) },
            responsible: responsible, bundleIDAtPath: { Bundle(path: $0)?.bundleIdentifier })
    }

    static func audioProcesses() -> [AudioProcessInfo] {
        HAL.audioProcesses().map {
            let output = HAL.get($0.objectID, kAudioProcessPropertyIsRunningOutput, default: UInt32(0)) ?? 0
            return AudioProcessInfo(objectID: $0.objectID, pid: $0.pid, bundleID: $0.bundleID, isPlaying: output != 0)
        }
    }

    /// The process objects that belong to the chosen apps right now.
    static func processObjects(of appBundleIDs: [String]) -> [AudioObjectID] {
        AudioAppResolver(inspection()).processObjects(of: appBundleIDs, among: audioProcesses())
    }
}

/// The apps a user can choose to hear (SCR-022). Earmark itself is never listed.
public struct AudioAppDirectory: AudioAppListing, AudioProcessAttributing {
    private let ownBundleID: String
    private let changes: @Sendable () -> AsyncStream<Void>
    private let inspect: @Sendable () -> ProcessInspection
    private let processes: @Sendable () -> [AudioProcessInfo]

    public init(ownBundleID: String = Bundle.main.bundleIdentifier ?? "") {
        self.init(
            ownBundleID: ownBundleID, changes: { AudioProcessObserver.changes() }, inspect: { SystemProcesses.inspection() },
            processes: { SystemProcesses.audioProcesses() })
    }

    init(
        ownBundleID: String, changes: @escaping @Sendable () -> AsyncStream<Void>, inspect: @escaping @Sendable () -> ProcessInspection,
        processes: @escaping @Sendable () -> [AudioProcessInfo]
    ) {
        self.ownBundleID = ownBundleID
        self.changes = changes
        self.inspect = inspect
        self.processes = processes
    }

    public func appBundleID(forProcess pid: Int32, bundleID: String) -> String? {
        AudioAppResolver(inspect()).appBundleID(for: AudioProcessInfo(objectID: 0, pid: pid, bundleID: bundleID))
    }

    public func apps() async -> [AudioApp] {
        Self.apps(inspect(), processes: processes(), excluding: ownBundleID)
    }

    /// Listens while someone is watching and reports only real changes.
    public func updates() -> AsyncStream<[AudioApp]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [AudioApp].self, bufferingPolicy: .bufferingNewest(1))
        // Subscribed before the first look, so a change in between is not missed.
        let signals = changes()
        let task = Task {
            var last = await apps()
            continuation.yield(last)
            for await _ in signals {
                let next = await apps()
                if next != last {
                    last = next
                    continuation.yield(next)
                }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    /// Running ordinary apps, plus apps that own an audio process, helpers folded in; unattributed processes are left
    /// out. Apps playing now come first, then by name.
    static func apps(_ inspection: ProcessInspection, processes: [AudioProcessInfo], excluding own: String) -> [AudioApp] {
        let resolver = AudioAppResolver(inspection)
        var found: [String: AudioApp] = [:]
        for app in inspection.applications where app.isRegular && !app.bundleID.isEmpty {
            found[app.bundleID] = AudioApp(
                bundleID: app.bundleID, name: app.name, bundleURL: app.bundlePath.map { URL(fileURLWithPath: $0) },
                isRunning: true, isPlaying: false)
        }
        for process in processes {
            guard let id = resolver.appBundleID(for: process) else { continue }
            if found[id] == nil {
                // Only an app that can be named is offered (a menu-bar app, say), not a bare daemon.
                guard let app = inspection.applications.first(where: { $0.bundleID == id }) else { continue }
                found[id] = AudioApp(
                    bundleID: id, name: app.name, bundleURL: app.bundlePath.map { URL(fileURLWithPath: $0) },
                    isRunning: true, isPlaying: false)
            }
            if process.isPlaying { found[id]?.isPlaying = true }
        }
        found = found.filter { AudioAppResolver.canonical($0.key) != AudioAppResolver.canonical(own) }
        return found.values.sorted { first, second in
            if first.isPlaying != second.isPlaying { return first.isPlaying }
            let order = first.name.localizedCaseInsensitiveCompare(second.name)
            if order != .orderedSame { return order == .orderedAscending }
            return first.bundleID < second.bundleID
        }
    }
}
