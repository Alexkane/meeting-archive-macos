import AppKit
import ArchiveCore
import Network
import Observation

enum SettingsTab: Hashable {
    case sources, backups, claude, privacy, general, license
}

/// The one object the UI watches (MACOS_APP §4): per-source status, backup
/// status, Claude's connection, the licence and overall health. It also owns
/// the schedule: when to sync, when to back up, and when to say something.
///
/// The app is quiet by default. Nothing here shows UI or posts a notification
/// for normal operation; `problems` is the only thing that ever asks for the
/// user's attention.
@MainActor
@Observable
final class Syncer {
    static let shared = Syncer()

    let environment = AppEnvironment.current
    let settings: AppSettings

    private(set) var store: ArchiveStore?
    private(set) var archiveURL: URL
    private(set) var archiveError: String?
    private(set) var sources: [SourceStats] = []
    /// Meetings in each of the last 26 weeks, oldest first, for the sparkline.
    private(set) var weeklyMeetings: [Int] = []
    private(set) var isSyncing = false
    private(set) var isBackingUp = false
    private(set) var granolaConnected = false
    private(set) var granolaKeyRejected: Bool
    /// Why the key can't be used (rejected, or the plan lost API access), in
    /// a sentence. Kept across launches with `granolaKeyRejected`.
    private(set) var granolaKeyProblem: String?
    /// The last sync's error when it was a passing one (no network, Granola
    /// down), in a plain sentence. Shown on the source's line; not a problem
    /// until it lasts two days. Kept across launches: forgotten, the two-day
    /// warning fell back to "Check your internet connection." whatever the
    /// real cause had been.
    private(set) var lastSyncError: String?
    /// Notes the last sync had to leave out (unshared, or unreadable).
    private(set) var lastSyncSkipped = 0
    private(set) var backupFolder: String?
    private(set) var lastBackup: Date?
    private(set) var lastBackupSize: Int64?
    private(set) var backupError: String?
    private(set) var claudeStatus: ClaudeConfig.Status = .notInstalled
    private(set) var entitlement: Entitlement
    private(set) var problems: [Problem] = []
    private(set) var onboardingComplete: Bool
    /// Flips while work is in flight, for the menu-bar icon's pulse.
    private(set) var pulse = false
    /// Which settings tab to show; set before opening Settings from a problem.
    var settingsTab: SettingsTab = .sources

    @ObservationIgnored private var syncTask: Task<Void, Never>?
    /// A sync asked for while one was running; `true` if any asked for everything.
    @ObservationIgnored private var pendingSync: Bool?
    /// Goes up each time the key is set or removed, so a sync that started
    /// with the old key can't mark the new one as rejected.
    @ObservationIgnored private var keyGeneration = 0
    @ObservationIgnored private var backupTask: Task<Void, Never>?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var pulseTimer: Timer?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var networkDown = false
    @ObservationIgnored private var notifier: ProblemNotifier
    @ObservationIgnored private var started = false
    /// Held for the app's whole life; how the helper knows the app is running.
    @ObservationIgnored private var presence: AppPresence?
    /// Set when macOS says it is logging out, restarting or shutting down, and
    /// for a second copy of the app on its way out: in both cases quitting
    /// isn't the user's decision and must not stop to ask about it.
    @ObservationIgnored private(set) var systemIsShuttingDown = false
    /// Whether macOS will really open the app at login.
    private(set) var loginState: LoginItem.State = LoginItem.state
    private(set) var keepRunning: Bool

    private typealias Key = AppSettings.Key

    private init() {
        settings = AppSettings(environment: environment)
        archiveURL = settings.archiveURL(environment)
        granolaKeyRejected = settings.defaults.bool(forKey: Key.granolaKeyRejected)
        granolaKeyProblem = settings.defaults.string(forKey: "granolaKeyProblem")
        lastSyncError = settings.defaults.string(forKey: "lastSyncError")
        onboardingComplete = settings.onboardingComplete
        keepRunning = settings.keepRunning
        entitlement = settings.entitlement()
        let announced = settings.defaults.dictionary(forKey: Key.notifiedProblems) as? [String: Date] ?? [:]
        notifier = ProblemNotifier(announced: announced)
    }

    var totalMeetings: Int { sources.reduce(0) { $0 + $1.meetings } }
    var isBusy: Bool { isSyncing || isBackingUp }

    // MARK: - Lifecycle

    /// Mark this process as the running app. False when another copy already
    /// is: two would sync and back up over each other.
    func claimPresence() -> Bool {
        switch AppPresence.claim(url: AppPresence.url(environment)) {
        case .held(let held):
            presence = held
            return true
        case .alreadyRunning:
            // This copy is about to leave; it has nothing to ask on the way out.
            systemIsShuttingDown = true
            return false
        case .unavailable:
            return true
        }
    }

