import AppCore
import FeatureSupport
import Foundation

/// Registers the global shortcuts Settings offers (other than dictation, which its controller owns) and runs an action on
/// every press. A shortcut the user changed applies at the next launch; one they removed is not registered.
public enum GlobalShortcuts {
    public typealias Action = @Sendable () async -> Void

    /// The combination to register for `action`: the user's, else the default; `nil` when they removed it.
    public static func combo(for action: HotkeyAction, settings: any SettingsStore) async -> KeyCombo? {
        let key = SettingsKey.shortcut(action.rawValue)
        if let stored = await settings.value(for: key, as: KeyCombo.self) { return stored }
        if await settings.value(for: key + ".cleared", as: Bool.self) == true { return nil }
        guard let shortcut = ShortcutAction(rawValue: action.rawValue) else { return nil }
        return await ShortcutsModel.defaultCombo(for: shortcut)
    }

    /// Runs until every shortcut stream ends. A registration failure (no Input Monitoring or Accessibility permission, or
    /// a combination already used) only disables that shortcut.
    public static func run(
        hotkeys: any HotkeyServicing, settings: any SettingsStore, actions: [HotkeyAction: Action]
    ) async {
        await withTaskGroup(of: Void.self) { group in
            for action in HotkeyAction.allCases {
                guard let perform = actions[action], let combo = await combo(for: action, settings: settings) else { continue }
                do {
                    let events = try await hotkeys.register(action, combo: combo)
                    group.addTask {
                        for await event in events where event == .pressed { await perform() }
                    }
                } catch {
                    let log = AppLog.logger("shortcuts")
                    log.error("\(action.rawValue, privacy: .public) not registered: \(String(describing: error), privacy: .public)")
                }
            }
        }
    }
}
