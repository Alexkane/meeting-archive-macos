import ArchiveCore
import Foundation

/// A tool failed in a way the assistant should see and can recover from.
/// Returned as a result with `isError: true`, never as a protocol error (SPEC §8).
struct ToolFailure: Error {
    let text: String
}

/// The MCP server (SPEC §8): JSON-RPC 2.0 over stdio, one message per line,
/// three read-only tools.
///
/// It mirrors the reference server (meeting_archive/mcp_server.py) reply for
/// reply: the same key order, the same Python-style JSON formatting inside
/// tool results, the same error texts. The conformance suite runs recorded
/// sessions against both and compares the output lines byte for byte.
struct MCPServer: Sendable {
    static let defaultProtocol = "2025-06-18"
    /// Characters of transcript per `get_meeting` call. A long meeting's
    /// transcript runs to hundreds of thousands of characters, more than an
    /// assistant should be handed in one tool result.
    static let transcriptPage = 40_000
    /// How long a tool call waits for sync-on-read before answering from the
    /// archive as it is. Long enough for the usual handful of new notes; short
    /// enough that the assistant never looks stuck.
    static let refreshWait: TimeInterval = 2.5

    /// Resolved on every call, not once: the user can move the archive in the
    /// app's settings while Claude keeps this process running.
    let archiveURL: @Sendable () -> URL
    let refresher: Refresher?
    /// Sync-on-read through the app, when it is running (see `AppRefresher`).
    /// Nil for a server with no app (`--db` runs), which only ever uses `refresher`.
    var viaApp: AppRefresher? = nil
    /// The app's "Fetch new meetings when Claude asks" setting, read per call.
    let refreshEnabled: @Sendable () -> Bool
    /// Where to note what the assistant asked for. Nil for a server with no
    /// app to report to (the conformance tests' `--db` runs).
    var activity: ActivityRecorder? = nil

    /// Handle one line; returns the reply line, or nil when none is due.
    func handle(line: String) async -> String? {
        let message: JSONValue
        do {
            message = try JSONValue.parse(line)
        } catch {
            return Self.error(id: .null, code: -32700, message: "parse error")
        }
        guard case .object = message else {
            // Valid JSON that isn't a request object. SPEC §8 doesn't cover it
            // and the reference server crashes on it; JSON-RPC's own answer is
            // "Invalid Request".
            return Self.error(id: .null, code: -32600, message: "invalid request")
        }
        // No id means a notification (notifications/initialized, say): no reply.
        guard let id = message["id"], !id.isNull else { return nil }
        let params = message["params"].flatMap { $0.objectValue == nil ? nil : $0 } ?? .object(JSONObject())

        let result: JSONValue
        switch message["method"]?.stringValue {
        case "initialize":
            activity?.connected(client: params["clientInfo"]?["name"]?.stringValue)
            result = [
                // Echo the client's version: the three tools use nothing that
                // differs between protocol revisions.
                "protocolVersion": params["protocolVersion"] ?? .string(Self.defaultProtocol),
                "capabilities": ["tools": .object(JSONObject())],
                "serverInfo": ["name": "meeting-archive", "version": .string(AppInfo.version)],
                "instructions": .string("Meetings from every note-taker the user has used, in one "
                    + "archive. Search here before concluding a meeting isn't recorded."),
            ]
        case "ping":
            result = .object(JSONObject())
        case "tools/list":
            result = ["tools": Tools.definitions]
        case "tools/call":
            result = await call(params)
        default:
            let method = message["method"].map(Self.pythonString) ?? "None"
            return Self.error(id: id, code: -32601, message: "method not found: \(method)")
        }
        return (["jsonrpc": "2.0", "id": id, "result": result] as JSONValue).serialized()
    }

