import Foundation
import Testing
@testable import ArchiveCore

/// Rules a review found missing: what one bad note, one dropped connection or
/// a stale archive may and may not do.

/// A transport that throws, as URLSession does when the network is gone.
private final class Flaky: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var failuresLeft: Int
    private(set) var calls = 0
    let body: String

    init(failures: Int, then body: String = #"{"notes": []}"#) {
        failuresLeft = failures
        self.body = body
    }

    func get(_ url: URL, headers: [String: String]) async throws -> HTTPResponse {
        let fail = lock.withLock { () -> Bool in
            calls += 1
            failuresLeft -= 1
            return failuresLeft >= 0
        }
        if fail { throw URLError(.networkConnectionLost) }
        return HTTPResponse(status: 200, body: Data(body.utf8))
    }
}

private final class Sleeps: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var all: [TimeInterval] = []
    func add(_ seconds: TimeInterval) { lock.withLock { all.append(seconds) } }
}

@Suite struct GranolaSyncRules {
    private static let note = #"{"id": "ID", "title": "Fine", "created_at": "2026-04-01T10:00:00Z", "transcript": []}"#

    private func adapter(_ notes: [(String, FakeGranola.Reply)]) -> GranolaAPIAdapter {
        let list = "{\"notes\": [" + notes.map { "{\"id\": \"\($0.0)\"}" }.joined(separator: ",") + "], \"hasMore\": false}"
        var routes: [(String, [FakeGranola.Reply])] = [("/v1/notes?", [.json(list)])]
        for (id, reply) in notes { routes.append(("/v1/notes/\(id)", [reply])) }
        return GranolaAPIAdapter(client: GranolaClient(apiKey: "k", baseURL: "https://api.test", minInterval: 0,
                                                       transport: FakeGranola(routes), sleep: { _ in }))
    }

    @Test func aDroppedConnectionIsRetriedNotFatal() async throws {
        let sleeps = Sleeps()
        let transport = Flaky(failures: 2)
        let client = GranolaClient(apiKey: "k", baseURL: "https://api.test", minInterval: 0, transport: transport,
                                   sleep: { sleeps.add($0) })
        #expect(try await client.listNotes().isEmpty)
        #expect(transport.calls == 3)
        #expect(sleeps.all == [1, 2])
    }

    @Test func aNetworkThatStaysDownFailsInTheSystemsOwnWords() async throws {
        let transport = Flaky(failures: 99)
        let client = GranolaClient(apiKey: "k", baseURL: "https://api.test", minInterval: 0, transport: transport,
                                   sleep: { _ in })
        await #expect(throws: URLError.self) { try await client.listNotes() }
        #expect(transport.calls == 6)
    }

    /// One note Granola lists but won't serve used to fail every sync, for good.
    @Test func oneNoteGranolaWillNotServeDoesNotStopTheRest() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        let source = adapter([
            ("not_ok", .json(Self.note.replacingOccurrences(of: "ID", with: "not_ok"))),
            ("not_gone", .status(403)),
            ("not_odd", .json(#"{"id": "not_odd", "title": "no start time at all"}"#)),
            ("not_torn", .json(#"{"id": "not_torn", "created_at": "2026-04-01T10:00:00Z", "transcript": [{"text": "no times"}]}"#)),
        ])
        let result = try await store.incrementalSync(source)
        #expect(result.inserted == 1)
        #expect(result.skipped.map(\.id) == ["not_gone", "not_odd", "not_torn"])
        #expect(result.skipped.first?.why == "HTTP 403")
        let stats = try await store.stats()[0]
        #expect(stats.lastStatus == "ok")
        #expect(stats.lastDetail?.contains("skipped 3: not_gone (HTTP 403)") == true)
        #expect(try await store.lastOKSync(source: "granola") != nil)   // the next run is not stuck behind it
    }

    @Test(arguments: [401, 402, 500])
    func whatIsAboutTheAccountOrTheServiceStillFailsTheRun(status: Int) async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        await #expect(throws: GranolaError.self) {
            try await store.incrementalSync(adapter([("not_a", .status(status))]))
        }
        #expect(try await store.lastOKSync(source: "granola") == nil)
    }

    @Test func whenEveryNoteFailsTheFaultIsNotInTheNotes() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        let all = (0..<5).map { ("not_\($0)", FakeGranola.Reply.status(403)) }
        await #expect(throws: GranolaError.self) { try await store.incrementalSync(adapter(all)) }
        // Four is still "some notes are bad": the run stands.
        #expect(try await store.incrementalSync(adapter(Array(all.prefix(4)))).skipped.count == 4)
    }

