import Foundation

public enum LiveSourceError: Error, LocalizedError, Equatable {
    case noGranolaKey
    case unknown(String)

    public var errorDescription: String? {
        switch self {
        case .noGranolaKey:
            return "no Granola API key: connect Granola in Meeting Archive"
        case .unknown(let name):
            return "no live source named '\(name)' (refreshable: granola)"
        }
    }
}

public enum LiveSources {
    /// Sources that sync on their own, as opposed to one-off file imports.
    public static let names = ["granola"]

    /// Build a live, refreshable source by provider name.
    ///
    /// `whileSomeoneWaits` is for sync-on-read: a failing provider gets two
    /// tries (about a second) instead of six, so a tool call is answered from
    /// the archive promptly. The next scheduled sync does the patient retrying.
    public static func make(_ name: String, environment: AppEnvironment = .current,
                            whileSomeoneWaits: Bool = false) throws -> any MeetingSource {
        guard name == "granola" else { throw LiveSourceError.unknown(name) }
        guard let key = try Credentials.granolaKey(environment) else { throw LiveSourceError.noGranolaKey }
        return GranolaAPIAdapter(client: GranolaClient(apiKey: key, baseURL: environment.granolaBaseURL,
                                                       maxAttempts: whileSomeoneWaits ? 2 : 6))
    }
}

/// Sync-on-read, the Proxy half of the design (SPEC §8): before the MCP helper
/// answers a tool call, pull recent changes from the live sources into the
/// archive, at most once per interval. The answer then comes from the archive,
/// never straight from a provider.
///
/// Failures never propagate. A failed fetch is recorded in `sync_runs` by the
/// store, and the caller carries on answering from what is already archived,
/// which is the point of keeping an archive.
public actor Refresher {
    public typealias SourceFactory = @Sendable () throws -> any MeetingSource

    private let archiveURL: @Sendable () -> URL
    /// Factories rather than sources, so the key is read at refresh time: a key
    /// added or changed after the helper started is picked up without
    /// restarting Claude.
    private let sources: [SourceFactory]
    private let minInterval: TimeInterval
    private let clock: @Sendable () -> TimeInterval
    private let log: @Sendable (String) -> Void
    private var last: TimeInterval?
    /// True while a refresh is under way, including one whose caller stopped
    /// waiting for it.
    private var running = false
    private let pause: @Sendable (TimeInterval) async -> Void

    public init(archiveURL: @escaping @Sendable () -> URL, sources: [SourceFactory], minInterval: TimeInterval = 300,
                clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                pause: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
                    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                },
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.archiveURL = archiveURL
        self.sources = sources
        self.minInterval = minInterval
        self.clock = clock
        self.pause = pause
        self.log = log
    }

    public var isRunning: Bool { running }

    /// Refresh if the interval has passed; returns one status line per source.
    ///
    /// `waitingAtMost` is how long the caller is prepared to be kept. A sync
    /// spaces its requests a quarter-second apart (SPEC §6.3), so a day with
    /// many meetings takes several seconds to pull: measured 7.4 s for 28
    /// changed notes, all of it spent before the assistant's question was even
    /// looked at. Past the limit this returns and the refresh carries on
    /// behind it; that question is answered from the archive as it stands, and
    /// the next one sees the new meetings.
    @discardableResult
    public func maybeRefresh(waitingAtMost limit: TimeInterval? = nil) async -> [String] {
        let now = clock()
        // One at a time. A refresh that outlasted an earlier caller is still
        // going; starting a second would fetch everything twice.
        if running { return [] }
        // Throttled from the START of the last attempt, successful or not: a
        // provider that is down must not be retried on every tool call of a
        // conversation.
        if let last, now - last < minInterval { return [] }
        last = now
        running = true
        guard let limit else { return await refresh() }
        return await refresh(waitingAtMost: limit)
    }

    /// What the most recent finished refresh reported.
    private var lastReport: [String] = []

    private func finished(_ report: [String]) {
        lastReport = report
        running = false
    }

    private func refresh() async -> [String] {
        let report = await Self.pull(archiveURL: archiveURL, sources: sources, log: log)
        finished(report)
        return report
    }

    /// Start the refresh and a timer, and return with whichever is first.
    ///
    /// Two free-standing tasks and one continuation, deliberately not a loop
    /// on this actor that sleeps and re-checks: that version aborted inside
    /// the Swift runtime (`swift_task_dealloc`: "freed pointer was not the
    /// last allocation", Swift 6.3.2) whenever it suspended more than once,
    /// for a reason not found. The tests in `SyncOnReadNeverKeepsTheAssistantWaiting`
    /// are what caught it.
    private func refresh(waitingAtMost limit: TimeInterval) async -> [String] {
        let archiveURL = self.archiveURL, sources = self.sources, log = self.log, pause = self.pause
        let report: [String]? = await withCheckedContinuation { continuation in
            let first = FirstAnswer(continuation)
            Task.detached {
                let report = await Self.pull(archiveURL: archiveURL, sources: sources, log: log)
                await self.finished(report)
                first.give(report)
            }
            Task.detached {
                await pause(limit)
                first.give(nil)
            }
        }
        if let report { return report }
        log("refresh is taking longer than \(limit) s; answering from the archive while it finishes")
        return ["refresh still running"]
    }

    /// Off the actor on purpose. Building a source reads the Keychain, which
    /// blocks for as long as macOS is asking the user for permission. On the
    /// actor that would also stall everything else it does: a tool call was
    /// measured waiting 24 s behind a Keychain prompt.
    private static func pull(archiveURL: @Sendable () -> URL, sources: [SourceFactory],
                             log: @Sendable (String) -> Void) async -> [String] {
        var report: [String] = []
        do {
            // A writable connection for the refresh only. Queries keep using
            // their own read-only connection.
            let store = try ArchiveStore(url: archiveURL())
            for factory in sources {
                do {
                    let source = try await offThePool(factory)
                    let result = try await store.incrementalSync(source)
                    report.append("\(source.name): \(result.inserted) new, \(result.updated) updated")
                } catch {
                    report.append("refresh failed: \(errorText(error))")
                    log("refresh failed: \(errorText(error))")
                }
            }
        } catch {
            report.append("refresh failed: \(errorText(error))")
            log("refresh failed: \(errorText(error))")
        }
        return report
    }

    /// Run a call that may block (building a source reads the Keychain, which
    /// waits for as long as macOS is asking the user) on a thread of its own.
    ///
    /// Not on Swift's task pool, which has about one thread per core. Blocked
    /// there, it held one of a GitHub runner's three threads, the tasks around
    /// it held the rest, and the timer that answers the assistant after
    /// `waitingAtMost` had nowhere to run: 1.7 s for a 0.2 s limit. With the
    /// pool cut to one thread (LIBDISPATCH_COOPERATIVE_POOL_STRICT=1) the
    /// limit was not kept at all.
    private static func offThePool<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(with: Result { try work() })
            }
        }
    }
}

/// Hands a continuation its first answer and ignores the rest: the refresh
/// and its timer both report here, and a continuation may be resumed once.
private final class FirstAnswer: @unchecked Sendable {   // `continuation` is guarded by `lock`
    private let lock = NSLock()
    private var continuation: CheckedContinuation<[String]?, Never>?

    init(_ continuation: CheckedContinuation<[String]?, Never>) {
        self.continuation = continuation
    }

    func give(_ value: [String]?) {
        let waiting = lock.withLock { () -> CheckedContinuation<[String]?, Never>? in
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: value)
    }
}
