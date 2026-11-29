import Foundation
import Testing
@testable import ArchiveCore

/// What must hold for the archive file itself: restoring, moving, backing up
/// and opening it never lose meetings, whoever else has the file open.
/// Each test here is a failure a review found in the first release.

private func inode(_ url: URL) throws -> UInt64 {
    (try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
}

private func mode(_ url: URL) throws -> Int {
    ((try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
}

@Suite struct RestoreInPlace {
    /// The helper and the CLI hold the archive open for hours. After a restore
    /// they must be on the same file as the app, or what they write is lost.
    @Test func otherConnectionsStayOnTheSameFile() async throws {
        let scratch = try Scratch()
        let app = try scratch.store()
        try await app.sync(from: Fixtures.jamie())
        let snapshot = try await app.backup(to: scratch.file("bk"), createDestination: true)
        try await app.sync(source: "t", meetings: [meeting(text: "after the backup")])

        let helper = try ArchiveStore(url: app.url)                      // another writer, opened BEFORE
        let reader = try ArchiveStore(url: app.url, mode: .readOnly)     // and a reader
        #expect(try await reader.meetingCount() == 4)
        let before = try inode(app.url)

        try await app.restore(from: snapshot)

        #expect(try inode(app.url) == before)                 // same file, new content
        #expect(try await reader.meetingCount() == 3)         // the old reader sees the restored archive
        try await helper.sync(source: "t", meetings: [meeting("9", text: "written by the old connection")])
        #expect(try await app.meetingCount() == 4)            // and the old writer's work is not lost
        #expect(try await app.search("old connection").count == 1)
        #expect(try await app.integrityCheck() == "ok")
        #expect(!scratch.names.contains { $0.hasSuffix("-journal") })
    }

    /// Nothing may be written between the safety copy and the restore: the
    /// copy is taken while the archive is locked against everyone else.
    @Test func theSafetyCopyIsTakenWhileTheArchiveIsLocked() throws {
        let scratch = try Scratch()
        let live = try SQLiteDatabase(path: scratch.file("live.db").path, readOnly: false)
        try live.exec("CREATE TABLE t (x); INSERT INTO t VALUES (1)")
        let incoming = try SQLiteDatabase(path: scratch.file("in.db").path, readOnly: false)
        try incoming.exec("CREATE TABLE t (x); INSERT INTO t VALUES (2); INSERT INTO t VALUES (3)")
        let other = try SQLiteDatabase(path: scratch.file("live.db").path, readOnly: false, busyTimeout: 0)

        var sawLocked = false, valueAtCopy: SQLiteValue = .null
        try live.replaceContents(from: incoming) {
            #expect(throws: SQLiteError.self) { try other.exec("INSERT INTO t VALUES (99)") }
            #expect(throws: SQLiteError.self) { try other.scalar("SELECT count(*) FROM t") }
            sawLocked = true
            // The file on disk is still the old archive, whole.
            try FileManager.default.copyItem(at: scratch.file("live.db"), to: scratch.file("copy.db"))
            let copy = try SQLiteDatabase(path: scratch.file("copy.db").path, readOnly: true)
            valueAtCopy = try copy.scalar("SELECT group_concat(x) FROM t")
            copy.close()
        }
        #expect(sawLocked)
        #expect(valueAtCopy == .text("1"))
        #expect(try other.scalar("SELECT group_concat(x) FROM t") == .text("2,3"))   // unlocked again, new content
    }

    /// If the step inside the lock fails, the archive is exactly as it was.
    @Test func aFailureUnderTheLockChangesNothing() throws {
        struct Stop: Error {}
        let scratch = try Scratch()
        let live = try SQLiteDatabase(path: scratch.file("live.db").path, readOnly: false)
        try live.exec("CREATE TABLE t (x); INSERT INTO t VALUES (1)")
        let incoming = try SQLiteDatabase(path: scratch.file("in.db").path, readOnly: false)
        try incoming.exec("CREATE TABLE t (x); INSERT INTO t VALUES (2)")
        #expect(throws: Stop.self) { try live.replaceContents(from: incoming) { throw Stop() } }
        #expect(try live.scalar("SELECT group_concat(x) FROM t") == .text("1"))
        try live.exec("INSERT INTO t VALUES (5)")      // and it is unlocked
    }

    @Test func aFileThatIsNotAnArchiveIsRefused() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())

        let empty = scratch.file("empty.db")            // a valid, empty SQLite file
        try SQLiteDatabase(path: empty.path, readOnly: false).exec("VACUUM")
        let foreign = scratch.file("someone-elses.db")  // another program's database
        try SQLiteDatabase(path: foreign.path, readOnly: false).exec("CREATE TABLE notes (body); INSERT INTO notes VALUES ('x')")
        let zero = scratch.file("zero.db")              // nothing at all
        try Data().write(to: zero)
        let text = scratch.file("readme.db")
        try Data("this is not a database, however it is named".utf8).write(to: text)

        // A table of the right name, even the right version, but not the archive's tables.
        let lookalike = scratch.file("lookalike.db")
        try SQLiteDatabase(path: lookalike.path, readOnly: false)
            .exec("CREATE TABLE meetings (id); INSERT INTO meetings VALUES ('x'); PRAGMA user_version = 1")
        // Every table, but not stamped as an archive.
        let unversioned = scratch.file("unversioned.db")
        try await store.copy(to: unversioned)
        try SQLiteDatabase(path: unversioned.path, readOnly: false).exec("PRAGMA user_version = 0")

        for wrong in [empty, foreign, zero, text, lookalike, unversioned] {
            await #expect(throws: ArchiveError.self, "\(wrong.lastPathComponent)") { try await store.restore(from: wrong) }
        }
        #expect(try await store.meetingCount() == 3)
        #expect(try await store.search("budget").count == 1)
        // A refused restore leaves no safety copy (nothing was replaced) and no working files.
        #expect(!scratch.names.contains { $0.contains("before-restore") || $0.contains(".partial") })
    }

    @Test func anArchiveWithNoMeetingsNeverReplacesOneWithMeetings() async throws {
        let scratch = try Scratch()
        let blank = try scratch.store("blank.db")
        let snapshot = try await blank.backup(to: scratch.file("bk"), createDestination: true)   // a real archive, just empty
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        await #expect(throws: ArchiveError.self) { try await store.restore(from: snapshot) }
        #expect(try await store.meetingCount() == 3)
        // Onto an archive that is itself empty it is harmless, and allowed.
        let other = try scratch.store("other.db")
        try await other.restore(from: snapshot)
    }

    /// A damaged archive is the commonest reason to restore. The first version
    /// made its safety copy with VACUUM INTO, which refuses a damaged file, so
    /// restore failed exactly when it was needed.
    @Test func aDamagedArchiveCanStillBeRestoredOver() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        var many: [Meeting] = []
        for n in 0..<40 { many.append(meeting("\(n)", text: String(repeating: "word\(n) ", count: 2000))) }
        try await store.sync(source: "t", meetings: many)
        let snapshot = try await store.backup(to: scratch.file("bk"), createDestination: true)

        // Scribble over the middle of the live file (not its first page).
        let handle = try FileHandle(forUpdating: store.url)
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: size / 2)
        try handle.write(contentsOf: Data(repeating: 0xAB, count: 16_384))
        try handle.close()
        let damaged = try ArchiveStore(url: store.url)
        // SQLite reports damage either as text or by refusing the check outright.
        #expect((try? await damaged.integrityCheck()) != "ok")

        let restored = try await damaged.restore(from: snapshot)
        #expect(restored.meetings == 40)
        #expect(try await damaged.integrityCheck() == "ok")
        #expect(try await damaged.meetingCount() == 40)
        #expect(FileManager.default.fileExists(atPath: restored.safetyCopy.path))   // even the damaged one is kept
    }

    @Test func restoreReportsWhatItReplaced() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        let snapshot = try await store.backup(to: scratch.file("bk"), createDestination: true)
        try await store.sync(source: "t", meetings: [meeting()])
        let first = try await store.restore(from: snapshot, now: Timestamp(iso: "2026-03-05T10:00:00Z")!)
        #expect(first.meetings == 3 && first.previousMeetings == 4)
        // A second restore in the same second must not overwrite the first safety copy.
        let second = try await store.restore(from: snapshot, now: Timestamp(iso: "2026-03-05T10:00:00Z")!)
        #expect(second.safetyCopy != first.safetyCopy)
        #expect(try count(first.safetyCopy, "meetings") == 4)
        #expect(try mode(first.safetyCopy) == 0o600)
    }
}

