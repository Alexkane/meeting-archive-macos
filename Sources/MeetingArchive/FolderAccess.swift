import AppKit
import ArchiveCore

/// Folders outside the App Store build's sandbox, opened with the user's
/// permission (`AppEnvironment.sandboxed`).
///
/// A sandboxed app may touch a folder outside its own only after the user has
/// picked it in an Open panel. That permission lasts until the app quits; a
/// "security-scoped bookmark" saved with the settings brings it back on the
/// next launch, for as long as the folder exists. Outside the sandbox none of
/// this is needed, and every call here does nothing but run what it is given.
@MainActor
enum FolderAccess {
    enum Place: String {
        /// Where nightly backups go.
        case backups = "backupFolderBookmark"
        /// `~/Library/Application Support/Claude`. The folder, not the
        /// settings file in it: writing the file safely means making a new
        /// one beside it and renaming it into place, and the first connect
        /// also leaves a copy of the old file there.
        case claude = "claudeFolderBookmark"
    }

    /// The user closed the Open panel without choosing. Not an error to show.
    struct Cancelled: Error {}

    /// Keep the permission the user just gave for `url`.
    static func remember(_ url: URL, for place: Place, settings: AppSettings) {
        guard settings.isAppStoreBuild,
              let data = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil,
                                               relativeTo: nil)
        else { return }
        settings.defaults.set(data, forKey: place.rawValue)
    }

    static func forget(_ place: Place, settings: AppSettings) {
        settings.defaults.removeObject(forKey: place.rawValue)
    }

    /// True outside the sandbox, or when permission for `place` was given.
    static func has(_ place: Place, settings: AppSettings) -> Bool {
        !settings.isAppStoreBuild || settings.defaults.data(forKey: place.rawValue) != nil
    }

    /// Run `body` while `place` is open. Without a saved permission (or with
    /// one for a folder since deleted) it runs anyway, and whatever it touches
    /// fails with the system's "not permitted", which the caller reports.
    static func with<T>(_ place: Place, settings: AppSettings, _ body: () throws -> T) rethrows -> T {
        let url = open(place, settings: settings)
        defer { url?.stopAccessingSecurityScopedResource() }
        return try body()
    }

    static func with<T>(_ place: Place, settings: AppSettings, _ body: () async throws -> T) async rethrows -> T {
        let url = open(place, settings: settings)
        defer { url?.stopAccessingSecurityScopedResource() }
        return try await body()
    }

    private static func open(_ place: Place, settings: AppSettings) -> URL? {
        guard settings.isAppStoreBuild, let data = settings.defaults.data(forKey: place.rawValue) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil,
                                 bookmarkDataIsStale: &stale),
              url.startAccessingSecurityScopedResource()
        else { return nil }
        // Stale means the folder moved or was renamed but is still found;
        // saving a fresh one keeps it working after the next move too.
        if stale { remember(url, for: place, settings: settings) }
        return url
    }
}
