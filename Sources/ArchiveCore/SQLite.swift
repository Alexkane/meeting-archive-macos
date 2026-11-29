import Foundation
import SQLite3

/// An error from SQLite, with its own message.
public struct SQLiteError: Error, LocalizedError, Equatable {
    public let code: Int32
    public let message: String
    public var errorDescription: String? { message }
}

enum SQLiteValue: Equatable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)

    static func optional(_ s: String?) -> SQLiteValue { s.map(SQLiteValue.text) ?? .null }
}

struct SQLiteRow {
    let columns: [String]
    let values: [SQLiteValue]

    subscript(name: String) -> SQLiteValue {
        guard let n = columns.firstIndex(of: name) else { return .null }
        return values[n]
    }

    func string(_ name: String) -> String? {
        if case .text(let s) = self[name] { return s }
        return nil
    }

    func int(_ name: String) -> Int64 {
        if case .integer(let n) = self[name] { return n }
        return 0
    }
}

/// The thin SQLite wrapper MACOS_APP.md §2.3 asks for instead of a framework.
/// Internal on purpose: `ArchiveStore` is the only gateway to the database, so
/// nothing outside ArchiveCore can run SQL against the archive.
final class SQLiteDatabase {
    private var handle: OpaquePointer?

    /// SQLite's "copy this buffer now" marker; Swift strings don't outlive the bind call.
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(path: String, readOnly: Bool, busyTimeout: Int32 = 5000) throws {
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open \(path)"
            sqlite3_close_v2(handle)
            handle = nil
            throw SQLiteError(code: rc, message: message)
        }
        // The app, the MCP helper and the CLI are separate processes on one file
        // (MACOS_APP §4). Without a timeout, a write that meets another process's
        // lock fails at once with SQLITE_BUSY instead of waiting its turn.
        sqlite3_busy_timeout(handle, busyTimeout)
    }

    deinit { sqlite3_close_v2(handle) }

    func close() {
        sqlite3_close_v2(handle)
        handle = nil
    }

    private func error(_ rc: Int32) -> SQLiteError {
        SQLiteError(code: rc, message: handle.map { String(cString: sqlite3_errmsg($0)) } ?? "database is closed")
    }

    /// Run one or more statements with no parameters (schema scripts, BEGIN/COMMIT).
    func exec(_ sql: String) throws {
        let rc = sqlite3_exec(handle, sql, nil, nil, nil)
        guard rc == SQLITE_OK else { throw error(rc) }
    }

    /// Run one statement and return its rows.
    @discardableResult
    func run(_ sql: String, _ params: [SQLiteValue] = []) throws -> [SQLiteRow] {
        var statement: OpaquePointer?
        var rc = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard rc == SQLITE_OK else { throw error(rc) }
        defer { sqlite3_finalize(statement) }

        for (n, value) in params.enumerated() {
            let index = Int32(n + 1)
            switch value {
            case .null: rc = sqlite3_bind_null(statement, index)
            case .integer(let v): rc = sqlite3_bind_int64(statement, index, v)
            case .real(let v): rc = sqlite3_bind_double(statement, index, v)
            case .text(let v):
                // Bound with an explicit byte length, so text containing a NUL
                // isn't silently cut at it.
                let utf8 = Array(v.utf8)
                rc = utf8.withUnsafeBufferPointer { buffer in
                    buffer.withMemoryRebound(to: CChar.self) {
                        sqlite3_bind_text(statement, index, $0.baseAddress, Int32(utf8.count), Self.transient)
                    }
                }
            }
            guard rc == SQLITE_OK else { throw error(rc) }
        }

        let count = sqlite3_column_count(statement)
        let columns = (0..<count).map { String(cString: sqlite3_column_name(statement, $0)) }
        var rows: [SQLiteRow] = []
        while true {
            rc = sqlite3_step(statement)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw error(rc) }
            var values: [SQLiteValue] = []
            values.reserveCapacity(Int(count))
            for c in 0..<count {
                switch sqlite3_column_type(statement, c) {
                case SQLITE_NULL: values.append(.null)
                case SQLITE_INTEGER: values.append(.integer(sqlite3_column_int64(statement, c)))
                case SQLITE_FLOAT: values.append(.real(sqlite3_column_double(statement, c)))
                default:
                    let bytes = sqlite3_column_text(statement, c)
                    let length = Int(sqlite3_column_bytes(statement, c))
                    if let bytes {
                        values.append(.text(String(decoding: UnsafeBufferPointer(start: bytes, count: length), as: UTF8.self)))
                    } else {
                        values.append(.text(""))
                    }
                }
            }
            rows.append(SQLiteRow(columns: columns, values: values))
        }
        return rows
    }

    /// The first column of the first row, for PRAGMAs and counts.
    func scalar(_ sql: String, _ params: [SQLiteValue] = []) throws -> SQLiteValue {
        try run(sql, params).first?.values.first ?? .null
    }

    /// Replace this database's whole content with `source`'s, in place, using
    /// SQLite's online backup API with this connection as the destination.
    ///
    /// In place is the point. Every other connection to the file (the MCP
    /// helper's, the CLI's, a second copy of the app) keeps the same file open
    /// and sees the new content through SQLite's ordinary locking. Renaming a
    /// new file over the path instead leaves those connections reading and
    /// writing a file that no longer has a name: their later writes vanish, and
    /// a writer caught mid-transaction leaves its journal beside the NEW file.
    ///
    /// `whileLocked` runs after the exclusive lock on this database is taken and
    /// before a single page is changed: the one moment a plain file copy of the
    /// database is guaranteed complete and current. If it throws, nothing is
    /// changed.
    func replaceContents(from source: SQLiteDatabase, whileLocked: () throws -> Void = {}) throws {
        guard let backup = sqlite3_backup_init(handle, "main", source.handle, "main") else {
            throw error(sqlite3_errcode(handle))
        }
        var finished = false
        defer { if !finished { sqlite3_backup_finish(backup) } }   // abandons the copy; the journal undoes it

        // A step of zero pages copies nothing but does open the destination's
        // write transaction, and the backup opens it EXCLUSIVE. Retried by
        // hand: the busy handler covers the lock itself, but a reader that
        // holds on past it returns BUSY here.
        var rc = sqlite3_backup_step(backup, 0)
        var waited = 0.0
        while (rc == SQLITE_BUSY || rc == SQLITE_LOCKED), waited < 10 {
            Thread.sleep(forTimeInterval: 0.1)
            waited += 0.1
            rc = sqlite3_backup_step(backup, 0)
        }
        guard rc == SQLITE_OK else { throw error(rc) }
        // That a zero-page step takes the lock is how SQLite has always
        // behaved, not something its documentation promises. If a future
        // SQLite stops, refuse rather than copy a file others can still write.
        guard sqlite3_txn_state(handle, "main") == SQLITE_TXN_WRITE else {
            throw SQLiteError(code: SQLITE_BUSY, message: "couldn't lock the archive to replace it")
        }
        try whileLocked()

        rc = sqlite3_backup_step(backup, -1)
        guard rc == SQLITE_DONE else { throw error(rc) }
        finished = true
        rc = sqlite3_backup_finish(backup)
        guard rc == SQLITE_OK else { throw error(rc) }
    }
}
