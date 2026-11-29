import Foundation

public enum ArchiveError: Error, LocalizedError, Equatable {
    case newerSchema(path: String, found: Int, supported: Int)
    case missingFTS5
    case readOnly
    case badTimestamp(String)
    case backupFailed(String)
    case notAnArchive(path: String)

    public var errorDescription: String? {
        switch self {
        case .newerSchema(let path, let found, let supported):
            return "\(path) uses schema version \(found); this version of Meeting Archive understands up to \(supported). Update the app."
        case .missingFTS5:
            return "This Mac's SQLite was built without FTS5, which the archive's search needs."
        case .readOnly:
            return "The archive is open read-only."
        case .badTimestamp(let value):
            return "\"\(value)\" is not a timestamp the archive can store."
        case .backupFailed(let why):
            return why
        case .notAnArchive(let path):
            return "\(path) is a database, but not a Meeting Archive one. Nothing in it was changed."
        }
    }
}

/// The one gateway to the archive file (MACOS_APP §2.2): every read and write,
/// from the app and from the MCP helper, goes through this actor. No SQL lives
/// anywhere else.
///
/// The behaviour is SPEC.md's, and the SQL is the reference implementation's
/// (`store.py`, `mcp_server.py`) kept as close to verbatim as Swift allows, so
/// the two implementations stay interchangeable on one file.
public actor ArchiveStore {
    public enum Mode: Sendable {
        case readWrite
        /// Queries only. The MCP helper answers from a connection SQLite itself
        /// opened read-only, so no tool call can modify the archive whatever
        /// it is asked (SPEC §8).
        case readOnly
    }

    public nonisolated let url: URL
    public nonisolated let mode: Mode
    var db: SQLiteDatabase

    /// Open the archive at `url`, creating it (and the schema) in read-write mode.
    /// Throws `ArchiveError.newerSchema` rather than write to a file made by a
    /// newer version (SPEC §2.3); such a file still opens with `.readOnly`.
    public init(url: URL, mode: Mode = .readWrite) throws {
        self.url = url
        self.mode = mode
        let isNew = !FileManager.default.fileExists(atPath: url.path)
        self.db = try Self.openDatabase(at: url, mode: mode)
        // Every transcript is in this file, and SQLite creates it readable by
        // every account on the Mac (0644). Only a file made here is narrowed:
        // an existing archive's permissions are its owner's decision, and the
        // CLI may have been told to share it.
        if isNew, mode == .readWrite { Self.makePrivate(url) }
    }

    /// Owner read/write only. Best effort: a volume without POSIX permissions
    /// (some network and FAT drives) refuses, and that must not fail a backup.
    nonisolated static func makePrivate(_ url: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func openDatabase(at url: URL, mode: Mode) throws -> SQLiteDatabase {
        let db = try SQLiteDatabase(path: url.path, readOnly: mode == .readOnly)
        // macOS's SQLite has always shipped FTS5, but nothing guarantees it.
        // Without this check the first search fails with "no such module: fts5",
        // which tells the user nothing (MACOS_APP §2.3).
        guard try db.scalar("SELECT sqlite_compileoption_used('ENABLE_FTS5')") == .integer(1) else {
            throw ArchiveError.missingFTS5
        }
        guard mode == .readWrite else { return db }

        // Checked before anything that writes. The reference sets journal_mode
        // first, which on a WAL file from some future version would already
        // have rewritten its header.
        let found: Int
        if case .integer(let v) = try db.scalar("PRAGMA user_version") { found = Int(v) } else { found = 0 }
        guard found <= Schema.version else {
            db.close()
            throw ArchiveError.newerSchema(path: url.path, found: found, supported: Schema.version)
        }
        let tables = Set(try db.run("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0.string("name") })
        // Another program's database (a file the user pointed the archive at
        // by mistake) is version 0 like a new file, but it is not empty.
        // Without this it would be stamped as ours and have our tables added.
        if found == 0, !tables.isEmpty, !tables.contains("meetings") {
            db.close()
            throw ArchiveError.notAnArchive(path: url.path)
        }
        try db.exec("PRAGMA foreign_keys = ON")
        // Rollback journal, not WAL (SPEC §2.1): the archive stays one
        // self-contained file that can be copied, synced and backed up.
        try db.exec("PRAGMA journal_mode = DELETE")
        // Only a new or unfinished file needs the schema. Running the script
        // on every open (as the reference does) takes a write lock each time
        // just to set user_version to what it already is, so every launch of
        // the app or helper would contend with whichever process is mid-sync.
        if found != Schema.version || !tables.isSuperset(of: Schema.tables) {
            // One transaction. The script sets the version FIRST, so run bare
            // and interrupted (a crash, a full disk) it leaves a file that
            // claims to be complete and has no tables: every later open would
            // skip the schema and fail on the first query.
            try db.exec("BEGIN IMMEDIATE")
            do {
                try db.exec(Schema.sql)
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }
        return db
    }

    private func requireWritable() throws {
        guard mode == .readWrite else { throw ArchiveError.readOnly }
    }

    // MARK: - Writing

    private enum Outcome { case inserted, updated, unchanged }

    /// Insert or update one meeting. Unchanged means its raw provider record is
    /// identical to what is stored, which makes re-running an import cheap.
    private func upsert(_ m: Meeting) throws -> Outcome {
        let raw = m.raw.serialized(sortKeys: true)
        let existing = try db.run("SELECT raw_json FROM meetings WHERE id = ?", [.text(m.id)]).first
        // Compared as bytes, as SPEC §3.2 says. Swift's String == treats
        // canonically equivalent text as equal, so a provider correcting "é"
        // from two code points to one would otherwise be missed.
        if let stored = existing?.string("raw_json"), stored.utf8.elementsEqual(raw.utf8) {
            return .unchanged
        }
        // `incomplete` only ever goes up here (SPEC §3.2). It is not part of
        // the raw record, so a provider editing a title would otherwise
        // quietly clear a flag the user set to say "this transcript was cut".
        let now = Timestamp.now().secondsForm
        let start = try canonicalUTC(m.startUTC)
        let end = try canonicalUTC(m.endUTC)
        guard let start else { throw ArchiveError.badTimestamp(m.startUTC) }
        try db.run(
            """
            INSERT INTO meetings (id, source, source_id, title, start_utc, end_utc,
                short_summary, summary, notes, tasks, transcript, url, incomplete,
                raw_json, imported_at, updated_at)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET
                title=excluded.title, start_utc=excluded.start_utc,
                end_utc=excluded.end_utc, short_summary=excluded.short_summary,
                summary=excluded.summary, notes=excluded.notes, tasks=excluded.tasks,
                transcript=excluded.transcript, url=excluded.url,
                incomplete=max(incomplete, excluded.incomplete), raw_json=excluded.raw_json,
                updated_at=excluded.updated_at
            """,
            [.text(m.id), .text(m.source), .text(m.sourceID), .text(m.title), .text(start), .optional(end),
             .text(m.shortSummary), .text(m.summary), .text(m.notes), .text(m.tasks), .text(m.transcript),
             .optional(m.url), .integer(m.incomplete ? 1 : 0), .text(raw), .text(now), .text(now)])
        // Child rows are simply replaced whenever the meeting changes.
        // OR IGNORE: an adapter may hand over the same address or tag twice;
        // the first one wins (SPEC §4.3).
        try db.run("DELETE FROM attendees WHERE meeting_id = ?", [.text(m.id)])
        for a in m.attendees {
            try db.run("INSERT OR IGNORE INTO attendees (meeting_id, email, name) VALUES (?,?,?)",
                       [.text(m.id), .text(a.email), .optional(a.name)])
        }
        try db.run("DELETE FROM tags WHERE meeting_id = ?", [.text(m.id)])
        for tag in m.tags {
            try db.run("INSERT OR IGNORE INTO tags (meeting_id, tag) VALUES (?,?)", [.text(m.id), .text(tag)])
        }
        return existing == nil ? .inserted : .updated
    }

    private func recordRun(source: String, started: String, status: String, result: SyncResult,
                           detail: String) throws {
        try db.run(
            """
            INSERT INTO sync_runs (source, started_at, finished_at, status,
                seen, inserted, updated, detail) VALUES (?,?,?,?,?,?,?,?)
            """,
            [.text(source), .text(started), .text(Timestamp.now().secondsForm), .text(status),
             .integer(Int64(result.seen)), .integer(Int64(result.inserted)), .integer(Int64(result.updated)),
             detail.isEmpty ? .null : .text(detail)])
    }

    /// Write one bare `sync_runs` row. Tests only: it is how a test makes an
    /// archive that last synced three weeks ago.
    func recordRunForTesting(source: String, started: String, status: String) throws {
        try db.run("INSERT INTO sync_runs (source, started_at, finished_at, status) VALUES (?,?,?,?)",
                   [.text(source), .text(started), .text(started), .text(status)])
    }

    /// Upsert `meetings` in one transaction and log the run in `sync_runs`
    /// whatever the outcome (SPEC §5.1): either every meeting is kept or none is.
    ///
    /// One meeting that cannot be stored (a start time that isn't one) is
    /// different from a failed run: it is skipped and named in the run's
    /// detail, and the rest are kept. `skipped` is what the adapter already
    /// left out for the same reason.
    @discardableResult
    public func sync(source: String, meetings: [Meeting], detail: String = "", startedAt: String? = nil,
                     skipped: [SkippedRecord] = [],
                     progress: (@Sendable (_ done: Int, _ total: Int) -> Void)? = nil) throws -> SyncResult {
        try requireWritable()
        let started = startedAt ?? Timestamp.now().secondsForm
        var result = SyncResult()
        result.skipped = skipped
        var failure: Error?
        do {
            // IMMEDIATE takes the write lock up front. A deferred transaction
            // would read first and upgrade later, and two processes doing that
            // at once (app and helper both syncing) deadlock: SQLite fails one
            // with SQLITE_BUSY without waiting for the busy timeout.
            try db.exec("BEGIN IMMEDIATE")
            do {
                for m in meetings {
                    result.seen += 1
                    do {
                        switch try upsert(m) {
                        case .inserted: result.inserted += 1
                        case .updated: result.updated += 1
                        case .unchanged: result.unchanged += 1
                        }
                    } catch let error as ArchiveError {
                        // Thrown before anything is written for this meeting,
                        // so the transaction is untouched by it.
                        guard case .badTimestamp = error else { throw error }
                        result.skipped.append(SkippedRecord(id: m.id, why: errorText(error)))
                    }
                    progress?(result.seen, meetings.count)
                }
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        } catch {
            failure = error
        }
        let note = (failure.map { "\(detail) \(errorText($0))" }
                    ?? "\(detail) \(SkippedRecord.note(result.skipped))").trimmingCharacters(in: .whitespaces)
        try recordRun(source: source, started: started, status: failure == nil ? "ok" : "error",
                      result: result, detail: note)
        if let failure { throw failure }
        return result
    }

    /// Pull from any `MeetingSource` and archive the result: the Client side of
    /// the Adapter pattern. The store depends only on the Target protocol.
    @discardableResult
    public func sync(from source: any MeetingSource, since: String? = nil,
                     progress: (@Sendable (_ done: Int, _ total: Int) -> Void)? = nil) async throws -> SyncResult {
        try requireWritable()
        let started = Timestamp.now().secondsForm
        let fetched: Fetched
        do {
            // Fetched in full BEFORE the transaction opens. Pulled inside it,
            // the write lock is held across every network request of a sync
            // and locks out the other processes sharing the file for as long
            // as the provider takes (MACOS_APP §4: keep write transactions short).
            fetched = try await source.fetch(since: since)
        } catch {
            // A run that never reached the database still gets its sync_runs
            // row; that row is how a silently broken sync becomes visible.
            try? recordRun(source: source.name, started: started, status: "error", result: SyncResult(),
                           detail: "\(source.detail) \(errorText(error))")
            throw error
        }
        return try sync(source: source.name, meetings: fetched.meetings, detail: source.detail, startedAt: started,
                        skipped: fetched.skipped, progress: progress)
    }

    /// Sync only what changed since the last good run (SPEC §5.2), or everything when `full`.
    @discardableResult
    public func incrementalSync(_ source: any MeetingSource, full: Bool = false) async throws -> SyncResult {
        var since: String?
        if !full, let last = try lastOKSync(source: source.name), let ts = Timestamp(iso: last) {
            // One day of overlap, so an edit made while the previous run was in
            // flight is never missed. Unchanged meetings cost one SELECT each.
            since = ts.adding(seconds: -86_400).secondsForm
        }
        return try await sync(from: source, since: since)
    }

    /// Set `incomplete` on meetings the provider shortened without saying so
    /// (Jamie's plan limits, SPEC §6.2). Returns how many rows changed.
    ///
    /// A direct update, not a re-import with the ids: `incomplete` is not part of
    /// the raw record, so re-importing an already archived meeting counts as
    /// unchanged and would leave the flag as it was.
    @discardableResult
    public func markIncomplete(source: String, sourceIDs: [String]) throws -> Int {
        try requireWritable()
        var changed = 0
        try db.exec("BEGIN IMMEDIATE")
        do {
            for sourceID in sourceIDs {
                let rows = try db.run(
                    "UPDATE meetings SET incomplete = 1, updated_at = ? WHERE id = ? AND incomplete = 0 RETURNING id",
                    [.text(Timestamp.now().secondsForm), .text("\(source):\(sourceID)")])
                changed += rows.count
            }
            try db.exec("COMMIT")
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }
        return changed
    }

    // MARK: - Reading

    /// Start time of the most recent successful run for a source, if any.
    public func lastOKSync(source: String) throws -> String? {
        try db.run("SELECT max(started_at) AS t FROM sync_runs WHERE source = ? AND status = 'ok'",
                   [.text(source)]).first?.string("t")
    }

    /// Full-text search, best match first, with matches marked « » in the excerpt.
    ///
    /// `query` is FTS5 syntax. When it isn't valid FTS5 (assistants and people
    /// type things like `Q3-budget`, which FTS5 reads as syntax), its words are
    /// retried as quoted literals joined by OR (SPEC §8).
    public func search(_ query: String, limit: Int = 10) throws -> [SearchHit] {
        let sql = """
            SELECT m.id, m.source, m.title, m.start_utc,
                   snippet(meetings_fts, -1, '«', '»', ' … ', 16) AS excerpt
            FROM meetings_fts JOIN meetings m ON m.rowid = meetings_fts.rowid
            WHERE meetings_fts MATCH ? ORDER BY rank LIMIT ?
            """
        let rows: [SQLiteRow]
        do {
            rows = try db.run(sql, [.text(query), .integer(Int64(limit))])
        } catch is SQLiteError {
            let words = Self.words(in: query)
            if words.isEmpty { return [] }
            rows = try db.run(sql, [.text(words.map { "\"\($0)\"" }.joined(separator: " OR ")), .integer(Int64(limit))])
        }
        return rows.map {
            SearchHit(id: $0.string("id") ?? "", source: $0.string("source") ?? "", title: $0.string("title") ?? "",
                      startUTC: $0.string("start_utc") ?? "", excerpt: $0.string("excerpt") ?? "")
        }
    }

    /// Runs of letters, digits and underscores: Python's `re.findall(r"\w+", query)`.
    static func words(in query: String) -> [String] {
        var words: [String] = []
        var current = String.UnicodeScalarView()
        for scalar in query.unicodeScalars {
            if scalar == "_" || scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
                current.append(scalar)
            } else if !current.isEmpty {
                words.append(String(current))
                current = String.UnicodeScalarView()
            }
        }
        if !current.isEmpty { words.append(String(current)) }
        return words
    }

    /// Meetings newest first, filtered by an inclusive date range and by a
    /// substring of an attendee's email.
    public func list(from: DateBound? = nil, to: DateBound? = nil, attendee: String? = nil,
                     limit: Int = 50) throws -> [MeetingSummary] {
        var conditions: [String] = []
        var params: [SQLiteValue] = []
        for bound in [from, to].compactMap({ $0 }) {
            // `comparison` is one of three fixed strings from DateBound, never input.
            conditions.append("m.start_utc \(bound.comparison) ?")
            params.append(.text(bound.moment))
        }
        if let attendee, !attendee.isEmpty {
            conditions.append("m.id IN (SELECT meeting_id FROM attendees WHERE email LIKE ?)")
            params.append(.text("%\(attendee)%"))
        }
        let sql = "SELECT m.id, m.source, m.title, m.start_utc, m.short_summary FROM meetings m"
            + (conditions.isEmpty ? "" : " WHERE " + conditions.joined(separator: " AND "))
            + " ORDER BY m.start_utc DESC LIMIT ?"
        params.append(.integer(Int64(limit)))
        return try db.run(sql, params).map {
            MeetingSummary(id: $0.string("id") ?? "", source: $0.string("source") ?? "",
                           title: $0.string("title") ?? "", startUTC: $0.string("start_utc") ?? "",
                           shortSummary: $0.string("short_summary") ?? "")
        }
    }

    /// One meeting with its attendees and tags, or nil if the id is unknown.
    public func meeting(id: String) throws -> MeetingRecord? {
        guard let row = try db.run("SELECT * FROM meetings WHERE id = ?", [.text(id)]).first else { return nil }
        let attendees = try db.run("SELECT email, name FROM attendees WHERE meeting_id = ? ORDER BY email",
                                   [.text(id)])
            .map { Attendee(email: $0.string("email") ?? "", name: $0.string("name")) }
        let tags = try db.run("SELECT tag FROM tags WHERE meeting_id = ? ORDER BY tag", [.text(id)])
            .compactMap { $0.string("tag") }
        return MeetingRecord(
            id: id, source: row.string("source") ?? "", sourceID: row.string("source_id") ?? "",
            title: row.string("title") ?? "", startUTC: row.string("start_utc") ?? "",
            endUTC: row.string("end_utc"), shortSummary: row.string("short_summary") ?? "",
            summary: row.string("summary") ?? "", notes: row.string("notes") ?? "",
            tasks: row.string("tasks") ?? "", transcript: row.string("transcript") ?? "",
            url: row.string("url"), incomplete: row.int("incomplete") != 0, attendees: attendees, tags: tags)
    }

    /// Per-source totals and sync health. Built from `sync_runs` as well as
    /// `meetings`, so a source that has synced but archived nothing yet, or
    /// keeps failing, is still reported (SPEC §5.3).
    public func stats() throws -> [SourceStats] {
        try db.run(
            """
            WITH sources AS (SELECT source FROM sync_runs UNION SELECT source FROM meetings)
            SELECT s.source,
                   (SELECT count(*) FROM meetings m WHERE m.source = s.source) AS meetings,
                   (SELECT coalesce(sum(incomplete), 0) FROM meetings m WHERE m.source = s.source) AS incomplete,
                   (SELECT min(start_utc) FROM meetings m WHERE m.source = s.source) AS first,
                   (SELECT max(start_utc) FROM meetings m WHERE m.source = s.source) AS last,
                   (SELECT started_at FROM sync_runs r WHERE r.source = s.source
                    ORDER BY r.id DESC LIMIT 1) AS last_run,
                   (SELECT status FROM sync_runs r WHERE r.source = s.source
                    ORDER BY r.id DESC LIMIT 1) AS last_status,
                   (SELECT detail FROM sync_runs r WHERE r.source = s.source
                    ORDER BY r.id DESC LIMIT 1) AS last_detail,
                   (SELECT max(started_at) FROM sync_runs r WHERE r.source = s.source
                    AND r.status = 'ok') AS last_ok
            FROM sources s ORDER BY s.source
            """
        ).map {
            SourceStats(source: $0.string("source") ?? "", meetings: Int($0.int("meetings")),
                        incomplete: Int($0.int("incomplete")), first: $0.string("first"), last: $0.string("last"),
                        lastRun: $0.string("last_run"), lastStatus: $0.string("last_status"),
                        lastOK: $0.string("last_ok"), lastDetail: $0.string("last_detail"))
        }
    }

    /// One sentence per live source the archive is behind on, for the
    /// assistant (SPEC §8.2). Empty when everything expected is current.
    ///
    /// Results from a stale archive look exactly like results from a current
    /// one. Without this an assistant asked "did I meet Sam this week?" says
    /// no, when the truth is that nothing has been copied for three weeks (a
    /// lapsed trial, a revoked key, a Mac that was off).
    public func staleness(now: Timestamp = .now()) throws -> [String] {
        var notes: [String] = []
        for source in LiveSources.names {
            guard let row = try db.run(
                """
                SELECT count(*) AS runs, max(CASE WHEN status = 'ok' THEN started_at END) AS last_ok
                FROM sync_runs WHERE source = ?
                """, [.text(source)]).first, row.int("runs") > 0
            else { continue }   // never connected: nothing of this source's is expected here
            guard let text = row.string("last_ok") else {
                notes.append("Note: \(source) has never synced successfully, so its meetings "
                             + "may be missing from these results.")
                continue
            }
            // Two days, like the app's own "hasn't synced" warning and the
            // CLI's `status --max-age-days`: a nightly job is a day behind by
            // design just before it runs.
            guard let last = Timestamp(iso: text) else { continue }
            if now.seconds(since: last) > 2 * 86_400 {
                let day = last.civil
                notes.append("Note: \(source) has not synced since "
                             + String(format: "%04d-%02d-%02d", day.year, day.month, day.day)
                             + ", so meetings after that may be missing from these results.")
            } else if try db.scalar("SELECT status FROM sync_runs WHERE source = ? ORDER BY id DESC LIMIT 1",
                                    [.text(source)]) == .text("error") {
                // Recent enough overall, but the newest attempt didn't work:
                // the meeting from ten minutes ago is the one that is missing.
                notes.append("Note: the last check of \(source) for new meetings failed, "
                             + "so the newest may be missing from these results.")
            }
        }
        return notes
    }

    public func meetingCount() throws -> Int {
        if case .integer(let n) = try db.scalar("SELECT count(*) FROM meetings") { return Int(n) }
        return 0
    }

    /// Meetings in each of the last `weeks` weeks, oldest first, the last
    /// bucket being the seven days ending at `now`: the numbers behind the
    /// app's sparkline. Rolling weeks rather than calendar ones, so the final
    /// bar is never a part-week that reads as a sudden drop.
    public func meetingsPerWeek(weeks: Int = 26, now: Date = Date()) throws -> [Int] {
        guard weeks > 0 else { return [] }
        let week: TimeInterval = 7 * 86_400
        let earliest = now.addingTimeInterval(-Double(weeks) * week)
        var counts = [Int](repeating: 0, count: weeks)
        for row in try db.run("SELECT start_utc FROM meetings WHERE start_utc > ?",
                              [.text(Timestamp(earliest).canonical)]) {
            guard case .text(let text) = row["start_utc"], let date = Timestamp(iso: text)?.date, date <= now
            else { continue }
            let index = Int(date.timeIntervalSince(earliest) / week)
            counts[min(max(index, 0), weeks - 1)] += 1
        }
        return counts
    }

    /// `PRAGMA integrity_check` on the live archive: "ok", or what SQLite found.
    public func integrityCheck() throws -> String {
        if case .text(let s) = try db.scalar("PRAGMA integrity_check") { return s }
        return "no result"
    }
}
