import Foundation
import Testing
@testable import ArchiveCore

@Suite struct WhatAFailedSyncMeans {
    @Test func aKeyOrPlanProblemNeedsTheUserAndSaysSoPlainly() {
        for error: Error in [GranolaError.unauthorized, GranolaError.http(status: 403, path: "/v1/notes", body: "{}"),
                             GranolaError.http(status: 402, path: "/v1/notes", body: "{}"), LiveSourceError.noGranolaKey] {
            #expect(SyncFailure(error).needsUser, "\(error)")
        }
        #expect(SyncFailure(GranolaError.http(status: 403, path: "/v1/notes", body: "{}")).sentence
                == "Your Granola plan no longer includes API access. It needs Business or Enterprise.")
    }

    @Test func whatWillPassIsRetriedQuietly() {
        for error: Error in [GranolaError.http(status: 500, path: "/x", body: ""), GranolaError.retriesExhausted(path: "/x"),
                             URLError(.notConnectedToInternet), URLError(.timedOut), CancellationError()] {
            #expect(!SyncFailure(error).needsUser, "\(error)")
        }
        #expect(SyncFailure(URLError(.timedOut)).sentence == "Couldn't reach Granola. Check your internet connection.")
    }

    /// The first release showed "GET /v1/notes failed: HTTP 403 {…}" to people who don't write software.
    @Test func noSentenceCarriesTheRawError() {
        let raw: [Error] = [GranolaError.http(status: 418, path: "/v1/notes/not_x", body: #"{"error":"teapot"}"#),
                            GranolaError.malformed("note not_x has no start time"), GranolaError.unauthorized,
                            LiveSourceError.noGranolaKey, URLError(.badServerResponse)]
        for error in raw {
            let sentence = SyncFailure(error).sentence
            for jargon in ["HTTP", "GET", "/v1", "{", "401", "API key:", "GRANOLA_API_KEY", "URLError", "not_x"] {
                #expect(!sentence.contains(jargon), "\(sentence)")
            }
        }
    }
}

@Suite struct TimesFromAClockThatWasWrong {
    @Test func aTimeInTheFutureNeverHappened() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(Schedule.plausible(nil, now: now) == nil)
        #expect(Schedule.plausible(now.addingTimeInterval(-60), now: now) == now.addingTimeInterval(-60))
        #expect(Schedule.plausible(now.addingTimeInterval(120), now: now) != nil)      // ordinary clock drift
        #expect(Schedule.plausible(now.addingTimeInterval(90 * 86_400), now: now) == nil)
    }
}

@Suite struct TheStaleWarning {
    @Test func staysWhileARetryRunsSoNoFalseAllClear() {
        // Not during the first sync ever…
        #expect(!Health.showStale(connected: true, everAttempted: true, stale: true, syncing: true, alreadyShowing: false))
        // …but once showing, a retry in flight doesn't hide it.
        #expect(Health.showStale(connected: true, everAttempted: true, stale: true, syncing: true, alreadyShowing: true))
        #expect(Health.showStale(connected: true, everAttempted: true, stale: true, syncing: false, alreadyShowing: false))
        #expect(!Health.showStale(connected: false, everAttempted: true, stale: true, syncing: false, alreadyShowing: true))
        #expect(!Health.showStale(connected: true, everAttempted: false, stale: true, syncing: false, alreadyShowing: false))
        #expect(!Health.showStale(connected: true, everAttempted: true, stale: false, syncing: false, alreadyShowing: true))
    }

    /// The whole sequence: Granola down for days, an hourly retry that fails.
    /// The first release announced "Everything is working again." during
    /// every retry, then the failure again as new.
    @Test func anHourlyRetryThatFailsAnnouncesNothing() {
        var notifier = ProblemNotifier()
        let stale = Problem(kind: .sourceStale, id: "sourceStale:granola", message: "Granola hasn't synced since Monday.")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var showing = false
        var posted: [String] = []
        // idle, retry starts, retry still running, retry failed: for six hours.
        for hour in 0..<6 {
            for (minute, syncing) in [(0, false), (1, true), (2, true), (3, false)] {
                showing = Health.showStale(connected: true, everAttempted: true, stale: true, syncing: syncing,
                                           alreadyShowing: showing)
                posted += notifier.update(active: showing ? [stale] : [],
                                          now: start.addingTimeInterval(Double(hour) * 3600 + Double(minute) * 60))
            }
        }
        #expect(posted == [stale.message])
    }
}

