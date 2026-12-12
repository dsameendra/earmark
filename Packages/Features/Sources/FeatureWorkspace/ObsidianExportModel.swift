import AppCore
import AppKit
import DesignSystem
import Export
import FeatureSupport
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

private enum ObsidianCollisionChoice: Equatable {
    case replace
    case newCopy
}

/// Prepares and safely writes the current Notes page and its optional transcript into the selected Obsidian folder.
@MainActor @Observable
final class ObsidianExportModel {
    static let summaryDirectoryName = "Summary"
    static let transcriptDirectoryName = "Transcript"
    static let chatDirectoryName = ObsidianChatNote.directoryName
    let kind: ObsidianExportKind
    private(set) var vaultFolder: URL?
    private(set) var isUsingCLI = false
    private(set) var cliConnectionMessage: String?
    private(set) var isRefreshingVault = false
    private(set) var vaultRefreshMessage: String?
    private(set) var destinationSubfolder = ""
    private(set) var isSaving = false
    private(set) var errorMessage: String?
    private(set) var savedFiles: [URL] = []
    private(set) var lastSavedName = ""
    private(set) var unusedManualFolder: URL?
    /// Chat answers offered to the sheet, and which of them are saved.
    private(set) var chatTurns: [ObsidianChatTurn] = []
    private(set) var chatAnswerID: ChatMessageID?
    private(set) var chatSelection: ObsidianChatSelection = .conversation
    var hasCollision = false
    private(set) var noteTitle = ""
    var noteName = ""
    var includeTranscript = false

    @ObservationIgnored private let workspace: WorkspaceModel
    @ObservationIgnored private var settings: any SettingsStore { workspace.services.settings }
    @ObservationIgnored private var pendingNotes = ""
    @ObservationIgnored private var pendingName = ""
    @ObservationIgnored private var proposedName = ""
    @ObservationIgnored private var noteDate = Date()

    init(workspace: WorkspaceModel, kind: ObsidianExportKind = .notes) {
        self.workspace = workspace
        self.kind = kind
    }

    /// The chat answers that will be written for the current choice.
    var selectedChatTurns: [ObsidianChatTurn] {
        switch chatSelection {
        case .conversation: chatTurns
        case .answer(let id): chatTurns.filter { $0.id == id }
        }
    }

    func canSave(notes: String) -> Bool {
        switch kind {
        case .notes: !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .chat: !selectedChatTurns.isEmpty
        }
    }

    /// Starts a chat save. `answerID` is the answer the user chose to save; nil saves the whole conversation.
    func configureChat(turns: [ObsidianChatTurn], answerID: ChatMessageID?) {
        chatTurns = turns
        chatAnswerID = answerID
        chatSelection = answerID.map { .answer($0) } ?? .conversation
        savedFiles = []
        lastSavedName = ""
        errorMessage = nil
        hasCollision = false
        noteName = ""
        proposedName = ""
    }

    func selectChat(_ selection: ObsidianChatSelection) {
        chatSelection = selection
        proposeName()
    }

    /// Fills the name unless the user has typed their own.
    private func proposeName() {
        guard noteName.isEmpty || noteName == proposedName else { return }
        let name: String
        switch kind {
        case .notes: name = Self.defaultName(title: noteTitle, date: noteDate)
        case .chat:
            name = ObsidianChatNote.defaultName(
                turns: selectedChatTurns, whole: chatSelection == .conversation, recordingTitle: noteTitle)
        }
        noteName = name
        proposedName = name
    }

    var vaultDisplayName: String? { vaultFolder?.lastPathComponent }
    var vaultDisplayPath: String? {
        guard let vaultFolder else { return nil }
        return (vaultFolder.path as NSString).abbreviatingWithTildeInPath
    }
    var destinationFolder: URL? {
        guard let vaultFolder else { return nil }
        return Self.folderURL(destinationSubfolder, under: vaultFolder)
    }
    var destinationDisplayPath: String? {
        guard let folder = destinationFolder else { return nil }
        return (folder.path as NSString).abbreviatingWithTildeInPath
    }

    func load() async {
        await reloadVault()
        guard noteName.isEmpty else { return }
        let transcript = try? await workspace.services.transcripts.transcript(workspace.transcriptID)
        noteTitle = transcript?.title ?? (kind == .chat ? "Earmark Chat" : "Earmark Note")
        noteDate = transcript?.createdAt ?? Date()
        proposeName()
    }

