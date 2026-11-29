import Foundation
import Testing
@testable import ArchiveCore

@Suite struct Timestamps {
    @Test func canonicalForm() throws {
        #expect(try canonicalUTC("2026-11-27T07:59:42.000Z") == "2026-11-27T07:59:42.000Z")       // Jamie
        #expect(try canonicalUTC("2026-04-01T10:00:00Z") == "2026-04-01T10:00:00.000Z")            // Granola
        #expect(try canonicalUTC("2026-04-01T06:00:00.123456-04:00") == "2026-04-01T10:00:00.123Z")
        #expect(try canonicalUTC("2026-04-01") == "2026-04-01T00:00:00.000Z")                      // date only
        #expect(try canonicalUTC("2026-04-01T10:00:00") == "2026-04-01T10:00:00.000Z")             // no offset = UTC
        #expect(try canonicalUTC("2026-04-01 10:00") == "2026-04-01T10:00:00.000Z")
        #expect(try canonicalUTC("2026-04-01T10:00:00.5+05:30") == "2026-04-01T04:30:00.500Z")
        #expect(try canonicalUTC("2026-04-01T10:00:00.9999999Z") == "2026-04-01T10:00:00.999Z")    // truncated, not rounded
        #expect(try canonicalUTC("2026-04-01T10:00:00.1239Z") == "2026-04-01T10:00:00.123Z")       // (Python: microsecond // 1000)
        #expect(try canonicalUTC("2026-01-01T00:30:00+01:00") == "2025-12-31T23:30:00.000Z")       // crosses the year
        #expect(try canonicalUTC("1969-12-31T23:59:59Z") == "1969-12-31T23:59:59.000Z")            // before the epoch
        #expect(try canonicalUTC(nil) == nil)
        #expect(try canonicalUTC("") == nil)
    }

    @Test func canonicalIsFixedWidthSoStringOrderIsTimeOrder() throws {
        let inputs = ["2026-04-01T10:00:00Z", "2026-04-01T09:59:59.999+00:00", "2026-04-01T12:00:00+03:00", "2026-04-01"]
        let canonical = try inputs.map { try #require(try canonicalUTC($0)) }
        #expect(canonical.allSatisfy { $0.count == 24 })
        let byString = canonical.sorted()
        let byTime = canonical.sorted { Timestamp(iso: $0)! < Timestamp(iso: $1)! }
        #expect(byString == byTime)
    }

    @Test(arguments: ["yesterday", "2026-13-01", "2026-02-30", "2026-04-01T25:00:00Z", "2026-04-01T10:00:00Zjunk", "20260401"])
    func rejectsWhatIsNotATimestamp(text: String) {
        #expect(Timestamp(iso: text) == nil)
        #expect(throws: ArchiveError.badTimestamp(text)) { try canonicalUTC(text) }
    }

    @Test func granolaWantsUTCWithZ() {
        // Granola answers 400 "Invalid date" to "+00:00" offsets.
        #expect(Timestamp(iso: "2026-11-27T05:48:42+00:00")?.granolaForm == "2026-11-27T05:48:42Z")
        #expect(Timestamp(iso: "2026-11-27T00:48:42-05:00")?.granolaForm == "2026-11-27T05:48:42Z")
        #expect(Timestamp(iso: "2026-11-27T05:48:42.123Z")?.granolaForm == "2026-11-27T05:48:42Z")
    }

    @Test func runTimesUseSecondsAndAnOffset() {
        #expect(Timestamp(iso: "2026-11-28T06:55:59.700Z")?.secondsForm == "2026-11-28T06:55:59+00:00")
        let now = Timestamp.now().secondsForm
        #expect(now.count == 25 && now.hasSuffix("+00:00"))
    }

    @Test func isoWeeksMatchPythonsIsocalendar() {
        func week(_ day: String) -> [Int] {
            let w = Timestamp(iso: day)!.isoWeek
            return [w.year, w.week]
        }
        #expect(week("2026-01-01") == [2026, 1])
        #expect(week("2027-01-01") == [2026, 53])   // 2026 has 53 weeks
        #expect(week("2024-12-30") == [2025, 1])    // late December can be next year's week 1
        #expect(week("2021-01-03") == [2020, 53])   // and early January last year's
        #expect(week("2026-11-28") == [2026, 48])
    }

    @Test func snapshotStampsRoundTrip() {
        let t = Timestamp(iso: "2026-11-28T03:17:05Z")!
        #expect(t.snapshotStamp == "20261128-031705")
        #expect(Timestamp(snapshotStamp: "20261128-031705") == t)
        #expect(Timestamp(snapshotStamp: "20261341-031705") == nil)
        #expect(Timestamp(snapshotStamp: "2026112-0031705") == nil)
    }
}

@Suite struct RetentionRules {
    private let start = Timestamp(iso: "2026-01-01T03:00:00Z")!

