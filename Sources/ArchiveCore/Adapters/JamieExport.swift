import Foundation

public enum JamieError: Error, LocalizedError, Equatable {
    case notAJamieExport(file: String, missing: [String])
    case unreadable(file: String)

    public var errorDescription: String? {
        switch self {
        case .notAJamieExport(let file, let missing):
            return "\(file) is not a Jamie export: missing columns \(missing.joined(separator: ", "))"
        case .unreadable(let file):
            return "\(file) couldn't be read as UTF-8 text"
        }
    }
}

/// Adaptee: a Jamie export file, exposing its rows exactly as Jamie wrote them.
/// Knows CSV and Jamie's column names; knows nothing about the archive.
public struct JamieExport: Sendable {
    public static let requiredColumns = ["meeting_id", "title", "start_time", "transcript"]

    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// One row of the export: column name to value, in the file's column order.
    /// A value is nil when the row is shorter than the header.
    public typealias Row = [(column: String, value: String?)]

    public func rows() throws -> [Row] {
        guard let data = try? Data(contentsOf: url) else { throw JamieError.unreadable(file: url.lastPathComponent) }
        var bytes = [UInt8](data)
        // Jamie's export is UTF-8 with or without a BOM (SPEC §6.2). Left in, the
        // BOM becomes part of the first column's name and "meeting_id" goes missing.
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
        guard let text = String(validatingUTF8: bytes) else { throw JamieError.unreadable(file: url.lastPathComponent) }

        var records = CSV.parse(text)
        guard !records.isEmpty else {
            throw JamieError.notAJamieExport(file: url.lastPathComponent, missing: Self.requiredColumns)
        }
        let header = records.removeFirst()
        let missing = Self.requiredColumns.filter { !header.contains($0) }.sorted()
        guard missing.isEmpty else {
            throw JamieError.notAJamieExport(file: url.lastPathComponent, missing: missing)
        }
        return records.map { fields in
            header.enumerated().map { n, column in (column, n < fields.count ? fields[n] : nil) }
        }
    }
}

extension String {
    /// Strict UTF-8 decoding: nil on invalid bytes instead of silently
    /// substituting U+FFFD into someone's transcript.
    init?(validatingUTF8 bytes: [UInt8]) {
        guard let s = String(bytes: bytes, encoding: .utf8) else { return nil }
        self = s
    }
}

/// A CSV reader that behaves like Python's `csv` module with its default
/// ("excel") dialect, which is what the reference importer uses. Foundation has
/// no CSV parser, and splitting on newlines and commas would break on the first
/// transcript: those are quoted fields with newlines and commas inside, and can
/// run past 1 MB (SPEC §6.2).
///
/// The states are the csv module's own, so the odd cases come out the same in
/// both implementations: a quote in the middle of an unquoted field is literal,
/// text after a closing quote is appended, and a blank line is not a record.
enum CSV {
    private enum State { case startRecord, startField, inField, inQuoted, quoteInQuoted }

    static func parse(_ text: String) -> [[String]] {
        var records: [[String]] = []
        var record: [String] = []
        var field = String.UnicodeScalarView()
        var state = State.startRecord
        // The previous character was a record-ending \r, so a \n right after it
        // is the second half of one \r\n line ending, not a blank line.
        var skipLineFeed = false

        func saveField() {
            record.append(String(field))
            field = String.UnicodeScalarView()
        }
        func endRecord(_ terminator: Unicode.Scalar) {
            records.append(record)
            record = []
            state = .startRecord
            skipLineFeed = terminator == "\r"
        }

        for c in text.unicodeScalars {
            if skipLineFeed {
                skipLineFeed = false
                if c == "\n" { continue }
            }
            let endOfLine = c == "\n" || c == "\r"
            switch state {
            case .startRecord, .startField:
                if endOfLine {
                    if state == .startField { saveField() }   // "a," ends with an empty field
                    endRecord(c)
                } else if c == "\"" {
                    state = .inQuoted
                } else if c == "," {
                    saveField()
                    state = .startField
                } else {
                    field.append(c)
                    state = .inField
                }
            case .inField:
                if endOfLine {
                    saveField()
                    endRecord(c)
                } else if c == "," {
                    saveField()
                    state = .startField
                } else {
                    field.append(c)
                }
            case .inQuoted:
                // Everything is literal in here, line endings included: this is
                // what carries a multi-line transcript in one field.
                if c == "\"" { state = .quoteInQuoted } else { field.append(c) }
            case .quoteInQuoted:
                if c == "\"" {                 // "" inside quotes is one literal quote
                    field.append(c)
                    state = .inQuoted
                } else if c == "," {
                    saveField()
                    state = .startField
                } else if endOfLine {
                    saveField()
                    endRecord(c)
                } else {
                    field.append(c)
                    state = .inField
                }
            }
        }
        // The last line usually has no terminator.
        if state != .startRecord {
            saveField()
            records.append(record)
        }
        return records.filter { !$0.isEmpty }
    }
}