    func reloadVault() async {
        let location = await ObsidianVaultLocator.locate(store: settings)
        vaultFolder = location.folder
        isUsingCLI = location.isUsingCLI
        cliConnectionMessage = location.cliError
        unusedManualFolder = location.unusedManualFolder
        errorMessage = location.folderError
        if location.folder == nil {
            destinationSubfolder = ""
        } else {
            await restoreDestinationSubfolder()
        }
    }

    func refreshVault() async {
        guard !isRefreshingVault else { return }
        isRefreshingVault = true
        vaultRefreshMessage = nil
        defer { isRefreshingVault = false }
        await reloadVault()
        if isUsingCLI {
            vaultRefreshMessage = "Active Obsidian vault refreshed."
        } else if let cliConnectionMessage {
            vaultRefreshMessage = "Couldn’t refresh through Obsidian CLI. Using the saved folder."
            errorMessage = cliConnectionMessage
        } else {
            vaultRefreshMessage = "Choose an Obsidian vault to continue."
        }
    }

    func chooseVault(_ folder: URL) async {
        guard Self.isFolder(folder) else {
            errorMessage = "Choose an available folder in your Obsidian vault."
            return
        }
        do {
            let bookmark = try ObsidianVaultAccess.bookmark(for: folder)
            await settings.set(bookmark, for: SettingsKey.obsidianVaultBookmark)
            vaultFolder = folder
            isUsingCLI = false
            unusedManualFolder = nil
            errorMessage = nil
            await rememberDestination("")
        } catch {
            errorMessage = "Earmark couldn’t remember that folder. Choose it again or check its permissions."
        }
    }

    func selectDestinationSubfolder(_ relativePath: String) async {
        guard let vaultFolder, let folder = Self.folderURL(relativePath, under: vaultFolder), Self.isFolder(folder) else {
            errorMessage = "That folder is unavailable. Choose another folder in the vault."
            return
        }
        errorMessage = nil
        await rememberDestination(relativePath)
    }

