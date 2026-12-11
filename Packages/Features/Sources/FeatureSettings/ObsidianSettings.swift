import AppCore
import DesignSystem
import FeatureSupport
import Foundation
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
public final class ObsidianSettingsModel {
    private(set) var folder: URL?
    private(set) var isUsingCLI = false
    private(set) var isRefreshing = false
    private(set) var unusedManualFolder: URL?
    private(set) var errorMessage: String?
    @ObservationIgnored private let store: any SettingsStore

    public init(store: any SettingsStore) { self.store = store }

    var displayPath: String? { folder.map(Self.display) }
    var unusedManualPath: String? { unusedManualFolder.map(Self.display) }

    private static func display(_ url: URL) -> String { (url.path as NSString).abbreviatingWithTildeInPath }

    func load() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let location = await ObsidianVaultLocator.locate(store: store)
        folder = location.folder
        isUsingCLI = location.isUsingCLI
        unusedManualFolder = location.unusedManualFolder
        // With no folder at all, explain why the CLI did not work. Otherwise show only a problem with the saved folder.
        errorMessage = location.folder == nil ? (location.folderError ?? location.cliError) : location.folderError
    }

    func choose(_ url: URL) async {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            errorMessage = "Choose an available folder inside your Obsidian vault."
            return
        }
        do {
            let bookmark = try ObsidianVaultAccess.bookmark(for: url)
            await store.set(bookmark, for: SettingsKey.obsidianVaultBookmark)
            await load()
        } catch {
            errorMessage = "Earmark couldn’t remember this folder. Check its permissions, then choose it again."
        }
    }

    func forget() async {
        await store.set(Data(), for: SettingsKey.obsidianVaultBookmark)
        await load()
    }
}

/// The Obsidian section of Settings → Export Defaults.
struct ObsidianSettingsSection: View {
    let model: ObsidianSettingsModel
    @State private var choosingFolder = false

    var body: some View {
        Section("Obsidian") {
            LabeledContent(model.isUsingCLI ? "Active vault" : "Folder") {
                Text(model.displayPath ?? "No vault connected")
                    .foregroundStyle(DSColor.secondaryText)
                    .lineLimit(2).truncationMode(.middle)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("settings.obsidian.location")
            }
            HStack {
                Button(model.isRefreshing ? "Refreshing…" : "Refresh") { Task { await model.load() } }
                    .disabled(model.isRefreshing)
                    .accessibilityIdentifier("settings.obsidian.refresh")
                if !model.isUsingCLI {
                    Button(model.folder == nil ? "Choose Vault or Folder…" : "Change…") { choosingFolder = true }
                        .accessibilityIdentifier("settings.obsidian.choose")
                    if model.folder != nil {
                        Button("Forget Location", role: .destructive) { Task { await model.forget() } }
                            .accessibilityIdentifier("settings.obsidian.forget")
                    }
                }
            }
            Text(model.isUsingCLI
                ? "Connected through Obsidian’s official local CLI. Earmark saves into the active vault, so switch vaults in Obsidian before saving to another one. Choose the folder inside it when you save a note."
                : "Open Obsidian and enable Command line interface in Settings → General for automatic active-vault connection. You can also choose a vault folder manually. Earmark creates Summary and Transcript subfolders there. Nothing is sent to Obsidian online.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
            if let unused = model.unusedManualPath {
                Label("The folder you chose, \(unused), is not used while Obsidian’s CLI is connected.", systemImage: "info.circle")
                    .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                    .accessibilityIdentifier("settings.obsidian.unusedFolder")
            }
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(DSTypography.caption).foregroundStyle(DSColor.danger)
                    .accessibilityIdentifier("settings.obsidian.error")
            }
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            Task { await model.choose(url) }
        }
        .task { await model.load() }
    }
}
