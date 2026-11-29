import Foundation

/// One end of `list_meetings`' date range, resolved to the archive's own
/// timestamp form (SPEC §8).
///
/// A bare date is a day **where the user is**, not a UTC day. Compared as UTC
/// (as both implementations once did), "yesterday" asked from Sydney left out
/// every meeting before 11:00 and added this morning's, and from New York lost
/// every meeting after 19:00: a confidently wrong list with nothing to show it.
public struct DateBound: Sendable, Equatable {
    /// `>=`, `<` or `<=`: how `start_utc` is compared with `moment`.
    public let comparison: String
    /// Canonical UTC (`YYYY-MM-DDTHH:MM:SS.fffZ`), so string order is time order.
    public let moment: String

    /// Resolve `value`, or nil if it is neither a date nor a timestamp.
    ///
    /// - `YYYY-MM-DD`: that day in `timeZone`. As a start, from its midnight;
    ///   as an end, up to (not including) the next midnight.
    /// - An ISO-8601 timestamp: that instant, inclusive either way. Without an
    ///   offset it is local time, unlike a stored timestamp (SPEC §4.1): this
    ///   one was typed by, or on behalf of, the person at this Mac.
    ///
    /// nil must reach the assistant as an error. Passed to SQLite, `last week`
    /// or `2026-3-5` simply matched nothing, which reads as "no meetings".
    public init?(_ value: String, end: Bool, timeZone: TimeZone = .current) {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // Parsed as if UTC first: this validates the form and yields the
        // calendar fields exactly as written.
        guard let written = Timestamp(iso: text) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let fields = written.civil

        let bytes = Array(text.utf8)
        if bytes.count == 10 {
            guard let midnight = calendar.date(from: DateComponents(year: fields.year, month: fields.month, day: fields.day)),
                  let instant = end ? calendar.date(byAdding: .day, value: 1, to: midnight) : midnight
            else { return nil }
            comparison = end ? "<" : ">="
            moment = Timestamp(instant).canonical
            return
        }
        comparison = end ? "<=" : ">="
        // An offset is a Z, or a sign after the date (the date's own hyphens
        // are in its first ten bytes).
        let hasOffset = bytes.last == UInt8(ascii: "Z") || bytes.last == UInt8(ascii: "z")
            || bytes.dropFirst(10).contains { $0 == UInt8(ascii: "+") || $0 == UInt8(ascii: "-") }
        if hasOffset {
            moment = written.canonical
            return
        }
        guard let local = calendar.date(from: DateComponents(year: fields.year, month: fields.month, day: fields.day,
                                                             hour: fields.hour, minute: fields.minute,
                                                             second: fields.second))
        else { return nil }
        moment = Timestamp(epochSeconds: Int64(local.timeIntervalSince1970.rounded(.down)),
                           microseconds: written.microseconds).canonical
    }
}
