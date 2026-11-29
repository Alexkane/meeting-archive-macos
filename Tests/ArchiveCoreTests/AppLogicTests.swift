import Foundation
import Testing
@testable import ArchiveCore

@Suite struct ClaudeConfigFile {
    private let helper = "/Applications/Meeting Archive.app/Contents/Helpers/meeting-archive-mcp"

    private func config(_ scratch: Scratch) -> ClaudeConfig {
        ClaudeConfig(configURL: scratch.file("Claude/claude_desktop_config.json"), helperPath: helper)
    }

    private func write(_ text: String, _ config: ClaudeConfig) throws {
        try FileManager.default.createDirectory(at: config.configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: config.configURL, atomically: true, encoding: .utf8)
    }

    @Test func connectsWhenThereIsNoFileYet() throws {
        let scratch = try Scratch()
        let config = config(scratch)
        #expect(config.status(claudeInstalled: false) == .notInstalled)
        #expect(config.status(claudeInstalled: true) == .notRegistered)
        try config.connect()
        #expect(config.status(claudeInstalled: true) == .registered)
        let written = try JSONValue.parse(try Data(contentsOf: config.configURL))
        #expect(written == ["mcpServers": ["meeting-archive": ["command": .string(helper), "args": ["--refresh", "granola"]]]])
        #expect(!FileManager.default.fileExists(atPath: config.backupURL.path))   // nothing existed to back up
    }

    @Test func preservesEverythingElseExactly() throws {
        let scratch = try Scratch()
        let config = config(scratch)
        let original = """
            {
              "globalShortcut": "Cmd+Shift+Space",
              "mcpServers": {
                "zeta": {"command": "/z", "args": ["--big", 10000000000000000000000, 1.50]},
                "alpha": {"command": "/a", "env": {"TOKEN": "s3cr3t"}}
              },
              "preferences": {"theme": "dark", "nested": [1, {"k": null}]}
            }
            """
        try write(original, config)
        try config.connect()

        let before = try JSONValue.parse(original), after = try JSONValue.parse(try Data(contentsOf: config.configURL))
        #expect(after["globalShortcut"] == before["globalShortcut"] && after["preferences"] == before["preferences"])
        #expect(after["mcpServers"]?["zeta"] == before["mcpServers"]?["zeta"])
        #expect(after["mcpServers"]?["alpha"] == before["mcpServers"]?["alpha"])
        // Order kept, ours appended; numbers not re-formatted.
        #expect(after.objectValue?.keys == ["globalShortcut", "mcpServers", "preferences"])
        #expect(after["mcpServers"]?.objectValue?.keys == ["zeta", "alpha", "meeting-archive"])
        let text = try String(contentsOf: config.configURL, encoding: .utf8)
        #expect(text.contains("10000000000000000000000") && text.contains("1.50"))

        // The backup is the file as it was before we ever touched it, and stays so.
        #expect(try String(contentsOf: config.backupURL, encoding: .utf8) == original)
        try config.connect()
        #expect(try String(contentsOf: config.backupURL, encoding: .utf8) == original)
    }

    @Test func neverTouchesAFileItCannotParse() throws {
        let scratch = try Scratch()
        let config = config(scratch)
        for broken in ["{ \"mcpServers\": { oops", "[1, 2, 3]", "{\"mcpServers\": []}"] {
            try write(broken, config)
            guard case .invalid = config.status(claudeInstalled: true) else {
                Issue.record("\(broken) should be reported invalid")
                continue
            }
            #expect(throws: ClaudeConfig.ConfigError.self) { try config.connect() }
            #expect(try String(contentsOf: config.configURL, encoding: .utf8) == broken)
            #expect(!FileManager.default.fileExists(atPath: config.backupURL.path))
        }
    }

