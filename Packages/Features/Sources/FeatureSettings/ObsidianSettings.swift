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
    private(set) var errorMessage: String?
    @ObservationIgnored private let store: any SettingsStore

    public init(store: any SettingsStore) { self.store = store }

    var displayPath: String? {
        guard let folder else { return nil }
        return (folder.path as NSString).abbreviatingWithTildeInPath
    }

    func load() async {
        var cliError: String?
        do {
            let activeVault = try await ObsidianCLI.activeVault()
            folder = activeVault
            isUsingCLI = true
            errorMessage = nil
            return
        } catch {
            cliError = error.localizedDescription
        }
        isUsingCLI = false
        var bookmark = await store.value(for: SettingsKey.obsidianVaultBookmark, as: Data.self)
        if bookmark == nil || bookmark?.isEmpty == true,
            let legacy = await store.value(for: SettingsKey.obsidianVaultLegacyPath, as: String.self), !legacy.isEmpty
        {
            let legacyURL = URL(fileURLWithPath: legacy, isDirectory: true)
            if let migrated = try? ObsidianVaultAccess.bookmark(for: legacyURL) {
                bookmark = migrated
                await store.set(migrated, for: SettingsKey.obsidianVaultBookmark)
            }
        }
        guard let bookmark, !bookmark.isEmpty else {
            folder = nil
            errorMessage = cliError
            return
        }
        do {
            let resolved = try ObsidianVaultAccess.resolve(bookmark)
            let access = resolved.folder.startAccessingSecurityScopedResource()
            defer { if access { resolved.folder.stopAccessingSecurityScopedResource() } }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolved.folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                folder = nil
                errorMessage = "This folder is unavailable. Choose it again to reconnect Earmark to Obsidian."
                return
            }
            folder = resolved.folder
            errorMessage = cliError
            if resolved.isStale, let refreshed = try? ObsidianVaultAccess.bookmark(for: resolved.folder) {
                await store.set(refreshed, for: SettingsKey.obsidianVaultBookmark)
            }
        } catch {
            folder = nil
            errorMessage = "This folder can’t be opened. Choose it again to reconnect Earmark to Obsidian."
        }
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
            folder = url
            isUsingCLI = false
            errorMessage = nil
        } catch {
            errorMessage = "Earmark couldn’t remember this folder. Check its permissions, then choose it again."
        }
    }

    func forget() async {
        await store.set(Data(), for: SettingsKey.obsidianVaultBookmark)
        await store.set("", for: SettingsKey.obsidianVaultLegacyPath)
        folder = nil
        errorMessage = nil
    }
}

struct ObsidianSettingsView: View {
    let model: ObsidianSettingsModel
    @State private var choosingFolder = false

    var body: some View {
        Form {
            Section("Save to Obsidian") {
                LabeledContent("Folder") {
                    Text(model.displayPath ?? "No vault connected")
                        .foregroundStyle(DSColor.secondaryText)
                        .lineLimit(2).truncationMode(.middle)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("settings.obsidian.location")
                }
                HStack {
                    if model.isUsingCLI {
                        Button("Refresh active vault") { Task { await model.load() } }
                            .accessibilityIdentifier("settings.obsidian.refresh")
                    } else {
                        Button(model.folder == nil ? "Choose Vault or Folder…" : "Change…") { choosingFolder = true }
                            .accessibilityIdentifier("settings.obsidian.choose")
                    }
                    if model.folder != nil && !model.isUsingCLI {
                        Button("Forget Location", role: .destructive) { Task { await model.forget() } }
                            .accessibilityIdentifier("settings.obsidian.forget")
                    }
                }
                Text(model.isUsingCLI
                    ? "Connected through Obsidian’s official local CLI. Earmark uses the active vault, so there is no path to choose. Switch vaults in Obsidian before saving to another vault."
                    : "Open Obsidian and enable Command line interface in Settings → General for automatic active-vault connection. You can also choose a vault folder manually. Earmark creates Summary and Transcript subfolders here. Nothing is sent to Obsidian online.")
                .font(DSTypography.caption).foregroundStyle(DSColor.secondaryText)
                if let error = model.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(DSTypography.caption).foregroundStyle(DSColor.danger)
                        .accessibilityIdentifier("settings.obsidian.error")
                }
            }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result else { return }
            Task { await model.choose(url) }
        }
        .task { await model.load() }
    }
}
