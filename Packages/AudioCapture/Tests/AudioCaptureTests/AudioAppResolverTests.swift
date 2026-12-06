import AppCore
import Synchronization
import Testing

@testable import AudioCapture

/// A made-up Mac with the process shapes recorded in specs/research/1.2.4/e14-process-attribution.md.
private struct FixtureSystem {
    var applications: [RunningAppInfo] = []
    var paths: [Int32: String] = [:]
    var parents: [Int32: Int32] = [:]
    var responsible: [Int32: Int32] = [:]
    var hasResponsibleCall = true
    var processes: [AudioProcessInfo] = []

    static let webKit = "/System/Cryptexes/OS/System/Library/Frameworks/WebKit.framework/XPCServices/"
        + "com.apple.WebKit.GPU.xpc/Contents/MacOS/com.apple.WebKit.GPU"

    var inspection: ProcessInspection {
        let paths = paths
        let parents = parents
        let responsible = responsible
        var call: (@Sendable (Int32) -> Int32?)?
        if hasResponsibleCall { call = { responsible[$0] ?? $0 } }
        return ProcessInspection(
            applications: applications, executablePath: { paths[$0] }, parent: { parents[$0] }, responsible: call,
            bundleIDAtPath: { path in path == "/Applications/Closed.app" ? "com.example.closed" : nil })
    }

    mutating func app(_ pid: Int32, _ bundleID: String, _ name: String, _ bundle: String) {
        applications.append(RunningAppInfo(pid: pid, bundleID: bundleID, name: name, bundlePath: bundle, isRegular: true))
        paths[pid] = bundle + "/Contents/MacOS/" + name
        parents[pid] = 1
    }

    mutating func process(_ pid: Int32, _ bundleID: String, path: String? = nil, parent: Int32 = 1, playing: Bool = false) {
        processes.append(AudioProcessInfo(objectID: UInt32(pid) + 1_000, pid: pid, bundleID: bundleID, isPlaying: playing))
        if let path { paths[pid] = path }
        if parents[pid] == nil { parents[pid] = parent }
    }

    mutating func webView(_ pid: Int32, of host: Int32, named name: String) {
        process(pid, "com.apple.WebKit.GPU", path: Self.webKit)
        responsible[pid] = host
        applications.append(RunningAppInfo(pid: pid, bundleID: "com.apple.WebKit.GPU", name: name, isRegular: false))
    }

    static var typical: FixtureSystem {
        var mac = FixtureSystem()
        let chrome = "/Applications/Google Chrome.app"
        mac.app(10, "com.google.Chrome", "Google Chrome", chrome)
        mac.process(11, "com.google.Chrome.helper", path: chrome + "/Contents/Frameworks/Helpers/Helper.app/Contents/MacOS/Helper", parent: 10)
        mac.app(20, "com.hnc.Discord", "Discord", "/Applications/Discord.app")
        mac.process(
            21, "com.hnc.Discord.helper.Renderer",
            path: "/Applications/Discord.app/Contents/Frameworks/Discord Helper (Renderer).app/Contents/MacOS/Helper", parent: 20)
        mac.app(30, "us.zoom.xos", "Zoom", "/Applications/zoom.us.app")
        mac.process(30, "us.zoom.xos")
        mac.process(31, "us.zoom.caphost", path: "/Applications/zoom.us.app/Contents/Frameworks/caphost.app/Contents/MacOS/caphost", parent: 30)
        mac.webView(32, of: 30, named: "Zoom Graphics and Media")
        mac.app(40, "com.apple.Safari", "Safari", "/Applications/Safari.app")
        mac.webView(41, of: 40, named: "Safari Graphics and Media")
        mac.app(50, "com.apple.mail", "Mail", "/System/Applications/Mail.app")
        mac.webView(51, of: 50, named: "Mail Graphics and Media")
        mac.process(60, "com.apple.avconferenced", path: "/usr/libexec/avconferenced")
        mac.app(70, "com.apple.Terminal", "Terminal", "/System/Applications/Utilities/Terminal.app")
        mac.process(71, "com.apple.afplay", path: "/usr/bin/afplay", parent: 70)
        mac.responsible[71] = 70
        return mac
    }