    @Test func anAddressIsNotAName() throws {
        let note = try JSONValue.parse(#"""
            {"id": "n", "created_at": "2026-04-01T10:00:00Z",
             "attendees": [{"email": "Pat@x.com", "name": "pat@x.com"}, {"email": "sam@x.com", "name": ""},
                           {"email": "lee@x.com", "name": "Lee"}]}
            """#)
        let attendees = try GranolaAPIAdapter.toMeeting(note).attendees
        #expect(attendees == [Attendee(email: "lee@x.com", name: "Lee"), Attendee(email: "pat@x.com", name: nil),
                              Attendee(email: "sam@x.com", name: nil)])
    }
}

@Suite struct DateBounds {
    private let sydney = TimeZone(identifier: "Australia/Sydney")!   // UTC+11 in March, +10 in July

    @Test func aDateIsADayWhereTheUserIs() {
        #expect(DateBound("2026-03-05", end: false, timeZone: sydney)
                == DateBound("2026-03-04T13:00:00Z", end: false, timeZone: sydney))
        let end = DateBound("2026-03-05", end: true, timeZone: sydney)
        #expect(end?.comparison == "<" && end?.moment == "2026-03-05T13:00:00.000Z")
        #expect(DateBound("2026-07-01", end: false, timeZone: sydney)?.moment == "2026-06-30T14:00:00.000Z")
        // The day the clocks go back is 25 hours long, and all of it is included.
        #expect(DateBound("2026-04-05", end: false, timeZone: sydney)?.moment == "2026-04-04T13:00:00.000Z")
        #expect(DateBound("2026-04-05", end: true, timeZone: sydney)?.moment == "2026-04-05T14:00:00.000Z")
    }

    @Test func aTimestampIsAnInstantAndLocalWithoutAnOffset() {
        #expect(DateBound("2026-03-05T22:00:00", end: false, timeZone: sydney)?.moment == "2026-03-05T11:00:00.000Z")
        #expect(DateBound("2026-03-05T22:00:00.250", end: true, timeZone: sydney)
                == DateBound("2026-03-05T11:00:00.250Z", end: true, timeZone: sydney))
        #expect(DateBound("2026-03-05T22:00:00+11:00", end: true, timeZone: sydney)?.comparison == "<=")
        #expect(DateBound("2026-03-05T11:00:00-05:00", end: false, timeZone: sydney)?.moment == "2026-03-05T16:00:00.000Z")
        #expect(DateBound(" 2026-03-05 ", end: false, timeZone: sydney) != nil)
    }

    @Test(arguments: ["last week", "2026-3-5", "yesterday", "2026-13-45", "2026-02-30", "", "20260305"])
    func whatIsNotADateIsRefused(text: String) {
        #expect(DateBound(text, end: false) == nil)
        #expect(DateBound(text, end: true) == nil)
    }
}

@Suite struct TellingTheAssistantTheArchiveIsBehind {
    private func run(_ store: ArchiveStore, _ ago: TimeInterval, _ status: String = "ok", source: String = "granola",
                     now: Timestamp) async throws {
        try await store.recordRunForTesting(source: source, started: now.adding(seconds: -Int64(ago)).secondsForm,
                                            status: status)
    }

    @Test func oneSentencePerSourceThatIsBehind() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        let now = Timestamp(iso: "2026-11-29T12:00:00Z")!
        #expect(try await store.staleness(now: now).isEmpty)          // Granola never connected: nothing expected
        try await run(store, 86_400, "error", now: now)
        #expect(try await store.staleness(now: now) == ["Note: granola has never synced successfully, so its meetings "
                                                        + "may be missing from these results."])
        try await run(store, 21 * 86_400, now: now)
        try await run(store, 3600, "error", now: now)                 // still trying, still failing
        #expect(try await store.staleness(now: now) == ["Note: granola has not synced since 2026-11-08, so meetings "
                                                        + "after that may be missing from these results."])
        try await run(store, 30 * 3600, now: now)                     // a nightly job is a day behind by design
        #expect(try await store.staleness(now: now).isEmpty)
        try await run(store, 300, "error", now: now)                  // current overall, but the newest check failed
        #expect(try await store.staleness(now: now) == ["Note: the last check of granola for new meetings failed, "
                                                        + "so the newest may be missing from these results."])
        try await run(store, 60, now: now)
        try await run(store, 30 * 86_400, source: "jamie", now: now)  // an import is not expected to recur
        #expect(try await store.staleness(now: now).isEmpty)
    }
}

@Suite struct AskingTheAppToSync {
    private final class World: @unchecked Sendable {
        let lock = NSLock()
        var appRunning = true, hasKey = true
        var runs: [(id: Int64, started: Timestamp)] = []
        var posts = 0
        /// What the app does when asked: after this many polls, record a run.
        var appAnswersAfter: Int? = 2
        var polls = 0
        let now = Timestamp(iso: "2026-11-29T12:00:00Z")!
    }

    private func refresher(_ world: World) -> AppRefresher {
        AppRefresher(minInterval: 300,
                     appRunning: { world.lock.withLock { world.appRunning } },
                     hasKey: { world.lock.withLock { world.hasKey } },
                     latestRun: { world.lock.withLock { world.runs.last } },
                     post: { world.lock.withLock { world.posts += 1; world.polls = 0 } },
                     now: { world.now },
                     pause: { _ in
                         world.lock.withLock {
                             world.polls += 1
                             if let after = world.appAnswersAfter, world.polls == after, world.posts > 0 {
                                 world.runs.append((Int64(world.runs.count + 1), world.now))
                             }
                         }
                     })
    }

    @Test func theAppSyncsAndTheHelperWaitsForIt() async {
        let world = World()
        #expect(await refresher(world).refresh(waitingAtMost: 2.5) == .refreshed)
        #expect(world.posts == 1 && world.polls == 2)
        // A run that recent is not asked for again, by this helper or any other.
        #expect(await refresher(world).refresh(waitingAtMost: 2.5) == .notNeeded)
        #expect(world.posts == 1)
    }

    @Test func aSlowSyncNeverKeepsTheAssistantWaiting() async {
        let world = World()
        world.appAnswersAfter = nil
        #expect(await refresher(world).refresh(waitingAtMost: 2.5) == .stillRunning)
        #expect(world.polls == 25)        // 2.5 s in tenths, then the archive as it stands
    }

    @Test func withNoAppTheHelperSyncsItself() async {
        let world = World()
        world.appRunning = false
        #expect(await refresher(world).refresh(waitingAtMost: 2.5) == .appNotRunning)
        #expect(world.posts == 0)
    }

    @Test func nothingIsAskedWithoutAKeyOrRightAfterAFailedRun() async {
        let world = World()
        world.hasKey = false
        #expect(await refresher(world).refresh(waitingAtMost: 2.5) == .notNeeded)
        world.hasKey = true
        world.runs = [(7, world.now.adding(seconds: -299))]     // any run, a failed one included
        #expect(await refresher(world).refresh(waitingAtMost: 2.5) == .notNeeded)
        world.runs = [(7, world.now.adding(seconds: -301))]
        #expect(await refresher(world).refresh(waitingAtMost: 2.5) == .refreshed)
        #expect(world.posts == 1)
    }

    @Test func aTestHomeNeverSharesTheRealAppsSignal() {
        let real = AppRefresher.notificationName(AppEnvironment(variables: [:]))
        let a = AppRefresher.notificationName(AppEnvironment(variables: ["MEETING_ARCHIVE_HOME": "/tmp/a"]))
        let b = AppRefresher.notificationName(AppEnvironment(variables: ["MEETING_ARCHIVE_HOME": "/tmp/b"]))
        #expect(real == "com.kanetechgroup.MeetingArchive.refresh-requested")
        #expect(a != real && b != real && a != b)
        #expect(a == AppRefresher.notificationName(AppEnvironment(variables: ["MEETING_ARCHIVE_HOME": "/tmp/a/"])))
    }

    @Test func theRunLogIsReadWithoutOpeningTheArchiveForWriting() async throws {
        let scratch = try Scratch()
        #expect(ArchiveStore.latestRun(source: "granola", at: scratch.file("none.db")) == nil)
        let store = try scratch.store()
        #expect(ArchiveStore.latestRun(source: "granola", at: store.url) == nil)
        try await store.sync(source: "granola", meetings: [])
        try await store.sync(source: "jamie", meetings: [])
        let first = try #require(ArchiveStore.latestRun(source: "granola", at: store.url))
        try await store.sync(source: "granola", meetings: [])
        #expect(ArchiveStore.latestRun(source: "granola", at: store.url)?.id != first.id)
    }
}

@Suite struct FileNames {
    @Test func fitIn255BytesWhateverTheScript() {
        for title in [String(repeating: "会議", count: 60), String(repeating: "🎉", count: 90),
                      String(repeating: "é", count: 200)] {
            let name = MarkdownExport.safeName(title)
            #expect(name.utf8.count <= MarkdownExport.maxNameBytes)
            #expect(name.unicodeScalars.count <= 80)
            #expect(!name.isEmpty)
        }
        #expect(MarkdownExport.safeName(String(repeating: "a", count: 79) + ". b") == String(repeating: "a", count: 79))
        #expect(MarkdownExport.safeName("  Q3 / plan: \"final\".  ") == "Q3 plan final")
        #expect(MarkdownExport.safeName("...") == "Untitled")
    }
}
