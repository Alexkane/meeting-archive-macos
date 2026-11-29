// Cross-implementation tests (MACOS_APP.md §8, layers 1–3): the same inputs go
// through the Python reference and through ArchiveCore, and the results must match.
//
// They need the reference repository. It is looked for at
// $MEETING_ARCHIVE_REFERENCE, then ../meeting-archive beside this package. If
// it isn't there the suite FAILS rather than skips: a skipped conformance tier
// looks exactly like a passing one. Set MEETING_ARCHIVE_SKIP_CONFORMANCE=1 to
// skip on purpose.

import Foundation
import Testing
@testable import ArchiveCore

enum Reference {
    static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    static let skip = ProcessInfo.processInfo.environment["MEETING_ARCHIVE_SKIP_CONFORMANCE"] == "1"

    static let repo: URL = {
        if let path = ProcessInfo.processInfo.environment["MEETING_ARCHIVE_REFERENCE"], !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        return packageRoot.deletingLastPathComponent().appendingPathComponent("meeting-archive")
    }()

    static let driver = packageRoot.appendingPathComponent("Tests/ConformanceTests/Drivers/reference.py")
    static let sessions = packageRoot.appendingPathComponent("Tests/ConformanceTests/Sessions")

    /// The helper `swift test` built next to the test bundle.
    static let helper: URL = {
        let bundle = Bundle.allBundles.first { $0.bundlePath.hasSuffix(".xctest") }
        let beside = bundle?.bundleURL.deletingLastPathComponent().appendingPathComponent("meeting-archive-mcp")
        if let beside, FileManager.default.isExecutableFile(atPath: beside.path) { return beside }
        return packageRoot.appendingPathComponent(".build/debug/meeting-archive-mcp")
    }()

    struct Missing: Error, CustomStringConvertible {
        var description: String {
            "reference implementation not found at \(Reference.repo.path). Set MEETING_ARCHIVE_REFERENCE to a "
                + "checkout of meeting-archive, or MEETING_ARCHIVE_SKIP_CONFORMANCE=1 to skip these tests on purpose."
        }
    }

    static func require() throws {
        guard FileManager.default.fileExists(atPath: repo.appendingPathComponent("src/meeting_archive/store.py").path)
        else { throw Missing() }
    }

    struct Output {
        var status: Int32
        var stdout: String
        var stderr: String
    }

