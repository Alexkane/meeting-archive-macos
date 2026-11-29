import Foundation
import Testing
@testable import ArchiveCore

enum Fixtures {
    static let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures")
    static let jamieCSV = folder.appendingPathComponent("jamie_export.csv")
    static let granolaNote = folder.appendingPathComponent("granola_note.json")

    static func jamie(incomplete: [String] = []) -> JamieCSVAdapter {
        JamieCSVAdapter(export: JamieExport(url: jamieCSV), incompleteIDs: incomplete)
    }
}

/// A scratch folder that removes itself.
final class Scratch {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("ma-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func file(_ name: String) -> URL { url.appendingPathComponent(name) }
    func store(_ name: String = "meetings.db") throws -> ArchiveStore { try ArchiveStore(url: file(name)) }
    var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted() }
}

func meeting(_ id: String = "1", source: String = "t", text: String = "", start: String = "2026-01-01T00:00:00Z",
             end: String? = nil, attendees: [Attendee] = []) -> Meeting {
    Meeting(source: source, sourceID: id, title: "T", startUTC: start, raw: ["text": .string(text)], endUTC: end,
            transcript: text, attendees: attendees)
}

/// A source whose provider fails, to check a failed run is logged and keeps nothing.
struct BrokenSource: MeetingSource {
    struct Gone: Error, LocalizedError { var errorDescription: String? { "provider went away" } }
    let name = "broken"
    func meetings(since: String?) async throws -> [Meeting] { throw Gone() }
}

/// Count rows through a second, independent connection, so the test sees what
/// another process would.
func count(_ url: URL, _ table: String) throws -> Int {
    let db = try SQLiteDatabase(path: url.path, readOnly: true)
    defer { db.close() }
    if case .integer(let n) = try db.scalar("SELECT count(*) FROM \(table)") { return Int(n) }
    return -1
}

@Suite struct StoreSync {
    @Test func syncIsIdempotent() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        let first = try await store.sync(from: Fixtures.jamie())
        let second = try await store.sync(from: Fixtures.jamie())
        #expect(first.inserted == 3 && first.updated == 0 && first.seen == 3)
        #expect(second.inserted == 0 && second.updated == 0 && second.unchanged == 3)
        #expect(try await store.integrityCheck() == "ok")
        #expect(try count(store.url, "sync_runs") == 2)   // every run is logged, changed or not
    }

    @Test func changedMeetingIsUpdatedAndReindexed() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(source: "t", meetings: [meeting(text: "alpha words", attendees: [Attendee(email: "a@b.c")])])
        let result = try await store.sync(source: "t", meetings: [meeting(text: "beta words")])
        #expect(result.updated == 1 && result.inserted == 0)
        #expect(try await store.search("beta").count == 1)
        #expect(try await store.search("alpha").isEmpty)            // the FTS index follows the row
        #expect(try await store.meeting(id: "t:1")?.attendees == [])  // child rows are replaced, not merged
        #expect(try count(store.url, "meetings") == 1)
    }

    @Test func changeDetectionComparesBytesNotCanonicalEquivalence() async throws {
        // "é" as one code point, then as "e" + combining accent. Swift's String ==
        // calls these equal; the archive must see the provider's correction.
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(source: "t", meetings: [meeting(text: "caf\u{E9}")])
        let result = try await store.sync(source: "t", meetings: [meeting(text: "cafe\u{301}")])
        #expect(result.updated == 1 && result.unchanged == 0)
    }

    @Test func failedFetchIsLoggedAndKeepsNothing() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        await #expect(throws: BrokenSource.Gone.self) { try await store.sync(from: BrokenSource()) }
        #expect(try count(store.url, "meetings") == 0)
        let stats = try await store.stats()
        #expect(stats.map(\.source) == ["broken"])        // visible in status with zero meetings
        #expect(stats[0].lastStatus == "error" && stats[0].lastOK == nil)
        #expect(stats[0].lastDetail?.contains("provider went away") == true)
    }

    /// One meeting that can't be stored is skipped and named; it does not
    /// cost the run the others (SPEC §5.1). The first release rolled the whole
    /// run back, and since a failed run never moves the window on, the same
    /// meeting failed every later run too.
    @Test func oneMeetingThatCannotBeStoredIsSkippedAndNamed() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        let batch = [meeting("1"), meeting("2", start: "not a time"), meeting("3")]
        let result = try await store.sync(source: "t", meetings: batch, detail: "d")
        #expect(result.seen == 3 && result.inserted == 2)
        #expect(result.skipped.map(\.id) == ["t:2"])
        #expect(try count(store.url, "meetings") == 2)
        let stats = try await store.stats()[0]
        #expect(stats.lastStatus == "ok")
        #expect(stats.lastDetail?.hasPrefix("d skipped 1: t:2 (") == true)
        #expect(try await store.lastOKSync(source: "t") != nil)   // the window moves on
    }

    @Test func timestampsAreStoredCanonical() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(source: "t", meetings: [meeting(start: "2026-04-01T06:00:00-04:00", end: "2026-04-01T10:30:00Z")])
        let stored = try #require(try await store.meeting(id: "t:1"))
        #expect(stored.startUTC == "2026-04-01T10:00:00.000Z")
        #expect(stored.endUTC == "2026-04-01T10:30:00.000Z")
    }

    @Test func incrementalSyncAsksForTheLastGoodRunMinusADay() async throws {
        actor Recorder { var seen: [String?] = []; func add(_ s: String?) { seen.append(s) } }
        struct Live: MeetingSource {
            let name = "granola"
            let recorder: Recorder
            func meetings(since: String?) async throws -> [Meeting] { await recorder.add(since); return [] }
        }
        let scratch = try Scratch()
        let store = try scratch.store()
        let recorder = Recorder()
        try await store.incrementalSync(Live(recorder: recorder))
        let lastOK = try #require(try await store.lastOKSync(source: "granola"))
        try await store.incrementalSync(Live(recorder: recorder))
        try await store.incrementalSync(Live(recorder: recorder), full: true)
        let seen = await recorder.seen
        #expect(seen[0] == nil && seen[2] == nil)         // first run and --full ask for everything
        let asked = try #require(seen[1])
        let since = try #require(Timestamp(iso: asked))
        #expect(since == Timestamp(iso: lastOK)!.adding(seconds: -86_400))
    }

    @Test func markIncompleteFlagsOnlyTheNamedMeetings() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        #expect(try await store.markIncomplete(source: "jamie", sourceIDs: ["lock00000001", "no-such-id"]) == 1)
        #expect(try await store.markIncomplete(source: "jamie", sourceIDs: ["lock00000001"]) == 0)   // already set
        #expect(try await store.meeting(id: "jamie:lock00000001")?.incomplete == true)
        #expect(try await store.meeting(id: "jamie:abc123def456")?.incomplete == false)
        #expect(try await store.stats()[0].incomplete == 1)
    }
}