    func childFolders(in relativePath: String) -> [ObsidianFolder] {
        guard let vaultFolder, let parent = Self.folderURL(relativePath, under: vaultFolder) else { return [] }
        let scoped = parent.startAccessingSecurityScopedResource()
        defer { if scoped { parent.stopAccessingSecurityScopedResource() } }
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: parent, includingPropertiesForKeys: [.isDirectoryKey, .isHiddenKey], options: [.skipsPackageDescendants])
        else { return [] }
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isHiddenKey]), values.isDirectory == true,
                values.isHidden != true, !url.lastPathComponent.hasPrefix(".")
            else { return nil }
            let path = relativePath.isEmpty ? url.lastPathComponent : relativePath + "/" + url.lastPathComponent
            return ObsidianFolder(name: url.lastPathComponent, relativePath: path)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func createSubfolder(named name: String, in parentPath: String) async throws -> String {
        guard let vaultFolder, let parent = Self.folderURL(parentPath, under: vaultFolder), Self.isFolder(parent) else {
            throw ObsidianSaveError.unavailable
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", !trimmed.contains("/"), !trimmed.contains(":"),
            !trimmed.contains("\\")
        else { throw ObsidianSaveError.invalidFolderName }
        let scoped = parent.startAccessingSecurityScopedResource()
        defer { if scoped { parent.stopAccessingSecurityScopedResource() } }
        let child = parent.appendingPathComponent(trimmed, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: child.path) else { throw ObsidianSaveError.folderAlreadyExists }
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false)
        let relative = parentPath.isEmpty ? trimmed : parentPath + "/" + trimmed
        errorMessage = nil
        await rememberDestination(relative)
        return relative
    }

    func reportFolderCreationError(_ error: Error) {
        errorMessage = (error as? ObsidianSaveError)?.message ?? "Earmark couldn’t create that folder. Check the vault permissions and try again."
    }

    /// Remembers the subfolder together with the vault it belongs to, so it is never applied to another vault.
    private func rememberDestination(_ relativePath: String) async {
        destinationSubfolder = relativePath
        await settings.set(relativePath, for: SettingsKey.obsidianDestinationSubfolder)
        await settings.set(vaultFolder?.standardizedFileURL.path ?? "", for: SettingsKey.obsidianDestinationVault)
    }

    private func restoreDestinationSubfolder() async {
        let saved = await settings.value(for: SettingsKey.obsidianDestinationSubfolder, as: String.self) ?? ""
        let savedVault = await settings.value(for: SettingsKey.obsidianDestinationVault, as: String.self) ?? ""
        guard let vaultFolder, savedVault == vaultFolder.standardizedFileURL.path,
            let folder = Self.folderURL(saved, under: vaultFolder), Self.isFolder(folder)
        else {
            destinationSubfolder = ""
            return
        }
        destinationSubfolder = saved
    }

    /// Begins a save. Existing output requires an explicit choice before anything is replaced.
    func save(notes: String, includeTranscript: Bool) async {
        guard !isSaving else { return }
        pendingNotes = notes
        pendingName = Self.noteFileName(noteName)
        await savePrepared(includeTranscript: includeTranscript, collisionChoice: nil)
    }

    func replaceExisting() async { await savePrepared(includeTranscript: includeTranscript, collisionChoice: .replace) }
    func saveNewCopy() async { await savePrepared(includeTranscript: includeTranscript, collisionChoice: .newCopy) }
    func cancelCollision() { hasCollision = false }

    private func savePrepared(includeTranscript: Bool, collisionChoice: ObsidianCollisionChoice?) async {
        guard !isSaving else { return }
        isSaving = true
        defer { isSaving = false }
        errorMessage = nil
        savedFiles = []

        do {
            let prepared: ObsidianPreparedExport
            switch kind {
            case .notes: prepared = try await prepareExport(notes: pendingNotes, includeTranscript: includeTranscript)
            case .chat: prepared = try await prepareChatExport()
            }
            // Save into the vault the sheet shows. If Obsidian has switched vaults since, stop and let the user check.
            guard let vault = vaultFolder else { throw ObsidianSaveError.noDestination }
            if isUsingCLI, let active = try? await ObsidianCLI.activeVault(),
                active.standardizedFileURL.path != vault.standardizedFileURL.path
            {
                await reloadVault()
                throw ObsidianSaveError.vaultChanged(active.lastPathComponent)
            }
            let scopedAccess = vault.startAccessingSecurityScopedResource()
            defer { if scopedAccess { vault.stopAccessingSecurityScopedResource() } }
            guard Self.isFolder(vault), let folder = Self.folderURL(destinationSubfolder, under: vault), Self.isFolder(folder) else {
                throw ObsidianSaveError.unavailable
            }

            var base = pendingName
            var outputs = prepared.outputs(baseName: base)
            var targets = Self.targetURLs(for: outputs, baseName: base, in: folder)
            if targets.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                guard let collisionChoice else {
                    hasCollision = true
                    return
                }
                hasCollision = false
                if collisionChoice == .newCopy {
                    var suffix = 2
                    repeat {
                        base = "\(pendingName) (\(suffix))"
                        targets = Self.targetURLs(for: outputs, baseName: base, in: folder)
                        suffix += 1
                    } while targets.contains(where: { FileManager.default.fileExists(atPath: $0.path) })
                    // The summary links to the transcript by name, so the link must follow the final name.
                    outputs = prepared.outputs(baseName: base)
                }
            }

            savedFiles = try Self.install(outputs, baseName: base, in: folder, replacing: collisionChoice == .replace)
            lastSavedName = base
        } catch {
            hasCollision = false
            if let error = error as? ObsidianSaveError {
                errorMessage = error.message
            } else {
                errorMessage = "Earmark couldn’t save the Markdown files. Check that the folder is available and writable, then try again."
            }
        }
    }

    private func prepareChatExport() async throws -> ObsidianPreparedExport {
        let turns = selectedChatTurns
        guard !turns.isEmpty else { throw ObsidianSaveError.noContent }
        let transcript = try await workspace.services.transcripts.transcript(workspace.transcriptID)
        let title = transcript?.title ?? noteTitle
        return ObsidianPreparedExport(
            summaryBody: ObsidianChatNote.document(turns: turns, recordingTitle: title), transcript: nil,
            directory: Self.chatDirectoryName)
    }

    private func prepareExport(notes: String, includeTranscript: Bool) async throws -> ObsidianPreparedExport {
        let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ObsidianSaveError.noContent }
        let transcript = try await workspace.services.transcripts.transcript(workspace.transcriptID)
        let title = transcript?.title ?? noteTitle
        let headingTitle = title.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        var body = Self.frontmatter(
            title: title, createdAt: transcript?.createdAt ?? Date(),
            summaryProvider: workspace.notes.summaryRoute.map(IntelligenceCopy.routeName), summaryDate: workspace.notes.summarizedAt)
        body += "# \(headingTitle)\n\n\(trimmed)\n"

        var transcriptData: Data?
        if includeTranscript {
            guard workspace.hasSegments, !workspace.isLive, !workspace.isFinalizing, let transcript else {
                throw ObsidianSaveError.transcriptUnavailable
            }
            let segments = try await workspace.services.transcripts.segments(for: workspace.transcriptID)
            guard !segments.isEmpty else { throw ObsidianSaveError.transcriptUnavailable }
            let document = TranscriptDocument(transcript: transcript, segments: segments)
            let artifact = try await ExportService().export(
                document, options: ExportOptions(format: .markdown, timestamps: .perSegment, includeSpeakers: true))
            transcriptData = artifact.data
        }
        return ObsidianPreparedExport(summaryBody: body, transcript: transcriptData)
    }

    static func frontmatter(title: String, createdAt: Date, summaryProvider: String?, summaryDate: Date?) -> String {
        var text = "---\ntitle: \(yamlString(title))\ndate: \(dateStamp(createdAt))\nsource: Earmark\ntags:\n  - meeting-notes\n"
        if let summaryProvider { text += "summary_provider: \(yamlString(summaryProvider))\n" }
        if let summaryDate { text += "summary_date: \(dateStamp(summaryDate))\n" }
        text += "---\n\n"
        return text
    }

    static func yamlString(_ value: String) -> String {
        var escaped = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            case "\r": escaped += "\\r"
            case "\t": escaped += "\\t"
            default:
                if !CharacterSet.controlCharacters.contains(scalar) { escaped.unicodeScalars.append(scalar) }
            }
        }
        return "\"\(escaped)\""
    }

    static func linkPath(_ filename: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~/")
        return filename.addingPercentEncoding(withAllowedCharacters: allowed) ?? filename
    }

    static func dateStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_CA_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private static func defaultName(title: String, date: Date) -> String {
        "\(noteFileName(title)) - \(dateStamp(date))"
    }

    /// A file name that is valid on disk and that Obsidian can link to (it cannot link to names with `# ^ [ ]`).
    static func noteFileName(_ title: String) -> String {
        let sanitized = FileNames.sanitize(title, fallback: "Earmark Note")
        let linkable = String(sanitized.map { "#^[]".contains($0) ? "-" : $0 })
        return linkable.trimmingCharacters(in: .whitespaces)
    }

    private static func isFolder(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func targetURLs(for outputs: [ObsidianOutput], baseName: String, in folder: URL) -> [URL] {
        outputs.map { output in
            folder.appendingPathComponent(output.directory, isDirectory: true)
                .appendingPathComponent(baseName + output.suffix + ".md")
        }
    }

    static func folderURL(_ relativePath: String, under root: URL) -> URL? {
        guard !relativePath.isEmpty else { return root.standardizedFileURL }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains(":") }) else { return nil }
        let folder = components.reduce(root) { $0.appendingPathComponent(String($1), isDirectory: true) }.standardizedFileURL
        return folder.path.hasPrefix(root.standardizedFileURL.path + "/") ? folder : nil
    }

    /// Stages every file in the destination folder. Replaced files are backed up until all new files are installed.
    static func install(_ outputs: [ObsidianOutput], baseName: String, in folder: URL, replacing: Bool) throws -> [URL] {
        let fm = FileManager.default
        let staging = folder.appendingPathComponent(".Earmark Obsidian \(UUID().uuidString)", isDirectory: true)
        let backup = staging.appendingPathComponent("Previous", isDirectory: true)
        let staged = staging.appendingPathComponent("New", isDirectory: true)
        let targets = targetURLs(for: outputs, baseName: baseName, in: folder)
        var backedUp: [(original: URL, saved: URL)] = []
        var installed: [URL] = []
        var createdDirectories: [URL] = []

        do {
            try fm.createDirectory(at: staged, withIntermediateDirectories: true)
            for (index, output) in outputs.enumerated() {
                let stagedURL = staged.appendingPathComponent("\(index).md")
                try output.data.write(to: stagedURL, options: .atomic)
            }
            if replacing { try fm.createDirectory(at: backup, withIntermediateDirectories: true) }
            for directory in Set(targets.map { $0.deletingLastPathComponent() }) where !fm.fileExists(atPath: directory.path) {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
                createdDirectories.append(directory)
            }
            for (index, target) in targets.enumerated() {
                if fm.fileExists(atPath: target.path) {
                    guard replacing else { throw ObsidianSaveError.collision }
                    let backupURL = backup.appendingPathComponent("\(index).md")
                    try fm.moveItem(at: target, to: backupURL)
                    backedUp.append((target, backupURL))
                }
                let stagedURL = staged.appendingPathComponent("\(index).md")
                try fm.moveItem(at: stagedURL, to: target)
                installed.append(target)
            }
            try? fm.removeItem(at: staging)
            return targets
        } catch {
            for target in installed { try? fm.removeItem(at: target) }
            var restoreFailed = false
            for item in backedUp where !fm.fileExists(atPath: item.original.path) {
                do { try fm.moveItem(at: item.saved, to: item.original) } catch { restoreFailed = true }
            }
            for directory in createdDirectories.reversed() { try? fm.removeItem(at: directory) }
            if restoreFailed { throw ObsidianSaveError.rollback(staging.path) }
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    func openInObsidian() {
        guard let note = savedFiles.first else { return }
        var components = URLComponents()
        components.scheme = "obsidian"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "path", value: note.path)]
        if let url = components.url, NSWorkspace.shared.open(url) { return }
        revealSavedFiles()
    }

    func revealSavedFiles() {
        guard !savedFiles.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(savedFiles)
    }
}

