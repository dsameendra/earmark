import AppCore
import Testing

@testable import Meetings

private struct FixedAttribution: AudioProcessAttributing {
    var owners: [Int32: String]
    func appBundleID(forProcess pid: Int32, bundleID: String) -> String? { owners[pid] }
}

@Suite struct ProcessAttributionTests {
    private func signature(_ name: String) throws -> MeetingAppSignature {
        let browser = try #require(BrowserSignature.defaults.first { $0.name == name })
        return MeetingAppSignature(app: .browser, bundleIDPrefixes: browser.bundleIDPrefixes)
    }

    @Test("Safari counts its own web content and no other app's")
    func safariWebContent() throws {
        let safari = try signature("Safari")
        let attribution = FixedAttribution(owners: [1: "com.apple.Safari", 2: "com.apple.mail"])
        #expect(safari.owns(processBundleID: "com.apple.WebKit.GPU", pid: 1, attribution: attribution))
        #expect(!safari.owns(processBundleID: "com.apple.WebKit.GPU", pid: 2, attribution: attribution))
        #expect(!safari.owns(processBundleID: "com.apple.WebKit.GPU", pid: 3, attribution: attribution))
        #expect(!safari.owns(processBundleID: "com.apple.WebKit.GPU", pid: 1, attribution: NoProcessAttribution()))
        #expect(safari.owns(processBundleID: "com.apple.Safari", pid: 3, attribution: NoProcessAttribution()))
    }

    @Test("an app's web view counts for that app, and helpers still match by name")
    func hostedWebViews() throws {
        let zoom = try #require(MeetingAppSignature.defaults.first { $0.app == .zoom })
        let attribution = FixedAttribution(owners: [4: "us.zoom.xos"])
        #expect(zoom.owns(processBundleID: "com.apple.WebKit.GPU", pid: 4, attribution: attribution))
        #expect(zoom.owns(processBundleID: "us.zoom.caphost", pid: 5, attribution: attribution))
    }

    @Test("the Safari capture target is the app, not WebKit")
    func safariTarget() {
        #expect(BrowserSignature.defaults.first { $0.name == "Safari" }?.captureBundleID == "com.apple.Safari")
    }
}
