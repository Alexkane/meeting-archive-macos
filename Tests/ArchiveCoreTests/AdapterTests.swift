import Foundation
import Testing
@testable import ArchiveCore

/// Stands in for Granola: serves canned responses by URL prefix and records every request.
final class FakeGranola: HTTPTransport, @unchecked Sendable {
    enum Reply {
        case json(String)
        case status(Int, headers: [String: String] = [:], body: String = "")
    }

    private let lock = NSLock()
    private var routes: [(prefix: String, replies: [Reply])]
    private(set) var calls: [String] = []
    private(set) var headers: [[String: String]] = []

    /// Routes are tried in order; a route with several replies serves them in
    /// turn and then repeats its last one.
    init(_ routes: [(String, [Reply])]) {
        self.routes = routes.map { ($0.0, $0.1) }
    }

    func get(_ url: URL, headers: [String: String]) async throws -> HTTPResponse {
        respond(url, headers)
    }

    private func respond(_ url: URL, _ headers: [String: String]) -> HTTPResponse {
        lock.withLock {
            calls.append(url.absoluteString)
            self.headers.append(headers)
            for n in routes.indices where url.absoluteString.hasPrefix("https://api.test" + routes[n].prefix) {
                let reply = routes[n].replies.count > 1 ? routes[n].replies.removeFirst() : routes[n].replies[0]
                switch reply {
                case .json(let body): return HTTPResponse(status: 200, body: Data(body.utf8))
                case .status(let code, let headers, let body):
                    return HTTPResponse(status: code, headers: headers, body: Data(body.utf8))
                }
            }
            Issue.record("unexpected request \(url.absoluteString)")
            return HTTPResponse(status: 404)
        }
    }

    func client() -> GranolaClient {
        GranolaClient(apiKey: "grn_test", baseURL: "https://api.test", minInterval: 0, transport: self, sleep: { _ in })
    }
}

