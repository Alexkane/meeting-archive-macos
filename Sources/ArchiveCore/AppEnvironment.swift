import Foundation

public enum AppInfo {
    /// The app's version. scripts/build-app.sh reads this line to fill in
    /// Info.plist, and the MCP helper reports it as `serverInfo.version`.
    public static let version = "1.0.0"
    public static let bundleID = "com.kanetechgroup.MeetingArchive"
    public static let name = "Meeting Archive"
}

/// Where things live on this Mac, resolved once from the process environment.
///
/// `MEETING_ARCHIVE_HOME` points everything at a stand-in home folder: the
/// default archive, Claude's config file, the cloud-storage scan, settings and
/// credentials. It exists so the app can be launched and driven end to end, and
/// the failure drills in MACOS_APP §8.5 rehearsed, without touching the real
/// archive, the real Claude config or the Keychain. With it set, credentials
/// are kept in a file under that folder and `MEETING_ARCHIVE_GRANOLA_URL` may
/// name a stand-in Granola server.
public struct AppEnvironment: Sendable {
    public let variables: [String: String]
    public let home: URL
    /// True when `MEETING_ARCHIVE_HOME` is set.
    public let usesTestHome: Bool

    public init(variables: [String: String]) {
        self.variables = variables
        if let path = variables["MEETING_ARCHIVE_HOME"], !path.isEmpty {
            home = URL(fileURLWithPath: path)
            usesTestHome = true
        } else {
            home = FileManager.default.homeDirectoryForCurrentUser
            usesTestHome = false
        }
    }

    public static let current = AppEnvironment(variables: ProcessInfo.processInfo.environment)

    /// `~/MeetingArchive/meetings.db`: the CLI's default, so an existing
    /// archive is picked up with no migration (SPEC §2.1).
    public var defaultArchiveURL: URL {
        home.appendingPathComponent("MeetingArchive/meetings.db")
    }

    /// `MEETING_ARCHIVE_DB`, which the CLI honours too (SPEC §2.1).
    ///
    /// Ignored with a test home. A developer who exports this for the CLI (its
    /// README suggests it) and ran `make tour` had the tour's stand-in Granola
    /// meetings synced into their real archive: the override was read before
    /// the test home was.
    public var archiveOverride: URL? {
        guard !usesTestHome, let path = variables["MEETING_ARCHIVE_DB"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    public var claudeConfigURL: URL {
        home.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
    }

    public var cloudStorageURL: URL { home.appendingPathComponent("Library/CloudStorage") }

    /// What assistants have asked the helper for (`ActivityLog`). With the
    /// app's own data rather than beside the archive: the archive's folder is
    /// the user's to copy and share, and this file names what they searched for.
    public var activityLogURL: URL {
        // SPEC §8.1: the same variable the CLI honours, so one setting moves
        // (or, when empty, turns off) the log for both.
        if let override = variables["MEETING_ARCHIVE_ACTIVITY_LOG"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath)
        }
        return home.appendingPathComponent("Library/Application Support/Meeting Archive/assistant-activity.jsonl")
    }

    /// False when `MEETING_ARCHIVE_ACTIVITY_LOG` is set to an empty string (SPEC §8.1).
    public var activityLogEnabled: Bool { variables["MEETING_ARCHIVE_ACTIVITY_LOG"] != "" }

    /// The CLI's nightly launchd job, if the user installed it (MACOS_APP §6.6).
    public var cliNightlyPlistURL: URL {
        home.appendingPathComponent("Library/LaunchAgents/com.meeting-archive.nightly.plist")
    }

    public var defaultsSuite: String {
        usesTestHome ? AppInfo.bundleID + ".testhome" : AppInfo.bundleID
    }

    /// Granola's API. Overridable only with a test home: there the key comes
    /// from a file, so a stray environment variable can never send the real
    /// Keychain key to another server.
    public var granolaBaseURL: String {
        if usesTestHome, let url = variables["MEETING_ARCHIVE_GRANOLA_URL"], !url.isEmpty { return url }
        return GranolaClient.defaultBaseURL
    }
}

/// The app's settings, shared with the MCP helper.
///
/// The helper is a separate process (Claude launches it), so it can't be handed
/// the archive location; it reads the same defaults domain the app writes
/// (MACOS_APP §6.4).
public struct AppSettings: @unchecked Sendable {   // UserDefaults is documented thread-safe
    public let defaults: UserDefaults

    public init(environment: AppEnvironment = .current) {
        let suite = environment.defaultsSuite
        // Inside the app its own domain IS the suite, and UserDefaults refuses
        // a suite named after the main bundle; the helper has no bundle id and
        // must name the suite to reach the same domain.
        if Bundle.main.bundleIdentifier == suite {
            defaults = .standard
        } else {
            defaults = UserDefaults(suiteName: suite) ?? .standard
        }
    }

