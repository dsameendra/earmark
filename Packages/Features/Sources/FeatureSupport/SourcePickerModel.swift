import AppCore
import Foundation
import Observation

/// The draft behind the source picker (plan 3.2). Nothing changes until Done.
@MainActor @Observable
public final class SourcePickerModel {
    public enum Mode: String, CaseIterable, Identifiable, Sendable {
        case off, allApps, chosenApps, allExcept
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .off: "Off"
            case .allApps: "All apps"
            case .chosenApps: "Chosen apps"
            case .allExcept: "All apps except chosen"
            }
        }
    }

    public struct Row: Identifiable, Equatable, Sendable {
        public var app: CapturedApp
        public var bundleURL: URL?
        public var isRunning: Bool
        public var isPlaying: Bool
        public var isSelected: Bool
        public var id: String { app.bundleID }
        public var isBrowser: Bool { AudioSourceText.isBrowser(app.bundleID) }
    }

    public struct Group: Identifiable, Equatable, Sendable {
        public var id: String
        public var title: String
        public var rows: [Row]
    }

    public var microphone: Bool
    /// `nil` follows the system default input.
    public var deviceUID: String?
    public var mode: Mode {
        didSet {
            // The two app lists mean opposite things, so a list never carries from one to the other.
            let opposite = (oldValue == .chosenApps && mode == .allExcept) || (oldValue == .allExcept && mode == .chosenApps)
            if opposite { selected = [] }
        }
    }
    public private(set) var selected: [CapturedApp]
    public var search = ""
    public private(set) var apps: [AudioApp] = []
    public private(set) var recent: [CapturedApp] = []
    public private(set) var devices: [AudioDevice] = []

    /// False where the microphone is chosen by its own control (meetings).
    public let showsMicrophone: Bool
    /// A running session: computer audio can change, but neither part can be turned on or off (plan 3.1).
    public let isRunning: Bool

    @ObservationIgnored private let listing: (any AudioAppListing)?
    @ObservationIgnored private let settings: any SettingsStore
    @ObservationIgnored private let audioDevices: (any AudioDeviceProviding)?
    @ObservationIgnored private let features: CaptureFeatures
    @ObservationIgnored private let startedWithComputer: Bool

    public init(
        selection: LiveSourceSelection, deviceUID: String? = nil, listing: (any AudioAppListing)?, settings: any SettingsStore,
        audioDevices: (any AudioDeviceProviding)? = nil, features: CaptureFeatures, showsMicrophone: Bool = true,
        isRunning: Bool = false
    ) {
        microphone = selection.microphone
        self.deviceUID = deviceUID
        switch selection.computerAudio?.mode {
        case nil: mode = .off
        case .allApps: mode = .allApps
        case .chosenApps: mode = .chosenApps
        case .allExcept: mode = .allExcept
        }
        selected = selection.computerAudio?.apps ?? []
        startedWithComputer = selection.computerAudio != nil
        self.listing = listing
        self.settings = settings
        self.audioDevices = audioDevices
        self.features = features
        self.showsMicrophone = showsMicrophone
        self.isRunning = isRunning
    }

    public var modes: [Mode] {
        Mode.allCases.filter { candidate in
            if candidate == .allExcept, !features[.allExcept] { return false }
            // A running session cannot gain or lose its computer track.
            if candidate == .off { return !isRunning || !startedWithComputer }
            if isRunning { return startedWithComputer }
            return true
        }
    }

    public var listsApps: Bool { mode == .chosenApps || mode == .allExcept }
    public var allowsSeveral: Bool { features[.severalApps] }

    public var computerAudio: ComputerAudio? {
        switch mode {
        case .off: nil
        case .allApps: .allApps
        case .chosenApps: .chosen(selected)
        case .allExcept: .allExcept(selected)
        }
    }

    public var selection: LiveSourceSelection { LiveSourceSelection(microphone: microphone, computerAudio: computerAudio) }

    /// Chosen apps with nothing chosen, or nothing at all, cannot be Done. A meeting's picker may turn computer audio
    /// off whatever its microphone control says; the screen then asks for one of the two.
    public var canFinish: Bool {
        if mode == .chosenApps { return !selected.isEmpty }
        return !showsMicrophone || selection.isValid
    }

    public var footer: String {
        if showsMicrophone { return AudioSourceText.footer(selection) }
        if mode == .off { return "Computer audio is off." }
        return AudioSourceText.footer(LiveSourceSelection(microphone: false, computerAudio: computerAudio))
    }

    public func isSelected(_ bundleID: String) -> Bool { selected.contains { $0.bundleID == bundleID } }

    public func setSelected(_ on: Bool, app: CapturedApp) {
        if !on {
            selected.removeAll { $0.bundleID == app.bundleID }
        } else if !isSelected(app.bundleID) {
            if allowsSeveral { selected.append(app) } else { selected = [app] }
        }
    }

    /// Playing now, then other running apps, then recent apps that are not running (plan 3.2).
    public var groups: [Group] {
        let running = apps.filter(\.isRunning)
        let listed = Set(running.map(\.bundleID))
        var seen = Set<String>()
        let gone = (selected + recent).filter { !listed.contains($0.bundleID) && seen.insert($0.bundleID).inserted }
        let playing = running.filter(\.isPlaying).map(row)
        let open = running.filter { !$0.isPlaying }.map(row)
        let past = gone.map { app in
            Row(app: app, bundleURL: nil, isRunning: false, isPlaying: false, isSelected: isSelected(app.bundleID))
        }
        let all = [
            Group(id: "playing", title: "Playing audio", rows: playing), Group(id: "open", title: "Open", rows: open),
            Group(id: "recent", title: "Recently used", rows: past),
        ]
        let query = search.trimmingCharacters(in: .whitespaces)
        return all.compactMap { group in
            var group = group
            if !query.isEmpty { group.rows = group.rows.filter { $0.app.name.localizedCaseInsensitiveContains(query) } }
            return group.rows.isEmpty ? nil : group
        }
    }

    private func row(_ app: AudioApp) -> Row {
        Row(
            app: CapturedApp(bundleID: app.bundleID, name: app.name), bundleURL: app.bundleURL, isRunning: app.isRunning,
            isPlaying: app.isPlaying, isSelected: isSelected(app.bundleID))
    }

    /// Follows the app list until cancelled.
    public func watch() async {
        recent = await RecentCaptureApps.load(from: settings)
        if let audioDevices { devices = await audioDevices.devices().filter(\.isInput) }
        guard let listing else { return }
        for await next in listing.updates() { apps = next }
    }

    /// Remembers the chosen apps. Call on Done.
    public func remember() async { await RecentCaptureApps.record(computerAudio, in: settings) }
}
