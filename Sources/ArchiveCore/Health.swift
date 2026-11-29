import Foundation

/// Sync health, by SPEC §5.3's rule.
public enum Health {
    /// A watched source with no successful run in this long is unhealthy.
    /// Two days, the CLI's `status --max-age-days` default: long enough that a
    /// laptop closed over a weekend day doesn't raise an alarm.
    public static let maxAge: TimeInterval = 2 * 86_400

    /// The watched sources that are unhealthy: no `ok` run within `maxAge`, or
    /// never run at all.
    public static func staleSources(stats: [SourceStats], watched: [String], now: Date = Date(),
                                    maxAge: TimeInterval = Health.maxAge) -> [String] {
        watched.filter { name in
            guard let lastOK = stats.first(where: { $0.source == name })?.lastOK,
                  let time = Timestamp(iso: lastOK)
            else { return true }   // a source that has never synced is the most stale of all
            return now.timeIntervalSince(time.date) > maxAge
        }
    }
}

/// Something the user needs to know about (MACOS_APP §6.5).
public struct Problem: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable {
        case archive, trialEnded, keyRejected, sourceStale, backupFailed, loginItem
    }

    public var kind: Kind
    /// Stable per problem (`sourceStale:granola`), so the same problem isn't announced twice.
    public var id: String
    /// A few words for the menu's top line, which is never more than one line (MACOS_APP §5.2).
    public var title: String
    /// One plain sentence: what is wrong and what to do.
    public var message: String

    public init(kind: Kind, id: String? = nil, title: String? = nil, message: String) {
        self.kind = kind
        self.id = id ?? kind.rawValue
        self.title = title ?? message
        self.message = message
    }
}

/// Decides when a problem deserves a notification. Pure, so the "exactly one
/// clear message" promise is tested rather than hoped for.
///
/// - A new problem is announced once.
/// - A stale source is announced again at most once a day while it lasts.
/// - A failed backup or a rejected key is announced once per occurrence.
/// - When every announced problem has cleared: one "back to normal".
/// - Success is never announced.
public struct ProblemNotifier: Sendable, Equatable {
    /// Problem id → when it was last announced. Persisted by the app, so
    /// relaunching doesn't repeat an announcement.
    public var announced: [String: Date]

    public init(announced: [String: Date] = [:]) {
        self.announced = announced
    }

    public static let allClear = "Everything is working again."

    /// Feed in the current problems; returns the notification texts to post now.
    public mutating func update(active: [Problem], now: Date = Date()) -> [String] {
        var messages: [String] = []
        for problem in active {
            if let last = announced[problem.id] {
                guard problem.kind == .sourceStale, now.timeIntervalSince(last) >= 86_400 else { continue }
            }
            announced[problem.id] = now
            messages.append(problem.message)
        }
        let activeIDs = Set(active.map(\.id))
        let cleared = announced.keys.filter { !activeIDs.contains($0) }
        for id in cleared { announced[id] = nil }
        // Only when nothing announced remains: "back to normal" while another
        // problem is still open would be a lie.
        if !cleared.isEmpty, announced.isEmpty { messages.append(Self.allClear) }
        return messages
    }
}