    /// Run a program to completion and collect its output.
    ///
    /// Async, with stdin/stdout/stderr as files rather than pipes. Swift Testing
    /// runs tests in parallel on the cooperative thread pool; the first version
    /// blocked those threads on pipe reads and `waitUntilExit`, and with every
    /// pool thread blocked the GCD work that fed the pipes never ran: the whole
    /// suite hung with no child process left alive.
    @discardableResult
    static func run(_ executable: URL, _ arguments: [String], stdin: String = "",
                    environment: [String: String] = [:]) async throws -> Output {
        let scratch = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let files = ["in", "out", "err"].map { scratch.appendingPathComponent($0) }
        try Data(stdin.utf8).write(to: files[0])
        for file in files.dropFirst() { FileManager.default.createFile(atPath: file.path, contents: nil) }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        // Never let a test reach the real key or the real archive.
        env["GRANOLA_API_KEY"] = nil
        env["MEETING_ARCHIVE_DB"] = nil
        // Nor the real home. The helper keeps its activity log and reads the
        // app's settings there, and a helper run with `--db` is supposed to
        // leave both alone, but "supposed to" is what a test exists to check:
        // when that rule was deliberately broken to see the test fail, the
        // helper wrote sixty lines of fixture searches into the developer's
        // real Application Support. With a throwaway home a broken rule has
        // nowhere real to write.
        env["MEETING_ARCHIVE_HOME"] = scratch.appendingPathComponent("home").path
        // The Python server logs wherever this says (SPEC §8.1) and knows
        // nothing of MEETING_ARCHIVE_HOME, so it needs its own fence. Left
        // alone when the test supplies a home, because then the log's default
        // place inside that home is the thing under test.
        if environment["MEETING_ARCHIVE_HOME"] == nil {
            env["MEETING_ARCHIVE_ACTIVITY_LOG"] = scratch.appendingPathComponent("activity.jsonl").path
        }
        for (key, value) in environment { env[key] = value }
        process.environment = env
        process.standardInput = try FileHandle(forReadingFrom: files[0])
        process.standardOutput = try FileHandle(forWritingTo: files[1])
        process.standardError = try FileHandle(forWritingTo: files[2])
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in done.resume() }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                done.resume(throwing: error)
            }
        }
        return Output(status: process.terminationStatus,
                      stdout: String(decoding: try Data(contentsOf: files[1]), as: UTF8.self),
                      stderr: String(decoding: try Data(contentsOf: files[2]), as: UTF8.self))
    }

    static func python(_ arguments: [String], stdin: String = "",
                       environment: [String: String] = [:]) async throws -> Output {
        try await run(URL(fileURLWithPath: "/usr/bin/env"), ["python3"] + arguments, stdin: stdin,
                environment: environment.merging(["PYTHONPATH": repo.appendingPathComponent("src").path]) { $1 })
    }

    static func cli(db: URL, _ arguments: [String], stdin: String = "",
                    environment: [String: String] = [:]) async throws -> Output {
        try await python(["-m", "meeting_archive.cli", "--db", db.path] + arguments, stdin: stdin,
                         environment: environment)
    }

    /// Where the recorded sessions pretend the user is. Far from UTC on
    /// purpose: a date range read as UTC days gives the same answers as one
    /// read as local days when the two coincide, and CI runs in UTC.
    static let sessionZone = ["TZ": "Australia/Sydney"]

    static func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ma-conformance-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The same text reference.py's LONG_TRANSCRIPT builds.
    static let longTranscript = String(repeating: "wörd 🙂 ", count: 12_000)

    /// Build the golden archive with the Python reference; returns (db, note JSON).
    static func pythonGolden(in folder: URL) async throws -> (db: URL, note: URL) {
        let db = folder.appendingPathComponent("python.db")
        let note = folder.appendingPathComponent("note.json")
        let result = try await python([driver.path, "golden", repo.path, db.path, note.path])
        guard result.status == 0 else { throw Failure(what: "reference.py golden failed: \(result.stderr)") }
        return (db, note)
    }

    /// Build the same archive with ArchiveCore, from the same inputs.
    static func swiftGolden(in folder: URL, note: URL) async throws -> URL {
        let db = folder.appendingPathComponent("swift.db")
        let store = try ArchiveStore(url: db)
        let fixture = repo.appendingPathComponent("tests/fixtures/jamie_export.csv")
        try await store.sync(from: JamieCSVAdapter(export: JamieExport(url: fixture), incompleteIDs: ["lock00000001"]))
        let meeting = try GranolaAPIAdapter.toMeeting(try JSONValue.parse(try Data(contentsOf: note)))
        try await store.sync(source: "granola", meetings: [meeting])
        try await store.sync(source: "granola", meetings: [
            Meeting(source: "granola", sourceID: "not_LONG", title: "Long one", startUTC: "2026-04-01T10:00:00Z",
                    raw: .object(JSONObject()), transcript: longTranscript,
                    attendees: [Attendee(email: "pat@example.com", name: "Pat Example")]),
        ])
        return db
    }

    struct Failure: Error, CustomStringConvertible {
        let what: String
        var description: String { what }
    }

    static func rows(_ db: URL, _ sql: String) throws -> [[SQLiteValue]] {
        let connection = try SQLiteDatabase(path: db.path, readOnly: true)
        defer { connection.close() }
        return try connection.run(sql).map(\.values)
    }
}

@Suite(.enabled(if: !Reference.skip, "MEETING_ARCHIVE_SKIP_CONFORMANCE=1"))
struct GoldenFixtures {
    /// Layer 1: the same inputs produce identical rows in both implementations,
    /// apart from imported_at and updated_at.
    @Test func sameInputsGiveSameRows() async throws {
        try Reference.require()
        let folder = try Reference.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let python = try await Reference.pythonGolden(in: folder)
        let swift = try await Reference.swiftGolden(in: folder, note: python.note)

        // raw_json is compared as bytes too. SPEC §3.2 doesn't require that,
        // but when it holds, moving between the CLI and the app rewrites nothing.
        let meetings = """
            SELECT id, source, source_id, title, start_utc, end_utc, short_summary, summary, notes,
                   tasks, transcript, url, incomplete, raw_json FROM meetings ORDER BY id
            """
        let fromPython = try Reference.rows(python.db, meetings)
        #expect(fromPython.count == 5)
        #expect(try Reference.rows(swift, meetings) == fromPython)
        for table in ["SELECT meeting_id, email, name FROM attendees ORDER BY meeting_id, email",
                      "SELECT meeting_id, tag FROM tags ORDER BY meeting_id, tag",
                      "SELECT source, status, seen, inserted, updated, detail FROM sync_runs ORDER BY id"] {
            #expect(try Reference.rows(swift, table) == Reference.rows(python.db, table), "\(table)")
        }
    }

