import AppCore
import Foundation

/// Where Earmark will save for Obsidian right now, and why.
public struct ObsidianVaultLocation: Sendable {
    /// The vault or folder to save into, if any.
    public var folder: URL?
    /// `true` when `folder` is the active vault reported by Obsidian's CLI.
    public var isUsingCLI: Bool
    /// Why the CLI could not be used, when it could not.
    public var cliError: String?
    /// A problem with the saved fallback folder, when one is saved and unusable.
    public var folderError: String?
    /// A fallback folder the user chose that is not used because the CLI reports a different vault.
    public var unusedManualFolder: URL?
}

/// Finds the vault: the CLI's active vault first, then the folder the user chose manually.
public enum ObsidianVaultLocator {
    public static func locate(store: any SettingsStore) async -> ObsidianVaultLocation {
        let saved = await savedFolder(store: store)
        do {
            let active = try await ObsidianCLI.activeVault()
            var unused: URL?
            if let manual = saved.folder, manual.standardizedFileURL.path != active.standardizedFileURL.path { unused = manual }
            return ObsidianVaultLocation(
                folder: active, isUsingCLI: true, cliError: nil, folderError: nil, unusedManualFolder: unused)
        } catch {
            return ObsidianVaultLocation(
                folder: saved.folder, isUsingCLI: false, cliError: error.localizedDescription, folderError: saved.error,
                unusedManualFolder: nil)
        }
    }

    private static func savedFolder(store: any SettingsStore) async -> (folder: URL?, error: String?) {
        guard let bookmark = await store.value(for: SettingsKey.obsidianVaultBookmark, as: Data.self), !bookmark.isEmpty else {
            return (nil, nil)
        }
        do {
            let resolved = try ObsidianVaultAccess.resolve(bookmark)
            let access = resolved.folder.startAccessingSecurityScopedResource()
            defer { if access { resolved.folder.stopAccessingSecurityScopedResource() } }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolved.folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                return (nil, "The saved Obsidian folder is unavailable. Choose it again in Settings → Export Defaults.")
            }
            if resolved.isStale, let refreshed = try? ObsidianVaultAccess.bookmark(for: resolved.folder) {
                await store.set(refreshed, for: SettingsKey.obsidianVaultBookmark)
            }
            return (resolved.folder, nil)
        } catch {
            return (nil, "The saved Obsidian folder can’t be opened. Choose it again in Settings → Export Defaults.")
        }
    }
}
