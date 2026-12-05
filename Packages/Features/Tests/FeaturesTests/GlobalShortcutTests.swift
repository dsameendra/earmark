import AppCore
import FeatureMenuBar
import FeatureMeetings
import FeatureSettings
import FeatureSupport
import Foundation
import Testing
import os

private final class FakeHotkeys: HotkeyServicing {
    private let state = OSAllocatedUnfairLock<[HotkeyAction: (KeyCombo, AsyncStream<HotkeyEvent>.Continuation)]>(initialState: [:])
    var registered: [HotkeyAction: KeyCombo] { state.withLock { $0.mapValues { $0.0 } } }
    func register(_ action: HotkeyAction, combo: KeyCombo) async throws -> AsyncStream<HotkeyEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: HotkeyEvent.self)
        state.withLock { $0[action] = (combo, continuation) }
        return stream
    }
    func unregister(_ action: HotkeyAction) async { state.withLock { _ = $0.removeValue(forKey: action) } }
    func press(_ action: HotkeyAction) {
        let continuation = state.withLock { $0[action]?.1 }
        continuation?.yield(.pressed)
        continuation?.yield(.released)
    }
    func finish() { state.withLock { for entry in $0.values { entry.1.finish() } } }
}

@Suite @MainActor struct GlobalShortcutTests {
    @Test func everyOfferedGlobalShortcutIsRegisteredAndRunsOncePerPress() async {
        let hotkeys = FakeHotkeys()
        let settings = InMemorySettingsStore()
        let presses = OSAllocatedUnfairLock<[HotkeyAction]>(initialState: [])
        let offered: [HotkeyAction] = [.toggleLiveCaptions, .toggleMeetingCapture, .bookmarkMoment, .toggleOverlayClickThrough]
        var actions: [HotkeyAction: GlobalShortcuts.Action] = [:]
        for action in offered { actions[action] = { presses.withLock { $0.append(action) } } }
        let running = Task { [actions] in await GlobalShortcuts.run(hotkeys: hotkeys, settings: settings, actions: actions) }
        #expect(await eventually { hotkeys.registered.count == offered.count })
        #expect(hotkeys.registered[.toggleLiveCaptions] == ShortcutsModel.defaultCombo(for: .toggleLiveCaptions))
        hotkeys.press(.toggleMeetingCapture)
        #expect(await eventually { presses.withLock { $0 } == [.toggleMeetingCapture] })
        hotkeys.finish()
        await running.value
    }

    @Test func removedShortcutsAreNotRegisteredAndChangedOnesAre() async {
        let settings = InMemorySettingsStore()
        await settings.set(true, for: SettingsKey.shortcut(HotkeyAction.toggleLiveCaptions.rawValue) + ".cleared")
        let custom = KeyCombo(keyCode: 1, modifiers: ModifierMask.command)
        await settings.set(custom, for: SettingsKey.shortcut(HotkeyAction.toggleMeetingCapture.rawValue))
        #expect(await GlobalShortcuts.combo(for: .toggleLiveCaptions, settings: settings) == nil)
        #expect(await GlobalShortcuts.combo(for: .toggleMeetingCapture, settings: settings) == custom)
    }

    @Test func captionsShortcutLeavesAMeetingsCaptionsAlone() async {
        let capture = FakeCapture()
        var services = AppServices.preview()
        services.settings = InMemorySettingsStore()
        services.meetingCapture = capture
        capture.setOwnsLive(true)
        let menu = MenuBarModel(services: services)
        await menu.toggleLiveFromShortcut()
        #expect(capture.stopCount == 0)
    }

    @Test func menuStopCaptionsStopsTheWholeMeetingThatOwnsThem() async {
        let capture = FakeCapture()
        var services = AppServices.preview()
        services.meetingCapture = capture
        capture.setOwnsLive(true)
        await MenuBarModel(services: services).stopLive()
        #expect(capture.stopCount == 1)
    }

    @Test func meetingShortcutTranscribesTheDetectedMeetingThenStopsIt() async {
        let capture = FakeCapture()
        var services = AppServices.preview()
        services.settings = InMemorySettingsStore()
        services.meetingCapture = capture
        let model = MeetingsModel(services: services)
        model.start()
        #expect(await eventually { capture.stateSubscriptions.value > 0 })
        await model.toggleCaptureFromShortcut()
        #expect(capture.starts.isEmpty, "nothing detected, nothing started")
        await model.handle(.started(.zoom, at: Date()))
        await model.toggleCaptureFromShortcut()
        #expect(capture.starts.map(\.1) == [.transcribeOnly], "ask first: the key never starts a recording")
        #expect(await eventually { if case .capturing = model.captureState { true } else { false } })
        await model.toggleCaptureFromShortcut()
        #expect(capture.stopCount == 1)
    }
}