@Suite struct TheLoginItem {
    @Test func switchedOffInSystemSettingsMeansDoNotKeepRunning() {
        #expect(KeepRunning.userSwitchedOffLoginItem(wanted: true, wasOn: true, isOn: false))
        #expect(!KeepRunning.userSwitchedOffLoginItem(wanted: true, wasOn: false, isOn: false))   // never registered: a real fault
        #expect(!KeepRunning.userSwitchedOffLoginItem(wanted: true, wasOn: true, isOn: true))
        #expect(!KeepRunning.userSwitchedOffLoginItem(wanted: false, wasOn: true, isOn: false))
    }
}

@Suite struct WritingClaudesConfig {
    private func mode(_ url: URL) throws -> Int {
        ((try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
    }

    /// Other servers' `env` blocks hold API keys. A config kept owner-only
    /// became readable by every account when this app added its entry.
    @Test func keepsTheFilesPermissions() throws {
        let scratch = try Scratch()
        let file = scratch.file("claude_desktop_config.json")
        try Data(#"{"mcpServers": {"other": {"command": "x", "env": {"KEY": "secret"}}}}"#.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try ClaudeConfig(configURL: file, helperPath: "/Applications/Meeting Archive.app/Contents/Helpers/meeting-archive-mcp").connect()
        #expect(try mode(file) == 0o600)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("\"secret\""))
        #expect(!scratch.names.contains { $0.hasSuffix(".tmp") })
        // A config that didn't exist is made owner-only.
        let fresh = scratch.file("new/claude_desktop_config.json")
        try ClaudeConfig(configURL: fresh, helperPath: "/h/meeting-archive-mcp").connect()
        #expect(try mode(fresh) == 0o600)
    }

    /// A config kept in a dotfiles folder and linked into place stays a link.
    @Test func writesThroughALink() throws {
        let scratch = try Scratch()
        let real = scratch.file("dotfiles/claude.json")
        try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: real)
        // A mode the default mask would not produce by itself, so this only
        // passes if the mode is really carried over.
        try FileManager.default.setAttributes([.posixPermissions: 0o664], ofItemAtPath: real.path)
        let link = scratch.file("claude_desktop_config.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        try ClaudeConfig(configURL: link, helperPath: "/h/meeting-archive-mcp").connect()
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == real.path)
        #expect(try String(contentsOf: real, encoding: .utf8).contains("meeting-archive-mcp"))
        #expect(try mode(real) == 0o664)
    }
}

@Suite struct PastingAKey {
    /// A key pasted over a selected, rejected one adds nothing to the field's
    /// length. Judged by length, it wasn't seen as a paste, and nothing happened.
    @Test func aPasteIsNewTextNotALongerField() {
        let rejected = "grn_AAAAAAAAAAAAAAAAAAAAAAAA", good = "grn_BBBBBBBBBBBBBBBBBBBBBBBB"
        #expect(KeyEntry.isPaste(old: "", new: good))
        #expect(KeyEntry.isPaste(old: rejected, new: good))                 // select all, paste
        #expect(KeyEntry.isPaste(old: rejected, new: rejected + good))      // pasted on the end
        #expect(!KeyEntry.isPaste(old: rejected, new: rejected + "x"))      // typing
        #expect(!KeyEntry.isPaste(old: rejected, new: String(rejected.dropLast())))
        #expect(!KeyEntry.isPaste(old: "grn_AAAABBBB", new: "grn_AAAAxBBBB"))   // one character put in the middle
        #expect(!KeyEntry.isPaste(old: good, new: ""))                      // cleared
        #expect(!KeyEntry.isPaste(old: good, new: good))
    }
}
