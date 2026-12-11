import AppCore
import AppKit
import Export
import FeatureSupport
import Foundation
import Observation

/// Drives the Export sheet: what to include, formats, where it goes, the preview of what will be saved, progress with cancel,
/// and the result. Everything runs on this Mac.
@MainActor @Observable
public final class ExportPackModel {
    public enum Phase: Equatable {
        case choosing
        /// A deck is large: ask what to do before writing.
        case largeDeck
        /// Some slide files are gone: export the rest, or stop.
        case missingFiles
        case running
        case finished
        case failed(String)
    }

    public var choices: ExportPackChoices
    /// A name typed by the user for the folder or zip; empty means the default.
    public var nameOverride = ""
    /// Chat messages to export; nil means all of them.
    public var chatSelection: Set<ChatMessageID>?
    public private(set) var meetings: [PackMeeting] = []
    public private(set) var isLoading = true
    public private(set) var plan: PackPlan?
    public private(set) var planError: String?
    public private(set) var phase: Phase = .choosing
    public private(set) var progress: PackProgress?
    public private(set) var result: PackResult?
    public private(set) var statusMessage: String?
    public private(set) var availability: [ExportPackItem: PackAvailability] = [:]
    public let transcriptIDs: [TranscriptID]

    @ObservationIgnored private let load: @MainActor () async -> [PackMeeting]
    @ObservationIgnored private let settings: (any SettingsStore)?
    @ObservationIgnored private let policy: PackPolicy
    @ObservationIgnored private let runner: ExportPackRunner
    @ObservationIgnored private let chooseFolder: @MainActor () async -> URL?
    @ObservationIgnored private let reveal: @MainActor (URL) -> Void
    @ObservationIgnored private var planGeneration = 0
    @ObservationIgnored private var largeDeckDecided = false
    @ObservationIgnored private var missingAccepted = false
    @ObservationIgnored private var runTask: Task<Void, Never>?
    @ObservationIgnored private let mediaGate: MediaMaintenanceGate?
    /// Keeps these meetings' recordings from being moved or cleaned up while the sheet is open.
    @ObservationIgnored private var mediaLease: MediaUseLease?
    @ObservationIgnored private var viewOptions: ExportOptions?
    @ObservationIgnored private var remember = true

    public init(
        transcriptIDs: [TranscriptID], settings: (any SettingsStore)?, policy: PackPolicy = PackPolicy(), runner: ExportPackRunner? = nil,
        mediaGate: MediaMaintenanceGate? = nil, load: @escaping @MainActor () async -> [PackMeeting],
        chooseFolder: @escaping @MainActor () async -> URL? = ExportPackModel.systemFolderPicker,
        reveal: @escaping @MainActor (URL) -> Void = ExportPackModel.systemReveal
    ) {
        self.transcriptIDs = transcriptIDs
        self.mediaGate = mediaGate
        self.settings = settings
        self.policy = policy
        self.runner = runner ?? ExportPackRunner(policy: policy)
        self.load = load
        self.chooseFolder = chooseFolder
        self.reveal = reveal
        choices = ExportPackChoices()
    }

    /// The editor's view (speakers, timestamps, language) becomes the transcript options; the format stays what was chosen.
    public func adoptViewOptions(_ options: ExportOptions) {
        viewOptions = options
    }

    // MARK: Derived

    public var isSeveral: Bool { transcriptIDs.count > 1 }
    public var title: String { isSeveral ? "Export \(transcriptIDs.count) meetings" : "Export" }
    public var subtitle: String {
        if isSeveral { return "One folder per meeting, named by title" }
        guard let meeting = meetings.first else { return "" }
        let minutes = max(1, Int((meeting.document.transcript.duration / 60).rounded()))
        return "\(meeting.title) · \(PackNaming.dayText(meeting.date, calendar: policy.calendar)) · \(minutes) min"
    }

    /// What is exported: the chosen items that exist.
    public var effective: ExportPackChoices {
        var c = choices
        c.included = choices.included.filter { availability[$0]?.isAvailable == true }
        return c
    }

    public func isIncluded(_ item: ExportPackItem) -> Bool { availability[item]?.isAvailable == true && choices.included.contains(item) }

    public func set(_ item: ExportPackItem, included: Bool) {
        guard availability[item]?.isAvailable == true else { return }
        if included { choices.included.insert(item) } else { choices.included.remove(item) }
    }

