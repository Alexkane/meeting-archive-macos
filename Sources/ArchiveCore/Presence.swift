import Foundation

/// Whether the menu-bar app is running, as seen from another process.
///
/// The app holds an exclusive `flock` on a file for as long as it lives. The
/// kernel drops the lock the instant the process ends, however it ends, so
/// there is no stale state after a crash and nothing to write every minute
/// (a heartbeat file would keep the disk awake to say "still here"). The
/// helper asks by trying for the lock itself.
public final class AppPresence: @unchecked Sendable {   // the descriptor is set once, in init
    private let descriptor: Int32

    public static func url(_ environment: AppEnvironment = .current) -> URL {
        // `shared`: in the App Store build the helper can see only the App Group folder.
        environment.shared.appendingPathComponent("Library/Application Support/Meeting Archive/app.lock")
    }

    public enum Claim {
        /// This process now holds the lock, for as long as the value is kept.
        case held(AppPresence)
        /// Another copy of the app holds it.
        case alreadyRunning
        /// The lock file couldn't be made (an unwritable Library, say). Not a
        /// reason to refuse to run: the app works without it, and the helper
        /// simply can't tell that it is running.
        case unavailable
    }

    /// Take the lock. The three outcomes are kept apart because the app quits
    /// on `alreadyRunning`, and quitting because a folder was read-only would
    /// make the app unopenable for a reason it never names.
    public static func claim(url: URL) -> Claim {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { return .unavailable }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(fd)
            return busy ? .alreadyRunning : .unavailable
        }
        return .held(AppPresence(descriptor: fd))
    }

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }

    /// True when some process holds the lock.
    public static func isHeld(at url: URL) -> Bool {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return false }   // never created: the app has never run here
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }
}

/// The rule for bringing the app back when it has stopped.
///
/// Claude starts the helper, so the helper is running exactly when someone is
/// about to ask about their meetings. If the app has died in the meantime (a
/// crash, a force-quit, an update that didn't relaunch it), nothing is syncing
/// or backing up and nothing on screen says so. The helper reopens it, quietly,
/// in the background. It never does so against the user's wishes: not after
/// they chose Quit, not if they turned "keep running" off, not before setup.
public enum KeepRunning {
    public static func shouldReopen(appRunning: Bool, setupDone: Bool, keepRunning: Bool, quitByUser: Bool,
                                    testHome: Bool) -> Bool {
        // A test or a drill must never launch an app on the real desktop.
        !appRunning && setupDone && keepRunning && !quitByUser && !testHome
    }

    /// The app that contains a helper at `path`:
    /// `…/Meeting Archive.app/Contents/Helpers/meeting-archive-mcp` → `…/Meeting Archive.app`.
    /// Nil for a helper that isn't inside an app (run from the build folder).
    public static func appBundle(forHelper path: String) -> URL? {
        let helpers = URL(fileURLWithPath: path).standardizedFileURL.deletingLastPathComponent()
        let contents = helpers.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        guard helpers.lastPathComponent == "Helpers", contents.lastPathComponent == "Contents",
              app.pathExtension == "app" else { return nil }
        return app
    }

    /// What the helper does at startup. Returns true when it asked for the app
    /// to be opened.
    @discardableResult
    public static func reopenAppIfNeeded(environment: AppEnvironment = .current, helperPath: String) -> Bool {
        let settings = AppSettings(environment: environment)
        guard shouldReopen(appRunning: AppPresence.isHeld(at: AppPresence.url(environment)),
                           setupDone: settings.onboardingComplete, keepRunning: settings.keepRunning,
                           quitByUser: settings.quitByUser, testHome: environment.usesTestHome),
              let app = appBundle(forHelper: helperPath) else { return false }
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        // -g: don't bring it forward. The user is in Claude; nothing should
        // move under them. LaunchServices starts the app, so it is not a child
        // of this helper and outlives it.
        open.arguments = ["-g", app.path]
        open.standardOutput = FileHandle.nullDevice
        open.standardError = FileHandle.nullDevice
        return (try? open.run()) != nil
    }
}