    /// The file itself is the same kind of file: schema, version, journal mode.
    @Test func sameSchema() async throws {
        try Reference.require()
        let folder = try Reference.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let python = try await Reference.pythonGolden(in: folder)
        let swift = try await Reference.swiftGolden(in: folder, note: python.note)
        for query in ["SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name",
                      "PRAGMA user_version", "PRAGMA journal_mode"] {
            #expect(try Reference.rows(swift, query) == Reference.rows(python.db, query), "\(query)")
        }
        let reference = try String(contentsOf: Reference.repo.appendingPathComponent("src/meeting_archive/schema.sql"),
                                   encoding: .utf8)
        #expect(Schema.sql == reference, "Schema.swift has drifted from the reference schema.sql")
    }

    /// The fixtures copied into this package are still the reference's.
    @Test func fixtureCopiesAreCurrent() async throws {
        try Reference.require()
        let fixtures = Reference.packageRoot.appendingPathComponent("Tests/Fixtures")
        #expect(try Data(contentsOf: fixtures.appendingPathComponent("jamie_export.csv"))
                == Data(contentsOf: Reference.repo.appendingPathComponent("tests/fixtures/jamie_export.csv")))
        let folder = try Reference.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let python = try await Reference.pythonGolden(in: folder)
        #expect(try JSONValue.parse(Data(contentsOf: fixtures.appendingPathComponent("granola_note.json")))
                == JSONValue.parse(Data(contentsOf: python.note)))
    }

    /// SPEC §10: a Markdown export reads the same from either implementation.
    @Test(arguments: ["UTC", "America/New_York", "Asia/Kolkata"])
    func sameMarkdown(zone: String) async throws {
        try Reference.require()
        let folder = try Reference.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let python = try await Reference.pythonGolden(in: folder)
        let out = folder.appendingPathComponent("md")
        let result = try await Reference.python([Reference.driver.path, "markdown", python.db.path, out.path, zone])
        #expect(result.status == 0, "\(result.stderr)")

        let store = try ArchiveStore(url: python.db, mode: .readOnly)
        let timeZone = try #require(TimeZone(identifier: zone))
        let ids = try await store.list(limit: 100).map(\.id)
        #expect(ids.count == 5)
        for id in ids {
            let meeting = try #require(try await store.meeting(id: id))
            let file = out.appendingPathComponent(MarkdownExport.fileName(for: meeting, timeZone: timeZone) + ".md")
            let expected = try String(contentsOf: file, encoding: .utf8)
            #expect(MarkdownExport.render(meeting, timeZone: timeZone) == expected, "\(id) in \(zone)")
        }
    }
}

@Suite(.enabled(if: !Reference.skip, "MEETING_ARCHIVE_SKIP_CONFORMANCE=1"))
struct RoundTrip {
    /// Layer 2: Python writes → Swift reads, searches and backs up → Python reads the backup.
    @Test func pythonWritesSwiftReadsAndBacksUp() async throws {
        try Reference.require()
        let folder = try Reference.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let python = try await Reference.pythonGolden(in: folder)

        let store = try ArchiveStore(url: python.db)
        #expect(try await store.search("budget").first?.id == "jamie:abc123def456")
        #expect(try await store.meetingCount() == 5)
        // Re-importing through Swift what Python imported changes nothing:
        // the two serialize raw_json to the same bytes.
        let fixture = Reference.repo.appendingPathComponent("tests/fixtures/jamie_export.csv")
        let again = try await store.sync(from: JamieCSVAdapter(export: JamieExport(url: fixture)))
        #expect(again.unchanged == 3 && again.inserted == 0 && again.updated == 0)

        let snapshot = try await store.backup(to: folder.appendingPathComponent("backups"), createDestination: true)
        let check = try await Reference.python([Reference.driver.path, "check-backup", snapshot.path])
        #expect(check.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "ok 5 1", "\(check.stderr)")
        // And the documented restore command works on it.
        let gunzip = try await Reference.run(URL(fileURLWithPath: "/usr/bin/gunzip"), ["-t", snapshot.path])
        #expect(gunzip.status == 0, "\(gunzip.stderr)")
    }

