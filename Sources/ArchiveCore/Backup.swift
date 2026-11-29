import Foundation

/// Backups and restore (SPEC §9), as part of the store so the SQL stays behind
/// the one gateway.
extension ArchiveStore {
    /// The archive's file name without its extension: `meetings` for `meetings.db`.
    /// Snapshot names start with it, which is how pruning tells its own files
    /// from everything else in the folder.
    nonisolated var stem: String { url.deletingPathExtension().lastPathComponent }

    /// Write a verified, dated, compressed snapshot into `destination` and prune old ones.
    ///
    /// - `VACUUM INTO` gives a consistent copy even while another process (an
    ///   MCP refresh, the CLI) is writing. A plain file copy can catch the
    ///   database mid-write and silently produce a corrupt backup.
    /// - The snapshot is built next to the live database, checked, compressed,
    ///   and only then moved into `destination`, so a folder a cloud service
    ///   syncs never sees a partial or unverified file.
    /// - `createDestination` is false for scheduled backups on purpose: if the
    ///   folder is gone (Google Drive not running, folder deleted) creating it
    ///   would quietly write backups to a local folder nothing syncs. That must
    ///   be a visible failure instead (MACOS_APP §6.2).
    ///
    /// - `latest`: write `<stem>-latest.db.gz`, replacing the previous one, and
    ///   prune nothing. The app refreshes it within the hour of any change,
    ///   so the cloud is never far behind; the dated nightly snapshots are the
    ///   history. Pruning's pattern never matches it, in either implementation.
    @discardableResult
    public func backup(to destination: URL, retention: Retention = .standard, compress: Bool = true,
                       createDestination: Bool = false, now: Timestamp = .now(), latest: Bool = false) throws -> URL {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if !fm.fileExists(atPath: destination.path, isDirectory: &isDirectory) {
            guard createDestination else {
                throw ArchiveError.backupFailed(
                    "The backup folder is missing: \(destination.path). Nothing was written anywhere else.")
            }
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        } else if !isDirectory.boolValue {
            throw ArchiveError.backupFailed("\(destination.path) is a file, not a folder.")
        }
        let folder = url.deletingLastPathComponent()
        // A run that was killed (the Mac lost power, the app was force-quit)
        // leaves its half-made copy behind, as large as the archive, and
        // nothing else ever looks at these hidden files.
        Self.sweepAbandoned(in: folder, stem: stem)
        Self.sweepAbandoned(in: destination, stem: stem)

        let stamp = now.snapshotStamp
        let name = "\(stem)-\(latest ? Self.latestTag : stamp).db" + (compress ? ".gz" : "")
        // Unique per run, not per second: two backups started in the same
        // second (the nightly one and a click on "Back Up Now", or the app and
        // the CLI) would otherwise each delete the other's half-made file.
        let work = try Self.privateFolder(in: folder, name: ".\(stem)-\(stamp)-\(Self.runTag()).partial")
        defer { try? fm.removeItem(at: work) }
        let staging = work.appendingPathComponent("\(stem).db")
        let stagedGzip = work.appendingPathComponent("\(stem).db.gz")

        // SQLite keeps up to `cache_spill` pages of the copy in memory before
        // writing any of them, and the system's default is 20,000 pages: 80 MB
        // held every night for an archive that size or larger (measured: 99 MB
        // on a 281 MB archive, 18 MB with this). Lowered for the copy only and
        // put back after, because during a sync an early spill would take the
        // write lock on the live archive long before the transaction commits.
        let spill = try db.scalar("PRAGMA cache_spill")
        try db.exec("PRAGMA cache_spill = 2000")
        defer { if case .integer(let pages) = spill { try? db.exec("PRAGMA cache_spill = \(pages)") } }
        try vacuum(into: staging)
        try Self.verifySnapshot(at: staging)
        var ready = staging
        if compress {
            try Self.compress(staging, to: stagedGzip)
            // The database check above was on the uncompressed copy. This
            // reads the file that is actually kept back through to its
            // checksum, so a compressor that failed quietly can't leave a
            // broken snapshot as the newest one while older ones are pruned.
            do { try Gzip.verify(stagedGzip) } catch {
                throw ArchiveError.backupFailed("The compressed snapshot didn't read back correctly: \(errorText(error))")
            }
            ready = stagedGzip
        } else {
            Self.flush(staging)
        }
        let target = destination.appendingPathComponent(name)
        try Self.moveIntoPlace(ready, to: target)
        Self.flush(destination)   // the rename itself, so the new name survives a power cut
        if latest { return target }

        // Prune only after the new snapshot is in place, and only our own files.
        let existing = Self.snapshots(in: destination, stem: stem)
        // The file just written is kept whatever the dates say. With the clock
        // set back (a dead battery, a restored VM) its stamp is older than
        // every other snapshot's, and rotation alone would delete it the
        // moment it was made, reporting a successful backup of nothing.
        let keep = retention.keep(existing).union([target])
        for file in existing.keys where !keep.contains(file) {
            // Best effort: the backup itself succeeded, and a snapshot that
            // couldn't be deleted today is offered for pruning again tomorrow.
            try? fm.removeItem(at: file)
        }
        return target
    }

