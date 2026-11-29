import Foundation
import Testing
@testable import ArchiveCore

private func mode(_ url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
}

/// The app tells its user their meetings are private to them. These are the
/// parts of that promise that live in files rather than in words.
@Suite struct PrivateFiles {
    @Test func aNewArchiveIsReadableOnlyByItsOwner() throws {
        let scratch = try Scratch()
        _ = try scratch.store()
        #expect(try mode(scratch.file("meetings.db")) == 0o600)
    }

    /// Someone who shares an archive on purpose (the CLI allows it) must not
    /// find the app has quietly locked it again on the next launch.
    @Test func anExistingArchiveKeepsThePermissionsItHas() throws {
        let scratch = try Scratch()
        _ = try scratch.store()
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: scratch.file("meetings.db").path)
        _ = try scratch.store()
        _ = try ArchiveStore(url: scratch.file("meetings.db"), mode: .readOnly)
        #expect(try mode(scratch.file("meetings.db")) == 0o644)
    }

    @Test func aBackupIsReadableOnlyByItsOwner() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        try await store.sync(from: Fixtures.jamie())
        let backups = scratch.file("backups")
        for compress in [true, false] {
            let snapshot = try await store.backup(to: backups, compress: compress, createDestination: true,
                                                  now: Timestamp(epochSeconds: compress ? 1_800_000_000 : 1_800_100_000))
            #expect(try mode(snapshot) == 0o600, "compress: \(compress)")
        }
    }
}

@Suite struct Activity {
    private func entry(_ n: Int, event: String = "search_meetings") -> ActivityEntry {
        ActivityEntry(at: "2026-11-29T10:00:\(String(format: "%02d", n % 60)).000Z", client: "claude-ai", event: event,
                      query: "q\(n)", results: n)
    }

    @Test func entriesComeBackNewestFirstAndWhole() throws {
        let scratch = try Scratch()
        let log = ActivityLog(url: scratch.file("nested/folder/log.jsonl"))   // the folder is made on first write
        let read = ActivityEntry(at: "2026-11-29T10:01:00.000Z", client: "claude-code", event: "get_meeting",
                                 meetingID: "granola:1", title: "Budget “review”\nQ4", characters: 12_400)
        let failed = ActivityEntry(at: "2026-11-29T10:02:00.000Z", event: "get_meeting", meetingID: "nope",
                                   error: "no meeting with id 'nope'")
        for item in [entry(1), read, failed] { try log.append(item) }
        // Quotes and a newline in a title must not break the one-entry-per-line format.
        #expect(log.entries() == [failed, read, entry(1)])
        #expect(log.entries(limit: 1) == [failed])
        #expect(try mode(log.url) == 0o600)
    }

    @Test func aDamagedLineIsSkippedNotFatal() throws {
        let scratch = try Scratch()
        let log = ActivityLog(url: scratch.file("log.jsonl"))
        try log.append(entry(1))
        let handle = try FileHandle(forWritingTo: log.url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"at\": \"2026-11-29T10:00:00.0\n[1, 2]\n".utf8))   // cut short; not an entry
        try handle.close()
        try log.append(entry(2))
        #expect(log.entries() == [entry(2), entry(1)])
    }

    @Test func theOldestHalfIsDroppedWhenTheFileGrowsTooLarge() throws {
        let scratch = try Scratch()
        let log = ActivityLog(url: scratch.file("log.jsonl"), maxBytes: 2_000)
        for n in 0..<60 { try log.append(entry(n)) }
        let kept = log.entries()
        let size = try #require(try FileManager.default.attributesOfItem(atPath: log.url.path)[.size] as? NSNumber)
        #expect(size.intValue <= 2_200)             // one entry past the limit at most
        #expect(kept.count < 60 && kept.count >= 8) // trimmed, but not emptied
        #expect(kept.first == entry(59))            // the newest is there,
        #expect(!kept.contains(entry(0)))           // and it is the oldest that went
        #expect(kept.map(\.results) == kept.map(\.results).sorted(by: { ($0 ?? 0) > ($1 ?? 0) }))
        #expect(try mode(log.url) == 0o600)         // the rewrite keeps it private
    }

    @Test func clearingRemovesTheFile() throws {
        let scratch = try Scratch()
        let log = ActivityLog(url: scratch.file("log.jsonl"))
        try log.append(entry(1))
        log.clear()
        #expect(log.entries().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: log.url.path))
    }

    @Test func entriesReadAsPlainSentences() {
        let at = "2026-11-29T10:00:00.000Z"
        let search = ActivityEntry(at: at, client: "claude-ai", event: "search_meetings", query: "budget", results: 1)
        #expect(search.who == "Claude" && search.what == "Searched for “budget”" && search.outcome == "1 meeting")
        let list = ActivityEntry(at: at, client: "claude-code", event: "list_meetings", fromDate: "2026-11-01T00:00:00Z",
                                 attendee: "sam@example.org", results: 12)
        #expect(list.who == "Claude Code")
        #expect(list.what == "Listed meetings from 2026-11-01 with sam@example.org" && list.outcome == "12 meetings")
        #expect(ActivityEntry(at: at, event: "list_meetings", results: 0).what == "Listed recent meetings")
        let read = ActivityEntry(at: at, client: "Cursor", event: "get_meeting", title: "Roadmap", characters: 12_400)
        #expect(read.who == "Cursor" && read.what == "Read “Roadmap”")
        #expect(read.outcome == "\(12_400.formatted()) characters of transcript")
        let failed = ActivityEntry(at: at, event: "get_meeting", meetingID: "x", error: "no meeting")
        #expect(failed.who == "An assistant" && failed.what == "Read “x”" && failed.outcome == "Failed: no meeting")
        #expect(ActivityEntry(at: at, event: ActivityEntry.connected).what == "Connected")
        #expect(search.date == Timestamp(iso: at)?.date)
    }
}