    func owner(_ pid: Int32) -> String? {
        guard let process = processes.first(where: { $0.pid == pid }) else { return nil }
        return AudioAppResolver(inspection).appBundleID(for: process)
    }

    /// The pids whose audio a choice of these apps would capture.
    func captured(_ bundleIDs: String...) -> [Int32] {
        let objects = AudioAppResolver(inspection).processObjects(of: bundleIDs, among: processes)
        return objects.map { Int32($0 - 1_000) }
    }
}

@Suite struct AudioAppResolverTests {
    @Test func helpersBelongToTheOutermostApp() {
        let mac = FixtureSystem.typical
        #expect(mac.owner(11) == "com.google.Chrome")
        #expect(mac.owner(21) == "com.hnc.Discord")
        #expect(mac.owner(31) == "us.zoom.xos")
        #expect(mac.captured("us.zoom.xos") == [30, 31, 32])
        #expect(mac.captured("com.hnc.Discord") == [21])
    }

    @Test func safariHearsOnlyItsOwnWebContent() {
        let mac = FixtureSystem.typical
        #expect(mac.owner(41) == "com.apple.Safari")
        #expect(mac.owner(51) == "com.apple.mail")
        #expect(mac.captured("com.apple.Safari") == [41])
        // The target up to 1.2.3 was WebKit's own prefix: it now means Safari, not every web view.
        #expect(mac.captured("com.apple.WebKit") == [41])
        #expect(mac.captured("com.apple.WebKit.GPU").isEmpty)
    }

    @Test func withoutThePrivateCallTheHelperNameIsUsed() {
        var mac = FixtureSystem.typical
        mac.hasResponsibleCall = false
        #expect(mac.owner(41) == "com.apple.Safari")
        #expect(mac.owner(32) == "us.zoom.xos")
        #expect(mac.owner(11) == "com.google.Chrome")
        #expect(mac.captured("com.apple.Safari") == [41])
    }

    @Test func aNameThatFitsNoAppOrTwoStaysShared() {
        var mac = FixtureSystem.typical
        mac.hasResponsibleCall = false
        mac.webView(80, of: 80, named: "Grafik und Medien")
        mac.app(81, "com.example.one", "Notes", "/Applications/Notes.app")
        mac.app(82, "com.example.two", "Notes", "/Applications/Notes 2.app")
        mac.webView(83, of: 81, named: "Notes Graphics and Media")
        #expect(mac.owner(80) == nil)
        #expect(mac.owner(83) == nil)
    }

    @Test func aCommandLineToolIsNotItsTerminal() {
        let mac = FixtureSystem.typical
        #expect(mac.owner(71) == nil)
        #expect(mac.captured("com.apple.Terminal").isEmpty)
    }

    @Test func aHelperOutsideTheBundleFollowsItsParentOnlyForTheSameVendor() {
        var mac = FixtureSystem.typical
        mac.process(90, "com.google.Chrome.audio", path: "/Library/Support/chrome-audio", parent: 10)
        mac.process(91, "org.other.player", path: "/Library/Support/player", parent: 10)
        #expect(mac.owner(90) == "com.google.Chrome")
        #expect(mac.owner(91) == nil)
    }

    @Test func theLookalikeAndTheUnrelatedAreLeftOut() {
        var mac = FixtureSystem.typical
        mac.app(95, "us.zoom.xos.lookalike", "Other", "/Applications/Other.app")
        mac.process(95, "us.zoom.xos.lookalike")
        #expect(mac.captured("us.zoom.xos") == [30, 31, 32])
    }

    @Test func sharedCallDaemonsStayUnattributed() {
        let mac = FixtureSystem.typical
        #expect(mac.owner(60) == nil)
        #expect(mac.captured("com.apple.FaceTime").isEmpty)
    }