    /// What a restore did, for the sentence the user is shown afterwards.
    public struct Restored: Sendable, Equatable {
        /// The archive as it was just before, kept beside the archive.
        public let safetyCopy: URL
        public let meetings: Int
        public let previousMeetings: Int
    }

    /// Replace the archive's content with a snapshot's, after making a safety
    /// copy of the current archive next to it.
    ///
    /// - The content is replaced **in place** (`SQLiteDatabase.replaceContents`).
    ///   The first version renamed the unpacked snapshot over `meetings.db`;
    ///   the MCP helper and the CLI, which had the old file open, then went on
    ///   reading and writing a file with no name, and whatever they archived
    ///   after the restore was lost without an error anywhere.
    /// - The safety copy is a plain file copy taken while this connection holds
    ///   the exclusive lock, so it is exactly what the restore replaces: no
    ///   sync can land between the copy and the restore. It is deliberately not
    ///   `VACUUM INTO`, which refuses a damaged archive, and a damaged archive
    ///   is the commonest reason to restore.
    /// - Restoring never deletes data (MACOS_APP §7): the safety copy is named
    ///   `<stem>-before-restore-<stamp>.db`, which pruning never matches because
    ///   its stem differs.
    @discardableResult
    public func restore(from snapshot: URL, now: Timestamp = .now()) throws -> Restored {
        guard mode == .readWrite else { throw ArchiveError.readOnly }
        let fm = FileManager.default
        let folder = url.deletingLastPathComponent()
        let stamp = now.snapshotStamp
        let work = try Self.privateFolder(in: folder, name: ".\(stem)-restore-\(stamp)-\(Self.runTag()).partial")
        defer { try? fm.removeItem(at: work) }
        let staging = work.appendingPathComponent("\(stem).db")

        // Unpack and check the snapshot before touching anything live.
        try Self.unpack(snapshot, to: staging)
        let incoming = try Self.inspectSnapshot(at: staging, calling: snapshot.lastPathComponent)
        let current = (try? meetingCount()) ?? 0
        // Any SQLite file passes an integrity check, an empty one included.
        // Nobody means to swap an archive of meetings for one with none; the
        // likely cause is picking the wrong file.
        guard incoming > 0 || current == 0 else {
            throw ArchiveError.backupFailed(
                "That backup has no meetings in it, and the archive has \(current). It was left alone.")
        }

        var safety = folder.appendingPathComponent("\(stem)-before-restore-\(stamp).db")
        var n = 2
        // Two restores in one second must not overwrite the first one's safety
        // copy: that copy is the only place the original archive still is.
        while fm.fileExists(atPath: safety.path) {
            safety = folder.appendingPathComponent("\(stem)-before-restore-\(stamp)-\(n).db")
            n += 1
        }
        let source = try SQLiteDatabase(path: staging.path, readOnly: true)
        defer { source.close() }
        let live = url, copy = safety
        do {
            try db.replaceContents(from: source) { try Self.plainCopy(of: live, to: copy) }
        } catch {
            // Nothing was replaced, so the copy is only a duplicate of the
            // archive; left behind it would read as evidence of a restore.
            try? FileManager.default.removeItem(at: safety)
            if let error = error as? SQLiteError {
                throw ArchiveError.backupFailed("Couldn't replace the archive: \(error.message)")
            }
            throw error
        }
        // The snapshot's header came with it. Ours are always rollback-journal
        // files, but one made elsewhere might not be (SPEC §2.1).
        try? db.exec("PRAGMA journal_mode = DELETE")
        // The search index is separate tables that integrity_check doesn't
        // compare with the text they index. Rebuilt only if it disagrees.
        do { try db.exec("INSERT INTO meetings_fts(meetings_fts) VALUES('integrity-check')") } catch {
            try? db.exec("INSERT INTO meetings_fts(meetings_fts) VALUES('rebuild')")
        }
        return Restored(safetyCopy: safety, meetings: incoming, previousMeetings: current)
    }

