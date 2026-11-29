import Foundation
import Testing
@testable import ArchiveCore

/// The App Store build runs sandboxed: the app and the helper Claude starts
/// each have a private container, and only the App Group folder is shared.
/// Anything both must reach has to be there, or the helper simply doesn't
/// find it (no error: an empty archive, a "not running" app).
@Suite struct TheAppStoreBuild {
    private let sandboxed = AppEnvironment(variables: ["APP_SANDBOX_CONTAINER_ID": "com.kanetechgroup.MeetingArchive"])

    @Test func everythingTheHelperNeedsIsInTheSharedFolder() {
        let env = sandboxed
        #expect(env.sandboxed && env.isAppStoreBuild)
        #expect(env.shared.path.hasSuffix("Library/Group Containers/\(AppInfo.appGroup)"))
        for shared in [env.defaultArchiveURL, env.activityLogURL, AppPresence.url(env)] {
            #expect(shared.path.hasPrefix(env.shared.path), "\(shared.path)")
        }
        #expect(env.defaultsSuite == AppInfo.appGroup)
    }

    @Test func whatBelongsToTheUserIsInTheirRealHome() {
        let env = sandboxed
        #expect(env.claudeConfigURL.path == env.realHome.path + "/Library/Application Support/Claude/claude_desktop_config.json")
        #expect(env.cloudStorageURL.path == env.realHome.path + "/Library/CloudStorage")
        #expect(!env.realHome.path.contains("/Library/Containers/"))
    }

    /// A path from outside can't be opened in the sandbox, and a file the
    /// helper can't reach must not become "the archive" or "the log".
    @Test func overridesFromOutsideAreIgnored() {
        let env = AppEnvironment(variables: ["APP_SANDBOX_CONTAINER_ID": "x", "MEETING_ARCHIVE_DB": "/tmp/elsewhere.db",
                                             "MEETING_ARCHIVE_ACTIVITY_LOG": "/tmp/elsewhere.jsonl"])
        #expect(env.archiveOverride == nil)
        #expect(env.activityLogURL.path.hasPrefix(env.shared.path))
    }

    /// A drill in the sandbox puts its home inside the App Group folder, the
    /// one place both sandboxed processes can reach; everything follows it.
    @Test func aTestHomeIsTheSharedFolder() {
        let home = "/tmp/Group Containers/\(AppInfo.appGroup)/drill"
        let env = AppEnvironment(variables: ["APP_SANDBOX_CONTAINER_ID": "x", "MEETING_ARCHIVE_HOME": home])
        #expect(env.shared.path == home && env.realHome.path == home)
        #expect(env.defaultArchiveURL.path == home + "/MeetingArchive/meetings.db")
        #expect(AppPresence.url(env).path.hasPrefix(home))
    }

    @Test func boughtOutrightThereIsNoTrialAndNoKey() {
        let defaults = UserDefaults(suiteName: "ma-tests-\(UUID().uuidString)")!
        let store = AppSettings(defaults: defaults, isAppStoreBuild: true)
        store.set(Date(timeIntervalSince1970: 0), for: AppSettings.LicenseKey.trialStarted)   // a trial long over
        #expect(store.entitlement() == .appStore)
        #expect(store.entitlement().allowsSync)
        #expect(AppSettings(defaults: defaults).entitlement() == .expired)   // the same settings, sold directly
    }

    /// Outside the sandbox nothing moves: the direct download and the CLI
    /// keep sharing ~/MeetingArchive/meetings.db.
    @Test func theDirectDownloadIsUnchanged() {
        let env = AppEnvironment(variables: [:])
        #expect(!env.sandboxed && !env.isAppStoreBuild)
        #expect(env.shared == env.home && env.realHome.path == env.home.path)
        #expect(env.defaultArchiveURL.path == env.home.path + "/MeetingArchive/meetings.db")
        #expect(env.defaultsSuite == AppInfo.bundleID)
    }
}
