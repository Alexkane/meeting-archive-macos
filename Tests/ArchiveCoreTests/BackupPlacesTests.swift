import Foundation
import Testing
@testable import ArchiveCore

@Suite struct WhereBackupsGo {
    private let home = URL(fileURLWithPath: "/Users/pat")

    private func suggest(_ folders: [String], sandboxed: Bool = false, ubiquity: URL? = nil) -> CloudFolder? {
        let present = Set(folders.map { home.appendingPathComponent($0).path })
        return CloudFolder.suggest(home: home, sandboxed: sandboxed, ubiquity: ubiquity,
                                   isFolder: { present.contains($0.path) },
                                   list: { root in
                                       present.compactMap { path -> String? in
                                           let parent = (path as NSString).deletingLastPathComponent
                                           return parent == root.path ? (path as NSString).lastPathComponent : nil
                                       }
                                   })
    }

    @Test func iCloudDriveComesFirst() {
        let found = suggest(["Library/Mobile Documents/com~apple~CloudDocs", "Library/CloudStorage/GoogleDrive-pat@x.com",
                             "Library/CloudStorage/GoogleDrive-pat@x.com/My Drive"])
        #expect(found?.service == "iCloud Drive")
        #expect(found?.url.path == "/Users/pat/Library/Mobile Documents/com~apple~CloudDocs/Meeting Archive Backups")
    }

    @Test func thenTheMountedCloudDrives() {
        let google = suggest(["Library/CloudStorage/GoogleDrive-pat@x.com", "Library/CloudStorage/GoogleDrive-pat@x.com/My Drive"])
        #expect(google?.service == "Google Drive")
        #expect(google?.url.path.hasSuffix("My Drive/Meeting Archive Backups") == true)
        #expect(suggest(["Library/CloudStorage/Dropbox"])?.display == "Dropbox → Meeting Archive Backups")
        #expect(suggest([]) == nil)
    }

    /// The App Store build may not look in other folders, and uses its own
    /// iCloud folder, which needs no permission. Without iCloud it suggests nothing.
    @Test func theAppStoreBuildUsesItsOwnICloudFolder() {
        let container = URL(fileURLWithPath: "/Users/pat/Library/Mobile Documents/iCloud~com~kanetechgroup~MeetingArchive")
        let found = suggest(["Library/Mobile Documents/com~apple~CloudDocs"], sandboxed: true, ubiquity: container)
        #expect(found?.url.path == container.path + "/Documents/Backups")
        #expect(found?.service == "iCloud Drive")
        #expect(suggest(["Library/Mobile Documents/com~apple~CloudDocs", "Library/CloudStorage/Dropbox"],
                        sandboxed: true, ubiquity: nil) == nil)
    }

    @Test func iCloudFoldersAreNamedAsPeopleSayThem() {
        #expect(CloudFolder.friendlyPath("/Users/pat/Library/Mobile Documents/iCloud~com~kanetechgroup~MeetingArchive/Documents/Backups",
                                         home: "/Users/pat") == "iCloud Drive › Meeting Archive › Backups")
        #expect(CloudFolder.friendlyPath("/Users/pat/Library/Mobile Documents/com~apple~CloudDocs/Meeting Archive Backups",
                                         home: "/Users/pat") == "iCloud Drive › Meeting Archive Backups")
        #expect(CloudFolder.friendlyPath("/Users/pat/Dropbox/x", home: "/Users/pat") == nil)
    }
}

@Suite struct TheLatestCopy {
    @Test func replacesItselfAndIsNeverPruned() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        let folder = scratch.file("bk")
        let tight = Retention(daily: 1, weekly: 0, monthly: 0)
        let first = try await store.backup(to: folder, retention: tight, createDestination: true, latest: true)
        #expect(first.lastPathComponent == "meetings-latest.db.gz")
        try await store.sync(source: "t", meetings: [meeting(text: "added later")])
        let second = try await store.backup(to: folder, retention: tight, latest: true)
        #expect(second == first)
        let unpacked = scratch.file("check.db")
        try Gzip.decompress(second, to: unpacked)
        #expect(try count(unpacked, "meetings") == 4)                  // replaced, with the newer content
        for day in [10, 11, 12] {
            try await store.backup(to: folder, retention: tight, now: Timestamp(iso: "2026-06-\(day)T03:17:00Z")!)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(names.contains("meetings-latest.db.gz"))               // pruning left it alone
        #expect(names.filter { $0.hasPrefix("meetings-2026") }.count == 1)
    }

    @Test func theNewestBackupIsWhicheverIsNewer() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        let folder = scratch.file("bk")
        #expect(ArchiveStore.newestBackup(in: folder, stem: "meetings") == nil)
        let dated = try await store.backup(to: folder, createDestination: true, now: Timestamp(iso: "2026-06-10T03:17:00Z")!)
        #expect(ArchiveStore.newestBackup(in: folder, stem: "meetings")?.url == dated)
        let latest = try await store.backup(to: folder, latest: true)   // written now: newer than 10 June
        #expect(ArchiveStore.newestBackup(in: folder, stem: "meetings")?.url == latest)
        let later = try await store.backup(to: folder, now: Timestamp(Date().addingTimeInterval(86_400)))
        #expect(ArchiveStore.newestBackup(in: folder, stem: "meetings")?.url == later)
        // Another archive's backups in the same folder are not this one's.
        #expect(ArchiveStore.newestBackup(in: folder, stem: "other") == nil)
    }

    @Test func dueWithinTheHourOfAChangeAndNotOtherwise() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func at(_ minutesAgo: Double?) -> Date? { minutesAgo.map { now.addingTimeInterval(-$0 * 60) } }
        #expect(!Schedule.latestCopyDue(changed: nil, lastCopy: nil, now: now))            // nothing changed
        #expect(Schedule.latestCopyDue(changed: at(1), lastCopy: nil, now: now))            // first change: now
        #expect(Schedule.latestCopyDue(changed: at(1), lastCopy: at(61), now: now))         // an hour since the last
        #expect(!Schedule.latestCopyDue(changed: at(1), lastCopy: at(20), now: now))        // waits out the hour
        #expect(!Schedule.latestCopyDue(changed: at(90), lastCopy: at(70), now: now))       // copied since the change
    }
}