/// The content of a save before file names are final. The summary links to the transcript by name, so the outputs are
/// built once the final name is known (it changes when the user saves a new copy).
@MainActor
struct ObsidianPreparedExport {
    var summaryBody: String
    var transcript: Data?
    /// The folder the note goes into: `Summary` for Notes, `Chat` for chat answers.
    var directory = ObsidianExportModel.summaryDirectoryName

    func outputs(baseName: String) -> [ObsidianOutput] {
        var body = summaryBody
        if transcript != nil {
            let link = ObsidianExportModel.linkPath(
                "../\(ObsidianExportModel.transcriptDirectoryName)/\(baseName) - Transcript.md")
            body += "\n## Transcript\n\n[Open the transcript](\(link))\n"
        }
        var result = [ObsidianOutput(directory: directory, suffix: "", data: Data(body.utf8))]
        if let transcript {
            result.append(
                ObsidianOutput(directory: ObsidianExportModel.transcriptDirectoryName, suffix: " - Transcript", data: transcript))
        }
        return result
    }
}

struct ObsidianOutput {
    var directory: String
    var suffix: String
    var data: Data
}

struct ObsidianFolder: Identifiable, Hashable {
    var name: String
    var relativePath: String
    var id: String { relativePath }
}

private enum ObsidianSaveError: Error {
    case noContent, noDestination, unavailable, transcriptUnavailable, collision, invalidFolderName, folderAlreadyExists
    case vaultChanged(String)
    case rollback(String)