    /// …and in reverse: Swift writes → the Python CLI reads, re-imports and
    /// backs up → Swift restores Python's backup.
    @Test func swiftWritesPythonReadsAndBacksUp() async throws {
        try Reference.require()
        let folder = try Reference.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let python = try await Reference.pythonGolden(in: folder)
        let swift = try await Reference.swiftGolden(in: folder, note: python.note)

        let status = try await Reference.cli(db: swift, ["status"])
        #expect(status.status == 0, "\(status.stdout)\(status.stderr)")
        #expect(status.stdout.contains("jamie: 3 meetings (1 incomplete)"))
        #expect(status.stdout.contains("granola: 2 meetings"))

        let search = try await Reference.cli(db: swift, ["search", "budget"])
        #expect(search.stdout.contains("jamie:abc123def456"))

        let fixture = Reference.repo.appendingPathComponent("tests/fixtures/jamie_export.csv").path
        let reimport = try await Reference.cli(db: swift, ["import-jamie", fixture])
        #expect(reimport.stdout.contains("3 seen, 0 new, 0 updated, 3 unchanged"), "\(reimport.stdout)")

        let backups = folder.appendingPathComponent("py-backups")
        let backup = try await Reference.cli(db: swift, ["backup", backups.path])
        #expect(backup.status == 0, "\(backup.stderr)")
        let snapshot = try #require(ArchiveStore.snapshots(in: backups, stem: "swift").keys.first)

        // Restore Python's snapshot over a different archive.
        let other = try ArchiveStore(url: folder.appendingPathComponent("other.db"))
        #expect(try await other.meetingCount() == 0)
        let safety = try await other.restore(from: snapshot).safetyCopy
        #expect(FileManager.default.fileExists(atPath: safety.path))
        #expect(try await other.meetingCount() == 5)
        #expect(try await other.search("budget").first?.id == "jamie:abc123def456")
        #expect(try await other.integrityCheck() == "ok")
    }
}

