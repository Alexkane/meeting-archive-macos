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
    /// The last sync's error when it was a passing one (no network, Granola
    /// down). Shown on the source's line; not a problem until it lasts two days.
    private(set) var lastSyncError: String?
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
            Task { @MainActor in Syncer.shared.systemIsShuttingDown = true }
        }
        TrialAnchor(environment: environment).touch(settings)
        entitlement = settings.entitlement()
        guard onboardingComplete else { return }   // nothing is created before the user says where
        openArchive()
        startSchedule()
        refreshClaude(autoRepair: true)
        syncNow()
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

    func finishOnboarding() {
        settings.onboardingComplete = true
        onboardingComplete = true
        LoginItem.setEnabled(settings.keepRunning)   // on by default, said in the finish text (MACOS_APP §5.1)
        loginState = LoginItem.state
        Notifier.requestPermission()
        startSchedule()
        refreshClaude(autoRepair: false)
        Task { await refresh() }
    }

    // MARK: - Schedule

    private func startSchedule() {
        guard timer == nil else { return }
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
        entitlement = settings.entitlement(now: now)
        let lastSync = settings.date(Key.lastSyncAttempt) ?? .distantPast
        if now.timeIntervalSince(lastSync) >= Double(settings.syncEveryHours) * 3600 { syncNow() }
        if backupDue(now) { backUpNow(manual: false) }
        Task { await refresh() }
    }

    /// Once a day, at 03:17 local time if the Mac is awake, otherwise at the
    /// first tick after that (MACOS_APP §6.2). 03:17 is the CLI's nightly time.
    private func backupDue(_ now: Date) -> Bool {
        guard settings.backupFolder != nil, entitlement.allowsSync, !isBackingUp else { return false }
        let calendar = Calendar.current
        guard var boundary = calendar.date(bySettingHour: 3, minute: 17, second: 0, of: now) else { return false }
        if boundary > now { boundary = calendar.date(byAdding: .day, value: -1, to: boundary) ?? boundary }
        let lastSuccess = settings.date(Key.lastBackupSuccess) ?? .distantPast
        if lastSuccess >= boundary { return false }
        // Today's backup hasn't happened. Try now; after a failure, hourly, so
        // a Drive folder that comes back is picked up without hammering a
        // folder that is gone.
        let lastAttempt = settings.date(Key.lastBackupAttempt) ?? .distantPast
        return lastAttempt < boundary || now.timeIntervalSince(lastAttempt) >= 3600
    }

    private func setBusyPulse() {
        if isBusy, pulseTimer == nil {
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
        guard syncTask == nil, store != nil else { return }
        syncTask = Task {
            await runSync(full: full)
            syncTask = nil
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
        granolaConnected = Credentials.hasGranolaKey(environment)
        guard entitlement.allowsSync, granolaConnected else {
            await refresh()
            return
        }
        isSyncing = true
        setBusyPulse()
        do {
            guard let key = try await loadKey() else { throw LiveSourceError.noGranolaKey }
            let client = GranolaClient(apiKey: key, baseURL: environment.granolaBaseURL)
            try await store.incrementalSync(GranolaAPIAdapter(client: client), full: full)
            setKeyRejected(false)
            lastSyncError = nil
        } catch GranolaError.unauthorized {
            // Needs the user, not a retry (MACOS_APP §6.1).
            setKeyRejected(true)
        } catch {
            // Network, 429, 5xx: retried at the next trigger. It becomes a
            // problem only if it lasts long enough to make the source stale.
            lastSyncError = errorText(error)
        }
        isSyncing = false
        setBusyPulse()
        await refresh()
    }

    private func setKeyRejected(_ rejected: Bool) {
        granolaKeyRejected = rejected
        settings.defaults.set(rejected, forKey: Key.granolaKeyRejected)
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
        setKeyRejected(false)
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
                setKeyRejected(false)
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
        setKeyRejected(false)
        granolaConnected = false
        lastSyncError = nil
        Task { await refresh() }
    }

    // MARK: - Jamie

    func importJamie(_ url: URL, progress: @escaping @Sendable (Int, Int) -> Void) async throws -> SyncResult {
        guard let store else { throw ArchiveError.readOnly }
        let result = try await store.sync(from: JamieCSVAdapter(export: JamieExport(url: url)), progress: progress)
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
            let snapshot = try await store.backup(to: URL(fileURLWithPath: folder), retention: settings.retention)
            let size = (try? FileManager.default.attributesOfItem(atPath: snapshot.path)[.size] as? NSNumber)?.int64Value
            settings.set(Date(), for: Key.lastBackupSuccess)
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
    func restore(from snapshot: URL) async throws -> URL {
        guard let store else { throw ArchiveError.readOnly }
        let safety = try await store.restore(from: snapshot)
        await refresh()
        return safety
    }

    // MARK: - Archive location

    /// Use `meetings.db` in another folder. If there is none there yet, the
    /// current archive is copied in; the original is left where it was.
    func moveArchive(to folder: URL) async throws {
        let target = folder.appendingPathComponent("meetings.db")
        if !FileManager.default.fileExists(atPath: target.path), let store {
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
    var isTranslocated: Bool { Bundle.main.bundlePath.contains("/AppTranslocation/") }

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
        claudeStatus = claudeConfig.status(claudeInstalled: claudeInstalled)
        // Apps get moved. Repair the path silently, but only for someone who
        // connected Claude through this app before (MACOS_APP §6.3): never
        // write to Claude's config uninvited.
        if autoRepair, settings.hasConnectedClaude, !isTranslocated, case .pathOutOfDate = claudeStatus {
            try? connectClaude()
        }
    }

    func connectClaude() throws {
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
    func assistantConnected(since date: Date) -> Bool {
        activityLog.entries(limit: 20).contains { entry in
            // One second of slack: the log's timestamps are whole milliseconds.
            entry.event == ActivityEntry.connected && (entry.date ?? .distantPast) >= date.addingTimeInterval(-1)
        }
    }

    /// Other apps are left alone in a test home: a tour or a drill must never
    /// quit the Claude someone is in the middle of using.
    var canDriveOtherApps: Bool { !environment.usesTestHome }

    var claudeRunning: Bool {
        canDriveOtherApps && !NSRunningApplication.runningApplications(withBundleIdentifier: Self.claudeBundleID).isEmpty
    }

    /// Quit Claude and open it again, which is when it reads its config and
    /// starts the helper. Asked for by a button, never done unprompted: the
    /// user may be mid-conversation.
    func restartClaude() async {
        guard canDriveOtherApps else { return }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: Self.claudeBundleID)
        running.forEach { $0.terminate() }
        // Opening it while the old process is still exiting just brings the
        // dying one forward. Ten seconds is generous for a quit; after that,
        // open anyway and let macOS sort it out.
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, running.contains(where: { !$0.isTerminated }) {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.claudeBundleID) else { return }
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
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
    func turnOffCLINightly() {
        let label = "com.meeting-archive.nightly"
        for arguments in [["bootout", "gui/\(getuid())/\(label)"], ["disable", "gui/\(getuid())/\(label)"]] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }
        settings.defaults.set(true, forKey: "cliNightlyTurnedOff")
    }

    var cliNightlyTurnedOff: Bool { settings.defaults.bool(forKey: "cliNightlyTurnedOff") }

    // MARK: - Status

    /// Re-read everything the UI shows and decide whether anything needs saying.
    func refresh() async {
        if let store, let stats = try? await store.stats() { sources = stats }
        if let store, let weeks = try? await store.meetingsPerWeek() { weeklyMeetings = weeks }
        granolaConnected = Credentials.hasGranolaKey(environment)
        entitlement = settings.entitlement()
        backupFolder = settings.backupFolder
        lastBackup = settings.date(Key.lastBackupSuccess)
        lastBackupSize = settings.defaults.object(forKey: Key.lastBackupSize) as? Int64
        backupError = settings.defaults.string(forKey: Key.lastBackupError)
        loginState = LoginItem.state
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
            found.append(Problem(kind: .keyRejected, title: "Granola key no longer works",
                                 message: "Granola key no longer works. Update it in Settings."))
        } else if granolaConnected, !isSyncing, settings.date(Key.lastSyncAttempt) != nil,
                  Health.staleSources(stats: sources, watched: ["granola"], now: now) == ["granola"] {
            // Watched only while connected: someone who imported from Jamie and
            // skipped Granola must not be told forever that Granola never synced.
            let lastOK = sources.first { $0.source == "granola" }?.lastOK.flatMap { Timestamp(iso: $0)?.date }
            let since = lastOK.map { "since \(Format.weekday($0))" } ?? "yet"
            found.append(Problem(kind: .sourceStale, id: "sourceStale:granola", title: "Granola hasn't synced \(since)",
                                 message: "Granola hasn't synced \(since). \(lastSyncError ?? "Check your internet connection.")"))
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
                if isSyncing {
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
