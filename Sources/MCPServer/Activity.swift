import ArchiveCore
import Foundation

/// Writes the activity log on the helper's behalf, remembering which client
/// this process is talking to (one helper process serves one client).
///
/// Every method swallows its own failures. The log is a courtesy to the
/// archive's owner; an assistant's question must be answered whether or not it
/// could be written down.
final class ActivityRecorder: @unchecked Sendable {   // `client` is guarded by `lock`
    private let log: ActivityLog
    private let lock = NSLock()
    private var client: String?

    init(log: ActivityLog) {
        self.log = log
    }

    private func now() -> String { Timestamp(Date()).canonical }

    func connected(client name: String?) {
        lock.withLock { client = name }
        try? log.append(ActivityEntry(at: now(), client: name, event: ActivityEntry.connected))
    }

    /// `result` is the tool's data before it is wrapped as MCP content: an
    /// array of meetings for search and list, one meeting object for a read.
    func record(tool: String, arguments: JSONValue, result: JSONValue?, error: String?) {
        var entry = ActivityEntry(at: now(), client: lock.withLock { client }, event: tool, error: error)
        func argument(_ key: String) -> String? {
            guard let value = arguments[key], value.isTruthy else { return nil }
            return value.stringValue ?? value.serialized()
        }
        switch tool {
        case "search_meetings":
            entry.query = argument("query")
            entry.results = result?.arrayValue?.count
        case "list_meetings":
            entry.fromDate = argument("from_date")
            entry.toDate = argument("to_date")
            entry.attendee = argument("attendee")
            entry.results = result?.arrayValue?.count
        default:
            entry.meetingID = argument("id")
            entry.title = result?.text("title")
            // Code points, the unit the tool itself pages in.
            // `stringValue`, not `text(_:)`: the latter treats an empty string
            // as absent, and a page past the end of a transcript is a real
            // answer of zero characters (SPEC §8.1; the Python server says 0).
            entry.characters = result?["transcript"]?.stringValue.map { $0.unicodeScalars.count }
        }
        try? log.append(entry)
    }
}