@Suite struct JamieAdapter {
    @Test func parsesAttendeesInMixedFormats() {
        #expect(JamieCSVAdapter.parseAttendees("Pat Example <PAT@example.com>; sam@example.org; ;")
                == [Attendee(email: "pat@example.com", name: "Pat Example"), Attendee(email: "sam@example.org")])
        // "addr <addr>" is a form Jamie really emits; the repeated address is not a name.
        #expect(JamieCSVAdapter.parseAttendees("x@y.com <x@y.com>") == [Attendee(email: "x@y.com")])
        #expect(JamieCSVAdapter.parseAttendees("\"Quoted Name\" <q@y.com>") == [Attendee(email: "q@y.com", name: "Quoted Name")])
        #expect(JamieCSVAdapter.parseAttendees("no address here; <>; ") == [])
        #expect(JamieCSVAdapter.parseAttendees("") == [])
    }

    @Test func translatesRows() async throws {
        let meetings = try await Fixtures.jamie(incomplete: ["lock00000001"]).meetings(since: nil)
        #expect(meetings.count == 3)
        let byID = Dictionary(uniqueKeysWithValues: meetings.map { ($0.sourceID, $0) })
        let m = try #require(byID["abc123def456"])
        #expect(m.id == "jamie:abc123def456")
        #expect(m.tags == ["planning", "q2"])
        #expect(m.transcript.contains("budget needs another pass"))
        #expect(m.transcript.components(separatedBy: "\n").count == 2)       // a multi-line quoted field, intact
        #expect(m.raw["meeting_id"] == .string("abc123def456"))             // the original row is preserved
        #expect(m.raw.objectValue?.keys.first == "meeting_id")              // in the file's column order
        #expect(byID["lock00000001"]?.incomplete == true && !m.incomplete)
        #expect(byID["zzz999yyy888"]?.title == "Vendor call: \"Acme\"")     // doubled quotes unescaped
        #expect(byID["lock00000001"]?.endUTC == "2026-03-09T14:30:00.000Z")
    }

    @Test func rejectsACSVThatIsNotAJamieExport() async throws {
        let scratch = try Scratch()
        let bad = scratch.file("other.csv")
        try "a,b\n1,2\n".write(to: bad, atomically: true, encoding: .utf8)
        await #expect(throws: JamieError.notAJamieExport(file: "other.csv", missing: ["meeting_id", "start_time", "title", "transcript"])) {
            try await JamieCSVAdapter(export: JamieExport(url: bad)).meetings(since: nil)
        }
        try Data().write(to: bad)
        await #expect(throws: JamieError.self) { try await JamieCSVAdapter(export: JamieExport(url: bad)).meetings(since: nil) }
    }

    @Test func handlesBOMCRLFAndMissingOptionalColumns() async throws {
        let scratch = try Scratch()
        let file = scratch.file("jamie.csv")
        // BOM, Windows line endings, only the required columns, an empty title, a short row.
        let text = "\u{FEFF}meeting_id,title,start_time,transcript\r\nm1,,2026-01-02T03:04:05Z,\"line one\r\nline two\"\r\nm2,Short row,2026-01-03\r\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        let meetings = try await JamieCSVAdapter(export: JamieExport(url: file)).meetings(since: nil)
        #expect(meetings.map(\.sourceID) == ["m1", "m2"])
        #expect(meetings[0].title == "Untitled")
        #expect(meetings[0].transcript == "line one\r\nline two")           // stored as delivered
        #expect(meetings[0].endUTC == nil && meetings[0].attendees.isEmpty)
        #expect(meetings[1].transcript == "" && meetings[1].raw["transcript"] == .null)
    }

    @Test func csvFollowsPythonsCsvModule() {
        #expect(CSV.parse("a,b\n1,2\n") == [["a", "b"], ["1", "2"]])
        #expect(CSV.parse("a,b\r\n\r\n1,2") == [["a", "b"], ["1", "2"]])                  // blank line is not a record
        #expect(CSV.parse("\"x,y\",\"he said \"\"hi\"\"\"\n") == [["x,y", "he said \"hi\""]])
        #expect(CSV.parse("a,\n,b\n") == [["a", ""], ["", "b"]])                          // empty fields survive
        #expect(CSV.parse("\"\",x") == [["", "x"]])
        #expect(CSV.parse("ab\"c,d") == [["ab\"c", "d"]])                                 // a quote mid-field is literal
        #expect(CSV.parse("\"multi\nline\",z\rnext,row") == [["multi\nline", "z"], ["next", "row"]])
        #expect(CSV.parse("") == [])
    }
}

@Suite struct GranolaAdapter {
    private func note() throws -> JSONValue { try JSONValue.parse(try Data(contentsOf: Fixtures.granolaNote)) }
    private func noteText() throws -> String { try String(contentsOf: Fixtures.granolaNote, encoding: .utf8) }