@Suite struct AssistantSetupText {
    let helper = "/Applications/Meeting Archive.app/Contents/Helpers/meeting-archive-mcp"

    /// The app's name has a space in it. Unquoted, the pasted command would
    /// register a server whose program is "/Applications/Meeting".
    @Test func theClaudeCodeCommandSurvivesTheSpaceInTheAppsName() {
        #expect(AssistantSetup.claudeCodeCommand(helperPath: helper)
            == "claude mcp add --scope user meeting-archive -- '\(helper)' --refresh granola")
        #expect(AssistantSetup.shellQuoted("it's here") == "'it'\\''s here'")
    }

    /// The snippet handed to other apps must be the very entry the app writes
    /// for Claude Desktop, or the two would drift and one would stop refreshing.
    @Test func theSnippetMatchesWhatIsWrittenForClaudeDesktop() throws {
        let scratch = try Scratch()
        let config = ClaudeConfig(configURL: scratch.file("claude_desktop_config.json"), helperPath: helper)
        try config.connect()
        let written = try JSONValue.parse(try Data(contentsOf: config.configURL))
        let snippet = try JSONValue.parse(Data(AssistantSetup.configSnippet(helperPath: helper).utf8))
        #expect(snippet == written)
    }
}

extension AssistantSetupText {
    /// The message a user pastes to their assistant has to carry everything
    /// the assistant needs, because the user can't supply what is missing.
    @Test func theMessageForAnAssistantIsCompleteOnItsOwn() {
        let message = AssistantSetup.agentMessage(helperPath: helper)
        #expect(message.hasPrefix("Use this new tool: Meeting Archive."))
        #expect(message.contains("command: \(helper)\n"))
        #expect(message.contains("arguments: --refresh granola\n"))
        #expect(message.contains(AssistantSetup.claudeCodeCommand(helperPath: helper)))
        #expect(message.contains(AssistantSetup.configSnippet(helperPath: helper)))
        for tool in ["search_meetings", "list_meetings", "get_meeting"] { #expect(message.contains(tool)) }
        // Pasted into a chat box: no line may be so long that it is the whole
        // message, and none of the Swift line-continuations may have leaked.
        #expect(!message.contains("\\\n"))
    }
}

@Suite struct SmallJudgements {
    @Test func aBackupFolderInsideACloudDriveIsNamed() {
        let home = "/Users/pat"
        #expect(CloudService.name(forPath: "\(home)/Library/CloudStorage/GoogleDrive-pat@example.com/My Drive/Backups") == "Google Drive")
        #expect(CloudService.name(forPath: "\(home)/Library/CloudStorage/Dropbox/Backups") == "Dropbox")
        #expect(CloudService.name(forPath: "\(home)/Library/CloudStorage/OneDrive-Personal/x") == "OneDrive")
        #expect(CloudService.name(forPath: "\(home)/Library/Mobile Documents/com~apple~CloudDocs/Backups") == "iCloud Drive")
        #expect(CloudService.name(forPath: "\(home)/Dropbox/meeting-archive-backups") == "Dropbox")
        // A plain folder or an external drive is not anyone else's computer.
        #expect(CloudService.name(forPath: "\(home)/Backups") == nil)
        #expect(CloudService.name(forPath: "/Volumes/Passport/Meeting Archive Backups") == nil)
        // "CloudStorage" only counts where macOS mounts drives, not as any folder's name.
        #expect(CloudService.name(forPath: "\(home)/Documents/CloudStorage/notes") == nil)
    }

    @Test func aPasteIsToldFromTyping() {
        #expect(KeyEntry.isPaste(old: "", new: "grn_0123456789abcdef"))
        #expect(KeyEntry.isPaste(old: "", new: "  grn_0123456789abcdef\n"))     // copied with stray whitespace
        #expect(KeyEntry.isPaste(old: "grn_old_key_0001", new: "grn_new_and_longer_key_0002_abcdefgh"))
        #expect(!KeyEntry.isPaste(old: "grn_", new: "grn_a"))                    // a keystroke
        #expect(!KeyEntry.isPaste(old: "grn_0123456789abcdef", new: ""))         // clearing the field
        #expect(!KeyEntry.isPaste(old: "grn_0123456789abcdef", new: "grn_0123456789abcde"))
    }

    @Test func meetingsAreCountedIntoRollingWeeks() async throws {
        let scratch = try Scratch()
        let store = try scratch.store()
        let now = try #require(Timestamp(iso: "2026-11-29T12:00:00Z")?.date)
        // Two in the week ending now, one eight days back, one exactly on the
        // window's far edge (out), one long ago (out), one in the future (out).
        let starts = ["2026-11-29T09:00:00Z", "2026-11-23T08:00:00Z", "2026-11-21T10:00:00Z",
                      "2026-11-01T12:00:00Z", "2025-01-01T00:00:00Z", "2026-12-25T00:00:00Z"]
        let meetings = starts.enumerated().map { meeting("\($0.offset)", start: $0.element) }
        try await store.sync(source: "t", meetings: meetings)
        #expect(try await store.meetingsPerWeek(weeks: 4, now: now) == [0, 0, 1, 2])
        #expect(try await store.meetingsPerWeek(weeks: 0, now: now) == [])
    }
}
