import Foundation

public struct Attendee: Sendable, Equatable {
    /// Lowercase (SPEC §4.3).
    public var email: String
    /// Display name, or nil when the provider has none or only repeats the address.
    public var name: String?

    public init(email: String, name: String? = nil) {
        self.email = email
        self.name = name
    }

    /// `Name <email>`, or the bare address: how the MCP tools and Markdown show a person.
    public var display: String { name.map { "\($0) <\(email)>" } ?? email }
}

/// A normalized meeting, independent of which note-taker recorded it (SPEC §2.2).
/// Adapters produce these; only `ArchiveStore` writes them.
public struct Meeting: Sendable {
    public var source: String
    public var sourceID: String
    public var title: String
    /// As the provider sent it. The store converts to the canonical form on
    /// write, so an adapter can't store a non-canonical time by forgetting to.
    public var startUTC: String
    public var endUTC: String?
    public var shortSummary: String
    public var summary: String
    public var notes: String
    public var tasks: String
    public var transcript: String
    public var url: String?
    public var incomplete: Bool
    /// The provider's record, stored verbatim and used for change detection (SPEC §3.2).
    public var raw: JSONValue
    public var attendees: [Attendee]
    public var tags: [String]

    public init(source: String, sourceID: String, title: String, startUTC: String, raw: JSONValue,
                endUTC: String? = nil, shortSummary: String = "", summary: String = "", notes: String = "",
                tasks: String = "", transcript: String = "", url: String? = nil, incomplete: Bool = false,
                attendees: [Attendee] = [], tags: [String] = []) {
        self.source = source
        self.sourceID = sourceID
        self.title = title
        self.startUTC = startUTC
        self.raw = raw
        self.endUTC = endUTC
        self.shortSummary = shortSummary
        self.summary = summary
        self.notes = notes
        self.tasks = tasks
        self.transcript = transcript
        self.url = url
        self.incomplete = incomplete
        self.attendees = attendees
        self.tags = tags
    }

    /// `<source>:<source_id>`: stable across re-imports and implementations (SPEC §3.1).
    public var id: String { "\(source):\(sourceID)" }
}

/// Counts from one sync run.
public struct SyncResult: Sendable, Equatable {
    public var seen = 0
    public var inserted = 0
    public var updated = 0
    public var unchanged = 0
    /// Records that could not be fetched, translated or stored. The rest of
    /// the run is kept (SPEC §5.1).
    public var skipped: [SkippedRecord] = []
    public init() {}
}

/// One record a sync left out, and why.
public struct SkippedRecord: Sendable, Equatable {
    public let id: String
    public let why: String

    public init(id: String, why: String) {
        self.id = id
        self.why = why
    }

    /// The part of `sync_runs.detail` that names skipped records (SPEC §5.1):
    /// `skipped 2: id (why); id (why)`, the first ten of them.
    public static func note(_ skipped: [SkippedRecord]) -> String {
        guard !skipped.isEmpty else { return "" }
        let shown = skipped.prefix(10).map { "\($0.id) (\($0.why))" }.joined(separator: "; ")
        return "skipped \(skipped.count): \(shown)" + (skipped.count > 10 ? "; and \(skipped.count - 10) more" : "")
    }
}

/// What a source returned: the meetings, and the records it had to leave out.
public struct Fetched: Sendable {
    public var meetings: [Meeting]
    public var skipped: [SkippedRecord]

    public init(meetings: [Meeting], skipped: [SkippedRecord] = []) {
        self.meetings = meetings
        self.skipped = skipped
    }
}

/// A stored meeting, as read back from the archive.
public struct MeetingRecord: Sendable, Identifiable, Equatable {
    public var id: String
    public var source: String
    public var sourceID: String
    public var title: String
    public var startUTC: String
    public var endUTC: String?
    public var shortSummary: String
    public var summary: String
    public var notes: String
    public var tasks: String
    public var transcript: String
    public var url: String?
    public var incomplete: Bool
    public var attendees: [Attendee]
    public var tags: [String]
}

/// One row of a meeting list: `list_meetings` and the search window's recent list.
public struct MeetingSummary: Sendable, Identifiable, Equatable {
    public var id: String
    public var source: String
    public var title: String
    public var startUTC: String
    public var shortSummary: String
}

/// One full-text search result.
public struct SearchHit: Sendable, Identifiable, Equatable {
    public var id: String
    public var source: String
    public var title: String
    public var startUTC: String
    /// A snippet with the matched words wrapped in « ».
    public var excerpt: String
}

/// Per-source totals and sync health, as the CLI's `status` reports them.
public struct SourceStats: Sendable, Equatable, Identifiable {
    public var source: String
    public var meetings: Int
    public var incomplete: Int
    public var first: String?
    public var last: String?
    public var lastRun: String?
    public var lastStatus: String?
    public var lastOK: String?
    /// The `detail` of the most recent run: on an error, the error text.
    public var lastDetail: String?

    public var id: String { source }
}

/// The text to show for an error: its own description when it has one.
public func errorText(_ error: Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? String(describing: error)
}