    @Test func translatesANote() throws {
        let m = try GranolaAPIAdapter.toMeeting(try note())
        #expect(m.id == "granola:not_AAAAAAAAAAAAAA")
        #expect(m.startUTC == "2026-04-01T10:00:00Z" && m.endUTC == "2026-04-01T10:30:00Z")   // the calendar's times
        // Attendees and invitees merged by lowercased email, sorted, first name wins.
        #expect(m.attendees == [Attendee(email: "pat@example.com", name: "Pat Example"), Attendee(email: "sam@example.org")])
        #expect(m.summary.hasPrefix("## Decisions") && m.notes == "my notes")                 // markdown preferred
        #expect(m.tags == ["Design"] && m.url == "https://notes.granola.ai/d/x")
        #expect(m.shortSummary.isEmpty && m.tasks.isEmpty)
        #expect(m.transcript.components(separatedBy: "\n") == [
            "[00:00:00 - 00:00:02] Pat Example: Hi all",       // "me" resolves to the note's owner
            "[00:00:03 - 00:00:05] Sam: Looks good",
        ])
    }

    @Test func fallsBackWhenFieldsAreMissing() throws {
        let m = try GranolaAPIAdapter.toMeeting(try JSONValue.parse("""
            {"id": "not_B", "title": "", "created_at": "2026-05-01T09:05:00Z",
             "calendar_event": null, "summary_text": "plain summary", "private_notes_text": "plain notes",
             "attendees": [{"email": "A@x.com", "name": ""}, {"email": "a@x.com", "name": "Ann"}, {"name": "no email"}],
             "transcript": [{"speaker": {"source": "speaker"}, "text": " late ", "start_time": "2026-05-01T09:05:10Z",
                             "end_time": "2026-05-01T10:35:12.9Z"}]}
            """))
        #expect(m.title == "Untitled")
        #expect(m.startUTC == "2026-05-01T09:05:00Z")                 // created_at when there is no event
        #expect(m.endUTC == "2026-05-01T10:35:12.9Z")                 // the last utterance's end
        #expect(m.summary == "plain summary" && m.notes == "plain notes")
        #expect(m.attendees == [Attendee(email: "a@x.com", name: "Ann")])
        #expect(m.transcript == "[00:00:00 - 01:30:02] Them: late")   // truncated seconds, trimmed text
        #expect(m.url == nil && m.tags.isEmpty)
    }

    @Test func labelsSpeakersInSpecOrder() {
        func label(_ json: String, owner: String? = "Owner") -> String {
            GranolaAPIAdapter.speakerLabel(try! JSONValue.parse(json), ownerName: owner)
        }
        #expect(label(#"{"name": "Sam", "attribution": "me"}"#) == "Sam")
        #expect(label(#"{"attribution": "me", "diarization_label": "Speaker A"}"#) == "Owner")
        #expect(label(#"{"attribution": "me"}"#, owner: nil) == "Me")
        #expect(label(#"{"diarization_label": "Speaker B", "attribution": "them"}"#) == "Speaker B")
        #expect(label(#"{"attribution": "them"}"#) == "Them")
        #expect(label(#"{"source": "speaker"}"#) == "Them")
        #expect(label(#"{"source": "microphone"}"#) == "Me")
        #expect(label("{}") == "Me")
    }

    @Test func transcriptOffsetsRunPastADay() throws {
        let items = try JSONValue.parse("""
            [{"speaker": {"name": "A"}, "text": "start", "start_time": "2026-04-01T10:00:00Z", "end_time": "2026-04-01T10:00:01Z"},
             {"speaker": {"name": "A"}, "text": "end", "start_time": "2026-04-02T11:02:03Z", "end_time": "2026-04-02T11:02:04Z"},
             {"speaker": {"name": "A"}, "text": "early", "start_time": "2026-04-01T09:59:00Z", "end_time": "2026-04-01T09:59:30Z"}]
            """).arrayValue!
        #expect(try GranolaAPIAdapter.formatTranscript(items).components(separatedBy: "\n") == [
            "[00:00:00 - 00:00:01] A: start",
            "[25:02:03 - 25:02:04] A: end",        // hours are not wrapped at 24
            "[00:00:00 - 00:00:00] A: early",      // never negative
        ])
        #expect(try GranolaAPIAdapter.formatTranscript([]) == "")
    }

    @Test func paginatesAndNeverFetchesDeletedNotes() async throws {
        let fake = FakeGranola([
            ("/v1/notes?page_size=30&cursor=c2", [.json(#"{"notes": [{"id": "not_BBBBBBBBBBBBBB", "deleted_at": "x"}], "hasMore": false, "cursor": null}"#)]),
            ("/v1/notes?page_size=30", [.json(#"{"notes": [{"id": "not_AAAAAAAAAAAAAA", "deleted_at": null}], "hasMore": true, "cursor": "c2"}"#)]),
            ("/v1/notes/not_AAAAAAAAAAAAAA?include=transcript", [.json(try noteText())]),
        ])
        let meetings = try await GranolaAPIAdapter(client: fake.client()).meetings(since: nil)
        #expect(meetings.map(\.sourceID) == ["not_AAAAAAAAAAAAAA"])
        #expect(!fake.calls.contains { $0.contains("not_BBBBBBBBBBBBBB") })
        #expect(fake.calls.count == 3)
        #expect(fake.headers[0]["Authorization"] == "Bearer grn_test")
    }

    @Test func largeTranscriptFallsBackToPaging() async throws {
        // HTTP 413 on the inline transcript: fetch the note bare, then page it.
        var bare = try note().objectValue!
        let items = bare["transcript"]!.arrayValue!
        bare["transcript"] = .null
        let fake = FakeGranola([
            ("/v1/notes/not_AAAAAAAAAAAAAA?include=transcript", [.status(413, body: "{}")]),
            ("/v1/notes/not_AAAAAAAAAAAAAA/transcript?page_size=100&cursor=p2",
             [.json((["transcript": [items[1]], "hasMore": false, "cursor": nil] as JSONValue).serialized())]),
            ("/v1/notes/not_AAAAAAAAAAAAAA/transcript?page_size=100",
             [.json((["transcript": [items[0]], "hasMore": true, "cursor": "p2"] as JSONValue).serialized())]),
            ("/v1/notes/not_AAAAAAAAAAAAAA", [.json(JSONValue.object(bare).serialized())]),
        ])
        let fetched = try await fake.client().note(id: "not_AAAAAAAAAAAAAA")
        #expect(fetched["transcript"]?.arrayValue?.compactMap { $0["text"]?.stringValue } == ["Hi all", "Looks good"])
        // The long meeting ends up with its whole transcript, same as a short one.
        #expect(try GranolaAPIAdapter.toMeeting(fetched).transcript == GranolaAPIAdapter.toMeeting(try note()).transcript)
    }

    @Test func retriesOn429And5xxThenSucceeds() async throws {
        let fake = FakeGranola([("/v1/notes", [
            .status(429, headers: ["retry-after": "0"]), .status(503),
            .json(#"{"notes": [], "hasMore": false, "cursor": null}"#),
        ])])
        #expect(try await fake.client().listNotes().isEmpty)
        #expect(fake.calls.count == 3)
    }

    @Test func givesUpAfterSixAttempts() async throws {
        let fake = FakeGranola([("/v1/notes", [.status(500)])])
        await #expect(throws: GranolaError.retriesExhausted(path: "/v1/notes")) { try await fake.client().listNotes() }
        #expect(fake.calls.count == 6)
    }

    @Test func syncOnReadGivesUpQuickly() async throws {
        // An assistant is waiting on the answer: two tries, not six.
        let fake = FakeGranola([("/v1/notes", [.status(503)])])
        let impatient = GranolaClient(apiKey: "k", baseURL: "https://api.test", minInterval: 0, maxAttempts: 2,
                                      transport: fake, sleep: { _ in })
        await #expect(throws: GranolaError.retriesExhausted(path: "/v1/notes")) { try await impatient.listNotes() }
        #expect(fake.calls.count == 2)
    }

    @Test func aRejectedKeyIsNotRetried() async throws {
        let fake = FakeGranola([("/v1/notes", [.status(401)])])
        await #expect(throws: GranolaError.unauthorized) { try await fake.client().validate() }
        #expect(fake.calls == ["https://api.test/v1/notes?page_size=1"])
        let forbidden = FakeGranola([("/v1/notes", [.status(403, body: "plan")])])
        await #expect(throws: GranolaError.http(status: 403, path: "/v1/notes", body: "plan")) {
            try await forbidden.client().validate()
        }
    }

    @Test func updatedAfterIsSentAsUTCWithZ() async throws {
        let fake = FakeGranola([("/v1/notes?", [.json(#"{"notes": [], "hasMore": false, "cursor": null}"#)])])
        _ = try await fake.client().listNotes(updatedAfter: "2026-11-27T00:48:42-05:00")
        #expect(fake.calls == ["https://api.test/v1/notes?page_size=30&updated_after=2026-11-27T05%3A48%3A42Z"])
    }

    @Test func aFailingProviderIsLoggedAndTheArchiveKeepsWhatItHad() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        let page = #"{"notes": [{"id": "not_AAAAAAAAAAAAAA"}], "hasMore": false, "cursor": null}"#
        let good = FakeGranola([("/v1/notes?page_size=30", [.json(page)]),
                                ("/v1/notes/not_AAAAAAAAAAAAAA", [.json(try noteText())])])
        try await store.incrementalSync(GranolaAPIAdapter(client: good.client()))
        #expect(try await store.meetingCount() == 1)

        let down = FakeGranola([("/v1/notes", [.status(401)])])
        await #expect(throws: GranolaError.unauthorized) {
            try await store.incrementalSync(GranolaAPIAdapter(client: down.client()))
        }
        #expect(try await store.meetingCount() == 1)
        let stats = try await store.stats()[0]
        #expect(stats.lastStatus == "error" && stats.lastOK != nil)
        #expect(stats.lastDetail?.contains("granola api https://api.test") == true)
    }
}

@Suite struct SyncOnRead {
    final class Clock: @unchecked Sendable { var now: TimeInterval = 0 }

    actor Live {
        var notes: [String: String] = [:]
        var failing = false
        func set(_ id: String, _ title: String) { notes[id] = title }
        func fail(_ on: Bool) { failing = on }
    }

    struct LiveSource: MeetingSource {
        struct Unavailable: Error, LocalizedError { var errorDescription: String? { "provider unavailable" } }
        let name = "granola"
        let live: Live
        func meetings(since: String?) async throws -> [Meeting] {
            if await live.failing { throw Unavailable() }
            return await live.notes.map { id, title in
                Meeting(source: "granola", sourceID: id, title: title, startUTC: "2026-12-01T15:00:00Z",
                        raw: ["t": .string(title)], transcript: "we discussed \(title)")
            }
        }
    }

    @Test func refreshesThrottlesAndSurvivesFailure() async throws {
        let scratch = try Scratch()
        let url = scratch.file("m.db")
        let live = Live(), clock = Clock()
        let refresher = Refresher(archiveURL: { url }, sources: [{ LiveSource(live: live) }], minInterval: 300,
                                  clock: { clock.now })
        await live.set("not_1", "kickoff")
        #expect(await refresher.maybeRefresh() == ["granola: 1 new, 0 updated"])

        clock.now = 10
        await live.set("not_2", "too soon")
        #expect(await refresher.maybeRefresh() == [])                      // throttled: nothing fetched
        let reader = try ArchiveStore(url: url, mode: .readOnly)
        #expect(try await reader.meetingCount() == 1)

        clock.now = 400
        await live.fail(true)
        #expect(await refresher.maybeRefresh().first?.hasPrefix("refresh failed") == true)   // reported, not thrown
        #expect(try await reader.stats()[0].lastStatus == "error")        // and recorded for status
        #expect(try await reader.search("kickoff").count == 1)            // the archive still answers

        clock.now = 800
        await live.fail(false)
        #expect(await refresher.maybeRefresh() == ["granola: 1 new, 0 updated"])
        #expect(try await reader.meetingCount() == 2)
    }

    @Test func aMissingKeyNeverBreaksARead() async throws {
        let scratch = try Scratch()
        let url = scratch.file("m.db")
        let refresher = Refresher(archiveURL: { url }, sources: [{ throw LiveSourceError.noGranolaKey }], minInterval: 0)
        #expect(await refresher.maybeRefresh().first?.contains("no Granola API key") == true)
        // No key is not a failed sync: someone who only imported Jamie must not
        // get a "granola" source that looks broken.
        #expect(try await ArchiveStore(url: url, mode: .readOnly).stats().isEmpty)
    }
}