    @Test func bundleIDsCompareWithoutCase() {
        #expect(FixtureSystem.typical.captured("COM.GOOGLE.CHROME") == [11])
    }

    @Test func aClosedAppIsReadFromItsBundle() {
        var mac = FixtureSystem.typical
        mac.process(96, "com.example.closed.helper", path: "/Applications/Closed.app/Contents/MacOS/helper")
        #expect(mac.owner(96) == "com.example.closed")
    }

    @Test func aProcessThatCannotBeReadMatchesOnlyItsExactID() {
        var mac = FixtureSystem()
        mac.process(5, "us.zoom.xos")
        mac.process(6, "us.zoom.xos.helper")
        #expect(mac.captured("us.zoom.xos") == [5])
    }

    @Test func theDirectoryFoldsHelpersMarksPlayingAndLeavesEarmarkOut() {
        var mac = FixtureSystem.typical
        mac.app(99, "lk.example.earmark", "Earmark", "/Applications/Earmark.app")
        mac.process(99, "lk.example.earmark", playing: true)
        if let index = mac.processes.firstIndex(where: { $0.pid == 41 }) { mac.processes[index].isPlaying = true }
        let apps = AudioAppDirectory.apps(mac.inspection, processes: mac.processes, excluding: "lk.example.earmark")
        #expect(apps.map(\.name) == ["Safari", "Discord", "Google Chrome", "Mail", "Terminal", "Zoom"])
        #expect(apps.map(\.isPlaying) == [true, false, false, false, false, false])
        #expect(apps.allSatisfy { $0.isRunning })
    }

    @Test func theDirectoryLooksAgainWhenToldAndReportsOnlyChanges() async {
        let mac = Mutex(FixtureSystem.typical)
        let (signals, change) = AsyncStream.makeStream(of: Void.self)
        let directory = AudioAppDirectory(
            ownBundleID: "", changes: { signals }, inspect: { mac.withLock { $0.inspection } },
            processes: { mac.withLock { $0.processes } })
        var updates = directory.updates().makeAsyncIterator()
        #expect(await updates.next()?.contains { $0.isPlaying } == false)
        change.yield()  // nothing is different, so nothing is reported
        mac.withLock { system in
            if let index = system.processes.firstIndex(where: { $0.pid == 41 }) { system.processes[index].isPlaying = true }
        }
        change.yield()
        #expect(await updates.next()?.first?.isPlaying == true)
        #expect(directory.appBundleID(forProcess: 41, bundleID: "com.apple.WebKit.GPU") == "com.apple.Safari")
    }
}

@Suite struct ComputerAudioTargetTests {
    private let zoom = CapturedApp(bundleID: "us.zoom.xos", name: "Zoom")
    private let chrome = CapturedApp(bundleID: "com.google.Chrome", name: "Google Chrome")

    @Test func aChoiceBecomesExactlyThatTarget() throws {
        #expect(try SystemAudioTarget(.allApps) == .system)
        #expect(try SystemAudioTarget(.allExcept([])) == .system)
        #expect(try SystemAudioTarget(.chosen([zoom])) == .app(bundleID: "us.zoom.xos"))
        #expect(try SystemAudioTarget(.chosen([zoom, chrome])) == .apps(bundleIDs: ["us.zoom.xos", "com.google.Chrome"]))
    }

    @Test func whatCannotBeCapturedExactlyIsRefused() {
        #expect(throws: AppError.self) { try SystemAudioTarget(.chosen([])) }
        #expect(throws: AppError.self) { try SystemAudioTarget(.allExcept([zoom])) }
    }

    @Test func severalAppsShareOneLaneAndNeverFallBack() {
        let target = SystemAudioTarget.apps(bundleIDs: ["us.zoom.xos", "com.google.Chrome"])
        #expect(SystemAudioSource.defaultBackends(for: target).map(\.name) == ["processTap"])
    }
}
