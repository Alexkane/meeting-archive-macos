import Foundation

/// Reads and repairs the `meeting-archive` entry in Claude Desktop's config
/// file (MACOS_APP §6.3). It lives in ArchiveCore, with no UI, so every rule
/// about someone else's file is unit-tested: never touch invalid JSON, keep
/// every other key and server, back the file up before the first change.
public struct ClaudeConfig: Sendable {
    public static let serverName = "meeting-archive"
    public static let helperName = "meeting-archive-mcp"

    public enum Status: Sendable, Equatable {
        /// The entry points at this app's helper.
        case registered
        /// The entry points at a helper somewhere else: the app was moved or replaced.
        case pathOutOfDate(command: String)
        /// The entry runs something else under our name: normally the CLI
        /// (`…/meeting-archive mcp`). Both serve the same archive.
        case otherCommand(command: String)
        case notRegistered
        /// The file exists but can't be used as is. It is left untouched.
        case invalid(reason: String)
        case notInstalled
    }

    public struct ConfigError: Error, LocalizedError, Equatable {
        public let reason: String
        public init(reason: String) { self.reason = reason }
        public var errorDescription: String? { reason }
    }

    public let configURL: URL
    /// Full path of this app's `Contents/Helpers/meeting-archive-mcp`.
    public let helperPath: String

    public init(configURL: URL, helperPath: String) {
        self.configURL = configURL
        self.helperPath = helperPath
    }

    public var backupURL: URL {
        URL(fileURLWithPath: configURL.path + ".meeting-archive-backup")
    }

    /// The config as an object: empty when the file is missing or blank,
    /// and an error when it isn't something we may safely rewrite.
    private func load() throws -> JSONObject {
        guard let data = try? Data(contentsOf: configURL) else { return JSONObject() }
        if String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return JSONObject()
        }
        let value: JSONValue
        do {
            value = try JSONValue.parse(data)
        } catch {
            throw ConfigError(reason: "Claude's settings file has a mistake in it, so Meeting Archive left it alone. Open Claude's Settings, then Developer, to fix or reset it. (\(errorText(error)))")
        }
        guard let object = value.objectValue else {
            throw ConfigError(reason: "Claude's settings file isn't in the form Claude writes, so Meeting Archive left it alone. Open Claude's Settings, then Developer, to fix or reset it.")
        }
        if let servers = object["mcpServers"], servers.objectValue == nil {
            throw ConfigError(reason: "The list of connections in Claude's settings file isn't in the form Claude writes, so Meeting Archive left it alone. Open Claude's Settings, then Developer, to fix or reset it.")
        }
        return object
    }

    public func status(claudeInstalled: Bool) -> Status {
        let object: JSONObject
        do {
            object = try load()
        } catch {
            return .invalid(reason: errorText(error))
        }
        guard let entry = object["mcpServers"]?[Self.serverName] else {
            return claudeInstalled ? .notRegistered : .notInstalled
        }
        let command = entry["command"]?.stringValue ?? ""
        if command == helperPath { return .registered }
        // Our helper's name at another path means this app used to live there.
        // Anything else under our name is the CLI's entry.
        return (command as NSString).lastPathComponent == Self.helperName
            ? .pathOutOfDate(command: command) : .otherCommand(command: command)
    }

    /// Point `mcpServers["meeting-archive"]` at this app's helper, leaving
    /// every other key and server exactly as it was.
    public func connect() throws {
        var object = try load()   // throws before anything is written if the file is unusable
        var servers = object["mcpServers"]?.objectValue ?? JSONObject()
        // Keys the user added to our entry (an "env" block, say) are kept; only
        // command and args are ours to set.
        var entry = servers[Self.serverName]?.objectValue ?? JSONObject()
        entry["command"] = .string(helperPath)
        // Always the same args. Whether a call really refreshes is the app's
        // "Fetch new meetings when Claude asks" setting, read by the helper at
        // call time, so toggling it never needs this file rewritten or Claude
        // restarted.
        entry["args"] = ["--refresh", "granola"]
        servers[Self.serverName] = .object(entry)
        object["mcpServers"] = .object(servers)

        let fm = FileManager.default
        // One backup, of the file as it was before we ever touched it. Not
        // refreshed on later writes: by then it would be a copy of our own edit.
        if fm.fileExists(atPath: configURL.path), !fm.fileExists(atPath: backupURL.path) {
            try fm.copyItem(at: configURL, to: backupURL)
        }
        try fm.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Two-space indent is how Claude writes it.
        try Self.replace(configURL, with: Data((JSONValue.object(object).serialized(indent: 2) + "\n").utf8))
    }

    /// Write `data` over `file` in one step, keeping what the user set up.
    ///
    /// Atomic (a temporary file renamed into place): Claude reading mid-write
    /// must see the old file or the new one, never half of either. But
    /// Foundation's own atomic write makes a NEW file with default
    /// permissions and renames it over the path, so:
    /// - a config kept owner-only because other servers' `env` blocks hold
    ///   API keys became readable by every account on the Mac;
    /// - a config that is a link into a dotfiles folder was replaced by a
    ///   plain file, and the two copies drifted apart from then on.
    /// Here the link's target is what gets replaced, with the mode it had.
    static func replace(_ file: URL, with data: Data) throws {
        let fm = FileManager.default
        let target = file.resolvingSymlinksInPath()
        let mode = (try? fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)?.uint16Value
        let temporary = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp")
        // Created with its final mode (or owner-only for a new file), never
        // briefly world-readable.
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(mode ?? 0o600))
        guard fd >= 0 else {
            throw ConfigError(reason: "Claude's config file couldn't be written: \(String(cString: strerror(errno)))")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            // open() applies the umask; this sets the mode exactly.
            if let mode { try fm.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: temporary.path) }
            guard rename(temporary.path, target.path) == 0 else {
                throw ConfigError(reason: "Claude's config file couldn't be replaced: \(String(cString: strerror(errno)))")
            }
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
    }
}
