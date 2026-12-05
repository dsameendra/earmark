import AppCore
import Foundation

// Maps audio processes to the app a user would name (plan 4.2, spike E14). Pure: everything it knows about the system
// comes in through `ProcessInspection`, so every rule is tested with fixtures.

/// One Core Audio process object.
public struct AudioProcessInfo: Sendable, Hashable {
    public var objectID: UInt32
    public var pid: Int32
    /// The process's own bundle ID, often a helper's. Empty when it has none.
    public var bundleID: String
    public var isPlaying: Bool
    public init(objectID: UInt32, pid: Int32, bundleID: String, isPlaying: Bool = false) {
        self.objectID = objectID
        self.pid = pid
        self.bundleID = bundleID
        self.isPlaying = isPlaying
    }
}

/// A process macOS knows as an application (including helpers with a name).
public struct RunningAppInfo: Sendable, Hashable {
    public var pid: Int32
    public var bundleID: String
    public var name: String
    public var bundlePath: String?
    /// An ordinary app with a Dock icon: the kind a user would name.
    public var isRegular: Bool
    public init(pid: Int32, bundleID: String, name: String, bundlePath: String? = nil, isRegular: Bool) {
        self.pid = pid
        self.bundleID = bundleID
        self.name = name
        self.bundlePath = bundlePath
        self.isRegular = isRegular
    }
}

/// What the resolver may ask about the running system.
public struct ProcessInspection: Sendable {
    public var applications: [RunningAppInfo]
    public var executablePath: @Sendable (Int32) -> String?
    public var parent: @Sendable (Int32) -> Int32?
    /// The process macOS holds responsible for `pid`; nil when the private call is unavailable.
    public var responsible: (@Sendable (Int32) -> Int32?)?
    /// The bundle ID of the app at a path, for apps that are not running themselves.
    public var bundleIDAtPath: @Sendable (String) -> String?

    public init(
        applications: [RunningAppInfo], executablePath: @escaping @Sendable (Int32) -> String?,
        parent: @escaping @Sendable (Int32) -> Int32?, responsible: (@Sendable (Int32) -> Int32?)?,
        bundleIDAtPath: @escaping @Sendable (String) -> String?
    ) {
        self.applications = applications
        self.executablePath = executablePath
        self.parent = parent
        self.responsible = responsible
        self.bundleIDAtPath = bundleIDAtPath
    }
}

public struct AudioAppResolver: Sendable {
    private let inspection: ProcessInspection
    private let applicationsByPID: [Int32: RunningAppInfo]

    public init(_ inspection: ProcessInspection) {
        self.inspection = inspection
        applicationsByPID = Dictionary(inspection.applications.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The bundle ID of the app `process` belongs to, or nil when it cannot be told (shown as shared, or hidden). Never a
    /// guess from the process's bundle-ID prefix alone: other apps' web content shares Safari's.
    public func appBundleID(for process: AudioProcessInfo) -> String? {
        // 1. The process is itself an ordinary app.
        if let id = regularApp(process.pid) { return id }
        // 2. The outermost `.app` containing the executable (helpers of Chromium, Electron, Zoom and the like).
        let path = inspection.executablePath(process.pid)
        if let path, let appPath = Self.outermostApp(in: path), let id = bundleID(ofAppAt: appPath) { return id }
        // 3. A parent app that the path or the vendor part of the bundle ID agrees with.
        if let id = parentApp(of: process, path: path) { return id }
        // 4 and 5. XPC services belong to no bundle and have no useful parent.
        guard let path, path.contains(".xpc/") else { return nil }
        if let responsible = inspection.responsible?(process.pid), responsible > 0, responsible != process.pid {
            return app(owning: responsible)
        }
        return appNamed(byHelper: process)
    }

    /// The process objects of the chosen apps, in the order given. A process nothing can attribute counts only when its
    /// own bundle ID is exactly a chosen one.
    public func processObjects(of appBundleIDs: [String], among processes: [AudioProcessInfo]) -> [UInt32] {
        let wanted = Set(appBundleIDs.map { Self.canonical($0) })
        return processes.filter { wanted.contains(owner(of: $0)) }.map(\.objectID)
    }

    /// The attributed app, else the process's own ID, lower-cased.
    private func owner(of process: AudioProcessInfo) -> String {
        if let id = appBundleID(for: process) { return Self.canonical(id) }
        // Shared system web content is never a match by its own ID.
        if process.bundleID.lowercased().hasPrefix("com.apple.webkit") { return "" }
        return process.bundleID.lowercased()
    }

    /// Bundle IDs compare without case. Up to 1.2.3 the Safari target was written as WebKit's own prefix.
    public static func canonical(_ bundleID: String) -> String {
        let lower = bundleID.lowercased()
        return lower == "com.apple.webkit" ? "com.apple.safari" : lower
    }

    static func outermostApp(in path: String) -> String? {
        var prefix: [Substring] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: false) {
            prefix.append(component)
            if component.hasSuffix(".app") { return prefix.joined(separator: "/") }
        }
        return nil
    }

    private func regularApp(_ pid: Int32) -> String? {
        guard let app = applicationsByPID[pid], app.isRegular, !app.bundleID.isEmpty else { return nil }
        return app.bundleID
    }

    private func bundleID(ofAppAt path: String) -> String? {
        let running = inspection.applications.first { $0.bundlePath == path && !$0.bundleID.isEmpty }
        return running?.bundleID ?? inspection.bundleIDAtPath(path)
    }

    private func app(owning pid: Int32) -> String? {
        if let id = regularApp(pid) { return id }
        guard let path = inspection.executablePath(pid), let appPath = Self.outermostApp(in: path) else { return nil }
        return bundleID(ofAppAt: appPath)
    }

    /// A command-line player started from a terminal must not become the terminal, so an ancestor counts only when the
    /// executable is inside its bundle or both bundle IDs share a vendor (Apple's own prefix proves nothing).
    private func parentApp(of process: AudioProcessInfo, path: String?) -> String? {
        var pid = process.pid
        for _ in 0..<8 {
            guard let next = inspection.parent(pid), next > 1, next != pid else { return nil }
            pid = next
            guard let app = applicationsByPID[pid], app.isRegular, !app.bundleID.isEmpty else { continue }
            if let path, let bundle = app.bundlePath, path.hasPrefix(bundle + "/") { return app.bundleID }
            if let vendor = Self.vendor(process.bundleID), vendor == Self.vendor(app.bundleID) { return app.bundleID }
            return nil
        }
        return nil
    }

    private static func vendor(_ bundleID: String) -> String? {
        let parts = bundleID.lowercased().split(separator: ".")
        guard parts.count >= 3 else { return nil }
        let vendor = "\(parts[0]).\(parts[1])"
        return vendor == "com.apple" ? nil : vendor
    }

    /// Fallback without the private call: a web view's helper is named "<App> Graphics and Media" or similar. The name is
    /// localized, so it counts only when exactly one ordinary app's name begins it.
    private func appNamed(byHelper process: AudioProcessInfo) -> String? {
        guard process.bundleID.lowercased().hasPrefix("com.apple.webkit"), let helper = applicationsByPID[process.pid] else {
            return nil
        }
        let owners = inspection.applications.filter { $0.isRegular && helper.name.hasPrefix($0.name + " ") }
        return owners.count == 1 ? owners[0].bundleID : nil
    }
}
