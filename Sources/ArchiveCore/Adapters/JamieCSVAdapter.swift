import Foundation

/// Adapter: presents a `JamieExport` as a `MeetingSource` (SPEC §6.2).
public struct JamieCSVAdapter: MeetingSource {
    public let name = "jamie"
    /// The adaptee, held by composition.
    public let export: JamieExport
    /// Jamie doesn't mark meetings its plan limits shortened; the user can name them.
    public let incompleteIDs: Set<String>

    public init(export: JamieExport, incompleteIDs: [String] = []) {
        self.export = export
        self.incompleteIDs = Set(incompleteIDs)
    }

    public var detail: String { "jamie csv \(export.url.lastPathComponent)" }

    /// Translate every row. `since` is ignored: a file has no history.
    public func meetings(since: String?) async throws -> [Meeting] {
        try export.rows().map(toMeeting)
    }

    public func toMeeting(_ row: JamieExport.Row) -> Meeting {
        // Last one wins for a repeated column name, as in csv.DictReader.
        var fields: [String: String] = [:]
        var raw = JSONObject()
        for (column, value) in row {
            fields[column] = value
            raw[column] = .optional(value)
        }
        func field(_ column: String) -> String { fields[column] ?? "" }
        let id = field("meeting_id")
        let end = field("end_time")
        return Meeting(
            source: name,
            sourceID: id,
            title: field("title").isEmpty ? "Untitled" : field("title"),
            startUTC: field("start_time"),
            // The row exactly as Jamie wrote it, so nothing the export held is
            // lost even if this mapping turns out to have missed a column.
            raw: .object(raw),
            endUTC: end.isEmpty ? nil : end,
            shortSummary: field("short_summary"),
            summary: field("summary"),
            notes: field("notes"),
            tasks: field("tasks"),
            // Jamie already writes "[HH:MM:SS - HH:MM:SS] Speaker: text", the
            // archive's transcript format, so it is stored as delivered (SPEC §4.2).
            transcript: field("transcript"),
            incomplete: incompleteIDs.contains(id),
            attendees: Self.parseAttendees(field("attendees")),
            tags: field("tags").split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty })
    }

    /// Split Jamie's `;`-separated attendees, which mix `email` and `Name <email>`.
    ///
    /// Parsed by hand, as the reference does: Jamie emits `addr <addr>`, a form
    /// that mailbox parsers (Python 3.13's `parseaddr` among them) reject, and a
    /// rejected attendee silently drops from "every meeting with X".
    public static func parseAttendees(_ value: String) -> [Attendee] {
        var out: [Attendee] = []
        for piece in value.split(separator: ";", omittingEmptySubsequences: false) {
            let part = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            var name = ""
            var email = part
            // `Name <email>`: the reference's ^(.*?)\s*<([^<>]+)>$
            if part.hasSuffix(">"), let open = part.lastIndex(of: "<") {
                let inner = part[part.index(after: open)..<part.index(before: part.endIndex)]
                if !inner.isEmpty, !inner.contains(">") {
                    email = inner.trimmingCharacters(in: .whitespacesAndNewlines)
                    name = part[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                }
            }
            guard email.contains("@") else { continue }
            let lowered = email.lowercased()
            // Jamie sometimes repeats the address as the display name; that is
            // not a name (SPEC §4.3).
            out.append(Attendee(email: lowered, name: name.isEmpty || name.lowercased() == lowered ? nil : name))
        }
        return out
    }
}