    func start() {
        guard !started else { return }
        started = true
        // Opening the app is the user saying "run", whatever happened last time.
        settings.quitByUser = false
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { _ in
            // Set here and now, not in a Task: a Task runs on a LATER turn of
            // the main thread, and AppKit can ask whether to quit before it
            // does. The flag was then still false, the "Quit Meeting Archive?"
            // alert went up, and logging out stalled behind it. (The observer
            // is delivered on the main queue, which is what assumeIsolated checks.)
            MainActor.assumeIsolated { Syncer.shared.systemIsShuttingDown = true }
        }
        touchTrial()
        if environment.sandboxed {
            // A sandboxed app may use its iCloud folder only after asking for
            // it in this launch; asked now, well before any backup is due.
            Task { _ = await CloudFolder.ubiquityContainer() }
        }
        guard onboardingComplete else { return }   // nothing is created before the user says where
        openArchive()
        startSchedule()
        refreshClaude(autoRepair: true)
        syncNow()
    }

    /// Start or advance the trial clock. The start date's second copy is in
    /// the Keychain, and a Keychain call blocks for as long as macOS is asking
    /// the user to unlock it, so it is made off the main thread: on it, a
    /// locked login keychain froze the menu-bar icon at login.
    private func touchTrial() {
        entitlement = settings.entitlement()
        guard !environment.isAppStoreBuild else { return }   // bought outright: no trial clock
        let environment = environment, settings = settings
        Task {
            await Task.detached { TrialAnchor(environment: environment).touch(settings) }.value
            entitlement = settings.entitlement()
        }
    }

