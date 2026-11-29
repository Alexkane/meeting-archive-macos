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
    @discardableResult
    public func backup(to destination: URL, retention: Retention = .standard, compress: Bool = true,
                       createDestination: Bool = false, now: Timestamp = .now()) throws -> URL {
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

        let stamp = now.snapshotStamp
        let name = "\(stem)-\(stamp).db" + (compress ? ".gz" : "")
        let staging = url.deletingLastPathComponent().appendingPathComponent(".\(stem)-\(stamp).db.partial")
        let stagedGzip = URL(fileURLWithPath: staging.path + ".gz")
        // VACUUM INTO refuses to overwrite, so a leftover from a crashed run
        // with the same stamp would fail every retry in that second.
        for leftover in [staging, stagedGzip] { try? fm.removeItem(at: leftover) }
        defer { for leftover in [staging, stagedGzip] { try? fm.removeItem(at: leftover) } }

        // SQLite keeps up to `cache_spill` pages of the copy in memory before
        // writing any of them, and the system's default is 20,000 pages: 80 MB
        // held every night for an archive that size or larger (measured: 99 MB
        // on a 281 MB archive, 18 MB with this). Lowered for the copy only and
        // put back after, because during a sync an early spill would take the
        // write lock on the live archive long before the transaction commits.
        let spill = try db.scalar("PRAGMA cache_spill")
        try db.exec("PRAGMA cache_spill = 2000")
        defer { if case .integer(let pages) = spill { try? db.exec("PRAGMA cache_spill = \(pages)") } }
        try db.run("VACUUM INTO ?", [.text(staging.path)])
        try Self.verifySnapshot(at: staging)
        var ready = staging
        if compress {
            try Self.compress(staging, to: stagedGzip)
            ready = stagedGzip
        }
        let target = destination.appendingPathComponent(name)
        // A snapshot holds everything the archive does; VACUUM INTO and the
        // gzip writer both leave it world-readable.
        Self.makePrivate(ready)
        try Self.moveIntoPlace(ready, to: target)

        // Prune only after the new snapshot is in place, and only our own files.
        let existing = Self.snapshots(in: destination, stem: stem)
        let keep = retention.keep(existing)
        for file in existing.keys where !keep.contains(file) {
            // Best effort: the backup itself succeeded, and a snapshot that
            // couldn't be deleted today is offered for pruning again tomorrow.
            try? fm.removeItem(at: file)
        }
        return target
    }

    /// Replace the archive with a snapshot, after making a safety copy of the
    /// current one next to it. Returns the safety copy's location.
    ///
    /// Restoring never deletes data (MACOS_APP §7): the safety copy is named
    /// `<stem>-before-restore-<stamp>.db`, which pruning never matches because
    /// its stem differs.
    @discardableResult
    public func restore(from snapshot: URL, now: Timestamp = .now()) throws -> URL {
        guard mode == .readWrite else { throw ArchiveError.readOnly }
        let fm = FileManager.default
        let folder = url.deletingLastPathComponent()
        let stamp = now.snapshotStamp
        let staging = folder.appendingPathComponent(".\(stem)-restore-\(stamp).db.partial")
        try? fm.removeItem(at: staging)
        defer { try? fm.removeItem(at: staging) }

        // Unpack and check the snapshot before touching anything live.
        try Self.unpack(snapshot, to: staging)
        try Self.verifySnapshot(at: staging, requireSupportedSchema: true)

        let safety = folder.appendingPathComponent("\(stem)-before-restore-\(stamp).db")
        try? fm.removeItem(at: safety)
        try db.run("VACUUM INTO ?", [.text(safety.path)])

        // EXCLUSIVE waits out any other process's transaction (a CLI sync, an
        // MCP refresh). Swapping the file under a half-finished write would
        // leave that writer's rollback journal beside the NEW file, and SQLite
        // would "recover" the restored archive with pages from the old one.
        try db.exec("BEGIN EXCLUSIVE")
        let swapped = rename(staging.path, url.path) == 0
        let swapError = errno
        try? db.exec("ROLLBACK")
        db.close()
        // Reopen whatever is now at the path, so the store is usable either way.
        db = try Self.openDatabase(at: url, mode: .readWrite)
        guard swapped else {
            throw ArchiveError.backupFailed("Couldn't replace the archive: \(String(cString: strerror(swapError)))")
        }
        return safety
    }

    /// Write a consistent, uncompressed copy of the archive to `target` (which
    /// must not exist). Used when the user moves the archive to another folder:
    /// the original is left where it was.
    public func copy(to target: URL) throws {
        try db.run("VACUUM INTO ?", [.text(target.path)])
        try Self.verifySnapshot(at: target)
    }

    // MARK: - Pieces, static so tests can drive them directly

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

    /// Check a snapshot with `PRAGMA integrity_check`; anything but `ok` fails the backup.
    nonisolated static func verifySnapshot(at file: URL, requireSupportedSchema: Bool = false) throws {
        do {
            let check = try SQLiteDatabase(path: file.path, readOnly: true)
            defer { check.close() }
            let result = try check.scalar("PRAGMA integrity_check")
            guard result == .text("ok") else {
                var text = "no result"
                if case .text(let s) = result { text = s }
                throw ArchiveError.backupFailed("backup failed integrity check: \(text)")
            }
            if requireSupportedSchema, case .integer(let version) = try check.scalar("PRAGMA user_version"),
               version > Schema.version {
                throw ArchiveError.newerSchema(path: file.path, found: Int(version), supported: Schema.version)
            }
        } catch let error as SQLiteError {
            // A file too damaged to open as a database fails here rather than in the PRAGMA.
            throw ArchiveError.backupFailed("backup failed integrity check: \(error.message)")
        }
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