    /// Write a consistent, uncompressed copy of the archive to `target`. Used
    /// when the user moves the archive to another folder: the original is left
    /// where it was.
    ///
    /// Built under a hidden name and renamed only once checked. Written
    /// straight to `target`, a copy cut short (disk full, lid closed) leaves a
    /// partial file called `meetings.db`, and the next attempt, seeing an
    /// archive already there, would adopt it and carry on with half the
    /// meetings.
    public func copy(to target: URL) throws {
        let fm = FileManager.default
        let work = try Self.privateFolder(in: target.deletingLastPathComponent(),
                                          name: ".\(stem)-move-\(Self.runTag()).partial")
        defer { try? fm.removeItem(at: work) }
        let hidden = work.appendingPathComponent(target.lastPathComponent)
        try vacuum(into: hidden)
        try Self.verifySnapshot(at: hidden)
        Self.flush(hidden)
        // link() rather than rename(): it fails if `target` appeared in the
        // meantime, where rename would silently replace someone's archive.
        guard link(hidden.path, target.path) == 0 else {
            throw ArchiveError.backupFailed(
                "Couldn't put the archive in \(target.deletingLastPathComponent().path): \(String(cString: strerror(errno)))")
        }
    }

    /// `VACUUM INTO` a file inside a private folder, then narrow the file too.
    ///
    /// SQLite creates the copy itself, readable by every account on the Mac,
    /// and it stays that way for the seconds or minutes the copy takes. It
    /// can't be handed a file made owner-only in advance: the system's SQLite
    /// (3.43 on macOS 15) answers "output file already exists" even to an
    /// empty one. So the copy is made inside a folder nobody else can enter.
    private func vacuum(into file: URL) throws {
        try db.run("VACUUM INTO ?", [.text(file.path)])
        Self.makePrivate(file)
    }

    // MARK: - Pieces, static so tests can drive them directly

    /// A byte-for-byte copy of a database file, owner-only and on the disk.
    /// Only sound while the caller holds the exclusive lock on `file`.
    nonisolated static func plainCopy(of file: URL, to target: URL) throws {
        let fm = FileManager.default
        try fm.copyItem(at: file, to: target)   // a clone on APFS: instant, and takes no room until one side changes
        makePrivate(target)
        let sizes = [file, target].map { (try? fm.attributesOfItem(atPath: $0.path)[.size] as? NSNumber)?.int64Value }
        guard let wanted = sizes[0], wanted == sizes[1] else {
            throw ArchiveError.backupFailed("Couldn't make a safety copy of the archive (is the disk full?).")
        }
        flush(target)
    }

