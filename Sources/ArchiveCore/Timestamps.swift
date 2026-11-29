import Foundation

/// A point in time, parsed and formatted without Foundation's formatters.
///
/// Hand-rolled because the archive's formats are fixed-width contracts (SPEC §4.1)
/// and the inputs are whatever a provider sends. `ISO8601DateFormatter` rejects
/// several forms Python's `datetime.fromisoformat` accepts (date-only, no offset,
/// 6-digit fractions), and the two implementations must store the same string.
public struct Timestamp: Sendable, Equatable, Comparable {
    /// Seconds since 1970-01-01T00:00:00Z.
    public var epochSeconds: Int64
    /// 0..<1_000_000. Kept at microsecond precision, as Python does, so
    /// transcript offsets truncate the same way in both implementations.
    public var microseconds: Int

    public init(epochSeconds: Int64, microseconds: Int = 0) {
        self.epochSeconds = epochSeconds
        self.microseconds = microseconds
    }

    public init(_ date: Date) {
        let t = date.timeIntervalSince1970
        let whole = t.rounded(.down)
        self.init(epochSeconds: Int64(whole), microseconds: min(999_999, Int((t - whole) * 1_000_000)))
    }

    public static func now() -> Timestamp { Timestamp(Date()) }

    public var date: Date {
        Date(timeIntervalSince1970: Double(epochSeconds) + Double(microseconds) / 1_000_000)
    }

    public static func < (a: Timestamp, b: Timestamp) -> Bool {
        (a.epochSeconds, a.microseconds) < (b.epochSeconds, b.microseconds)
    }

    public func adding(seconds: Int64) -> Timestamp {
        Timestamp(epochSeconds: epochSeconds + seconds, microseconds: microseconds)
    }

    /// Seconds from `other` to `self`, with the fraction.
    public func seconds(since other: Timestamp) -> Double {
        Double(epochSeconds - other.epochSeconds) + Double(microseconds - other.microseconds) / 1_000_000
    }

    // MARK: Parsing

