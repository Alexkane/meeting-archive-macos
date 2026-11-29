// meeting-archive-mcp: the MCP helper inside Meeting Archive.app.
//
// Claude Desktop launches this (Contents/Helpers/meeting-archive-mcp) and talks
// to it over stdin/stdout; it never talks to a note-taking provider on Claude's
// behalf. With --refresh it is a sync-on-read proxy: before answering, it pulls
// recent changes from Granola into the archive, then answers from the archive.
//
//   meeting-archive-mcp [--db PATH] [--refresh granola] [--refresh-interval SECONDS]
//
// The archive is --db, else MEETING_ARCHIVE_DB, else the location chosen in the
// app, else ~/MeetingArchive/meetings.db. stdout carries only protocol messages;
// everything else goes to stderr (SPEC §8).

import ArchiveCore
import Foundation

func log(_ message: String) {
    FileHandle.standardError.write(Data("meeting-archive-mcp: \(message)\n".utf8))
}

func usage() -> Never {
    log("usage: meeting-archive-mcp [--db PATH] [--refresh granola] [--refresh-interval SECONDS]")
    exit(2)
}

let environment = AppEnvironment.current
var explicitArchive: URL?
var refreshNames: [String] = []
var refreshInterval: TimeInterval = 300   // the reference's default: at most one refresh per 5 minutes

var arguments = Array(CommandLine.arguments.dropFirst())
while !arguments.isEmpty {
    let flag = arguments.removeFirst()
    switch flag {
    case "--version":
        print("meeting-archive-mcp \(AppInfo.version)")
        exit(0)
    case "--db", "--refresh", "--refresh-interval":
        guard !arguments.isEmpty else { usage() }
        let value = arguments.removeFirst()
        if flag == "--db" {
            explicitArchive = URL(fileURLWithPath: (value as NSString).expandingTildeInPath)
        } else if flag == "--refresh" {
            guard LiveSources.names.contains(value) else {
                log("no live source named '\(value)' (refreshable: \(LiveSources.names.joined(separator: ", ")))")
                exit(2)
            }
            refreshNames.append(value)
        } else {
            guard let seconds = TimeInterval(value) else { usage() }
            refreshInterval = seconds
        }
    default:
        usage()
    }
}

let fixedArchive = explicitArchive
let archiveURL: @Sendable () -> URL = {
    fixedArchive ?? AppSettings(environment: environment).archiveURL(environment)
}

var refresher: Refresher?
if !refreshNames.isEmpty {
    // Make sure the archive exists before it is opened read-only, as the
    // reference does: a new user's first question to Claude then syncs into a
    // fresh archive instead of failing with "no archive".
    do {
        let url = archiveURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try ArchiveStore(url: url)
        let names = refreshNames
        // Not in the App Store build. There the helper is a separate sandboxed
        // program: it may not read the app's Keychain item, nor reach Granola
        // (it has no network permission). It asks the app to sync instead
        // (`viaApp` below) and, with the app closed, answers from the archive,
        // telling the assistant when that is behind (SPEC 8.2).
        if !environment.sandboxed { refresher = Refresher(
            archiveURL: archiveURL,
            sources: names.map { name in { try LiveSources.make(name, environment: environment, whileSomeoneWaits: true) } },
            minInterval: refreshInterval,
            log: { log($0) }) }
    } catch {
        // An archive from a newer version still opens read-only (SPEC §2.3), so
        // keep answering from it; just don't try to write.
        log("serving without refresh: \(errorText(error))")
    }
}

guard FileManager.default.fileExists(atPath: archiveURL().path) else {
    log("no archive at \(archiveURL().path)")
    exit(2)
}

// Claude closing the pipe must end the loop below, not kill the process
// mid-write with SIGPIPE.
signal(SIGPIPE, SIG_IGN)

// Only when the app chose the archive (no --db): that is how an assistant the
// app set up starts the helper. A run pointed at an explicit file is a script
// or a test and has no business writing into the app's own records.
let activity = fixedArchive != nil || !environment.activityLogEnabled
    ? nil : ActivityRecorder(log: ActivityLog(url: environment.activityLogURL))

// If the app has stopped without being asked to, bring it back (see
// KeepRunning). Only for a helper the app set up, like the activity log.
if fixedArchive == nil {
    KeepRunning.reopenAppIfNeeded(environment: environment, helperPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
}

let wantsRefresh = !refreshNames.isEmpty
let server = MCPServer(archiveURL: archiveURL, refresher: refresher,
                       // Only a helper the app set up has an app to ask. One
                       // pointed at an explicit file syncs itself, as the CLI does.
                       viaApp: fixedArchive == nil && wantsRefresh
                           ? AppRefresher.live(environment: environment, archiveURL: archiveURL,
                                               minInterval: refreshInterval)
                           : nil,
                       refreshEnabled: {
                           // Off when the user turned it off, and paused with the rest of
                           // syncing once a trial has lapsed. Answers still come from the
                           // archive either way: reading is never gated.
                           let settings = AppSettings(environment: environment)
                           return settings.syncOnRead && settings.entitlement().allowsSync
                       },
                       activity: activity)

while let line = readLine(strippingNewline: true) {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { continue }
    guard let reply = await server.handle(line: trimmed) else { continue }
    do {
        // Written unbuffered and whole: a reply sitting in a stdio buffer is a
        // reply Claude is still waiting for.
        try FileHandle.standardOutput.write(contentsOf: Data((reply + "\n").utf8))
    } catch {
        break
    }
}