    public var mergeUnavailableReason: String? {
        guard isSeveral else { return "Only for several meetings." }
        return ExportPackPlanner.mergeUnavailableReason(for: choices.transcript.format)
    }

    public var combineUnavailableReason: String? {
        let both = isIncluded(.slidesAdded) && isIncluded(.slidesCaptured)
        if !both { return "Needs both slide sets." }
        if choices.addedSlidesFormat != .pdfDeck || choices.capturedSlidesFormat != .pdfDeck { return "Needs PDF decks for both." }
        return nil
    }

    // MARK: Presets (SCR-034)

    public enum Preset: String, CaseIterable, Sendable {
        /// Everything except the video.
        case meetingPack
        /// Only the recording's video.
        case videoOnly

        public var title: String {
            switch self {
            case .meetingPack: "Meeting pack"
            case .videoOnly: "Video only"
            }
        }
    }

    /// Why a preset cannot be used for these meetings; nil when it can.
    public func unavailableReason(_ preset: Preset) -> String? {
        switch preset {
        case .meetingPack: return nil
        case .videoOnly:
            if isLoading { return "Loading" }
            let video = availability[.video] ?? .unavailable(reason: "Loading")
            return video.isAvailable ? nil : video.text
        }
    }

    public func apply(_ preset: Preset) {
        guard unavailableReason(preset) == nil else { return }
        switch preset {
        case .meetingPack:
            // The video is listed but stays unchecked: it can be many gigabytes.
            choices.included = ExportPackItem.defaults
            choices.videoCaptions = false
        case .videoOnly:
            choices.included = [.video]
            choices.videoCaptions = false
            // A video is already compressed: a zip only costs time, so the copy goes straight into a folder.
            choices.container = .folder
        }
    }

    /// A warning under the preview when the plan holds a lot of video for a zip, in the user's words.
    public var videoWarning: String? {
        guard let plan, plan.warnsLargeVideoZip else { return nil }
        return "The video is \(PackSize.text(plan.videoBytes)). A zip of this size is slow to make and to open, and needs that much free space. Folder copies it directly and is usually instant on the same disk."
    }

    public var canExport: Bool { phase == .choosing && !(plan?.isEmpty ?? true) && planError == nil }

    public var chatMessages: [PackChatMessage] { meetings.first?.chat ?? [] }

    /// Footer text: "7 files, about 49 MB".
    public var summaryLine: String {
        guard let plan, !plan.isEmpty else { return "Nothing to export" }
        let count = plan.files.count
        let size = PackSize.text(plan.estimatedBytes)
        let place = plan.container == .zip && !plan.isSingleFile ? " in 1 archive" : ""
        return "\(count) file\(count == 1 ? "" : "s")\(place), about \(size)"
    }

    // MARK: Loading and planning

    public func start() async {
        isLoading = true
        mediaLease = mediaGate?.exportLease(for: transcriptIDs)
        if let settings {
            remember = await settings.value(for: SettingsKey.exportPackRemember, as: Bool.self) ?? true
            if remember, let saved = await settings.value(for: SettingsKey.exportPackChoices, as: ExportPackChoices.self) {
                choices = saved
                // A video is never switched on by something remembered: it is a large, deliberate choice each time.
                choices.included.remove(.video)
                choices.videoCaptions = false
            }
        }
        meetings = await load()
        if let view = viewOptions {
            var options = choices.transcript
            options.translation = view.translation
            options.translationLanguage = view.translationLanguage
            options.includeSpeakers = view.includeSpeakers
            options.includeIgnored = view.includeIgnored
            options.paragraphGrouping = view.paragraphGrouping
            options.timestamps = view.timestamps
            choices.transcript = options
        }
        refreshAvailability()
        isLoading = false
        await refreshPlan()
    }

    private func refreshAvailability() {
        for item in ExportPackItem.allCases {
            availability[item] = ExportPackPlanner.availability(item, in: meetings, chatSelection: chatSelection)
        }
        if mergeUnavailableReason != nil { choices.mergeTranscripts = false }
        if combineUnavailableReason != nil, !(isIncluded(.slidesAdded) && isIncluded(.slidesCaptured)) { choices.combineSlides = false }
    }

