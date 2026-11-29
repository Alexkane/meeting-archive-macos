import Foundation

/// One meeting as a Markdown document with YAML front matter (SPEC §10): the
/// search window's "Export as Markdown…". The layout is the CLI's
/// `export-markdown`, so a file from either reads the same.
public enum MarkdownExport {
    private static let weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    private struct LocalTime {
        var components: DateComponents
        var offsetSeconds: Int
        var microseconds: Int
        var date: Date
    }

    private static func local(_ value: String, _ timeZone: TimeZone) -> LocalTime? {
        guard let ts = Timestamp(iso: value) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: ts.date)
        return LocalTime(components: parts, offsetSeconds: timeZone.secondsFromGMT(for: ts.date),
                         microseconds: ts.microseconds, date: ts.date)
    }

    private static func two(_ n: Int?) -> String { String(format: "%02d", n ?? 0) }

    /// Python's `datetime.isoformat()` with a local offset: `2026-03-02T10:00:00-05:00`.
    private static func isoformat(_ t: LocalTime) -> String {
        let c = t.components
        var out = String(format: "%04d-%02d-%02dT%02d:%02d:%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0,
                         c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        if t.microseconds != 0 { out += String(format: ".%06d", t.microseconds) }
        let offset = abs(t.offsetSeconds)
        out += (t.offsetSeconds < 0 ? "-" : "+") + String(format: "%02d:%02d", offset / 3600, offset % 3600 / 60)
        return out
    }

    /// Bytes of a title kept in a file name. File names are limited to 255
    /// BYTES on every common file system, and 80 characters of Japanese or
    /// emoji are 240 to 320; this leaves room for the date, " (2)" and ".md".
    static let maxNameBytes = 200

    /// Make a title safe for file names on macOS, Windows and Linux: at most
    /// 80 characters and `maxNameBytes` bytes.
    public static func safeName(_ title: String) -> String {
        let forbidden = Set(#"\/:*?"<>|"#.unicodeScalars)
        var cleaned = String.UnicodeScalarView()
        var inRun = false
        for scalar in title.unicodeScalars {
            if forbidden.contains(scalar) || scalar.value < 0x20 {
                if !inRun { cleaned.append(" ") }
                inRun = true
            } else {
                cleaned.append(scalar)
                inRun = false
            }
        }
        let collapsed = String(cleaned).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        var short = String.UnicodeScalarView(collapsed.unicodeScalars.prefix(80))
        // Whole code points only, so the cut never lands inside a character.
        while String(short).utf8.count > maxNameBytes { short.removeLast() }
        var name = String(short)
        // Trailing dots and spaces go LAST: cutting can expose one, and
        // Windows silently strips them, which would make two exports of one
        // archive disagree about a file's name.
        while name.hasSuffix(".") || name.hasSuffix(" ") { name.removeLast() }
        return name.isEmpty ? "Untitled" : name
    }

    /// `YYYY-MM-DD HHMM <title>` in local time, without the `.md`.
    public static func fileName(for meeting: MeetingRecord, timeZone: TimeZone = .current) -> String {
        guard let start = local(meeting.startUTC, timeZone) else { return safeName(meeting.title) }
        let c = start.components
        return String(format: "%04d-%02d-%02d %02d%02d ", c.year ?? 0, c.month ?? 0, c.day ?? 0,
                      c.hour ?? 0, c.minute ?? 0) + safeName(meeting.title)
    }

    private static func yaml(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    public static func render(_ meeting: MeetingRecord, timeZone: TimeZone = .current) -> String {
        let start = local(meeting.startUTC, timeZone)
        let end = meeting.endUTC.flatMap { local($0, timeZone) }

        var lines = ["---", "title: \(yaml(meeting.title))", "id: \(meeting.id)", "source: \(meeting.source)"]
        if let start { lines.append("start: \(isoformat(start))") }
        if let end { lines.append("end: \(isoformat(end))") }
        if let url = meeting.url, !url.isEmpty { lines.append("url: \(url)") }
        lines.append("attendees:" + (meeting.attendees.isEmpty ? " []" : ""))
        lines += meeting.attendees.map { "  - \(yaml($0.display))" }
        lines.append("tags:" + (meeting.tags.isEmpty ? " []" : ""))
        lines += meeting.tags.map { "  - \(yaml($0))" }
        if meeting.incomplete { lines.append("incomplete: true") }
        lines.append("---")

        lines += ["", "# \(meeting.title)", ""]
        if let start {
            let c = start.components
            var when = "\(weekdays[(c.weekday ?? 1) - 1]) \(months[(c.month ?? 1) - 1]) \(c.day ?? 0), "
                + String(format: "%04d, %02d:%02d", c.year ?? 0, c.hour ?? 0, c.minute ?? 0)
            if let end {
                // Half-minutes round to even, as Python's round() does.
                let minutes = (end.date.timeIntervalSince(start.date) / 60).rounded(.toNearestOrEven)
                when += " (\(Int(minutes)) min)"
            }
            lines.append("**When:** \(when)  ")
        }
        if !meeting.attendees.isEmpty {
            lines.append("**Attendees:** " + meeting.attendees.map { $0.name ?? $0.email }.joined(separator: ", "))
        }
        lines.append("")
        if meeting.incomplete {
            lines += ["> **Note:** the provider withheld part of this meeting "
                      + "(for example because of plan limits), so content may be shortened.", ""]
        }
        let sections = [("Overview", meeting.shortSummary), ("Summary", meeting.summary),
                        ("Notes", meeting.notes), ("Tasks", meeting.tasks)]
        for (heading, body) in sections {
            var text = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            if heading == "Summary" {
                // Demote the summary's own headings so they nest under ours.
                text = text.components(separatedBy: "\n").map { line -> String in
                    let hashes = line.prefix(while: { $0 == "#" }).count
                    return (1...5).contains(hashes) && line.dropFirst(hashes).hasPrefix(" ") ? "#" + line : line
                }.joined(separator: "\n")
            }
            lines += ["## \(heading)", "", text, ""]
        }
        let transcript = meeting.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        lines += ["## Transcript", "", transcript.isEmpty ? "_(none)_" : transcript, ""]
        return lines.joined(separator: "\n")
    }
}