@Suite struct StoreRead {
    @Test func searchFindsAndExcerpts() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        let hits = try await store.search("budget")
        #expect(hits.map(\.id) == ["jamie:abc123def456"])
        #expect(hits[0].excerpt.contains("«"))            // the match is marked for highlighting
        #expect(try await store.meeting(id: "jamie:abc123def456")?.attendees.map(\.email)
                == ["pat@example.com", "sam@example.org"])
    }

    @Test func searchToleratesTextThatIsNotFTS5() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        // A hyphen and an unbalanced quote are FTS5 syntax errors.
        #expect(try await store.search("Q2-roadmap \"unbalanced").first?.id == "jamie:abc123def456")
        #expect(try await store.search("---").isEmpty)
        #expect(try await store.search("").isEmpty)
        #expect(ArchiveStore.words(in: "Q3-budget, naïve_x 42!") == ["Q3", "budget", "naïve_x", "42"])
    }

    @Test func listFiltersByDateAndAttendee() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        #expect(try await store.list().map(\.id)
                == ["jamie:lock00000001", "jamie:zzz999yyy888", "jamie:abc123def456"])   // newest first
        #expect(try await store.list(attendee: "sam@example.org").map(\.id) == ["jamie:abc123def456"])
        // to_date includes the whole end day: the 18:30 meeting on the 5th is in.
        let utc = TimeZone(identifier: "UTC")!
        #expect(try await store.list(from: DateBound("2026-03-03", end: false, timeZone: utc),
                                     to: DateBound("2026-03-05", end: true, timeZone: utc)).map(\.id)
                == ["jamie:zzz999yyy888"])
        #expect(try await store.list(limit: 1).count == 1)
    }

    @Test func unknownMeetingIsNil() async throws {
        let scratch = try Scratch()
        #expect(try await scratch.store().meeting(id: "nope") == nil)
    }
}

