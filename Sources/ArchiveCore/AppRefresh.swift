import Foundation

/// Sync-on-read by asking the app, instead of the helper syncing itself.
///
/// The Granola key lives in a Keychain item the app made, and macOS trusts
/// only the program that made an item to read it. The helper is a different
/// program (`meeting-archive-mcp`, inside the app). So the first time Claude
/// asked a question, the helper's own sync made macOS put up "meeting-archive-mcp
/// wants to use your confidential information stored in "granola-api-key"": a
/// dialog naming a program the user has never heard of, in the middle of
/// using Claude, and back every five minutes if they chose Deny.
///
/// The app is running whenever the helper is (it reopens it, see
/// `KeepRunning`), and the app can read its own key without asking anyone. So
/// the helper posts a request, the app syncs, and the helper answers from the
/// archive once the new run lands or its patience runs out. The key never
/// reaches the helper at all. Only when the app is NOT running does the helper
/// fall back to syncing itself (`Refresher`).
public struct AppRefresher: Sendable {
    /// The distributed notification the app listens for. A test home gets a
    /// name of its own, so a drill can never make the real app sync.
    public static func notificationName(_ environment: AppEnvironment = .current) -> String {
        let base = AppInfo.bundleID + ".refresh-requested"
        guard environment.usesTestHome else { return base }
        // FNV-1a of the folder's path: stable across processes, unlike hashValue.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in environment.home.standardizedFileURL.path.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return base + "." + String(hash, radix: 16)
    }

    /// The setting through which the app tells a sandboxed helper whether a
    /// Granola key is saved (it can't look in the Keychain itself).
    public static let keySavedKey = "granolaKeySaved"

    public enum Outcome: Equatable, Sendable {
        /// The app isn't running: the caller should sync itself.
        case appNotRunning
        /// Nothing to ask for: no key, or a sync ran moments ago.
        case notNeeded
        /// Asked, and a new run was recorded in time.
        case refreshed
        /// Asked; the app is still at it. Answer from the archive as it is.
        case stillRunning
    }

    let source: String
    let minInterval: TimeInterval
    let appRunning: @Sendable () -> Bool
    let hasKey: @Sendable () -> Bool
    /// The newest run of `source`: its row id and when it started.
    let latestRun: @Sendable () -> (id: Int64, started: Timestamp)?
    let post: @Sendable () -> Void
    let now: @Sendable () -> Timestamp
    let pause: @Sendable (TimeInterval) async -> Void

    public init(source: String = "granola", minInterval: TimeInterval = 300,
                appRunning: @escaping @Sendable () -> Bool, hasKey: @escaping @Sendable () -> Bool,
                latestRun: @escaping @Sendable () -> (id: Int64, started: Timestamp)?,
                post: @escaping @Sendable () -> Void,
                now: @escaping @Sendable () -> Timestamp = { .now() },
                pause: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
                    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                }) {
        self.source = source
        self.minInterval = minInterval
        self.appRunning = appRunning
        self.hasKey = hasKey
        self.latestRun = latestRun
        self.post = post
        self.now = now
        self.pause = pause
    }

    /// The helper's real wiring: the app's lock file, the Keychain item's
    /// existence (attributes only, which never prompts), the archive's run
    /// log, and a distributed notification.
    public static func live(environment: AppEnvironment, archiveURL: @escaping @Sendable () -> URL,
                            minInterval: TimeInterval) -> AppRefresher {
        let name = notificationName(environment)
        return AppRefresher(
            minInterval: minInterval,
            appRunning: { AppPresence.isHeld(at: AppPresence.url(environment)) },
            hasKey: {
                environment.sandboxed
                    ? AppSettings(environment: environment).defaults.bool(forKey: keySavedKey)
                    : Credentials.store(for: environment).hasGranolaKey()
            },
            latestRun: { ArchiveStore.latestRun(source: "granola", at: archiveURL()) },
            post: {
                // deliverImmediately: a menu-bar app is never "active", and
                // the default is to hold notifications until it is.
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name(name), object: nil, userInfo: nil, deliverImmediately: true)
            })
    }

    /// Ask the app for a sync if one is due, and wait up to `limit` for it.
    ///
    /// Stateless on purpose: whether a sync is due is read from the archive's
    /// own run log, which the app, the CLI and every helper share. A private
    /// "last asked" time would have each of several helpers (Claude Desktop
    /// and Claude Code each start one) asking on its own schedule.
    public func refresh(waitingAtMost limit: TimeInterval) async -> Outcome {
        guard appRunning() else { return .appNotRunning }
        guard hasKey() else { return .notNeeded }
        let before = latestRun()
        // Any run counts, failed ones too: a provider that is down must not be
        // asked again on every tool call of a conversation.
        if let before, now().seconds(since: before.started) < minInterval { return .notNeeded }
        post()
        var waited: TimeInterval = 0
        while waited < limit {
            await pause(0.1)
            waited += 0.1
            if latestRun()?.id != before?.id { return .refreshed }
        }
        return .stillRunning
    }
}

extension ArchiveStore {
    /// The newest `sync_runs` row for `source`, read through a short-lived
    /// read-only connection. Nil when there is none, or no archive yet.
    public nonisolated static func latestRun(source: String, at url: URL) -> (id: Int64, started: Timestamp)? {
        guard FileManager.default.fileExists(atPath: url.path),
              let db = try? SQLiteDatabase(path: url.path, readOnly: true) else { return nil }
        defer { db.close() }
        guard let row = try? db.run("SELECT id, started_at FROM sync_runs WHERE source = ? ORDER BY id DESC LIMIT 1",
                                    [.text(source)]).first,
              let started = row.string("started_at").flatMap(Timestamp.init(iso:)) else { return nil }
        return (row.int("id"), started)
    }
}