    /// Parse ISO-8601 the way Python 3.11+'s `datetime.fromisoformat` does, after
    /// the reference's `.strip().replace("Z", "+00:00")`:
    /// `YYYY-MM-DD[(T| )HH[:MM[:SS[.ffffff]]]][Z|±HH[:MM[:SS]]]`.
    /// A value with no offset is UTC; a date alone is midnight UTC (SPEC §4.1).
    public init?(iso value: String) {
        let s = Array(value.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        var i = 0

        func digits(_ count: Int) -> Int? {
            guard i + count <= s.count else { return nil }
            var n = 0
            for b in s[i..<i + count] {
                guard (0x30...0x39).contains(b) else { return nil }
                n = n * 10 + Int(b - 0x30)
            }
            return n
        }
        func take(_ count: Int) -> Int? {
            guard let n = digits(count) else { return nil }
            i += count
            return n
        }
        func skip(_ ch: Character) -> Bool {
            guard i < s.count, s[i] == ch.asciiValue else { return false }
            i += 1
            return true
        }

        guard let year = take(4), skip("-"), let month = take(2), skip("-"), let day = take(2),
              (1...12).contains(month), (1...Timestamp.daysIn(month: month, year: year)).contains(day)
        else { return nil }

        var hour = 0, minute = 0, second = 0, micros = 0, offset = 0
        if i < s.count {
            guard skip("T") || skip("t") || skip(" ") else { return nil }
            guard let h = take(2), h < 24 else { return nil }
            hour = h
            if skip(":") {
                guard let m = take(2), m < 60 else { return nil }
                minute = m
                if skip(":") {
                    guard let sec = take(2), sec < 60 else { return nil }
                    second = sec
                    if skip(".") || skip(",") {
                        var count = 0
                        while i < s.count, (0x30...0x39).contains(s[i]) {
                            // Digits past the sixth are dropped, not rounded, as in Python.
                            if count < 6 { micros = micros * 10 + Int(s[i] - 0x30) }
                            count += 1
                            i += 1
                        }
                        guard count > 0 else { return nil }
                        for _ in count..<max(count, 6) { micros *= 10 }
                    }
                }
            }
            if skip("Z") || skip("z") {
                // UTC
            } else if i < s.count, s[i] == UInt8(ascii: "+") || s[i] == UInt8(ascii: "-") {
                let sign = s[i] == UInt8(ascii: "-") ? -1 : 1
                i += 1
                guard let oh = take(2), oh < 24 else { return nil }
                var om = 0, os = 0
                if i < s.count {
                    _ = skip(":")
                    guard let m = take(2), m < 60 else { return nil }
                    om = m
                    if i < s.count {
                        _ = skip(":")
                        guard let sec = take(2), sec < 60 else { return nil }
                        os = sec
                    }
                }
                offset = sign * (oh * 3600 + om * 60 + os)
            }
            guard i == s.count else { return nil }
        }

        let days = Timestamp.daysFromCivil(year: year, month: month, day: day)
        self.init(epochSeconds: days * 86_400 + Int64(hour * 3600 + minute * 60 + second - offset),
                  microseconds: micros)
    }

    // MARK: Formatting

    public struct Civil: Sendable, Equatable {
        public var year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int
    }

    /// The UTC calendar fields.
    public var civil: Civil {
        // Floor division, so times before 1970 land on the right day.
        let days = epochSeconds >= 0 ? epochSeconds / 86_400 : -((-epochSeconds + 86_399) / 86_400)
        let rest = Int(epochSeconds - days * 86_400)
        let (y, m, d) = Timestamp.civilFromDays(days)
        return Civil(year: y, month: m, day: d, hour: rest / 3600, minute: rest % 3600 / 60, second: rest % 60)
    }

    private func stamp(_ c: Civil) -> String {
        "\(pad(c.year, 4))-\(pad(c.month, 2))-\(pad(c.day, 2))T\(pad(c.hour, 2)):\(pad(c.minute, 2)):\(pad(c.second, 2))"
    }

    /// `YYYY-MM-DDTHH:MM:SS.fffZ`: the archive's one form for `start_utc` and
    /// `end_utc`. Fixed width, so string order is time order (SPEC §4.1).
    public var canonical: String {
        stamp(civil) + "." + pad(microseconds / 1000, 3) + "Z"
    }

    /// `2026-11-28T06:55:59+00:00`: `imported_at`, `updated_at` and `sync_runs`
    /// times, which is Python's `isoformat(timespec="seconds")`.
    public var secondsForm: String { stamp(civil) + "+00:00" }

    /// `2026-11-28T06:55:59Z`. Granola answers HTTP 400 "Invalid date" to a
    /// `+00:00` offset, so `updated_after` must be sent in this form (SPEC §6.3).
    public var granolaForm: String { stamp(civil) + "Z" }

    /// `YYYYMMDD-HHMMSS` in UTC: the stamp in a backup snapshot's name (SPEC §9).
    public var snapshotStamp: String {
        let c = civil
        return "\(pad(c.year, 4))\(pad(c.month, 2))\(pad(c.day, 2))-\(pad(c.hour, 2))\(pad(c.minute, 2))\(pad(c.second, 2))"
    }

    /// Parse a snapshot stamp. Returns nil for an impossible date, so a file
    /// that merely looks like a snapshot is left alone rather than pruned.
    public init?(snapshotStamp s: String) {
        let b = Array(s.utf8)
        guard b.count == 15, b[8] == UInt8(ascii: "-") else { return nil }
        func n(_ range: Range<Int>) -> Int? { Int(String(decoding: b[range], as: UTF8.self)) }
        guard let y = n(0..<4), let mo = n(4..<6), let d = n(6..<8),
              let h = n(9..<11), let mi = n(11..<13), let sec = n(13..<15),
              (1...12).contains(mo), (1...Timestamp.daysIn(month: mo, year: y)).contains(d),
              h < 24, mi < 60, sec < 60
        else { return nil }
        self.init(epochSeconds: Timestamp.daysFromCivil(year: y, month: mo, day: d) * 86_400
                  + Int64(h * 3600 + mi * 60 + sec))
    }

    // MARK: Calendar arithmetic (proleptic Gregorian; Howard Hinnant's algorithms)

    static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: return (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
        let y = Int64(month <= 2 ? year - 1 : year)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = Int64((153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1)
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    static func civilFromDays(_ days: Int64) -> (year: Int, month: Int, day: Int) {
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = Int(doy - (153 * mp + 2) / 5 + 1)
        let month = Int(mp < 10 ? mp + 3 : mp - 9)
        return (Int(yoe + era * 400) + (month <= 2 ? 1 : 0), month, day)
    }

    /// ISO-8601 week-numbering year and week, as Python's `date.isocalendar()`.
    /// Retention counts weeks this way (SPEC §9), and the last days of December
    /// can belong to week 1 of the next year.
    public var isoWeek: (year: Int, week: Int) {
        let c = civil
        let days = Timestamp.daysFromCivil(year: c.year, month: c.month, day: c.day)
        let weekday = Int(((days % 7) + 7 + 3) % 7) + 1          // 1970-01-01 was a Thursday; Mon=1
        let ordinal = Int(days - Timestamp.daysFromCivil(year: c.year, month: 1, day: 1)) + 1
        let week = (ordinal - weekday + 10) / 7
        if week < 1 { return (c.year - 1, Timestamp.weeksIn(isoYear: c.year - 1)) }
        if week > Timestamp.weeksIn(isoYear: c.year) { return (c.year + 1, 1) }
        return (c.year, week)
    }

    private static func weeksIn(isoYear year: Int) -> Int {
        // A year has 53 ISO weeks when 1 January is a Thursday, or a Wednesday in a leap year.
        let jan1 = Int(((daysFromCivil(year: year, month: 1, day: 1) % 7) + 7 + 3) % 7) + 1
        let leap = daysIn(month: 2, year: year) == 29
        return jan1 == 4 || (leap && jan1 == 3) ? 53 : 52
    }
}

private func pad(_ n: Int, _ width: Int) -> String {
    let s = String(n)
    return s.count >= width ? s : String(repeating: "0", count: width - s.count) + s
}

/// Normalize a provider's timestamp to the canonical form, or nil for none.
/// Throws on text that is not a timestamp: storing it would break every date
/// filter that relies on string order, so the sync fails loudly instead.
public func canonicalUTC(_ value: String?) throws -> String? {
    guard let value, !value.isEmpty else { return nil }
    guard let ts = Timestamp(iso: value) else { throw ArchiveError.badTimestamp(value) }
    return ts.canonical
}