@Suite struct BackupsThatCanBeCountedOn {
    /// With the clock set back, the snapshot just written has the oldest
    /// stamp in the folder. Rotation alone deleted it on the spot.
    @Test func theSnapshotJustWrittenIsNeverPruned() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        let folder = scratch.file("bk")
        let tight = Retention(daily: 2, weekly: 0, monthly: 0)
        for day in ["2026-06-10", "2026-06-11", "2026-06-12"] {
            try await store.backup(to: folder, retention: tight, createDestination: true, now: Timestamp(iso: "\(day)T03:17:00Z")!)
        }
        let early = try await store.backup(to: folder, retention: tight, now: Timestamp(iso: "2026-01-01T03:17:00Z")!)
        #expect(FileManager.default.fileExists(atPath: early.path))
        try ArchiveStore.verifySnapshot(at: { let out = scratch.file("check.db"); try Gzip.decompress(early, to: out); return out }())
    }

    @Test func aCompressedFileThatDoesNotReadBackIsCaught() throws {
        let scratch = try Scratch()
        let source = scratch.file("in.bin"), packed = scratch.file("in.gz")
        try Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: source)
        try Gzip.compress(source, to: packed)
        try Gzip.verify(packed)
        #expect(try mode(packed) == 0o600)

        var bytes = try Data(contentsOf: packed)
        bytes[bytes.count / 2] ^= 0xFF                              // one flipped byte in the middle
        try bytes.write(to: scratch.file("flipped.gz"))
        #expect(throws: (any Error).self) { try Gzip.verify(scratch.file("flipped.gz")) }
        try (try Data(contentsOf: packed)).dropLast(9).write(to: scratch.file("short.gz"))   // cut off
        #expect(throws: (any Error).self) { try Gzip.verify(scratch.file("short.gz")) }
        #expect(throws: (any Error).self) { try Gzip.verify(source) }   // not gzip at all
    }

    @Test func abandonedWorkingFilesAreSweptButFreshOnesAreNot() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        let fm = FileManager.default
        let old = scratch.file(".meetings-20260101-031700-DEADBEEF.partial")
        let fresh = scratch.file(".meetings-20260102-031700-CAFEF00D.partial")
        let unrelated = scratch.file(".other-20260101-031700-DEADBEEF.partial")
        for folder in [old, fresh, unrelated] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data("x".utf8).write(to: folder.appendingPathComponent("meetings.db"))
        }
        let longAgo = Date().addingTimeInterval(-3 * 86_400)
        for stale in [old, unrelated] { try fm.setAttributes([.modificationDate: longAgo], ofItemAtPath: stale.path) }

        try await store.backup(to: scratch.file("bk"), createDestination: true)
        #expect(!fm.fileExists(atPath: old.path))
        #expect(fm.fileExists(atPath: fresh.path))          // another run may still be writing it
        #expect(fm.fileExists(atPath: unrelated.path))      // not this archive's
    }

    @Test func nothingWrittenAlongTheWayIsReadableByOthers() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        let plain = try await store.backup(to: scratch.file("bk"), compress: false, createDestination: true)
        #expect(try mode(plain) == 0o600)
        let packed = try await store.backup(to: scratch.file("bk2"), createDestination: true)
        #expect(try mode(packed) == 0o600)
        let unpacked = scratch.file("unpacked.db")
        try Gzip.decompress(packed, to: unpacked)
        #expect(try mode(unpacked) == 0o600)
        try Gzip.decompress(plain, to: unpacked)             // the not-gzip path
        #expect(try mode(unpacked) == 0o600)
        #expect(try count(unpacked, "meetings") == 3)
    }
}

