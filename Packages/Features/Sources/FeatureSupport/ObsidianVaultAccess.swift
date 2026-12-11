import Foundation

/// Security-scoped access to a user-selected Obsidian folder. The app stores only this bookmark, not a library path.
public enum ObsidianVaultAccess {
    public static func bookmark(for folder: URL) throws -> Data {
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        return try folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// Returns the folder and whether its bookmark needs refreshing.
    public static func resolve(_ data: Data) throws -> (folder: URL, isStale: Bool) {
        var stale = false
        let url = try URL(
            resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI], relativeTo: nil,
            bookmarkDataIsStale: &stale)
        return (url, stale)
    }
}