    /// The helper asking for a sync because an assistant is about to read the
    /// archive (`AppRefresher`). Any program can post the notification, so it
    /// buys at most one sync a minute and nothing else.
    private func listenForRefreshRequests() {
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(AppRefresher.notificationName(environment)), object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                let syncer = Syncer.shared
                let last = Schedule.plausible(syncer.settings.date(Key.lastSyncAttempt)) ?? .distantPast
                guard syncer.settings.syncOnRead, Date().timeIntervalSince(last) >= 60 else { return }
                syncer.syncNow()
            }
        }
    }

    /// Open (creating if needed) the archive at the configured location.
    @discardableResult
    func openArchive() -> Bool {
        archiveURL = settings.archiveURL(environment)
        do {
            try FileManager.default.createDirectory(at: archiveURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            store = try ArchiveStore(url: archiveURL)
            archiveError = nil
        } catch {
            store = nil
            archiveError = errorText(error)
        }
        Task { await refresh() }
        return store != nil
    }

    /// What is in an archive, without creating or changing it: for first-run's
    /// "Found 95 meetings from Jamie."
    func peek(at url: URL) async -> [SourceStats]? {
        guard FileManager.default.fileExists(atPath: url.path),
              let reader = try? ArchiveStore(url: url, mode: .readOnly)
        else { return nil }
        return try? await reader.stats()
    }

    func useArchive(folder: URL) -> Bool {
        let url = folder.appendingPathComponent("meetings.db")
        // Only remembered when it isn't the default, so a default-path user and
        // the CLI keep agreeing if the default ever moves.
        settings.archivePath = url.path == environment.defaultArchiveURL.path ? nil : url.path
        return openArchive()
    }

    // MARK: - Staying running

    /// The one switch: open at login, and let the helper bring the app back if
    /// it stops without being asked to.
    func setKeepRunning(_ on: Bool) {
        settings.keepRunning = on
        keepRunning = on
        LoginItem.setEnabled(on)
        loginState = LoginItem.state
        // Turned off here is not "the user switched it off in System Settings".
        settings.defaults.set(loginState == .on, forKey: "loginItemWasOn")
        Task { await refresh() }
    }

    /// Asked on every way of quitting (the menu, ⌘Q). Says what stops, because
    /// the app has no window whose absence would show it, then records that the
    /// quit was meant so nothing reopens the app behind the user's back.
    func confirmQuit() -> Bool {
        // Log-out and shutdown must never wait on a question, and are not the
        // user choosing to stop the app. Before setup there is nothing to stop.
        guard onboardingComplete, !systemIsShuttingDown, Tour.folder == nil else { return true }
        if !settings.defaults.bool(forKey: "skipQuitNote") {
            let alert = NSAlert()
            alert.messageText = "Quit Meeting Archive?"
            alert.informativeText = "New meetings won't be copied and backups won't run until you open it again. "
                + "Claude can still search everything already in your archive."
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Keep Running")
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Don't ask again"
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
            if alert.suppressionButton?.state == .on { settings.defaults.set(true, forKey: "skipQuitNote") }
        }
        settings.quitByUser = true
        return true
    }

    /// `openAtLogin` is the user's answer to setup's last question. It is the
    /// whole "Keep running" setting: opening at login, and being reopened by
    /// an assistant if the app stops. Both run code without the user starting
    /// it, so both wait for a yes.
    func finishOnboarding(openAtLogin: Bool) {
        settings.onboardingComplete = true
        onboardingComplete = true
        settings.keepRunning = openAtLogin
        keepRunning = openAtLogin
        LoginItem.setEnabled(openAtLogin)
        loginState = LoginItem.state
        settings.defaults.set(loginState == .on, forKey: "loginItemWasOn")
        Notifier.requestPermission()
        startSchedule()
        refreshClaude(autoRepair: false)
        Task { await refresh() }
    }

    // MARK: - Schedule

    private func startSchedule() {
        guard timer == nil else { return }
        listenForRefreshRequests()
        // One coarse tick decides what is due. Wall-clock checks, not long
        // timers: a timer set for "in an hour" or "at 03:17" doesn't fire on
        // time across sleep, and the first wake after 03:17 must still back up.
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            Task { @MainActor in Syncer.shared.tick() }
        }
        // Nothing here is due to the second. Ten seconds of slack lets macOS
        // fire this together with other apps' timers instead of waking the
        // processor just for us.
        timer?.tolerance = 10
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                // Wi-Fi takes a few seconds to come back after wake; syncing
                // at once would just record a failure.
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                Syncer.shared.syncNow()
                Syncer.shared.tick()
            }
        }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let online = path.status == .satisfied
            Task { @MainActor in Syncer.shared.networkChanged(online: online) }
        }
        monitor.start(queue: DispatchQueue(label: "meeting-archive.network"))
        pathMonitor = monitor
    }

    private func networkChanged(online: Bool) {
        // Sync on recovery, not on every path change (those fire constantly).
        if online, networkDown { syncNow() }
        networkDown = !online
    }

    func tick() {
        guard onboardingComplete, store != nil else { return }
        let now = Date()
        // The trial clock moves while the app runs, not only at launch: an app
        // left open for weeks otherwise knew nothing later than its launch.
        // Hourly is plenty, and spares a write to disk every minute.
        let seen = settings.date(AppSettings.LicenseKey.lastSeen) ?? .distantPast
        if now.timeIntervalSince(seen) >= 3600 { settings.set(now, for: AppSettings.LicenseKey.lastSeen) }
        entitlement = settings.entitlement(now: now)
        let lastSync = Schedule.plausible(settings.date(Key.lastSyncAttempt), now: now) ?? .distantPast
        if now.timeIntervalSince(lastSync) >= Double(settings.syncEveryHours) * 3600 { syncNow() }
        if backupDue(now) { backUpNow(manual: false) }
        else if latestCopyDue(now) { refreshLatestCopy() }
        Task { await refresh() }
    }

    /// Once a day, at 03:17 local time if the Mac is awake, otherwise at the
    /// first tick after that (MACOS_APP §6.2). 03:17 is the CLI's nightly time.
    private func backupDue(_ now: Date) -> Bool {
        guard settings.backupFolder != nil, entitlement.allowsSync, !isBackingUp else { return false }
        let calendar = Calendar.current
        guard var boundary = calendar.date(bySettingHour: 3, minute: 17, second: 0, of: now) else { return false }
        if boundary > now { boundary = calendar.date(byAdding: .day, value: -1, to: boundary) ?? boundary }
        let lastSuccess = Schedule.plausible(settings.date(Key.lastBackupSuccess), now: now) ?? .distantPast
        if lastSuccess >= boundary { return false }
        // Today's backup hasn't happened. Try now; after a failure, hourly, so
        // a Drive folder that comes back is picked up without hammering a
        // folder that is gone.
        let lastAttempt = Schedule.plausible(settings.date(Key.lastBackupAttempt), now: now) ?? .distantPast
        return lastAttempt < boundary || now.timeIntervalSince(lastAttempt) >= 3600
    }

    private enum LatestKey {
        /// When the archive last gained or changed a meeting.
        static let changed = "archiveChangedAt"
        /// When the rolling latest copy was last attempted.
        static let copied = "latestCopyAt"
    }

    /// Note that the archive changed, so the rolling copy follows within the hour.
    private func noteArchiveChanged() {
        settings.set(Date(), for: LatestKey.changed)
    }

    private func latestCopyDue(_ now: Date) -> Bool {
        guard settings.backupFolder != nil, entitlement.allowsSync, backupTask == nil else { return false }
        return Schedule.latestCopyDue(changed: Schedule.plausible(settings.date(LatestKey.changed), now: now),
                                      lastCopy: Schedule.plausible(settings.date(LatestKey.copied), now: now), now: now)
    }

    /// Replace `meetings-latest.db.gz` in the backup folder, quietly: no
    /// pulse, no problem raised on failure. The nightly backup is the one
    /// that reports a folder that has gone; this one only keeps the cloud
    /// close behind between nights.
    private func refreshLatestCopy() {
        guard backupTask == nil, let store, let folder = settings.backupFolder else { return }
        settings.set(Date(), for: LatestKey.copied)
        let settings = settings, retention = settings.retention
        backupTask = Task {
            _ = try? await FolderAccess.with(.backups, settings: settings) {
                try await store.backup(to: URL(fileURLWithPath: folder), retention: retention, latest: true)
            }
            backupTask = nil
        }
    }

    private func setBusyPulse() {
        // No blinking for someone who has asked macOS for less motion: the
        // icon then simply shows its "working" form until the work is done.
        if isBusy, pulseTimer == nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            pulseTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { _ in
                Task { @MainActor in Syncer.shared.pulse.toggle() }
            }
        } else if !isBusy {
            pulseTimer?.invalidate()
            pulseTimer = nil
            pulse = false
        }
    }

    // MARK: - Sync

    /// Sync Granola now. Triggers are coalesced: at most one sync runs at a time.
    func syncNow(full: Bool = false) {
        guard store != nil else { return }
        guard syncTask == nil else {
            // Remembered, not dropped. A key pasted while a scheduled sync was
            // running asked for a full sync here and silently didn't get one.
            pendingSync = (pendingSync ?? false) || full
            return
        }
        syncTask = Task {
            await runSync(full: full)
            syncTask = nil
            if let again = pendingSync {
                pendingSync = nil
                syncNow(full: again)
            }
        }
    }

    private func loadKey() async throws -> String? {
        let environment = environment
        // Off the main thread: the first read of a key the CLI stored makes
        // macOS show an "allow access" dialog, and the call blocks until the
        // user answers it.
        return try await Task.detached { try Credentials.granolaKey(environment) }.value
    }

    private func runSync(full: Bool) async {
        guard let store else { return }
        settings.set(Date(), for: Key.lastSyncAttempt)
        entitlement = settings.entitlement()
        granolaConnected = await hasGranolaKey()
        guard entitlement.allowsSync, granolaConnected else {
            await refresh()
            return
        }
        isSyncing = true
        setBusyPulse()
        let generation = keyGeneration
        do {
            guard let key = try await loadKey() else { throw LiveSourceError.noGranolaKey }
            let client = GranolaClient(apiKey: key, baseURL: environment.granolaBaseURL)
            let result = try await store.incrementalSync(GranolaAPIAdapter(client: client), full: full)
            lastSyncSkipped = result.skipped.count
            if result.inserted + result.updated > 0 { noteArchiveChanged() }
            if generation == keyGeneration { setKeyRejected(nil) }
            setLastSyncError(nil)
        } catch {
            let failure = SyncFailure(error)
            if failure.needsUser {
                // Needs the user, not a retry (MACOS_APP §6.1): said at once.
                // Unless the key was replaced while this run was under way;
                // then the verdict is on a key that is no longer in use.
                if generation == keyGeneration { setKeyRejected(failure.sentence) }
            } else {
                // Network, 429, 5xx: retried at the next trigger. It becomes a
                // problem only if it lasts long enough to make the source stale.
                setLastSyncError(failure.sentence)
            }
        }
        isSyncing = false
        setBusyPulse()
        await refresh()
    }

    /// Off the main thread, like every Keychain call: one made here once a
    /// minute froze the menu for as long as a locked keychain kept its
    /// "unlock" dialog up.
    private func hasGranolaKey() async -> Bool {
        let environment = environment
        return await Task.detached { Credentials.hasGranolaKey(environment) }.value
    }

    /// nil clears it.
    /// Whether a key is saved, written where the helper can read it. In the
    /// App Store build the helper can't look in the Keychain (it is a
    /// different program in a different sandbox), and it needs to know
    /// whether asking the app for a sync would do anything.
    private func noteKeySaved(_ saved: Bool) {
        settings.defaults.set(saved, forKey: AppRefresher.keySavedKey)
    }

    private func setKeyRejected(_ why: String?) {
        granolaKeyRejected = why != nil
        granolaKeyProblem = why
        settings.defaults.set(why != nil, forKey: Key.granolaKeyRejected)
        settings.defaults.set(why, forKey: "granolaKeyProblem")
    }

    private func setLastSyncError(_ sentence: String?) {
        lastSyncError = sentence
        settings.defaults.set(sentence, forKey: "lastSyncError")
    }

    // MARK: - Granola

    enum KeyCheck: Equatable {
        case ok
        case failed(String)
    }

    /// Try a key with one cheap request, in plain English (MACOS_APP §5.1, step 2).
    func check(key: String) async -> KeyCheck {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failed("Paste your Granola API key first.") }
        do {
            try await GranolaClient(apiKey: trimmed, baseURL: environment.granolaBaseURL).validate()
            return .ok
        } catch GranolaError.unauthorized {
            return .failed("Granola didn't accept this key. Check that you copied all of it.")
        } catch GranolaError.http(let status, _, _) where status == 403 || status == 402 {
            return .failed("Your Granola plan doesn't include API access. It needs Business or Enterprise.")
        } catch is GranolaError {
            return .failed("Granola is having trouble right now. Try again in a minute.")
        } catch {
            return .failed("Couldn't reach Granola. Check your internet connection.")
        }
    }

    /// Validate a key, save it to the Keychain and start the first full sync.
    func connectGranola(key: String) async -> KeyCheck {
        let result = await check(key: key)
        guard result == .ok else { return result }
        do {
            try Credentials.store(for: environment).setGranolaKey(key)
        } catch {
            return .failed("Couldn't save the key to your Keychain: \(errorText(error))")
        }
        keyGeneration += 1
        setKeyRejected(nil)
        granolaConnected = true
        syncNow(full: true)
        return .ok
    }

    /// Use the key the command-line tool already stored. macOS asks once for
    /// access; the caller explains that before calling this.
    func adoptExistingKey() async -> KeyCheck {
        do {
            guard let key = try await loadKey() else { return .failed("No saved key was found.") }
            let result = await check(key: key)
            if result == .ok {
                keyGeneration += 1
                setKeyRejected(nil)
                granolaConnected = true
                syncNow(full: true)
            }
            return result
        } catch {
            return .failed("Meeting Archive wasn't allowed to read the key. You can paste it instead.")
        }
    }

    /// Remove the key. Archived meetings stay (MACOS_APP §5.4).
    func disconnectGranola() {
        try? Credentials.store(for: environment).removeGranolaKey()
        keyGeneration += 1
        setKeyRejected(nil)
        granolaConnected = false
        setLastSyncError(nil)
        Task { await refresh() }
    }

    // MARK: - Jamie

    func importJamie(_ url: URL, progress: @escaping @Sendable (Int, Int) -> Void) async throws -> SyncResult {
        guard let store else { throw ArchiveError.readOnly }
        let result = try await store.sync(from: JamieCSVAdapter(export: JamieExport(url: url)), progress: progress)
        if result.inserted + result.updated > 0 { noteArchiveChanged() }
        await refresh()
        return result
    }

    func markJamieIncomplete(ids: [String]) async throws -> Int {
        guard let store else { return 0 }
        let changed = try await store.markIncomplete(source: "jamie", sourceIDs: ids)
        await refresh()
        return changed
    }

    // MARK: - Backups

    func setBackupFolder(_ url: URL) throws {
        // In the App Store build the Open panel's permission is for this
        // launch only; saved, it lets tonight's backup in.
        FolderAccess.remember(url, for: .backups, settings: settings)
        // Created once, here, when the user chooses it. Scheduled backups never
        // create it: see ArchiveStore.backup.
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        settings.backupFolder = url.path
        backupFolder = url.path
        backUpNow()
    }

    func setRetention(_ retention: Retention) {
        settings.retention = retention
    }

    func backUpNow(manual: Bool = true) {
        guard backupTask == nil, store != nil, settings.backupFolder != nil else { return }
        backupTask = Task {
            await runBackup()
            backupTask = nil
        }
    }

    private func runBackup() async {
        guard let store, let folder = settings.backupFolder else { return }
        isBackingUp = true
        setBusyPulse()
        settings.set(Date(), for: Key.lastBackupAttempt)
        do {
            let snapshot = try await FolderAccess.with(.backups, settings: settings) {
                try await store.backup(to: URL(fileURLWithPath: folder), retention: settings.retention)
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: snapshot.path)[.size] as? NSNumber)?.int64Value
            settings.set(Date(), for: Key.lastBackupSuccess)
            // The dated copy just made is newer than the rolling one.
            settings.set(Date(), for: LatestKey.copied)
            settings.defaults.set(size ?? 0, forKey: Key.lastBackupSize)
            settings.defaults.removeObject(forKey: Key.lastBackupError)
        } catch {
            settings.defaults.set(errorText(error), forKey: Key.lastBackupError)
        }
        isBackingUp = false
        setBusyPulse()
        await refresh()
    }

    /// Replace the archive with a snapshot; returns where the safety copy of
    /// the current archive went.
    func restore(from snapshot: URL) async throws -> ArchiveStore.Restored {
        guard let store else { throw ArchiveError.readOnly }
        let restored = try await store.restore(from: snapshot)
        noteArchiveChanged()
        await refresh()
        return restored
    }

    /// Bring in the command-line version's archive (App Store build, where the
    /// archive lives in the app's own folder). Only into an archive with no
    /// meetings yet: it replaces the content, it doesn't merge. Returns how
    /// many meetings came in.
    func importArchive(from file: URL) async throws -> Int {
        guard let store else { throw ArchiveError.readOnly }
        guard try await store.meetingCount() == 0 else {
            throw ArchiveError.backupFailed("Your archive already has meetings, so it was left as it is. To replace it, use Settings → Backups → Restore from a Backup.")
        }
        let restored = try await store.restore(from: file)
        // The archive it replaced was empty: a safety copy of nothing would
        // only puzzle someone who finds it.
        if restored.previousMeetings == 0 { try? FileManager.default.removeItem(at: restored.safetyCopy) }
        noteArchiveChanged()
        await refresh()
        return restored.meetings
    }

    // MARK: - Archive location

    /// Use `meetings.db` in another folder. If there is none there yet, the
    /// current archive is copied in; the original is left where it was.
    func moveArchive(to folder: URL) async throws {
        let target = folder.appendingPathComponent("meetings.db")
        if FileManager.default.fileExists(atPath: target.path) {
            // Only a real archive is adopted. Whatever else is called
            // meetings.db there (a copy that was cut short, another program's
            // file) would otherwise become "the archive", with the real one
            // left behind and nothing saying so.
            _ = try ArchiveStore.meetingCount(inArchiveAt: target)
        } else if let store {
            try await store.copy(to: target)
        }
        settings.archivePath = target.path == environment.defaultArchiveURL.path ? nil : target.path
        openArchive()
    }

    // MARK: - Claude

    /// This app's helper. Its path is what Claude's config must point at.
    var helperPath: String {
        let bundle = Bundle.main.bundleURL
        if bundle.pathExtension == "app" {
            return bundle.appendingPathComponent("Contents/Helpers/\(ClaudeConfig.helperName)").path
        }
        // Run straight from the build folder (swift run): the helper is a sibling.
        return (Bundle.main.executableURL ?? bundle).deletingLastPathComponent()
            .appendingPathComponent(ClaudeConfig.helperName).path
    }

    /// True when macOS is running the app from a randomized read-only location
    /// (an app opened straight from Downloads or a disk image). That path
    /// changes on every launch, so registering it with Claude would break at
    /// the next one.
    ///
    /// The same goes for a copy opened from a disk image that macOS did not
    /// translocate: its path is gone when the image is ejected.
    var isTranslocated: Bool {
        if Bundle.main.bundlePath.contains("/AppTranslocation/") { return true }
        let values = try? Bundle.main.bundleURL.resourceValues(forKeys: [.volumeIsReadOnlyKey])
        return values?.volumeIsReadOnly == true
    }

    var claudeInstalled: Bool {
        if FileManager.default.fileExists(atPath: environment.claudeConfigURL.deletingLastPathComponent().path) {
            return true
        }
        if environment.usesTestHome { return false }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") != nil
    }

    private var claudeConfig: ClaudeConfig {
        ClaudeConfig(configURL: environment.claudeConfigURL, helperPath: helperPath)
    }

    func refreshClaude(autoRepair: Bool) {
        claudeStatus = FolderAccess.with(.claude, settings: settings) {
            claudeConfig.status(claudeInstalled: claudeInstalled)
        }
        // Apps get moved. Repair the path silently, but only for someone who
        // connected Claude through this app before (MACOS_APP §6.3): never
        // write to Claude's config uninvited.
        //
        // And only when the helper Claude points at is really gone. A second
        // copy of the app (a newer download, opened once from Downloads)
        // otherwise took Claude over from the copy in Applications, and when
        // the download was deleted Claude's tools stopped working.
        if autoRepair, settings.hasConnectedClaude, !isTranslocated, case .pathOutOfDate(let command) = claudeStatus,
           !FileManager.default.fileExists(atPath: command), FolderAccess.has(.claude, settings: settings) {
            try? FolderAccess.with(.claude, settings: settings) { try connectClaudeNow() }
        }
    }

    /// In the App Store build, asks once for permission to Claude's settings
    /// folder first; throws `FolderAccess.Cancelled` if the user declines.
    func connectClaude() throws {
        if !FolderAccess.has(.claude, settings: settings) {
            let folder = environment.claudeConfigURL.deletingLastPathComponent()
            guard let chosen = Panels.chooseFolder(
                prompt: "Allow",
                message: "To add itself to Claude's settings, Meeting Archive needs your permission for this folder. Click Allow.",
                start: folder, canCreate: false)
            else { throw FolderAccess.Cancelled() }
            guard chosen.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path else {
                throw ClaudeConfig.ConfigError(reason: "That isn't Claude's settings folder, so nothing was changed. Try again and click Allow without choosing another folder.")
            }
            FolderAccess.remember(chosen, for: .claude, settings: settings)
        }
        try FolderAccess.with(.claude, settings: settings) { try connectClaudeNow() }
    }

    private func connectClaudeNow() throws {
        try claudeConfig.connect()
        settings.hasConnectedClaude = true
        claudeStatus = claudeConfig.status(claudeInstalled: claudeInstalled)
    }

    // MARK: - Assistants

    static let claudeBundleID = "com.anthropic.claudefordesktop"
    static let granolaBundleID = "com.granola.app"

    /// What assistants have asked for, newest first (the helper writes it).
    var activityLog: ActivityLog { ActivityLog(url: environment.activityLogURL) }

    /// True once an assistant has opened a session with the helper at or after
    /// `date`: the proof that connecting worked, as opposed to the config file
    /// merely having been written.
    ///
    /// Only the Claude desktop app counts (or a client that gave no name).
    /// Any client counted at first, so Claude Code starting up while this
    /// page was open made it say that Claude, the app, was connected.
    func assistantConnected(since date: Date) -> Bool {
        activityLog.entries(limit: 20).contains { entry in
            // One second of slack: the log's timestamps are whole milliseconds.
            entry.event == ActivityEntry.connected && (entry.date ?? .distantPast) >= date.addingTimeInterval(-1)
                && (entry.client.map(AssistantSetup.isClaudeDesktop) ?? true)
        }
    }

    /// Other apps are left alone in a test home: a tour or a drill must never
    /// quit the Claude someone is in the middle of using.
    var canDriveOtherApps: Bool { !environment.usesTestHome }

    /// Quitting another app takes an Apple event, which the App Store build's
    /// sandbox does not allow (only with an exception Apple rarely grants).
    /// There the user is asked to restart Claude instead.
    var canRestartOtherApps: Bool { canDriveOtherApps && !environment.sandboxed }

    var claudeRunning: Bool {
        canDriveOtherApps && !NSRunningApplication.runningApplications(withBundleIdentifier: Self.claudeBundleID).isEmpty
    }

    /// Quit Claude and open it again, which is when it reads its config and
    /// starts the helper. Asked for by a button, never done unprompted: the
    /// user may be mid-conversation.
    ///
    /// Returns false when Claude would not quit (it has a question of its own
    /// up, or macOS refused the request). Opening it then only brings the old
    /// one forward, with the old settings: the caller must say so rather than
    /// wait for a connection that can't come.
    @discardableResult
    func restartClaude() async -> Bool {
        guard canRestartOtherApps else { return false }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: Self.claudeBundleID)
        running.forEach { _ = $0.terminate() }
        // Opening it while the old process is still exiting just brings the
        // dying one forward. Ten seconds is generous for a quit.
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, running.contains(where: { !$0.isTerminated }) {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        guard !running.contains(where: { !$0.isTerminated }) else { return false }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.claudeBundleID) else { return false }
        return (try? await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())) != nil
    }

    var granolaInstalled: Bool {
        canDriveOtherApps && NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.granolaBundleID) != nil
    }

    func openGranola() {
        guard canDriveOtherApps,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.granolaBundleID) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    // MARK: - Licence

    func applyLicense(_ key: String) throws {
        _ = try License.verify(key)
        settings.licenseKey = key.components(separatedBy: .whitespacesAndNewlines).joined()
        entitlement = settings.entitlement()
        Task { await refresh() }
        syncNow()   // pick up everything missed while the trial was lapsed
    }

    func removeLicense() {
        settings.licenseKey = nil
        entitlement = settings.entitlement()
        Task { await refresh() }
    }

    // MARK: - The CLI's nightly job (MACOS_APP §6.6)

    var cliNightlyInstalled: Bool {
        FileManager.default.fileExists(atPath: environment.cliNightlyPlistURL.path)
    }

    /// Stop launchd running the CLI's nightly job. The plist and the CLI are
    /// left exactly as they are: we never modify the CLI's installation.
    ///
    /// `disable` is remembered by launchd outside that plist; the CLI's
    /// `install-nightly` undoes it (`launchctl enable`) if the user goes back.
    /// Returns false, recording nothing, when launchd refused.
    @discardableResult
    func turnOffCLINightly() -> Bool {
        guard !environment.usesTestHome else { return false }   // a drill must never touch a real launchd job
        let label = "com.meeting-archive.nightly"
        var disabled = false
        for arguments in [["bootout", "gui/\(getuid())/\(label)"], ["disable", "gui/\(getuid())/\(label)"]] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { continue }
            process.waitUntilExit()
            // bootout fails when the job isn't loaded, which is fine; what
            // has to work is disable, or the job runs again after a restart.
            if arguments[0] == "disable" { disabled = process.terminationStatus == 0 }
        }
        if disabled { settings.defaults.set(true, forKey: "cliNightlyTurnedOff") }
        return disabled
    }

    var cliNightlyTurnedOff: Bool { settings.defaults.bool(forKey: "cliNightlyTurnedOff") }

    // MARK: - Status

    /// Re-read everything the UI shows and decide whether anything needs saying.
    func refresh() async {
        if let store, let stats = try? await store.stats() { sources = stats }
        if let store, let weeks = try? await store.meetingsPerWeek() { weeklyMeetings = weeks }
        granolaConnected = await hasGranolaKey()
        noteKeySaved(granolaConnected)
        entitlement = settings.entitlement()
        backupFolder = settings.backupFolder
        lastBackup = Schedule.plausible(settings.date(Key.lastBackupSuccess))
        lastBackupSize = settings.defaults.object(forKey: Key.lastBackupSize) as? Int64
        backupError = settings.defaults.string(forKey: Key.lastBackupError)
        loginState = LoginItem.state
        // The login item switched off in System Settings is the user saying
        // "don't keep this running", in the place macOS gives them to say it.
        let wasOn = settings.defaults.bool(forKey: "loginItemWasOn")
        if KeepRunning.userSwitchedOffLoginItem(wanted: keepRunning, wasOn: wasOn, isOn: loginState == .on) {
            settings.keepRunning = false
            keepRunning = false
        }
        if loginState != .notApplicable { settings.defaults.set(loginState == .on, forKey: "loginItemWasOn") }
        problems = currentProblems()
        guard onboardingComplete else { return }
        let messages = notifier.update(active: problems)
        settings.defaults.set(notifier.announced, forKey: Key.notifiedProblems)
        if settings.notifyProblems { messages.forEach(Notifier.post) }
    }

    private func currentProblems(now: Date = Date()) -> [Problem] {
        var found: [Problem] = []
        if let archiveError {
            found.append(Problem(kind: .archive, title: "The archive can't be opened", message: archiveError))
        }
        if entitlement == .expired {
            // Stale syncs and missed backups are consequences of this, so they
            // aren't reported on top of it.
            found.append(Problem(kind: .trialEnded, title: "Your free trial has ended",
                                 message: "Your free trial has ended. Syncing and backups are paused until you add a licence. Your archive is still yours to search and export."))
            return found
        }
        if granolaKeyRejected {
            found.append(Problem(kind: .keyRejected, title: "Granola needs your attention",
                                 message: granolaKeyProblem ?? "Granola no longer accepts your key. Add a new one in Settings."))
        } else if Health.showStale(
            // Watched only while connected: someone who imported from Jamie and
            // skipped Granola must not be told forever that Granola never synced.
            connected: granolaConnected, everAttempted: settings.date(Key.lastSyncAttempt) != nil,
            stale: Health.staleSources(stats: sources, watched: ["granola"], now: now) == ["granola"],
            syncing: isSyncing, alreadyShowing: problems.contains { $0.kind == .sourceStale }) {
            let lastOK = sources.first { $0.source == "granola" }?.lastOK.flatMap { Timestamp(iso: $0)?.date }
            let since = lastOK.map { "since \(Format.since($0, now: now))" } ?? "yet"
            found.append(Problem(kind: .sourceStale, id: "sourceStale:granola", title: "Granola hasn't synced \(since)",
                                 message: "Granola hasn't synced \(since). "
                                    + (lastSyncError ?? "Meeting Archive will keep trying.")))
        }
        if let backupError {
            found.append(Problem(kind: .backupFailed, title: "Last backup failed", message: "Backup failed. \(backupError)"))
        }
        // Asked to keep running, but macOS won't open it at login: after the
        // next restart nothing would sync or back up, with no sign of it.
        if onboardingComplete, keepRunning, loginState == .needsApproval || loginState == .off {
            found.append(Problem(kind: .loginItem, title: "Won't open after a restart",
                                 message: loginState == .needsApproval
                                    ? "macOS needs your OK before Meeting Archive can open at login. Allow it in Login Items."
                                    : "Meeting Archive isn't in your login items, so it won't reopen after a restart. Move it to your Applications folder, then turn Keep Running on again."))
        }
        return found
    }

    func tab(for problem: Problem) -> SettingsTab {
        switch problem.kind {
        case .archive, .loginItem: return .general
        case .trialEnded: return .license
        case .keyRejected, .sourceStale: return .sources
        case .backupFailed: return .backups
        }
    }

    /// "Backups — last night" for the menu, or nil before setup. The menu
    /// said "All good" without a word about backups, so "off" and "three days
    /// ago" both looked like "fine".
    var backupLine: String? {
        guard onboardingComplete else { return nil }
        guard backupFolder != nil else { return "Backups — off" }
        if isBackingUp { return "Backups — backing up…" }
        guard let lastBackup else { return "Backups — none yet" }
        return "Backups — last \(Format.relative(lastBackup))"
    }

    /// True when there is nothing for "All good" to be about: no note-taker
    /// connected and nothing imported.
    var nothingConnected: Bool { !granolaConnected && totalMeetings == 0 }

    /// One line per source for the menu: "Granola — synced 4 min ago · 42".
    var sourceLines: [String] {
        var lines: [String] = []
        var names = sources.map(\.source)
        if granolaConnected, !names.contains("granola") { names.insert("granola", at: 0) }
        for name in names {
            let stats = sources.first { $0.source == name }
            let title = name.prefix(1).uppercased() + name.dropFirst()
            let count = stats.map { " · \($0.meetings)" } ?? ""
            var state: String
            if LiveSources.names.contains(name) {
                if !granolaConnected {
                    // Its archived meetings stay, but "synced 4 min ago" after
                    // Disconnect says something is still being copied.
                    state = "not connected"
                } else if isSyncing {
                    state = "syncing…"
                } else if let lastOK = stats?.lastOK.flatMap({ Timestamp(iso: $0)?.date }) {
                    state = "synced \(Format.relative(lastOK))"
                } else {
                    state = granolaConnected ? "waiting for first sync" : "not connected"
                }
            } else {
                state = "imported"
            }
            lines.append("\(title) — \(state)\(count)")
        }
        return lines
    }
}