@Suite struct MovingTheArchive {
    @Test func theCopyIsWholePrivateAndLeavesNothingBehind() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        let folder = scratch.file("elsewhere")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent("meetings.db")
        try await store.copy(to: target)
        #expect(try count(target, "meetings") == 3)
        #expect(try mode(target) == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["meetings.db"])
    }

    @Test func anExistingFileIsNeverOverwritten() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        let target = scratch.file("taken.db")
        try Data("someone else's".utf8).write(to: target)
        await #expect(throws: ArchiveError.self) { try await store.copy(to: target) }
        #expect(try Data(contentsOf: target) == Data("someone else's".utf8))
        #expect(!scratch.names.contains { $0.contains(".partial") })
    }
}

@Suite struct OpeningAnArchive {
    @Test func anotherProgramsDatabaseIsRefusedAndNotChanged() throws {
        let scratch = try Scratch()
        let path = scratch.file("photos.db")
        do {
            let db = try SQLiteDatabase(path: path.path, readOnly: false)
            try db.exec("CREATE TABLE albums (name); INSERT INTO albums VALUES ('holiday')")
            db.close()
        }
        let before = try Data(contentsOf: path)
        #expect(throws: ArchiveError.notAnArchive(path: path.path)) { try ArchiveStore(url: path) }
        #expect(try Data(contentsOf: path) == before)
    }

