import Foundation

/// Decisions the app makes that are worth testing without an app: each was a
/// fault found in the first release, and each is a pure function of its inputs.

/// What a failed sync means, in a sentence the user can act on.
public struct SyncFailure: Sendable, Equatable {
    /// True when retrying can't help: the user has to do something in Granola
    /// or in Settings. Shown at once, not after two days of silence.
    public let needsUser: Bool
    /// One plain sentence. Never the raw error: "GET /v1/notes failed: HTTP
    /// 403 {…}" tells someone who doesn't write software nothing.
    public let sentence: String

    public init(_ error: Error) {
        switch error {
        case GranolaError.unauthorized:
            (needsUser, sentence) = (true, "Granola no longer accepts your key. Add a new one in Settings.")
        case GranolaError.http(let status, _, _) where status == 402 || status == 403:
            // The first release filed this under "retry later", said nothing
            // for two days, and then blamed the internet connection.
            (needsUser, sentence) = (true, "Your Granola plan no longer includes API access. It needs Business or Enterprise.")
        case is GranolaError:
            (needsUser, sentence) = (false, "Granola is having trouble right now. Meeting Archive will keep trying.")
        case LiveSourceError.noGranolaKey:
            (needsUser, sentence) = (true, "No Granola key is saved. Add one in Settings.")
        case is KeychainError:
            (needsUser, sentence) = (false, "Meeting Archive couldn't read your Granola key from the Keychain.")
        case is URLError:
            (needsUser, sentence) = (false, "Couldn't reach Granola. Check your internet connection.")
        case let error as ArchiveError:
            (needsUser, sentence) = (false, errorText(error))
        default:
            (needsUser, sentence) = (false, "Something went wrong while copying meetings. Meeting Archive will keep trying.")
        }
    }
}

public enum Schedule {
    /// A stored time, unless it is in the future, which no time the app
    /// recorded can honestly be.
    ///
    /// It happens when the clock was wrong for one launch (a restored VM, a
    /// dead clock battery, someone trying a date) and was then corrected.
    /// "Last synced next March" made the hourly sync wait until next March,
    /// and "last backed up next March" stopped the nightly backup for good,
    /// with nothing shown. Treated as never having happened, the work is
    /// simply due.
    public static func plausible(_ date: Date?, now: Date = Date(), slack: TimeInterval = 300) -> Date? {
        guard let date, date.timeIntervalSince(now) <= slack else { return nil }
        return date
    }
}

extension Schedule {
    /// Whether the rolling latest copy is due: the archive has changed since
    /// the last one, and that was at least `interval` ago. So a busy day
    /// costs one copy an hour, a quiet one none, and the copy in the cloud
    /// is never more than about an hour behind.
    ///
    /// `lastCopy` is the last *attempt*: a copy that failed (the drive is
    /// offline) is not retried every minute, only after the next change, and
    /// the nightly backup still reports a folder that is gone.
    public static func latestCopyDue(changed: Date?, lastCopy: Date?, now: Date = Date(),
                                     interval: TimeInterval = 3600) -> Bool {
        guard let changed else { return false }
        let last = lastCopy ?? .distantPast
        return changed > last && now.timeIntervalSince(last) >= interval
    }
}

extension Health {
    /// Whether "Granola hasn't synced" should be showing.
    ///
    /// Not during the first sync ever (it hasn't synced *yet* is not a
    /// problem). But a problem already showing must stay while a retry runs:
    /// dropped for the length of each attempt, it read as fixed, so the app
    /// posted "Everything is working again." every hour that Granola was
    /// down, then the failure again as if it were new.
    public static func showStale(connected: Bool, everAttempted: Bool, stale: Bool, syncing: Bool,
                                 alreadyShowing: Bool) -> Bool {
        connected && everAttempted && stale && (!syncing || alreadyShowing)
    }
}

extension KeepRunning {
    /// True when the login item was on and now isn't, and the app didn't turn
    /// it off: the user did, in System Settings. That is them saying "don't
    /// keep this running". The first release answered with a permanent
    /// warning badge, and the helper went on reopening the app.
    public static func userSwitchedOffLoginItem(wanted: Bool, wasOn: Bool, isOn: Bool) -> Bool {
        wanted && wasOn && !isOn
    }
}