@Suite struct SchemaVersions {
    @Test func refusesToWriteANewerSchemaButReadsIt() async throws {
        let scratch = try Scratch()
        let path = scratch.file("future.db")
        do {
            let db = try SQLiteDatabase(path: path.path, readOnly: false)
            try db.exec("PRAGMA user_version = 99")
            db.close()
        }
        let before = try Data(contentsOf: path)
        #expect(throws: ArchiveError.newerSchema(path: path.path, found: 99, supported: 1)) {
            try ArchiveStore(url: path)
        }
        #expect(try Data(contentsOf: path) == before)     // not one byte re-stamped
        _ = try ArchiveStore(url: path, mode: .readOnly)  // SHOULD still open read-only (SPEC §2.3)
    }

    @Test func readOnlyStoreCannotWrite() async throws {
        let scratch = try Scratch()
        try await scratch.store().sync(from: Fixtures.jamie())
        let reader = try ArchiveStore(url: scratch.file("meetings.db"), mode: .readOnly)
        await #expect(throws: ArchiveError.readOnly) { try await reader.sync(source: "t", meetings: [meeting()]) }
        #expect(try await reader.meetingCount() == 3)
    }

    @Test func newArchiveUsesARollbackJournalAndVersionOne() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        let db = try SQLiteDatabase(path: store.url.path, readOnly: true)
        #expect(try db.scalar("PRAGMA journal_mode") == .text("delete"))   // one self-contained file
        #expect(try db.scalar("PRAGMA user_version") == .integer(1))
        db.close()
    }
}

@Suite struct Backups {
    @Test func backupIsCompressedVerifiedAndRestorable() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        let target = try await store.backup(to: scratch.file("bk"), createDestination: true)
        #expect(target.lastPathComponent.hasPrefix("meetings-") && target.lastPathComponent.hasSuffix(".db.gz"))
        #expect(try Data(contentsOf: target).prefix(2) == Data([0x1F, 0x8B]))   // really gzip

        let restored = scratch.file("restored.db")
        try Gzip.decompress(target, to: restored)
        #expect(try count(restored, "meetings") == 3)
        try ArchiveStore.verifySnapshot(at: restored)