    @Test func grandfatherFatherSon() {
        // A snapshot every day for 400 days, and two on the newest day.
        var snaps: [String: Timestamp] = [:]
        for i in 0..<400 { snaps["\(i)"] = start.adding(seconds: Int64(i) * 86_400) }
        snaps["extra"] = start.adding(seconds: 399 * 86_400 + 5 * 3600)
        let keep = Retention(daily: 7, weekly: 4, monthly: 12).keep(snaps)

        #expect(keep.contains("extra") && !keep.contains("399"))   // newest of a day wins
        #expect(keep.count <= 7 + 4 + 12)
        let oldest = keep.map { snaps[$0]! }.min()!
        #expect(oldest >= start.adding(seconds: Int64(399 - 366) * 86_400))   // reaches back about a year
        // The 7 most recent days are all there.
        for i in 393...398 { #expect(keep.contains("\(i)")) }
        // 12 distinct months are represented.
        #expect(Set(keep.map { "\(snaps[$0]!.civil.year)-\(snaps[$0]!.civil.month)" }).count == 12)
    }

    @Test func gapsDoNotUseUpSlots() {
        // A Mac that was off for weeks loses nothing: 3 snapshots far apart are all dailies.
        let sparse = ["a": start, "b": start.adding(seconds: 30 * 86_400), "c": start.adding(seconds: 90 * 86_400)]
        #expect(Retention(daily: 7, weekly: 0, monthly: 0).keep(sparse) == ["a", "b", "c"])
    }

    @Test func newestSurvivesEvenWithZeroRetention() {
        let snaps = ["old": start, "new": start.adding(seconds: 86_400)]
        #expect(Retention(daily: 0, weekly: 0, monthly: 0).keep(snaps) == ["new"])
        #expect(Retention().keep([String: Timestamp]()).isEmpty)
    }
}

@Suite struct JSONFormat {
    @Test func serializesLikePythonsJsonDumps() throws {
        // Expected strings are json.dumps(value, ensure_ascii=False[, sort_keys=True][, indent=1]).
        let value = try JSONValue.parse(#"{"b": [1, 2.50, true, null], "a": {"é": "q\"\\\n\t\u0001", "Z": {}}, "c": []}"#)
        #expect(value.serialized() == #"{"b": [1, 2.50, true, null], "a": {"é": "q\"\\\n\t\u0001", "Z": {}}, "c": []}"#)
        #expect(value.serialized(sortKeys: true) == #"{"a": {"Z": {}, "é": "q\"\\\n\t\u0001"}, "b": [1, 2.50, true, null], "c": []}"#)
        #expect((["a": [1, ["b": nil]], "c": []] as JSONValue).serialized(indent: 1)
                == "{\n \"a\": [\n  1,\n  {\n   \"b\": null\n  }\n ],\n \"c\": []\n}")
    }

    @Test func keepsOrderNumbersAndUnicode() throws {
        let text = #"{"z": 1.0, "a": 10000000000000000000000, "m": "🙂 café", "n": -0.0e+5}"#
        let value = try JSONValue.parse(text)
        #expect(value.objectValue?.keys == ["z", "a", "m", "n"])
        #expect(value["a"] == .number("10000000000000000000000"))   // no Double round trip
        #expect(value["m"]?.stringValue == "🙂 café")
        #expect(value.serialized() == #"{"z": 1.0, "a": 10000000000000000000000, "m": "🙂 café", "n": -0.0e+5}"#)
    }

    @Test(arguments: ["", "{", #"{"a" 1}"#, "[1,]", #"{"a": 1} x"#, "nul", #""unterminated"#, "01x"])
    func rejectsInvalidJSON(text: String) {
        #expect(throws: JSONParseError.self) { try JSONValue.parse(text) }
    }

    @Test func truthinessIsPythons() {
        let falsy: [JSONValue] = [nil, false, 0, "", [], .object(JSONObject()), .number("0.0")]
        let truthy: [JSONValue] = [true, 1, "x", [nil], ["a": nil], .number("-1")]
        #expect(falsy.allSatisfy { !$0.isTruthy })
        #expect(truthy.allSatisfy { $0.isTruthy })
    }
}

@Suite struct MarkdownFormat {
    private func record() -> MeetingRecord {
        MeetingRecord(id: "jamie:x", source: "jamie", sourceID: "x", title: "Vendor call: \"Acme\"",
                      startUTC: "2026-03-05T18:30:00.000Z", endUTC: "2026-03-05T18:50:00.000Z",
                      shortSummary: "Pricing discussed", summary: "## Summary\n\nQuoted.\n###### six stays",
                      notes: "", tasks: "", transcript: "[00:00:00 - 00:00:03] Pat: Hi", url: nil, incomplete: true,
                      attendees: [Attendee(email: "pat@example.com", name: "Pat"), Attendee(email: "sam@example.org")],
                      tags: ["q2"])
    }

    @Test func rendersFrontMatterAndSections() {
        let text = MarkdownExport.render(record(), timeZone: TimeZone(identifier: "America/New_York")!)
        #expect(text.hasPrefix("---\ntitle: \"Vendor call: \\\"Acme\\\"\"\nid: jamie:x\nsource: jamie\nstart: 2026-03-05T13:30:00-05:00\n"))
        #expect(text.contains("**When:** Thu Mar 5, 2026, 13:30 (20 min)  \n"))
        #expect(text.contains("**Attendees:** Pat, sam@example.org"))
        #expect(text.contains("  - \"Pat <pat@example.com>\"\n  - \"sam@example.org\"\n"))
        #expect(text.contains("incomplete: true"))
        #expect(text.contains("### Summary") && text.contains("\n###### six stays"))   // demoted one level, h6 left alone
        #expect(!text.contains("## Notes") && !text.contains("## Tasks"))             // empty sections omitted
    }

    @Test func fileNamesAreSafeEverywhere() {
        #expect(MarkdownExport.safeName("a/b\\c:d*e?f\"g<h>i|j") == "a b c d e f g h i j")
        #expect(MarkdownExport.safeName("  trailing dots... ") == "trailing dots")
        #expect(MarkdownExport.safeName("///") == "Untitled")
        #expect(MarkdownExport.safeName(String(repeating: "x", count: 200)).count == 80)
        #expect(MarkdownExport.fileName(for: record(), timeZone: TimeZone(identifier: "UTC")!)
                == "2026-03-05 1830 Vendor call Acme")
    }
}
