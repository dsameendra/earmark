#if DEBUG
    import AppCore
    import AppCoreTesting
    import FeatureSupport
    import Foundation

    /// Scripted apps and capture states for `-UseMocks`, so the picker and every state can be shown without an app
    /// playing, a tap or a prompt.
    ///
    /// - `-EarmarkTestCaptureState waiting|quiet|reconnecting|permission|interrupted` for a running Live session or the
    ///   scripted meeting.
    @MainActor
    enum MockSources {
        static let zoom = CapturedApp(bundleID: "us.zoom.xos", name: "Zoom")

        static var apps: [AudioApp] {
            [
                AudioApp(bundleID: zoom.bundleID, name: zoom.name, isRunning: true, isPlaying: true),
                AudioApp(bundleID: "com.google.Chrome", name: "Google Chrome", isRunning: true, isPlaying: true),
                AudioApp(bundleID: "com.hnc.Discord", name: "Discord", isRunning: true, isPlaying: false),
                AudioApp(bundleID: "com.apple.Safari", name: "Safari", isRunning: true, isPlaying: false),
            ]
        }

        static var health: AudioSourceHealth? {
            switch UITestConfiguration.value("-EarmarkTestCaptureState") {
            case "waiting": .waitingForApp
            case "quiet": .quiet
            case "reconnecting": .reconnecting
            case "permission": .permissionSuspected
            case "interrupted": .interrupted
            default: nil
            }
        }

        static func apply(to services: inout AppServices) {
            services.audioApps = MockAudioAppListing(apps: apps)
            services.captureFeatures = .releaseDefaults
            if health != nil { services.liveExtras = MockCaptureExtras(health: health) }
        }
    }

    /// Only what the capture states need; the rest is inert.
    struct MockCaptureExtras: LiveSessionExtras {
        let health: AudioSourceHealth?
        func setPaused(_ paused: Bool) async {}
        func levels() -> AsyncStream<Float> { AsyncStream { $0.finish() } }
        func notices() -> AsyncStream<LiveNotice> { AsyncStream { $0.finish() } }
        func setOverlayEnabled(_ enabled: Bool) async {}
        func isOverlayEnabled() async -> Bool { false }
        func presets() async -> [CaptionPreset] { [] }
        func activePreset() async -> CaptionPreset { CaptionPreset(name: "Subtle") }
        func setActivePreset(_ id: PresetID) async {}
        func commit(_ preset: CaptionPreset) async -> CaptionPreset { preset }
        func captureStatus() -> AsyncStream<LiveCaptureStatus> {
            let health = health
            return AsyncStream { $0.yield(LiveCaptureStatus(health: health)) }
        }
    }
#endif