    /// For tests: settings over a throwaway defaults domain.
    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public enum Key {
        public static let archivePath = "archivePath"
        public static let onboardingComplete = "onboardingComplete"
        public static let backupFolder = "backupFolder"
        public static let retainDaily = "retainDaily"
        public static let retainWeekly = "retainWeekly"
        public static let retainMonthly = "retainMonthly"
        public static let syncOnRead = "syncOnRead"
        public static let syncEveryHours = "syncEveryHours"
        public static let notifyProblems = "notifyProblems"
        public static let hasConnectedClaude = "hasConnectedClaude"
        public static let lastSyncAttempt = "lastSyncAttempt"
        public static let lastBackupAttempt = "lastBackupAttempt"
        public static let lastBackupSuccess = "lastBackupSuccess"
        public static let lastBackupSize = "lastBackupSize"
        public static let lastBackupError = "lastBackupError"
        public static let granolaKeyRejected = "granolaKeyRejected"
        public static let notifiedProblems = "notifiedProblems"
        public static let keepRunning = "keepRunning"
        public static let quitByUser = "quitByUser"
    }

    public var archivePath: String? {
        get { defaults.string(forKey: Key.archivePath) }
        nonmutating set { defaults.set(newValue, forKey: Key.archivePath) }
    }

    /// The archive to use: `MEETING_ARCHIVE_DB`, then the location chosen in
    /// the app, then the CLI's default path.
    public func archiveURL(_ environment: AppEnvironment = .current) -> URL {
        if let override = environment.archiveOverride { return override }
        if let path = archivePath, !path.isEmpty { return URL(fileURLWithPath: path) }
        return environment.defaultArchiveURL
    }

    public var onboardingComplete: Bool {
        get { defaults.bool(forKey: Key.onboardingComplete) }
        nonmutating set { defaults.set(newValue, forKey: Key.onboardingComplete) }
    }

    public var backupFolder: String? {
        get { defaults.string(forKey: Key.backupFolder) }
        nonmutating set { defaults.set(newValue, forKey: Key.backupFolder) }
    }

    public var retention: Retention {
        get {
            func value(_ key: String, _ fallback: Int) -> Int {
                defaults.object(forKey: key) == nil ? fallback : defaults.integer(forKey: key)
            }
            return Retention(daily: value(Key.retainDaily, 7), weekly: value(Key.retainWeekly, 4),
                             monthly: value(Key.retainMonthly, 12))
        }
        nonmutating set {
            defaults.set(newValue.daily, forKey: Key.retainDaily)
            defaults.set(newValue.weekly, forKey: Key.retainWeekly)
            defaults.set(newValue.monthly, forKey: Key.retainMonthly)
        }
    }

    /// "Fetch new meetings when Claude asks". On unless turned off: an unset key reads as on.
    public var syncOnRead: Bool {
        get { defaults.object(forKey: Key.syncOnRead) == nil ? true : defaults.bool(forKey: Key.syncOnRead) }
        nonmutating set { defaults.set(newValue, forKey: Key.syncOnRead) }
    }

    /// 1 (hourly, the default) or 4.
    public var syncEveryHours: Int {
        get { defaults.integer(forKey: Key.syncEveryHours) == 4 ? 4 : 1 }
        nonmutating set { defaults.set(newValue, forKey: Key.syncEveryHours) }
    }

    public var notifyProblems: Bool {
        get { defaults.object(forKey: Key.notifyProblems) == nil ? true : defaults.bool(forKey: Key.notifyProblems) }
        nonmutating set { defaults.set(newValue, forKey: Key.notifyProblems) }
    }

    /// "Keep Meeting Archive running": open at login, and reopen if it stops
    /// without being asked to. On unless turned off.
    public var keepRunning: Bool {
        get { defaults.object(forKey: Key.keepRunning) == nil ? true : defaults.bool(forKey: Key.keepRunning) }
        nonmutating set { defaults.set(newValue, forKey: Key.keepRunning) }
    }

    /// True from the moment the user chooses Quit until the app is next
    /// opened. It is what tells a deliberate quit from a crash.
    public var quitByUser: Bool {
        get { defaults.bool(forKey: Key.quitByUser) }
        nonmutating set { defaults.set(newValue, forKey: Key.quitByUser) }
    }

    public var hasConnectedClaude: Bool {
        get { defaults.bool(forKey: Key.hasConnectedClaude) }
        nonmutating set { defaults.set(newValue, forKey: Key.hasConnectedClaude) }
    }

    public func date(_ key: String) -> Date? { defaults.object(forKey: key) as? Date }
    public func set(_ date: Date?, for key: String) { defaults.set(date, forKey: key) }
}
