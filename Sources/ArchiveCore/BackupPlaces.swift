import Foundation

/// A cloud-synced folder offered as the backup destination.
///
/// The archive itself stays on the Mac, always: a live SQLite file in a
/// synced folder gets uploaded mid-write, overwritten by another Mac's copy,
/// or evicted to save space. The cloud gets checked snapshots instead, and
/// this is where setup suggests putting them, so that for most people
/// "backed up off this Mac" takes no decision at all.
public struct CloudFolder: Equatable, Sendable {
    /// "iCloud Drive → Meeting Archive Backups"
    public let display: String
    public let url: URL
    /// "iCloud Drive", "Google Drive": who else holds the copies.
    public let service: String

    public init(display: String, url: URL, service: String) {
        self.display = display
        self.url = url
        self.service = service
    }

    public static let folderName = "Meeting Archive Backups"
    /// The App Store build's own iCloud container. Its Documents folder shows
    /// in iCloud Drive as "Meeting Archive" (Info.plist NSUbiquitousContainers).
    public static let iCloudContainer = "iCloud.com.kanetechgroup.MeetingArchive"
    static let iCloudDriveFolder = "Library/Mobile Documents/com~apple~CloudDocs"
    static let containerFolder = "Library/Mobile Documents/iCloud~com~kanetechgroup~MeetingArchive/Documents"

    /// The suggestion, in this order:
    ///
    /// 1. **iCloud Drive.** Every Mac has it, most people have it on, and
    ///    writing there asks nothing of anyone. In the App Store build it is
    ///    the app's own iCloud folder (`ubiquity`), which needs no Open panel
    ///    either; nil there means the user isn't signed in to iCloud or has
    ///    iCloud Drive off.
    /// 2. The first other cloud drive macOS has mounted under
    ///    ~/Library/CloudStorage: Google Drive, Dropbox, OneDrive, Box. Not in
    ///    the App Store build, which may not look there until the user picks it.
    ///
    /// The checks are passed in so the rule can be tested without a Mac's
    /// real folders.
    public static func suggest(home: URL, sandboxed: Bool, ubiquity: URL?,
                               isFolder: (URL) -> Bool, list: (URL) -> [String]) -> CloudFolder? {
        if sandboxed {
            guard let ubiquity else { return nil }
            return CloudFolder(display: "iCloud Drive → Meeting Archive → Backups",
                               url: ubiquity.appendingPathComponent("Documents/Backups"), service: "iCloud Drive")
        }
        let iCloud = home.appendingPathComponent(iCloudDriveFolder)
        if isFolder(iCloud) {
            return CloudFolder(display: "iCloud Drive → \(folderName)", url: iCloud.appendingPathComponent(folderName),
                               service: "iCloud Drive")
        }
        let root = home.appendingPathComponent("Library/CloudStorage")
        for name in list(root).filter({ !$0.hasPrefix(".") }).sorted() {
            let drive = root.appendingPathComponent(name)
            guard isFolder(drive) else { continue }
            // The folder is "GoogleDrive-you@example.com"; show the service, not the account.
            let service = CloudService.name(forPath: drive.path) ?? name
            // Google Drive's own files live one level down, in "My Drive";
            // a folder beside it is not synced.
            let myDrive = drive.appendingPathComponent("My Drive")
            if isFolder(myDrive) {
                return CloudFolder(display: "\(service) → My Drive/\(folderName)",
                                   url: myDrive.appendingPathComponent(folderName), service: service)
            }
            return CloudFolder(display: "\(service) → \(folderName)", url: drive.appendingPathComponent(folderName),
                               service: service)
        }
        return nil
    }

    /// `suggest` with this Mac's real folders. Async because finding the
    /// iCloud container can wait on iCloud itself, and must never do that on
    /// the main thread.
    public static func detect(_ environment: AppEnvironment) async -> CloudFolder? {
        let sandboxed = environment.sandboxed && !environment.usesTestHome
        let ubiquity = sandboxed ? await ubiquityContainer() : nil
        return suggest(home: environment.realHome, sandboxed: sandboxed, ubiquity: ubiquity,
                       isFolder: { url in
                           var isDirectory: ObjCBool = false
                           return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                               && isDirectory.boolValue
                       },
                       list: { (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? [] })
    }

    /// The app's iCloud container, or nil without iCloud. Asking is also what
    /// opens the container to a sandboxed app for this launch, so the app asks
    /// once at start-up before any backup can be due.
    public static func ubiquityContainer() async -> URL? {
        await Task.detached { FileManager.default.url(forUbiquityContainerIdentifier: iCloudContainer) }.value
    }

    /// "iCloud Drive › Meeting Archive › Backups" for a path inside iCloud,
    /// or nil for anywhere else.
    public static func friendlyPath(_ path: String, home: String) -> String? {
        let pairs = [(home + "/" + containerFolder, "iCloud Drive › Meeting Archive"),
                     (home + "/" + iCloudDriveFolder, "iCloud Drive")]
        for (prefix, name) in pairs where path == prefix || path.hasPrefix(prefix + "/") {
            let rest = path.dropFirst(prefix.count).split(separator: "/").map(String.init)
            return ([name] + rest).joined(separator: " › ")
        }
        return nil
    }

    /// Make sure an iCloud file is on this Mac before it is read. A new Mac
    /// sees the names of the backups in iCloud before it has their contents.
    /// Does nothing for a file that isn't in iCloud. Gives up after `limit`.
    public static func ensureDownloaded(_ url: URL, limit: TimeInterval = 300) async throws {
        let keys: Set<URLResourceKey> = [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]
        guard (try? url.resourceValues(forKeys: keys))?.isUbiquitousItem == true else { return }
        try FileManager.default.startDownloadingUbiquitousItem(at: url)
        let deadline = Date().addingTimeInterval(limit)
        while Date() < deadline {
            var fresh = url
            fresh.removeAllCachedResourceValues()
            if (try? fresh.resourceValues(forKeys: keys))?.ubiquitousItemDownloadingStatus == .current { return }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        throw ArchiveError.backupFailed("The backup is still downloading from iCloud. Try again in a few minutes.")
    }
}