    /// A hidden, owner-only folder for half-made files. Its name ends
    /// `.partial` so `sweepAbandoned` finds it if the run is killed.
    nonisolated static func privateFolder(in folder: URL, name: String) throws -> URL {
        let work = folder.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw ArchiveError.backupFailed("Couldn't write to \(folder.path): \(errorText(error))")
        }
        return work
    }

    /// A few characters that differ for every run in every process.
    nonisolated static func runTag() -> String { String(UUID().uuidString.prefix(8)) }

    /// Force a file (or a folder's list of names) onto the disk. `fsync` on
    /// macOS only hands the data to the drive; F_FULLFSYNC waits for it.
    /// Best effort: network and cloud volumes may refuse either.
    nonisolated static func flush(_ url: URL) {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return }
        if fcntl(fd, F_FULLFSYNC) != 0 { fsync(fd) }
        close(fd)
    }

    /// Remove half-made files (`.<stem>….partial…`) that no run can still be
    /// writing. A day is far longer than any backup takes.
    nonisolated static func sweepAbandoned(in folder: URL, stem: String, olderThan age: TimeInterval = 86_400,
                                           now: Date = Date()) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        where name.hasPrefix(".\(stem)") && name.contains(".partial") {
            let file = folder.appendingPathComponent(name)
            guard let modified = try? fm.attributesOfItem(atPath: file.path)[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > age else { continue }
            try? fm.removeItem(at: file)
        }
    }

    /// The name part of the rolling copy: `meetings-latest.db.gz`.
    public static let latestTag = "latest"

    /// A backup found in a folder, and when it was made.
    public struct FoundBackup: Sendable, Equatable {
        public let url: URL
        public let date: Date
    }

    /// The most recent backup of the archive named `stem` in `folder`: a dated
    /// snapshot (dated by its name) or the rolling latest copy (dated by when
    /// it was written), whichever is newer. For a new Mac's setup, which
    /// offers to bring it back.
    public nonisolated static func newestBackup(in folder: URL, stem: String) -> FoundBackup? {
        var found = snapshots(in: folder, stem: stem).map { FoundBackup(url: $0.key, date: $0.value.date) }
        for name in ["\(stem)-\(latestTag).db.gz", "\(stem)-\(latestTag).db"] {
            let url = folder.appendingPathComponent(name)
            if let date = try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date {
                found.append(FoundBackup(url: url, date: date))
            }
        }
        return found.max { $0.date < $1.date }
    }

    /// Snapshots of the archive named `stem` in `folder`, with the time in each name.
    /// Matches `^<stem>-\d{8}-\d{6}\.db(\.gz)?$` and nothing else: other files in
    /// the folder, and other archives' snapshots, are never candidates for pruning.
    public nonisolated static func snapshots(in folder: URL, stem: String) -> [URL: Timestamp] {
        var found: [URL: Timestamp] = [:]
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names {
            var base = name
            if base.hasSuffix(".db.gz") { base.removeLast(6) }
            else if base.hasSuffix(".db") { base.removeLast(3) }
            else { continue }
            // "<stem>-YYYYMMDD-HHMMSS": the stamp is the last 15 characters.
            guard base.count > 16, base.dropLast(15).last == "-",
                  String(base.dropLast(16)) == stem,
                  let stamp = Timestamp(snapshotStamp: String(base.suffix(15)))
            else { continue }
            found[folder.appendingPathComponent(name)] = stamp
        }
        return found
    }

    /// Check that `file` is a sound Meeting Archive database and return how
    /// many meetings it holds.
    ///
    /// `PRAGMA integrity_check` alone is not enough to restore from: an empty
    /// file passes it, and so does any other app's SQLite database. The file
    /// must also carry this schema's version and its tables.
    @discardableResult
    nonisolated static func inspectSnapshot(at file: URL, calling given: String? = nil) throws -> Int {
        // What the user knows the file as: restore checks an unpacked copy
        // with a working name, and "meetings.db is damaged" would point at
        // their live archive instead of the backup they picked.
        let name = given ?? file.lastPathComponent
        do {
            let check = try SQLiteDatabase(path: file.path, readOnly: true)
            defer { check.close() }
            let result = try check.scalar("PRAGMA integrity_check")
            guard result == .text("ok") else {
                var text = "no result"
                if case .text(let s) = result { text = s }
                throw ArchiveError.backupFailed("\(name) is damaged and can't be used (\(text)).")
            }
            var version = 0
            if case .integer(let v) = try check.scalar("PRAGMA user_version") { version = Int(v) }
            guard version <= Schema.version else {
                throw ArchiveError.newerSchema(path: file.path, found: version, supported: Schema.version)
            }
            let tables = Set(try check.run("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0.string("name") })
            guard version == Schema.version, tables.isSuperset(of: Schema.tables) else {
                throw ArchiveError.backupFailed("\(name) is not a Meeting Archive backup.")
            }
            if case .integer(let n) = try check.scalar("SELECT count(*) FROM meetings") { return Int(n) }
            return 0
        } catch let error as SQLiteError {
            // A file too damaged to open as a database fails here rather than in the PRAGMA.
            throw ArchiveError.backupFailed("\(name) is damaged, or isn't a backup at all (\(error.message)).")
        }
    }

    /// How many meetings the archive file at `url` holds; throws if it is not
    /// a sound Meeting Archive file. For adopting an archive that is already
    /// in a folder the user picked.
    public nonisolated static func meetingCount(inArchiveAt url: URL) throws -> Int {
        do {
            return try inspectSnapshot(at: url)
        } catch ArchiveError.backupFailed {
            throw ArchiveError.notAnArchive(path: url.path)
        }
    }

    /// Check a snapshot just written; anything but a sound archive fails the backup.
    nonisolated static func verifySnapshot(at file: URL) throws {
        try inspectSnapshot(at: file, calling: "The new copy")
    }

    /// Move a finished snapshot into the destination in one step (SPEC §9, step 4).
    nonisolated static func moveIntoPlace(_ source: URL, to target: URL) throws {
        if rename(source.path, target.path) == 0 { return }
        guard errno == EXDEV else {
            throw ArchiveError.backupFailed(
                "Couldn't write to the backup folder: \(String(cString: strerror(errno)))")
        }
        // The destination is on another volume, where rename can't work. Copying
        // straight to the final name (what shutil.move does) would show the sync
        // client a growing file under a snapshot's name, so copy under a hidden
        // name that pruning ignores, then rename within the volume.
        let fm = FileManager.default
        let hidden = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).partial")
        try? fm.removeItem(at: hidden)
        do {
            try fm.copyItem(at: source, to: hidden)
            // A cloud or network volume can run out of room partway through
            // and still report success; a short copy must not get a
            // snapshot's name, because pruning would then count on it.
            let sizes = [source, hidden].map { (try? fm.attributesOfItem(atPath: $0.path)[.size] as? NSNumber)?.int64Value }
            guard let wanted = sizes[0], wanted == sizes[1] else {
                throw ArchiveError.backupFailed("Couldn't write to the backup folder: the copy came out short (is it full?).")
            }
            makePrivate(hidden)
            flush(hidden)
            guard rename(hidden.path, target.path) == 0 else {
                throw ArchiveError.backupFailed(
                    "Couldn't write to the backup folder: \(String(cString: strerror(errno)))")
            }
            try? fm.removeItem(at: source)
        } catch {
            try? fm.removeItem(at: hidden)
            throw error
        }
    }

    nonisolated static func compress(_ source: URL, to target: URL) throws {
        do {
            try Gzip.compress(source, to: target)
        } catch {
            throw ArchiveError.backupFailed("Couldn't compress the snapshot (is the disk full?): \(errorText(error))")
        }
    }

    /// Unpack a `.db.gz` snapshot; a plain `.db` snapshot is copied as is.
    nonisolated static func unpack(_ source: URL, to target: URL) throws {
        do {
            try Gzip.decompress(source, to: target)
        } catch {
            throw ArchiveError.backupFailed(errorText(error))
        }
    }
}