    @Test func noticesAMovedAppAndRepairsThePath() throws {
        let scratch = try Scratch()
        let config = config(scratch)
        let old = "/Users/x/Downloads/Meeting Archive.app/Contents/Helpers/meeting-archive-mcp"
        try write(#"{"mcpServers": {"meeting-archive": {"command": "\#(old)", "args": ["--refresh", "granola"], "env": {"MEETING_ARCHIVE_DB": "/data/m.db"}}}}"#, config)
        #expect(config.status(claudeInstalled: true) == .pathOutOfDate(command: old))
        try config.connect()
        #expect(config.status(claudeInstalled: true) == .registered)
        let entry = try JSONValue.parse(try Data(contentsOf: config.configURL))["mcpServers"]?["meeting-archive"]
        #expect(entry?["env"] == ["MEETING_ARCHIVE_DB": "/data/m.db"])    // the user's own additions stay
    }

    @Test func recognisesTheCLIsEntry() throws {
        let scratch = try Scratch()
        let config = config(scratch)
        try write(#"{"mcpServers": {"meeting-archive": {"command": "/Users/x/.local/bin/meeting-archive", "args": ["mcp", "--refresh", "granola"]}}}"#, config)
        #expect(config.status(claudeInstalled: true) == .otherCommand(command: "/Users/x/.local/bin/meeting-archive"))
        try config.connect()
        let entry = try JSONValue.parse(try Data(contentsOf: config.configURL))["mcpServers"]?["meeting-archive"]
        #expect(entry == ["command": .string(helper), "args": ["--refresh", "granola"]])   // "mcp" is the CLI's arg, not ours
    }

    @Test func treatsAnEmptyFileAsEmptyConfig() throws {
        let scratch = try Scratch()
        let config = config(scratch)
        try write("  \n", config)
        #expect(config.status(claudeInstalled: true) == .notRegistered)
        try config.connect()
        #expect(config.status(claudeInstalled: true) == .registered)
    }
}

@Suite struct HealthAndNotifications {
    private func stats(_ source: String, lastOK: String?) -> SourceStats {
        SourceStats(source: source, meetings: 1, incomplete: 0, lastRun: lastOK, lastStatus: "ok", lastOK: lastOK)
    }

    @Test func staleMeansNoGoodRunInTwoDaysOrEver() {
        let now = Timestamp(iso: "2026-11-28T12:00:00Z")!.date
        #expect(Health.staleSources(stats: [stats("granola", lastOK: "2026-11-27T12:00:00+00:00")], watched: ["granola"], now: now) == [])
        #expect(Health.staleSources(stats: [stats("granola", lastOK: "2026-11-26T11:59:00+00:00")], watched: ["granola"], now: now) == ["granola"])
        #expect(Health.staleSources(stats: [stats("granola", lastOK: nil)], watched: ["granola"], now: now) == ["granola"])
        #expect(Health.staleSources(stats: [], watched: ["granola"], now: now) == ["granola"])     // never ran at all
        // An old one-off import is not a problem: only watched sources are judged.
        #expect(Health.staleSources(stats: [stats("jamie", lastOK: "2020-01-01T00:00:00+00:00")], watched: [], now: now) == [])
    }

    private let backup = Problem(kind: .backupFailed, message: "Backup failed.")
    private let stale = Problem(kind: .sourceStale, id: "sourceStale:granola", message: "Granola hasn't synced.")
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func aProblemIsAnnouncedExactlyOnce() {
        var notifier = ProblemNotifier()
        #expect(notifier.update(active: [backup], now: t0) == ["Backup failed."])
        for hour in 1...72 {    // it stays broken for three days
            #expect(notifier.update(active: [backup], now: t0.addingTimeInterval(Double(hour) * 3600)) == [])
        }
        #expect(notifier.update(active: [], now: t0.addingTimeInterval(80 * 3600)) == [ProblemNotifier.allClear])
        #expect(notifier.update(active: [], now: t0.addingTimeInterval(81 * 3600)) == [])   // success is never announced
        #expect(notifier.announced.isEmpty)
    }

    @Test func aStaleSourceIsRepeatedAtMostOnceADay() {
        var notifier = ProblemNotifier()
        var sent = 0
        for hour in 0..<72 { sent += notifier.update(active: [stale], now: t0.addingTimeInterval(Double(hour) * 3600)).count }
        #expect(sent == 3)
    }

    @Test func backToNormalWaitsUntilEverythingIsFixed() {
        var notifier = ProblemNotifier()
        #expect(notifier.update(active: [backup, stale], now: t0).count == 2)
        #expect(notifier.update(active: [stale], now: t0.addingTimeInterval(60)) == [])          // one of two fixed: say nothing
        #expect(notifier.update(active: [], now: t0.addingTimeInterval(120)) == [ProblemNotifier.allClear])
    }

    @Test func survivesARelaunchWithoutRepeating() {
        var first = ProblemNotifier()
        _ = first.update(active: [backup], now: t0)
        var relaunched = ProblemNotifier(announced: first.announced)   // what the app persists
        #expect(relaunched.update(active: [backup], now: t0.addingTimeInterval(30)) == [])
    }
}

@Suite struct Environment {
    @Test func testHomeRedirectsEverything() {
        let env = AppEnvironment(variables: ["MEETING_ARCHIVE_HOME": "/tmp/fake", "MEETING_ARCHIVE_GRANOLA_URL": "http://127.0.0.1:9"])
        #expect(env.usesTestHome)
        #expect(env.defaultArchiveURL.path == "/tmp/fake/MeetingArchive/meetings.db")
        #expect(env.claudeConfigURL.path == "/tmp/fake/Library/Application Support/Claude/claude_desktop_config.json")
        #expect(env.defaultsSuite != AppInfo.bundleID)
        #expect(env.granolaBaseURL == "http://127.0.0.1:9")
        #expect(Credentials.store(for: env) is FileCredentialStore)     // the real Keychain is left alone
    }

    @Test func theRealKeyCanNeverBeSentToAnotherServer() {
        // Without a test home the URL override is ignored, so an environment
        // variable alone can't redirect the Keychain key.
        let env = AppEnvironment(variables: ["MEETING_ARCHIVE_GRANOLA_URL": "http://evil.example"])
        #expect(!env.usesTestHome)
        #expect(env.granolaBaseURL == "https://public-api.granola.ai")
        #expect(env.defaultsSuite == "com.kanetechgroup.MeetingArchive")
        #expect(Credentials.store(for: env) is KeychainCredentialStore)
    }

    @Test func archiveLocationPrecedence() throws {
        let scratch = try Scratch()
        let env = AppEnvironment(variables: ["MEETING_ARCHIVE_DB": "/data/explicit.db"])
        #expect(env.archiveOverride?.path == "/data/explicit.db")
        #expect(AppEnvironment(variables: [:]).archiveOverride == nil)
        // A test home is a fence. A developer who exports MEETING_ARCHIVE_DB
        // for the CLI must not have `make tour` sync its stand-in meetings
        // into their real archive.
        let fenced = AppEnvironment(variables: ["MEETING_ARCHIVE_HOME": scratch.url.path, "MEETING_ARCHIVE_DB": "/data/explicit.db"])
        #expect(fenced.archiveOverride == nil)
        #expect(AppSettings(defaults: UserDefaults(suiteName: "ma-tests-\(UUID().uuidString)")!).archiveURL(fenced).path
                == scratch.url.appendingPathComponent("MeetingArchive/meetings.db").path)
    }

    @Test func environmentKeyWinsOverTheStore() throws {
        let scratch = try Scratch()
        let env = AppEnvironment(variables: ["MEETING_ARCHIVE_HOME": scratch.url.path])
        #expect(try Credentials.granolaKey(env) == nil && !Credentials.hasGranolaKey(env))
        try Credentials.store(for: env).setGranolaKey("  grn_stored\n")
        #expect(try Credentials.granolaKey(env) == "grn_stored")        // trimmed
        // SPEC §7's order: the variable first. (It answers before the
        // Keychain is consulted, so this never touches the real one.)
        let withEnv = AppEnvironment(variables: ["GRANOLA_API_KEY": "grn_env"])
        #expect(try Credentials.granolaKey(withEnv) == "grn_env" && Credentials.hasGranolaKey(withEnv))
        // But never in a test home, where a real key exported in the
        // developer's shell would be sent to the stand-in server.
        let fenced = AppEnvironment(variables: ["MEETING_ARCHIVE_HOME": scratch.url.path, "GRANOLA_API_KEY": "grn_real"])
        #expect(try Credentials.granolaKey(fenced) == "grn_stored")
        try Credentials.store(for: env).removeGranolaKey()
        #expect(try Credentials.granolaKey(fenced) == nil && !Credentials.hasGranolaKey(fenced))
        #expect(!Credentials.hasGranolaKey(env))
    }
}
