import AppCore
import Foundation

/// The words for a source choice: the control's summary, the picker's footer and what a capture is labelled with.
public enum AudioSourceText {
    private static let browsers = [
        "com.google.Chrome": "Google Chrome", "com.apple.Safari": "Safari", "org.mozilla.firefox": "Firefox",
        "com.microsoft.edgemac": "Microsoft Edge", "com.brave.Browser": "Brave", "company.thebrowser.Browser": "Arc",
    ]

    /// A browser means all its tabs, and the interface says so (plan 3.1).
    public static func isBrowser(_ bundleID: String) -> Bool { browsers[bundleID] != nil }
    public static func browserName(_ bundleID: String) -> String? { browsers[bundleID] }
    public static let allTabs = "All tabs"

    /// A choice made from a bare bundle ID has no name of its own.
    public static func name(of app: CapturedApp) -> String {
        guard app.name == app.bundleID else { return app.name }
        return browsers[app.bundleID] ?? "the chosen app"
    }

    /// "Off", "All apps", "Zoom", "3 apps", "All except 2".
    public static func computerName(_ audio: ComputerAudio?) -> String {
        guard let audio else { return "Off" }
        switch audio.mode {
        case .allApps: return "All apps"
        case .chosenApps:
            if audio.apps.isEmpty { return "Not chosen" }
            if audio.apps.count == 1 { return name(of: audio.apps[0]) }
            return "\(audio.apps.count) apps"
        case .allExcept:
            return audio.apps.isEmpty ? "All apps" : "All except \(audio.apps.count)"
        }
    }

    /// The source control: "Mic + Zoom", "Mic + 3 apps", "Mic + all except 2".
    public static func summary(_ selection: LiveSourceSelection) -> String {
        guard let audio = selection.computerAudio else { return selection.microphone ? "Microphone" : "No source" }
        var computer = computerName(audio)
        guard selection.microphone else { return computer }
        if computer.hasPrefix("All ") { computer = "all " + computer.dropFirst(4) }
        return "Mic + \(computer)"
    }

    /// What a finished capture was asked to hear: "Microphone · Zoom, Google Chrome", "All apps".
    public static func captured(_ info: CapturedAudioInfo) -> String {
        var parts: [String] = []
        if info.microphone { parts.append("Microphone") }
        if let audio = info.computerAudio {
            let names = audio.apps.map(name(of:)).joined(separator: ", ")
            switch audio.mode {
            case .allApps: parts.append("All apps")
            case .chosenApps: if !audio.apps.isEmpty { parts.append(names) }
            case .allExcept: parts.append(audio.apps.isEmpty ? "All apps" : "All apps except \(names)")
            }
        }
        return parts.joined(separator: " · ")
    }

    /// The picker's footer: what will be captured.
    public static func footer(_ selection: LiveSourceSelection) -> String {
        guard selection.isValid else {
            if selection.computerAudio != nil { return "Choose at least one app." }
            return "Choose a microphone or computer audio"
        }
        var heard: [String] = []
        if selection.microphone { heard.append("your microphone") }
        if let audio = selection.computerAudio {
            let names = audio.apps.map(name(of:))
            switch audio.mode {
            case .allApps: heard.append("all computer audio")
            case .chosenApps: heard.append(joined(names))
            case .allExcept: heard.append(names.isEmpty ? "all computer audio" : "all computer audio except \(joined(names))")
            }
        }
        var text = "Captures \(joined(heard))."
        guard let audio = selection.computerAudio, audio.mode != .allApps else { return text }
        if audio.mode == .chosenApps, audio.apps.count > 1 { text += " Chosen apps are mixed into one track." }
        if audio.mode == .allExcept { text += " Checked apps are left out of the capture." }
        if audio.mode == .chosenApps, audio.apps.contains(where: { isBrowser($0.bundleID) }) { text += " A browser means all its tabs." }
        return text
    }

    private static func joined(_ words: [String]) -> String {
        guard let last = words.last else { return "" }
        if words.count == 1 { return last }
        return words.dropLast().joined(separator: ", ") + " and " + last
    }
}

/// The apps chosen before, most recent first, so one that is not running can be chosen again (`capture.recentApps`).
public enum RecentCaptureApps {
    static let limit = 8

    public static func load(from settings: any SettingsStore) async -> [CapturedApp] {
        await settings.value(for: SettingsKey.captureRecentApps, as: [CapturedApp].self) ?? []
    }

    public static func merged(_ chosen: [CapturedApp], into recent: [CapturedApp]) -> [CapturedApp] {
        var seen = Set<String>()
        let all = (chosen + recent).filter { seen.insert($0.bundleID).inserted }
        return Array(all.prefix(limit))
    }

    public static func record(_ audio: ComputerAudio?, in settings: any SettingsStore) async {
        guard let apps = audio?.apps, !apps.isEmpty else { return }
        let recent = await load(from: settings)
        await settings.set(merged(apps, into: recent), for: SettingsKey.captureRecentApps)
    }
}