    /// Recomputes the list of files and sizes after any change. A newer change supersedes an older one.
    public func refreshPlan() async {
        planGeneration += 1
        let generation = planGeneration
        refreshAvailability()
        guard !meetings.isEmpty else {
            plan = nil
            return
        }
        do {
            let next = try await ExportPackPlanner.plan(
                meetings: meetings, choices: effective, chatSelection: chatSelection, rootName: nameOverride, largeDeckDecided: largeDeckDecided,
                policy: policy)
            guard generation == planGeneration, !Task.isCancelled else { return }
            plan = next
            planError = nil
        } catch is CancellationError {
        } catch {
            guard generation == planGeneration else { return }
            plan = nil
            planError = (error as? AppError).map { if case .exportFailed(let reason) = $0 { reason } else { "\($0)" } } ?? error.localizedDescription
        }
    }

    // MARK: Running

    /// Export pressed: ask about a large deck or missing files first, then choose the place and write.
    public func export() {
        guard canExport, let plan else { return }
        if !plan.largeDeck.isEmpty, !largeDeckDecided {
            phase = .largeDeck
            return
        }
        if !plan.missingFiles.isEmpty, !missingAccepted {
            phase = .missingFiles
            return
        }
        runTask = Task { await run() }
    }

    public func chooseLargeDeck(_ choice: ExportLargeDeckChoice) {
        choices.largeDeck = choice
        largeDeckDecided = true
        phase = .choosing
        Task {
            await refreshPlan()
            export()
        }
    }

    public func acceptMissingFiles() {
        missingAccepted = true
        phase = .choosing
        export()
    }

    /// Back to the choices (from a question, or after a failure).
    public func backToChoices() {
        phase = .choosing
        statusMessage = nil
        Task { await refreshPlan() }
    }

    private func run() async {
        guard let plan else { return }
        guard let folder = await chooseFolder() else {
            phase = .choosing
            return
        }
        phase = .running
        progress = nil
        statusMessage = nil
        let runner = runner
        do {
            let made = try await runner.run(plan, into: folder) { [weak self] update in
                Task { @MainActor in self?.progress = update }
            }
            result = made
            phase = .finished
            await rememberChoices()
        } catch is CancellationError {
            phase = .choosing
            statusMessage = "Export cancelled. Nothing was saved."
        } catch {
            phase = .failed((error as? PackError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Waits for the export that `export()` started (tests, and anything that must follow it).
    public func waitUntilDone() async { await runTask?.value }

    /// Stops the export; nothing is left behind.
    public func cancel() { runTask?.cancel() }

    public func showInFinder() {
        guard let location = result?.location else { return }
        reveal(location)
    }

    /// Names, places and the chat selection are never remembered.
    private func rememberChoices() async {
        guard remember, let settings else { return }
        var saved = choices
        saved.included.remove(.video)
        saved.videoCaptions = false
        await settings.set(saved, for: SettingsKey.exportPackChoices)
    }

    // MARK: Copy and share (one transcript)

    /// The first transcript as plain text or Markdown on the pasteboard.
    public func copyTranscript(markdown: Bool) async {
        guard let meeting = meetings.first else { return }
        var options = choices.transcript
        options.format = markdown ? .markdown : .txt
        do {
            let artifact = try await ExportService().export(meeting.document, options: options)
            copy(String(decoding: artifact.data, as: UTF8.self))
            statusMessage = markdown ? "Copied as Markdown" : "Copied as text"
        } catch {
            statusMessage = (error as? AppError).map { if case .exportFailed(let reason) = $0 { reason } else { "\($0)" } } ?? error.localizedDescription
        }
    }

    /// A temporary file of the first transcript for the system share sheet.
    public func prepareShareFile() async -> URL? {
        guard let meeting = meetings.first else { return nil }
        do {
            let artifact = try await ExportService().export(meeting.document, options: choices.transcript)
            let folder = FileManager.default.temporaryDirectory.appending(path: "EarmarkShare-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appending(path: artifact.suggestedFilename)
            try artifact.data.write(to: url)
            return url
        } catch {
            statusMessage = error.localizedDescription
            return nil
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Languages with a translation in these transcripts.
    public var translationLanguages: [LanguageCode] {
        Array(Set(meetings.flatMap { $0.document.segments.flatMap { $0.translations.map(\.language) } })).sorted()
    }

    // MARK: System

    public static let systemFolderPicker: @MainActor () async -> URL? = {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Export Here"
        panel.message = "Choose where to save the export."
        return panel.runModal() == .OK ? panel.url : nil
    }

    public static let systemReveal: @MainActor (URL) -> Void = { url in
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