    /// The schema script sets the version before it makes the tables. Cut off
    /// in between, the first release left a file that said "version 1" and
    /// had nothing in it, and never repaired it.
    @Test func aHalfMadeArchiveIsFinished() async throws {
        let scratch = try Scratch()
        let path = scratch.file("meetings.db")
        do {
            let db = try SQLiteDatabase(path: path.path, readOnly: false)
            try db.exec("PRAGMA user_version = 1; CREATE TABLE meetings (id TEXT PRIMARY KEY)")
            try db.exec("DROP TABLE meetings")
            db.close()
        }
        let store = try ArchiveStore(url: path)
        try await store.sync(from: Fixtures.jamie())
        #expect(try await store.search("budget").count == 1)
    }

    @Test func aFailedSchemaLeavesNoVersionStamp() throws {
        let scratch = try Scratch()
        let db = try SQLiteDatabase(path: scratch.file("x.db").path, readOnly: false)
        try db.exec("BEGIN IMMEDIATE")
        try db.exec(Schema.sql)
        try db.exec("ROLLBACK")
        // The version is part of the transaction, so an interrupted setup leaves a new file new.
        #expect(try db.scalar("PRAGMA user_version") == .integer(0))
        #expect(try db.scalar("SELECT count(*) FROM sqlite_master") == .integer(0))
    }
}

@Suite struct IncompleteIsNeverClearedByAnUpdate {
    @Test func aChangedRecordKeepsTheFlag() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(source: "t", meetings: [meeting("1", text: "first half only")])
        #expect(try await store.markIncomplete(source: "t", sourceIDs: ["1"]) == 1)
        // The provider edits the record; the adapter knows nothing about the flag.
        let result = try await store.sync(source: "t", meetings: [meeting("1", text: "first half only, retitled")])
        #expect(result.updated == 1)
        #expect(try await store.meeting(id: "t:1")?.incomplete == true)
        // An adapter that does say so still sets it.
        var flagged = meeting("2", text: "cut")
        flagged.incomplete = true
        try await store.sync(source: "t", meetings: [meeting("2", text: "whole")])
        try await store.sync(source: "t", meetings: [flagged])
        #expect(try await store.meeting(id: "t:2")?.incomplete == true)
    }
}