@Suite(.enabled(if: !Reference.skip, "MEETING_ARCHIVE_SKIP_CONFORMANCE=1"))
struct MCPConformance {
    /// The reference server reports its own version; nothing else may differ.
    static func normalize(_ line: String) -> String {
        line.replacingOccurrences(of: #""version": "[^"]*""#, with: #""version": "X""#, options: .regularExpression)
    }

    /// Layer 3: recorded JSON-RPC sessions against both servers; every reply
    /// line must match byte for byte.
    @Test(arguments: ["01-handshake", "02-errors", "03-search", "04-list", "05-get"])
    func sameReplies(session: String) async throws {
        try Reference.require()
        let folder = try Reference.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try await Reference.pythonGolden(in: folder).db
        let input = try String(contentsOf: Reference.sessions.appendingPathComponent("\(session).jsonl"), encoding: .utf8)

        let python = try await Reference.cli(db: db, ["mcp"], stdin: input, environment: Reference.sessionZone)
        let swift = try await Reference.run(Reference.helper, ["--db", db.path], stdin: input,
                                            environment: Reference.sessionZone)
        try Self.expectSame(python, swift, session)
    }

    private static func expectSame(_ python: Reference.Output, _ swift: Reference.Output, _ session: String) throws {
        #expect(python.status == 0, "\(python.stderr)")
        #expect(swift.status == 0, "\(swift.stderr)")

        let expected = python.stdout.split(separator: "\n").map { Self.normalize(String($0)) }
        let actual = swift.stdout.split(separator: "\n").map { Self.normalize(String($0)) }
        #expect(!expected.isEmpty)
        #expect(actual.count == expected.count)
        for (n, pair) in zip(actual, expected).enumerated() {
            #expect(pair.0 == pair.1, "\(session), reply \(n + 1)")
        }
    }

    /// The date range is read as days where the user is, in both, and the
    /// answer really changes with the zone (so the session can't be passing
    /// by both ignoring it).
    @Test func aDateIsADayWhereTheUserIs() async throws {
        try Reference.require()
        let folder = try Reference.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try await Reference.pythonGolden(in: folder).db
        // jamie:zzz999yyy888 starts 2026-03-05T18:30Z: the 5th in London, already the 6th in Sydney.
        let ask = #"{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "list_meetings", "arguments": {"from_date": "2026-03-06", "to_date": "2026-03-06"}}}"# + "\n"
        var answers: [String: String] = [:]
        for zone in ["Australia/Sydney", "Europe/London", "America/Los_Angeles"] {
            let python = try await Reference.cli(db: db, ["mcp"], stdin: ask, environment: ["TZ": zone])
            let swift = try await Reference.run(Reference.helper, ["--db", db.path], stdin: ask, environment: ["TZ": zone])
            try Self.expectSame(python, swift, zone)
            answers[zone] = swift.stdout
        }
        #expect(answers["Australia/Sydney"]?.contains("jamie:zzz999yyy888") == true)
        #expect(answers["Europe/London"]?.contains("jamie:zzz999yyy888") == false)
        #expect(answers["America/Los_Angeles"]?.contains("jamie:zzz999yyy888") == false)
    }

    /// Both servers tell the assistant, in the same words, when the archive is behind.
    @Test(arguments: [["30", "ok"], ["0", "error"]])
    func sameNotesWhenTheArchiveIsBehind(_ how: [String]) async throws {
        try Reference.require()
        let folder = try Reference.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try await Reference.pythonGolden(in: folder).db
        let aged = try await Reference.python([Reference.driver.path, "age-runs", db.path, how[0], how[1]])
        #expect(aged.status == 0, "\(aged.stderr)")
        for session in ["03-search", "04-list", "05-get"] {
            let input = try String(contentsOf: Reference.sessions.appendingPathComponent("\(session).jsonl"), encoding: .utf8)
            let python = try await Reference.cli(db: db, ["mcp"], stdin: input, environment: Reference.sessionZone)
            let swift = try await Reference.run(Reference.helper, ["--db", db.path], stdin: input,
                                                environment: Reference.sessionZone)
            try Self.expectSame(python, swift, "\(session), runs \(how)")
            // And the note is really there (search and list) or really absent (get).
            let noted = swift.stdout.contains(how[1] == "ok" ? "Note: granola has not synced since"
                                                              : "Note: the last check of granola for new meetings failed")
            #expect(noted == (session != "05-get"), "\(session)")
        }
    }

    /// Queries really are read-only: the archive's bytes don't change.
    @Test func serverNeverWrites() async throws {
        try Reference.require()
        let folder = try Reference.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try await Reference.pythonGolden(in: folder).db
        let before = try Data(contentsOf: db)
        for session in ["03-search", "04-list", "05-get"] {
            let input = try String(contentsOf: Reference.sessions.appendingPathComponent("\(session).jsonl"), encoding: .utf8)
            _ = try await Reference.run(Reference.helper, ["--db", db.path], stdin: input)
        }
        #expect(try Data(contentsOf: db) == before)
    }

    @Test func missingArchiveExitsWithoutTouchingStdout() async throws {
        let folder = try Reference.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try await Reference.run(Reference.helper, ["--db", folder.appendingPathComponent("none.db").path])
        #expect(result.status == 2)
        #expect(result.stdout.isEmpty)
        #expect(result.stderr.contains("no archive at"))
    }
}

/// The helper's record of what an assistant asked, checked on the real binary:
/// the log is the app's evidence that Claude connected, and its owner's
/// evidence of what was read.
@Suite struct HelperActivity {
    private static let session = [
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"claude-ai","version":"1"}}}"#,
        #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
        #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search_meetings","arguments":{"query":"budget"}}}"#,
        #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"get_meeting","arguments":{"id":"nope"}}}"#,
    ].joined(separator: "\n") + "\n"

    private func logLines(_ home: URL) -> [String] {
        let url = home.appendingPathComponent("Library/Application Support/Meeting Archive/assistant-activity.jsonl")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    @Test func aSessionTheAppSetUpIsWrittenDown() async throws {
        let home = try Reference.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: home) }
        // As Claude starts it: no --db, so the archive is the app's (here, the
        // test home's). --refresh makes the helper create that archive; with
        // no key in the test home the refresh itself is a recorded no-op.
        let out = try await Reference.run(Reference.helper, ["--refresh", "granola"], stdin: Self.session,
                                          environment: ["MEETING_ARCHIVE_HOME": home.path])
        #expect(out.status == 0)
        #expect(out.stdout.split(separator: "\n").count == 4)   // every request with an id was still answered

        let lines = logLines(home)
        #expect(lines.count == 3)   // connected, the search, the failed read; tools/list is not an interaction with meetings
        #expect(lines.first?.contains(#""event": "connected""#) == true && lines.first?.contains(#""client": "claude-ai""#) == true)
        #expect(lines.dropFirst().first?.contains(#""query": "budget""#) == true)
        #expect(lines.dropFirst().first?.contains(#""results": 0"#) == true)
        #expect(lines.last?.contains(#""meeting_id": "nope""#) == true && lines.last?.contains(#""error""#) == true)

        let log = home.appendingPathComponent("Library/Application Support/Meeting Archive/assistant-activity.jsonl")
        let mode = (try FileManager.default.attributesOfItem(atPath: log.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(mode == 0o600)
    }

    /// SPEC §8.1 on both sides: the Python server and this helper, given the
    /// same session over the same archive, must write the same record, since
    /// they share one log file and the app shows whatever either wrote.
    @Test func bothImplementationsWriteTheSameRecord() async throws {
        try Reference.require()
        let folder = try Reference.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let db = try await Reference.pythonGolden(in: folder).db
        // Every recorded session, end to end: the handshake, the errors, and
        // the searches, lists and reads, awkward arguments included.
        let session = try ["01-handshake", "02-errors", "03-search", "04-list", "05-get"].map {
            try String(contentsOf: Reference.sessions.appendingPathComponent("\($0).jsonl"), encoding: .utf8)
        }.joined()

        let pythonLog = folder.appendingPathComponent("python.jsonl")
        let python = try await Reference.run(
            URL(fileURLWithPath: "/usr/bin/env"), ["python3", "-m", "meeting_archive.cli", "--db", db.path, "mcp"],
            stdin: session,
            environment: ["PYTHONPATH": Reference.repo.appendingPathComponent("src").path,
                          "MEETING_ARCHIVE_ACTIVITY_LOG": pythonLog.path])
        #expect(python.status == 0, "\(python.stderr)")

        // The helper logs only for the archive the app chose, so give it a home
        // whose archive is a copy of the same file.
        let home = folder.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("MeetingArchive"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: db, to: home.appendingPathComponent("MeetingArchive/meetings.db"))
        let swiftLog = folder.appendingPathComponent("swift.jsonl")
        let swift = try await Reference.run(Reference.helper, [], stdin: session,
                                            environment: ["MEETING_ARCHIVE_HOME": home.path,
                                                          "MEETING_ARCHIVE_ACTIVITY_LOG": swiftLog.path])
        #expect(swift.status == 0, "\(swift.stderr)")

        // Identical but for the clock.
        func record(_ url: URL) throws -> [String] {
            try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map { line in
                line.replacingOccurrences(of: #""at": "[^"]*""#, with: #""at": """#, options: .regularExpression)
            }
        }
        let fromPython = try record(pythonLog), fromSwift = try record(swiftLog)
        #expect(fromPython.count > 30)   // the sessions really were recorded, not skipped
        #expect(fromSwift == fromPython)
        // And each can read what the other wrote.
        #expect(ActivityLog(url: pythonLog).entries(limit: 1000).count == fromPython.count)
    }

    /// The switch in SPEC §8.1: an empty MEETING_ARCHIVE_ACTIVITY_LOG means no log.
    @Test func anEmptySettingTurnsTheLogOff() async throws {
        let home = try Reference.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: home) }
        let out = try await Reference.run(Reference.helper, ["--refresh", "granola"], stdin: Self.session,
                                          environment: ["MEETING_ARCHIVE_HOME": home.path, "MEETING_ARCHIVE_ACTIVITY_LOG": ""])
        #expect(out.status == 0)
        #expect(logLines(home).isEmpty)
    }

    /// A run pointed at an explicit file is a script or one of these tests,
    /// and must leave the app's records alone.
    @Test func aRunWithAnExplicitArchiveWritesNoLog() async throws {
        let home = try Reference.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: home) }
        let first = try await Reference.run(Reference.helper, ["--refresh", "granola"], stdin: Self.session,
                                            environment: ["MEETING_ARCHIVE_HOME": home.path])
        #expect(first.status == 0)
        let before = logLines(home)
        let db = home.appendingPathComponent("MeetingArchive/meetings.db")
        let second = try await Reference.run(Reference.helper, ["--db", db.path], stdin: Self.session,
                                             environment: ["MEETING_ARCHIVE_HOME": home.path])
        #expect(second.status == 0)
        #expect(logLines(home) == before)
    }
}
