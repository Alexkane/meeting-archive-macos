import Foundation

/// Adapter: presents a `GranolaClient` as a `MeetingSource` (SPEC §6.3).
public struct GranolaAPIAdapter: MeetingSource {
    public let name = "granola"
    /// The adaptee, held by composition.
    public let client: GranolaClient

    public init(client: GranolaClient) {
        self.client = client
    }

    public var detail: String { "granola api \(client.baseURL)" }

    /// Every note updated after `since` (all notes when nil).
    public func meetings(since: String?) async throws -> [Meeting] {
        try await fetch(since: since).meetings
    }

    /// If this many notes or more are fetched and every one is skipped, the
    /// fault is not in the notes (SPEC §5.1).
    static let allSkippedFailsAt = 5

    /// Every note updated after `since`, leaving out (and naming) any that
    /// can't be fetched or translated.
    ///
    /// Without the skipping, one note Granola lists but won't serve (a shared
    /// note whose access was withdrawn answers 403) failed the whole run, and
    /// because a failed run never moves the incremental window on, every
    /// later run met the same note and failed too: nothing was archived
    /// again, by the app, the helper or the CLI, with no way out.
    public func fetch(since: String?) async throws -> Fetched {
        var fetched = Fetched(meetings: [])
        for summary in try await client.listNotes(updatedAfter: since) {
            // A note deleted in Granola is skipped, never removed here: the
            // archive is a record of what existed (SPEC §3.3).
            if summary["deleted_at"]?.isTruthy == true { continue }
            let id = summary.text("id")
            do {
                guard let id else { throw GranolaError.malformed("a note without an id") }
                fetched.meetings.append(try Self.toMeeting(try await client.note(id: id)))
            } catch let error as GranolaError {
                // Only what is about this one note. A rejected key, a plan
                // without API access (402), rate limiting and the network are
                // about the account or the service, and fail the run.
                switch error {
                case .http(let status, _, _) where status != 402 && (400..<500).contains(status):
                    fetched.skipped.append(SkippedRecord(id: id ?? "(a note without an id)", why: "HTTP \(status)"))
                case .malformed(let what):
                    fetched.skipped.append(SkippedRecord(id: id ?? "(a note without an id)",
                                                         why: "unexpected content: \(what)"))
                default:
                    throw error
                }
            }
        }
        if fetched.meetings.isEmpty, fetched.skipped.count >= Self.allSkippedFailsAt, let first = fetched.skipped.first {
            throw GranolaError.malformed(
                "none of \(fetched.skipped.count) notes could be read (the first: \(first.id), \(first.why))")
        }
        return fetched
    }

    /// Map a Granola note (from Get Note, with transcript) to a Meeting.
    public static func toMeeting(_ note: JSONValue) throws -> Meeting {
        guard let id = note.text("id") else { throw GranolaError.malformed("a note without an id") }
        let event = note["calendar_event"] ?? .null
        let items = note["transcript"]?.arrayValue ?? []
        // The scheduled time when the note came from a calendar event: that is
        // when the meeting was, whereas created_at is when Granola made the
        // note, which can be minutes into it.
        guard let start = event.text("scheduled_start_time") ?? note.text("created_at") else {
            throw GranolaError.malformed("note \(id) has no start time")
        }
        let end = event.text("scheduled_end_time") ?? items.last?.text("end_time")

        // Attendees plus calendar invitees, merged by email. The first
        // non-empty name wins (SPEC §4.3).
        var names: [String: String?] = [:]
        for person in (note["attendees"]?.arrayValue ?? []) + (event["invitees"]?.arrayValue ?? []) {
            guard let email = person.text("email")?.lowercased() else { continue }
            if let existing = names[email], existing != nil { continue }
            // The address repeated as the name is not a name (SPEC §4.3), and
            // would be shown to the assistant as "pat@x.com <pat@x.com>".
            let name = person.text("name").flatMap { $0.lowercased() == email ? nil : $0 }
            // updateValue, not subscript assignment: assigning nil through the
            // subscript would remove the attendee instead of recording "no name".
            names.updateValue(name, forKey: email)
        }
        let attendees = names
            .map { Attendee(email: $0.key, name: $0.value) }
            // By code point, like the reference's sorted(): the order goes into
            // the row, and the two implementations' rows must match.
            .sorted { $0.email.unicodeScalars.lexicographicallyPrecedes($1.email.unicodeScalars) }

        return Meeting(
            source: "granola",
            sourceID: id,
            title: note.text("title") ?? event.text("event_title") ?? "Untitled",
            startUTC: start,
            raw: note,
            endUTC: end,
            summary: note.text("summary_markdown") ?? note.text("summary_text") ?? "",
            notes: note.text("private_notes_markdown") ?? note.text("private_notes_text") ?? "",
            transcript: try formatTranscript(items, ownerName: note["owner"]?.text("name")),
            url: note.text("web_url"),
            attendees: attendees,
            // Granola has folders rather than tags; folder names are archived as tags.
            tags: (note["folder_membership"]?.arrayValue ?? []).compactMap { $0.text("name") })
    }

    /// Best available name for a transcript speaker, in SPEC §4.2's order.
    static func speakerLabel(_ speaker: JSONValue, ownerName: String?) -> String {
        if let name = speaker.text("name") { return name }
        if speaker["attribution"]?.stringValue == "me" { return ownerName ?? "Me" }
        if let label = speaker.text("diarization_label") { return label }
        // No name at all: system audio is other people, the microphone is the user.
        return speaker["attribution"]?.stringValue == "them" || speaker["source"]?.stringValue == "speaker"
            ? "Them" : "Me"
    }

    /// Render transcript items as `[HH:MM:SS - HH:MM:SS] Speaker: text` lines.
    /// Offsets are from the first utterance, so transcripts from different
    /// providers read the same (SPEC §4.2).
    public static func formatTranscript(_ items: [JSONValue], ownerName: String? = nil) throws -> String {
        guard let first = items.first else { return "" }
        func time(_ item: JSONValue, _ key: String) throws -> Timestamp {
            guard let text = item.text(key), let ts = Timestamp(iso: text) else {
                throw GranolaError.malformed("a transcript item without a valid \(key)")
            }
            return ts
        }
        let zero = try time(first, "start_time")
        func offset(_ ts: Timestamp) -> String {
            // Truncated, not rounded, and never negative: items can arrive
            // slightly out of order.
            let seconds = max(0, Int(ts.seconds(since: zero)))
            // Hours are not wrapped at 24 (SPEC §4.2).
            return String(format: "%02d:%02d:%02d", seconds / 3600, seconds % 3600 / 60, seconds % 60)
        }
        return try items.map { item in
            guard let text = item["text"]?.stringValue else {
                throw GranolaError.malformed("a transcript item without text")
            }
            let speaker = speakerLabel(item["speaker"] ?? .null, ownerName: ownerName)
            return "[\(offset(try time(item, "start_time"))) - \(offset(try time(item, "end_time")))] "
                + "\(speaker): \(text.trimmingCharacters(in: .whitespacesAndNewlines))"
        }.joined(separator: "\n")
    }
}
