import AppCore
import FeatureLive
import FeatureMeetings
import FeatureSupport
import Testing

private struct Speakers: AudioDeviceProviding {
    var headphones = false
    func devices() async -> [AudioDevice] { [AudioDevice(id: "mic", name: "Mic", isInput: true, isOutput: false)] }
    func defaultInput() async -> AudioDevice? { nil }
    func changes() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    func defaultOutputLooksLikeHeadphones() async -> Bool { headphones }
}

@Suite @MainActor struct HeadphoneHintTests {
    @Test func headphoneHintShowsOnceAndOnlyOnSpeakers() async {
        var services = AppServices.preview()
        services.settings = InMemorySettingsStore()
        services.audioDevices = Speakers()
        let model = LiveModel(services: services)
        model.source = .micAndSystem
        await model.start()
        #expect(model.notice?.message == HeadphoneHint.message)
        await model.stop()
        await model.start()
        #expect(model.notice == nil, "once only")
        let fresh = InMemorySettingsStore()
        #expect(await HeadphoneHint.take(devices: Speakers(headphones: true), settings: fresh) == nil)
    }

    @Test func meetingCardGetsTheHeadphoneHint() async {
        let capture = FakeCapture()
        var services = AppServices.preview()
        services.settings = InMemorySettingsStore()
        services.meetingCapture = capture
        services.audioDevices = Speakers()
        let model = MeetingsModel(services: services)
        model.start()
        #expect(await eventually { capture.stateSubscriptions.value > 0 })
        await model.startCapture(.zoom, mode: .transcribeOnly)
        #expect(await eventually { model.headphoneHint == HeadphoneHint.message })
        await model.stopCapture()
        #expect(model.headphoneHint == nil)
    }
}