    private static func error(id: JSONValue, code: Int, message: String) -> String {
        (["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(message)]] as JSONValue)
            .serialized()
    }

    private static func failure(_ text: String) -> JSONValue {
        ["isError": true, "content": [["type": "text", "text": .string(text)]]]
    }

    // MARK: - Tools

    private func call(_ params: JSONValue) async -> JSONValue {
        let name = params["name"]?.stringValue
        let arguments = params["arguments"].flatMap { $0.objectValue == nil ? nil : $0 } ?? .object(JSONObject())
        guard let name, Tools.names.contains(name) else {
            return Self.failure("unknown tool: \(params["name"].map(Self.pythonString) ?? "None")")
        }
        // Sync-on-read: pull recent changes into the archive, then answer from
        // the archive. Never fails the call; a provider that is down just
        // means the answer comes from what is already archived (SPEC §8).
        if refresher != nil || viaApp != nil, refreshEnabled() {
            // The app does the syncing when it is running: it can read its own
            // Keychain item without macOS asking anyone. The helper syncs
            // itself only when there is no app to ask.
            let outcome = await viaApp?.refresh(waitingAtMost: Self.refreshWait) ?? .appNotRunning
            if outcome == .appNotRunning { await refresher?.maybeRefresh(waitingAtMost: Self.refreshWait) }
        }
        do {
            // A fresh read-only connection per call. A long-lived one would keep
            // reading the old file after the app restores a backup or moves the
            // archive, because both swap the file under the same path.
            let store = try ArchiveStore(url: archiveURL(), mode: .readOnly)
            let data: JSONValue
            switch name {
            case "search_meetings": data = try await search(store, arguments)
            case "list_meetings": data = try await list(store, arguments)
            default: data = try await get(store, arguments)
            }
            activity?.record(tool: name, arguments: arguments, result: data, error: nil)
            // indent=1, as the reference formats tool results.
            var content: [JSONValue] = [["type": "text", "text": .string(data.serialized(indent: 1))]]
            // How current the archive is, as a block of its own so the result
            // keeps its shape (SPEC §8.2). Only where "is there a meeting?" is
            // the question: get_meeting returns a meeting that is there.
            if name != "get_meeting", let notes = try? await store.staleness(), !notes.isEmpty {
                content.append(["type": "text", "text": .string(notes.joined(separator: "\n"))])
            }
            return ["content": .array(content)]
        } catch let failure as ToolFailure {
            activity?.record(tool: name, arguments: arguments, result: nil, error: failure.text)
            return Self.failure(failure.text)
        } catch {
            activity?.record(tool: name, arguments: arguments, result: nil, error: errorText(error))
            return Self.failure(errorText(error))
        }
    }

    private func search(_ store: ArchiveStore, _ a: JSONValue) async throws -> JSONValue {
        let query = try Self.required(a, "query")
        // Clamped to the schema's 1–50. The reference passes the number straight
        // to SQL, where a negative LIMIT means "no limit": one bad argument
        // would return every meeting in the archive.
        let limit = min(max(try Self.integer(a["limit"], default: 10), 1), 50)
        let hits = try await store.search(Self.text(query), limit: limit)
        return .array(hits.map {
            ["id": .string($0.id), "source": .string($0.source), "title": .string($0.title),
             "start_utc": .string($0.startUTC), "excerpt": .string($0.excerpt)]
        })
    }

    private func list(_ store: ArchiveStore, _ a: JSONValue) async throws -> JSONValue {
        let limit = min(max(try Self.integer(a["limit"], default: 50), 1), 200)
        let rows = try await store.list(from: try Self.bound(a, "from_date", end: false),
                                        to: try Self.bound(a, "to_date", end: true),
                                        attendee: a["attendee"].flatMap(Self.optionalText), limit: limit)
        return .array(rows.map {
            ["id": .string($0.id), "source": .string($0.source), "title": .string($0.title),
             "start_utc": .string($0.startUTC), "short_summary": .string($0.shortSummary)]
        })
    }

    private func get(_ store: ArchiveStore, _ a: JSONValue) async throws -> JSONValue {
        let idValue = try Self.required(a, "id")
        let offset = try Self.integer(a["transcript_offset"], default: 0)
        // An error in both implementations (SPEC §8). Clamped to zero here and
        // sliced from the end in the reference, the same call returned the
        // first page from one server and the last 100 characters from the other.
        guard offset >= 0 else { throw ToolFailure(text: "transcript_offset must be 0 or more") }
        guard let m = try await store.meeting(id: Self.text(idValue)) else {
            throw ToolFailure(text: "no meeting with id \(Self.pythonRepr(idValue)); "
                              + "use search_meetings or list_meetings to find ids")
        }
        // Offsets count Unicode code points, as the reference's Python string
        // slicing does. Swift's default Character count would disagree on any
        // transcript with emoji or combining marks, and a client paging with
        // next_offset from one server could not continue on the other.
        let scalars = Array(m.transcript.unicodeScalars)
        let start = min(offset, scalars.count)
        let end = min(start + Self.transcriptPage, scalars.count)
        let page = String(String.UnicodeScalarView(scalars[start..<end]))

        var out = JSONObject()
        out["id"] = .string(m.id)
        out["source"] = .string(m.source)
        out["title"] = .string(m.title)
        out["start_utc"] = .string(m.startUTC)
        out["end_utc"] = .optional(m.endUTC)
        out["url"] = .optional(m.url)
        out["short_summary"] = .string(m.shortSummary)
        out["summary"] = .string(m.summary)
        out["notes"] = .string(m.notes)
        out["tasks"] = .string(m.tasks)
        out["attendees"] = .array(m.attendees.map { .string($0.display) })
        out["tags"] = .array(m.tags.map(JSONValue.string))
        if m.incomplete {
            out["note"] = "The provider withheld part of this meeting (e.g. plan limits); content may be shortened."
        }
        out["transcript"] = .string(page)
        out["transcript_total_chars"] = .int(scalars.count)
        out["next_offset"] = offset + (end - start) < scalars.count ? .int(offset + (end - start)) : .null
        return .object(out)
    }

    // MARK: - Arguments, read the way the reference's Python reads them

    /// A missing required argument fails with Python's `KeyError` text (`'query'`),
    /// which is what the reference returns.
    private static func required(_ arguments: JSONValue, _ key: String) throws -> JSONValue {
        guard let value = arguments[key] else { throw ToolFailure(text: "'\(key)'") }
        return value
    }

    private static func text(_ value: JSONValue) -> String {
        switch value {
        case .string(let s): return s
        case .number(let n): return n
        default: return value.serialized()
        }
    }

    /// A date-range argument, or the error the assistant is shown for one
    /// that is neither a date nor a timestamp (the reference's text).
    private static func bound(_ arguments: JSONValue, _ key: String, end: Bool) throws -> DateBound? {
        guard let value = arguments[key], value.isTruthy else { return nil }
        guard case .string(let text) = value, let bound = DateBound(text, end: end) else {
            throw ToolFailure(text: "\(key) must be a date like 2026-09-01 or an ISO-8601 timestamp, "
                              + "not \(pythonRepr(value))")
        }
        return bound
    }

    /// A filter argument: absent, null or empty all mean "no filter".
    private static func optionalText(_ value: JSONValue) -> String? {
        value.isTruthy ? text(value) : nil
    }

    /// Python's `int(value)`: numbers truncate, numeric strings parse.
    private static func integer(_ value: JSONValue?, default fallback: Int) throws -> Int {
        guard let value, !value.isNull else { return fallback }
        switch value {
        case .number(let token):
            if let n = Int(token) { return n }
            if let d = Double(token), d.isFinite, abs(d) < 1e15 { return Int(d) }
        case .bool(let b):
            return b ? 1 : 0
        case .string(let s):
            if let n = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) { return n }
        default:
            break
        }
        throw ToolFailure(text: "invalid literal for int() with base 10: \(pythonRepr(value))")
    }

    /// Python's `str(value)`, for texts the reference builds with f-strings.
    private static func pythonString(_ value: JSONValue) -> String {
        switch value {
        case .null: return "None"
        case .bool(let b): return b ? "True" : "False"
        case .string(let s): return s
        default: return value.serialized()
        }
    }

    /// Python's `repr(value)`: strings in single quotes, switched to double
    /// when the text holds a single quote and no double one.
    private static func pythonRepr(_ value: JSONValue) -> String {
        guard case .string(let s) = value else { return pythonString(value) }
        let quote: Unicode.Scalar = s.contains("'") && !s.contains("\"") ? "\"" : "'"
        var out = String(quote)
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case quote: out += "\\" + String(scalar)
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    out += String(format: "\\x%02x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + String(quote)
    }
}
