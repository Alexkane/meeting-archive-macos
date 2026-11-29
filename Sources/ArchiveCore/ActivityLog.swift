import Foundation

/// One thing an assistant did through the helper: opened a session, searched,
/// listed, or read a meeting.
///
/// It records what was asked and how much came back, never the content itself.
/// The content is already in the archive; a second copy of transcripts in a
/// log would be one more file to protect and nothing gained.
public struct ActivityEntry: Sendable, Equatable {
    public static let connected = "connected"

    /// Canonical UTC (SPEC §4), like every other timestamp the app stores.
    public var at: String
    /// The client's own name from its MCP handshake ("claude-ai"), when it gave one.
    public var client: String?
    /// `connected`, or the tool's name.
    public var event: String
    public var query: String?
    public var fromDate: String?
    public var toDate: String?
    public var attendee: String?
    public var meetingID: String?
    public var title: String?
    /// Meetings returned by a search or a list.
    public var results: Int?
    /// Characters of transcript handed over by a read.
    public var characters: Int?
    public var error: String?

    public init(at: String, client: String? = nil, event: String, query: String? = nil, fromDate: String? = nil,
                toDate: String? = nil, attendee: String? = nil, meetingID: String? = nil, title: String? = nil,
                results: Int? = nil, characters: Int? = nil, error: String? = nil) {
        self.at = at
        self.client = client
        self.event = event
        self.query = query
        self.fromDate = fromDate
        self.toDate = toDate
        self.attendee = attendee
        self.meetingID = meetingID
        self.title = title
        self.results = results
        self.characters = characters
        self.error = error
    }

    public var date: Date? { Timestamp(iso: at)?.date }

    /// Who asked, in words a person uses. Clients name themselves however they
    /// like; the two Claude ones are worth recognising, the rest are shown as given.
    public var who: String {
        switch client?.lowercased() {
        case nil, "": return "An assistant"
        case "claude-ai": return "Claude"
        case "claude-code": return "Claude Code"
        default: return client ?? "An assistant"
        }
    }

    /// What happened, as one plain sentence fragment: "Searched for “budget”".
    public var what: String {
        switch event {
        case Self.connected:
            return "Connected"
        case "search_meetings":
            return "Searched for “\(query ?? "")”"
        case "list_meetings":
            var parts: [String] = []
            if let fromDate { parts.append("from \(fromDate.prefix(10))") }
            if let toDate { parts.append("to \(toDate.prefix(10))") }
            if let attendee { parts.append("with \(attendee)") }
            return parts.isEmpty ? "Listed recent meetings" : "Listed meetings " + parts.joined(separator: " ")
        case "get_meeting":
            return "Read “\(title ?? meetingID ?? "a meeting")”"
        default:
            return event
        }
    }

    /// What it got back: "4 meetings", "12,400 characters", or why it failed.
    public var outcome: String? {
        if let error { return "Failed: \(error)" }
        if let results { return "\(results) meeting\(results == 1 ? "" : "s")" }
        if let characters { return "\(characters.formatted()) character\(characters == 1 ? "" : "s") of transcript" }
        return nil
    }

    // MARK: JSON, one object per line

    var json: JSONValue {
        var object = JSONObject()
        object["at"] = .string(at)
        func put(_ key: String, _ value: String?) { if let value { object[key] = .string(value) } }
        put("client", client)
        object["event"] = .string(event)
        put("query", query)
        put("from_date", fromDate)
        put("to_date", toDate)
        put("attendee", attendee)
        put("meeting_id", meetingID)
        put("title", title)
        if let results { object["results"] = .int(results) }
        if let characters { object["characters"] = .int(characters) }
        put("error", error)
        return .object(object)
    }

    init?(json: JSONValue) {
        guard let at = json.text("at"), let event = json.text("event") else { return nil }
        func number(_ key: String) -> Int? {
            if case .number(let n)? = json[key] { return Int(n) }
            return nil
        }
        self.init(at: at, client: json.text("client"), event: event, query: json.text("query"),
                  fromDate: json.text("from_date"), toDate: json.text("to_date"), attendee: json.text("attendee"),
                  meetingID: json.text("meeting_id"), title: json.text("title"), results: number("results"),
                  characters: number("characters"), error: json.text("error"))
    }
}

/// The record of what assistants asked for, kept as JSON Lines in a file of
/// its own beside the app's other data.
///
/// Not a table in the archive, deliberately. The archive's schema is a
/// contract shared with the command-line tool (SPEC §2), and the helper opens
/// it read-only so that nothing an assistant does can ever change a meeting.
/// Logging there would break both. A plain text file can also be read, kept
/// or deleted by its owner without this app.
public struct ActivityLog: Sendable {
    public let url: URL
    /// When the file passes this size the oldest half is dropped. A megabyte
    /// is roughly five thousand entries: years of ordinary use.
    public let maxBytes: Int

    public init(url: URL, maxBytes: Int = 1_000_000) {
        self.url = url
        self.maxBytes = maxBytes
    }

    /// Add one entry. Never throws to its caller's caller: the helper wraps
    /// this in `try?`, because a full disk must not fail the assistant's
    /// question, only go unrecorded.
    public func append(_ entry: ActivityEntry) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let line = Data((entry.json.serialized() + "\n").utf8)
        // O_APPEND makes each write land whole at the end even with two
        // helpers running (Claude and Claude Code at once), and 0600 keeps
        // search terms and meeting titles private to this account.
        let descriptor = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard descriptor >= 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: line)
        let size = (try? handle.seekToEnd()) ?? 0
        try handle.close()
        if size > UInt64(maxBytes) { trim() }
    }

    /// Keep the newest half. Rewritten atomically, so a reader sees the old
    /// file or the new one. An entry another helper appends during the rewrite
    /// can be lost; that is one line of history, once per megabyte.
    private func trim() {
        guard let data = try? Data(contentsOf: url) else { return }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
        let kept = lines.suffix(lines.count / 2).joined(separator: "\n") + "\n"
        try? Data(kept.utf8).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// The newest entries first. A line that doesn't parse (a half-written
    /// one, or one from a future version) is skipped, not fatal.
    public func entries(limit: Int = 500) -> [ActivityEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
        return lines.suffix(limit).reversed().compactMap { line in
            (try? JSONValue.parse(Data(line.utf8))).flatMap(ActivityEntry.init(json:))
        }
    }

    public func clear() {
        try? FileManager.default.removeItem(at: url)
    }
}