    var message: String {
        switch self {
        case .noContent: "There is nothing to save yet."
        case .noDestination: "Open Obsidian and enable Command line interface in Settings → General, or choose a vault folder manually."
        case .unavailable: "The Obsidian folder is unavailable. Choose it again in Settings."
        case .transcriptUnavailable: "The transcript is not ready to export. Wait for the recording to finish, then try again."
        case .collision: "A file with that name already exists. Choose Replace, Save as a New Copy, or Cancel."
        case .invalidFolderName: "Use a folder name without slashes, colons, or only dots."
        case .folderAlreadyExists: "A folder with that name already exists in this location."
        case .vaultChanged(let name):
            "Obsidian now has the vault “\(name)” open. Check the destination shown, then save again."
        case .rollback(let folder):
            "The save failed and Earmark couldn’t restore every replaced file. The previous files are kept in \(folder). Check that folder before trying again."
        }
    }
}

struct ObsidianExportSheet: View {
    @Bindable var model: ObsidianExportModel
    let notes: String
    let canIncludeTranscript: Bool
    let dismiss: () -> Void
    @State private var choosingFolder = false
    @State private var choosingDestination = false

    var body: some View {
        VStack(alignment: .leading, spacing: DSSpacing.md) {
            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                Text("Save to Obsidian").font(DSTypography.title)
                Text(
                    model.kind == .chat
                        ? "Save a Markdown copy of chat answers under a Chat/ folder inside your selected vault folder. Earmark keeps its own chat unchanged."
                        : "Save a Markdown copy under Summary/ and Transcript/ folders inside your selected vault folder. Earmark keeps its own notes and transcript unchanged."
                )
                .foregroundStyle(DSColor.secondaryText)
            }

            GroupBox {
                HStack(spacing: DSSpacing.sm) {
                    Image(systemName: "folder") // stock-chrome: destination folder
                    VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                        Text(model.vaultDisplayName ?? "No vault connected")
                        if let path = model.vaultDisplayPath {
                            Text(path).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                    Spacer()
                    if model.isUsingCLI {
                        Button(model.isRefreshingVault ? "Refreshing…" : "Refresh") { Task { await model.refreshVault() } }
                            .disabled(model.isRefreshingVault || model.isSaving)
                            .accessibilityIdentifier("obsidian.refreshVault")
                    } else {
                        Button(model.vaultFolder == nil ? "Choose Folder…" : "Change…") { choosingFolder = true }
                            .disabled(model.isSaving)
                            .accessibilityIdentifier("obsidian.chooseVault")
                    }
                }
                if model.isUsingCLI {
                    Text("Using the active vault through Obsidian CLI.")
                        .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                } else if let cliMessage = model.cliConnectionMessage {
                    Text("Obsidian CLI unavailable: \(cliMessage)")
                        .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let unused = model.unusedManualFolder {
                    Text("The folder you chose in Settings, \((unused.path as NSString).abbreviatingWithTildeInPath), is not used while Obsidian’s CLI is connected.")
                        .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("obsidian.unusedFolder")
                }
                if let refreshMessage = model.vaultRefreshMessage {
                    Text(refreshMessage).font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("obsidian.refreshStatus")
                }
                if let destination = model.destinationDisplayPath {
                    HStack {
                        VStack(alignment: .leading, spacing: DSSpacing.xxs) {
                            Text("Save in").font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                            Text(destination).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Button("Choose Folder…") { choosingDestination = true }
                            .disabled(model.isSaving)
                            .accessibilityIdentifier("obsidian.chooseDestination")
                    }
                    .padding(.top, DSSpacing.xs)
                }
            }

            TextField("Note name", text: $model.noteName)
                .textFieldStyle(.roundedBorder)
                .disabled(model.isSaving)
                .accessibilityIdentifier("obsidian.noteName")
            if !model.savedFiles.isEmpty {
                LabeledContent("Saved as", value: model.lastSavedName)
            }
            if model.kind == .chat {
                if model.chatAnswerID != nil {
                    Picker("Save", selection: Binding(get: { model.chatSelection }, set: { model.selectChat($0) })) {
                        Text("This answer").tag(model.chatAnswerID.map(ObsidianChatSelection.answer) ?? .conversation)
                        Text("Whole conversation").tag(ObsidianChatSelection.conversation)
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.isSaving)
                    .accessibilityIdentifier("obsidian.chatSelection")
                }
                let count = model.selectedChatTurns.count
                LabeledContent("Includes") { Text(count == 1 ? "1 answer" : "\(count) answers") }
                    .accessibilityIdentifier("obsidian.chatCount")
            } else {
                LabeledContent("Save notes or summary") { Image(systemName: "checkmark").foregroundStyle(DSColor.success) }
                Toggle("Also save the transcript", isOn: $model.includeTranscript)
                    .disabled(!canIncludeTranscript || model.isSaving)
                    .accessibilityIdentifier("obsidian.includeTranscript")
                if !canIncludeTranscript {
                    Text("Transcript export is available after the recording has finished and transcript segments are ready.")
                        .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                }
            }

            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(DSColor.danger).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("obsidian.error")
            }
            if !model.savedFiles.isEmpty {
                Label(
                    "Saved \(model.savedFiles.count) Markdown file\(model.savedFiles.count == 1 ? "" : "s").",
                    systemImage: "checkmark.circle.fill"
                )
                .foregroundStyle(DSColor.success).accessibilityIdentifier("obsidian.success")
            }

            HStack {
                if !model.savedFiles.isEmpty {
                    Button("Open in Obsidian") { model.openInObsidian() }
                        .accessibilityIdentifier("obsidian.open")
                    Button("Show in Finder") { model.revealSavedFiles() }
                        .accessibilityIdentifier("obsidian.reveal")
                }
                Spacer()
                if model.savedFiles.isEmpty {
                    Button("Cancel", role: .cancel, action: dismiss).keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("obsidian.cancel")
                }
                Button(model.isSaving ? "Saving…" : (model.savedFiles.isEmpty ? "Save" : "Save Again")) {
                    Task {
                        await model.save(notes: notes, includeTranscript: model.includeTranscript && canIncludeTranscript)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(model.vaultFolder == nil || model.isSaving || !model.canSave(notes: notes))
                .accessibilityIdentifier("obsidian.save")
                if !model.savedFiles.isEmpty {
                    Button("Done", action: dismiss)
                        .accessibilityIdentifier("obsidian.done")
                }
            }
        }
        .padding(DSSpacing.lg)
        .frame(width: 560)
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            Task { await model.chooseVault(url) }
        }
        .sheet(isPresented: $choosingDestination) {
            ObsidianFolderPicker(model: model) { choosingDestination = false }
        }
        .confirmationDialog(
            "A note with this name already exists", isPresented: $model.hasCollision, titleVisibility: .visible
        ) {
            Button("Replace Existing Note", role: .destructive) {
                Task { await model.replaceExisting() }
            }
            .accessibilityIdentifier("obsidian.replace")
            Button("Save as a New Copy") { Task { await model.saveNewCopy() } }
                .accessibilityIdentifier("obsidian.newCopy")
            Button("Cancel", role: .cancel) { model.cancelCollision() }
                .accessibilityIdentifier("obsidian.collisionCancel")
        } message: {
            Text("Earmark will not overwrite files unless you choose Replace. Saving a new copy adds a number to the filename.")
        }
        .task { await model.load() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("obsidian.exportSheet")
    }
}

private struct ObsidianFolderPicker: View {
    @Bindable var model: ObsidianExportModel
    let dismiss: () -> Void
    @State private var currentPath = ""
    @State private var newFolderName = ""
    @State private var showingNewFolder = false

    var body: some View {
        NavigationStack {
            List {
                Section("Current folder") {
                    Button {
                        Task {
                            await model.selectDestinationSubfolder(currentPath)
                            if model.errorMessage == nil { dismiss() }
                        }
                    } label: {
                        Label(currentPath.isEmpty ? "Use vault root" : "Use \(currentPath)", systemImage: "checkmark.circle")
                    }
                    .accessibilityIdentifier("obsidian.useCurrentFolder")
                }
                Section("Folders") {
                    if !currentPath.isEmpty {
                        Button {
                            currentPath = currentPath.split(separator: "/").dropLast().joined(separator: "/")
                        } label: {
                            Label("Back", systemImage: "arrow.turn.up.left")
                        }
                        .accessibilityIdentifier("obsidian.folderBack")
                    }
                    let folders = model.childFolders(in: currentPath)
                    if folders.isEmpty {
                        Text("No folders here yet.").foregroundStyle(DSColor.secondaryText)
                    } else {
                        ForEach(folders) { folder in
                            Button {
                                currentPath = folder.relativePath
                            } label: {
                                Label(folder.name, systemImage: DSSymbol.folder.systemImageName)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("obsidian.folder.\(folder.relativePath)")
                        }
                    }
                }
            }
            .navigationTitle("Choose Obsidian Folder")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("obsidian.folderCancel")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("New Folder") { showingNewFolder = true }
                        .accessibilityIdentifier("obsidian.newFolder")
                }
            }
            .alert("Create Folder", isPresented: $showingNewFolder) {
                TextField("Folder name", text: $newFolderName)
                    .accessibilityIdentifier("obsidian.newFolderName")
                Button("Create") {
                    let name = newFolderName
                    Task {
                        do {
                            currentPath = try await model.createSubfolder(named: name, in: currentPath)
                            newFolderName = ""
                        } catch {
                            model.reportFolderCreationError(error)
                        }
                    }
                }
                .accessibilityIdentifier("obsidian.newFolderCreate")
                Button("Cancel", role: .cancel) { newFolderName = "" }
                    .accessibilityIdentifier("obsidian.newFolderCancel")
            } message: {
                Text("Create a folder inside \(currentPath.isEmpty ? "the vault root" : currentPath).")
            }
        }
        .frame(minWidth: 440, minHeight: 420)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("obsidian.folderPicker")
    }
}