        let plain = try await store.backup(to: scratch.file("bk2"), compress: false, createDestination: true)
        #expect(plain.pathExtension == "db")
        #expect(try count(plain, "meetings") == 3)
    }

    @Test func missingDestinationFailsAndWritesNowhere() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        let gone = scratch.file("Drive/Backups")
        await #expect(throws: ArchiveError.self) { try await store.backup(to: gone) }
        #expect(!FileManager.default.fileExists(atPath: gone.path))            // not recreated locally
        #expect(scratch.names == ["meetings.db"])                              // and no staging file left
    }

    @Test func pruningTouchesOnlyThisArchivesSnapshots() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        let dest = scratch.file("bk")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        for day in 1...20 {   // 20 old daily snapshots, mixed formats
            let name = String(format: "meetings-202001%02d-030000.db%@", day, day % 2 == 1 ? ".gz" : "")
            try Data("x".utf8).write(to: dest.appendingPathComponent(name))
        }
        for other in ["unrelated.db", "other-20200101-030000.db", "meetings-notastamp.db",
                      "meetings-20201341-030000.db", "meetings-extra-20200101-030000.db"] {
            try Data("keep me".utf8).write(to: dest.appendingPathComponent(other))
        }
        try await store.backup(to: dest, retention: Retention(daily: 3, weekly: 0, monthly: 0))
        let names = try FileManager.default.contentsOfDirectory(atPath: dest.path)
        for other in ["unrelated.db", "other-20200101-030000.db", "meetings-notastamp.db",
                      "meetings-20201341-030000.db", "meetings-extra-20200101-030000.db"] {
            #expect(names.contains(other), "\(other) is not ours to delete")
        }
        let ours = ArchiveStore.snapshots(in: dest, stem: "meetings")
        #expect(ours.count == 3)                          // the new one + the 2 newest old days
        #expect(names.contains("meetings-20200120-030000.db") && names.contains("meetings-20200119-030000.db.gz"))
    }

    @Test func backupLeavesNoPartialFiles() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        try await store.backup(to: scratch.file("bk"), createDestination: true)
        #expect(scratch.names == ["bk", "meetings.db"])
        let written = try FileManager.default.contentsOfDirectory(atPath: scratch.file("bk").path)
        #expect(written.count == 1 && written[0].hasSuffix(".db.gz"))
    }

    @Test func backupIsConsistentWhileAnotherConnectionWrites() async throws {
        // An open, uncommitted write elsewhere must not leak into the snapshot.
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        let other = try SQLiteDatabase(path: store.url.path, readOnly: false)
        try other.exec("BEGIN")
        try other.exec("UPDATE meetings SET title = 'half-written'")
        let target = try await store.backup(to: scratch.file("bk"), createDestination: true)
        try other.exec("ROLLBACK")
        other.close()
        let restored = scratch.file("restored.db")
        try Gzip.decompress(target, to: restored)
        let db = try SQLiteDatabase(path: restored.path, readOnly: true)
        let titles = try db.run("SELECT title FROM meetings").compactMap { $0.string("title") }
        #expect(titles.count == 3 && !titles.contains("half-written"))
    }

    @Test func damagedSnapshotFailsTheIntegrityCheck() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        let plain = try await store.backup(to: scratch.file("bk"), compress: false, createDestination: true)
        try ArchiveStore.verifySnapshot(at: plain)        // sound before the damage

        var bytes = try Data(contentsOf: plain)
        // Scribble over a page in the middle: the kind of damage a half-synced
        // or bit-rotted file has. The header stays valid, so only
        // integrity_check can tell.
        for i in 4096..<(4096 + 2048) { bytes[i] = 0xAB }
        let damaged = scratch.file("damaged.db")
        try bytes.write(to: damaged)
        #expect(throws: ArchiveError.self) { try ArchiveStore.verifySnapshot(at: damaged) }

        try Data("this is not a database at all".utf8).write(to: damaged)
        #expect(throws: ArchiveError.self) { try ArchiveStore.verifySnapshot(at: damaged) }
    }

    @Test func truncatedGzipIsRejectedNotRestored() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        let target = try await store.backup(to: scratch.file("bk"), createDestination: true)
        let whole = try Data(contentsOf: target)
        let cut = scratch.file("meetings-20200101-000000.db.gz")
        try whole.prefix(whole.count / 2).write(to: cut)
        await #expect(throws: ArchiveError.self) { try await store.restore(from: cut) }
        #expect(try await store.meetingCount() == 3)       // the live archive is untouched
        #expect(!scratch.names.contains { $0.contains(".partial") })
    }

    @Test func restoreReplacesTheArchiveAfterASafetyCopy() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        let snapshot = try await store.backup(to: scratch.file("bk"), createDestination: true)

        try await store.sync(source: "t", meetings: [meeting(text: "added after the backup")])
        #expect(try await store.meetingCount() == 4)

        let safety = try await store.restore(from: snapshot).safetyCopy
        #expect(try await store.meetingCount() == 3)       // back to the snapshot
        #expect(try await store.search("budget").count == 1)   // and still a working archive
        #expect(try count(safety, "meetings") == 4)        // nothing was lost: the newer state is beside it
        #expect(safety.lastPathComponent.hasPrefix("meetings-before-restore-"))
        // The safety copy must never look like a snapshot to pruning.
        #expect(ArchiveStore.snapshots(in: scratch.url, stem: "meetings").isEmpty)
        // The store keeps working on the restored file.
        try await store.sync(source: "t", meetings: [meeting("2", text: "after restore")])
        #expect(try await store.meetingCount() == 4)
    }

    @Test func gzipRoundTripsAndInteroperatesWithSystemGunzip() throws {
        let scratch = try Scratch()
        // Larger than one internal buffer, and not very compressible.
        var bytes = Data((0..<300_000).map { UInt8(truncatingIfNeeded: ($0 &* 2_654_435_761) >> 13) })
        bytes.append(Data(repeating: 0x41, count: 200_000))
        let source = scratch.file("in.bin"), packed = scratch.file("in.bin.gz"), back = scratch.file("out.bin")
        try bytes.write(to: source)
        try Gzip.compress(source, to: packed)
        try Gzip.decompress(packed, to: back)
        #expect(try Data(contentsOf: back) == bytes)

        // The system's gunzip is what SPEC §9's restore instructions use.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gunzip")
        process.arguments = ["-k", "-f", "-S", ".gz", packed.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(try Data(contentsOf: source) == bytes)

        // And a file that isn't gzip passes through (plain .db snapshots).
        try Gzip.decompress(source, to: back)
        #expect(try Data(contentsOf: back) == bytes)
    }
}
