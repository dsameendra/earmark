import AppCore
import FeatureSupport
import Foundation
import Testing

@testable import FeatureLive
@testable import FeatureMenuBar

@MainActor @Suite struct LiveSourceSelectionTests {
    private let zoom = CapturedApp(bundleID: "us.zoom.xos", name: "Zoom")

    private func store(_ raw: String, selection: LiveSourceSelection? = nil) async -> InMemorySettingsStore {
        let settings = InMemorySettingsStore()
        await settings.set(raw, for: SettingsKey.liveSource)
        if let selection { await settings.set(selection, for: SettingsKey.liveSourceSelection) }
        return settings
    }

    @Test func theThreeOldChoicesCaptureWhatTheyDid() async {
        let expected: [(String, CaptureSource)] = [
            ("mic", .mic(deviceUID: "usb")), ("system", .system), ("micAndSystem", .micAndSystem(deviceUID: "usb", lanes: true)),
        ]
        for (raw, source) in expected {
            let stored = await LiveSourceSelection.stored(in: await store(raw))
            #expect(stored?.captureSource(deviceUID: "usb") == source)
            #expect(stored?.legacyValue == raw)
            #expect(stored.flatMap(LiveSourceChoice.init(selection:))?.rawValue == raw)
        }
    }

    @Test func anOldValueWinsOverALeftOverSelection() async {
        let left = LiveSourceSelection(microphone: false, computerAudio: .chosen([zoom]))
        let settings = await store("mic", selection: left)
        #expect(await LiveSourceSelection.stored(in: settings) == .microphoneOnly)
    }

    @Test func aPerAppChoiceIsStoredBesideTheOldKey() async {
        let settings = InMemorySettingsStore()
        let choice = LiveSourceSelection(microphone: true, computerAudio: .chosen([zoom]))
        await choice.save(to: settings)
        #expect(await settings.value(for: SettingsKey.liveSource, as: String.self) == "apps")
        #expect(await LiveSourceSelection.stored(in: settings) == choice)
        #expect(choice.captureSource(deviceUID: nil) == .computer(.chosen([zoom]), microphone: MicrophoneChoice()))
        #expect(LiveSourceChoice(selection: choice) == nil)
    }

    @Test func nothingUnreadableOrUnusableEverWidens() async {
        let nothing = LiveSourceSelection(microphone: false, computerAudio: nil)
        let noApps = LiveSourceSelection(microphone: true, computerAudio: .chosen([]))
        #expect(await LiveSourceSelection.stored(in: InMemorySettingsStore()) == nil)
        #expect(await LiveSourceSelection.stored(in: await store("somethingNew")) == nil)
        #expect(await LiveSourceSelection.stored(in: await store("apps")) == nil)
        #expect(await LiveSourceSelection.stored(in: await store("apps", selection: noApps)) == nil)
        for selection in [nothing, noApps] {
            #expect(!selection.isValid)
            #expect(selection.captureSource(deviceUID: nil) == nil)
            let settings = InMemorySettingsStore()
            await selection.save(to: settings)
            #expect(await settings.value(for: SettingsKey.liveSource, as: String.self) == nil)
        }
    }

    @Test func liveLoadsAPerAppChoiceAndAsksOnlyForWhatItUses() async {
        let choice = LiveSourceSelection(microphone: false, computerAudio: .chosen([zoom]))
        var services = AppServices.preview()
        services.settings = await store("apps", selection: choice)
        let model = LiveModel(services: services)
        await model.loadPreferences()
        #expect(model.selection == choice)
        #expect(model.source == nil)
        #expect(model.selection.requiredPermissions == [.systemAudioRecording])
        model.source = .micAndSystem
        let settings = services.settings
        #expect(await eventually { await settings.value(for: SettingsKey.liveSource, as: String.self) == "micAndSystem" })
    }
}
