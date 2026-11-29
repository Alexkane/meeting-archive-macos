import Foundation

/// What an assistant other than Claude Desktop needs in order to use the
/// archive: the helper's path and its arguments, in the two forms people paste.
///
/// The app writes Claude Desktop's config itself (`ClaudeConfig`). Every other
/// MCP client has its own file or command, so for those the app hands over a
/// ready-made line instead of guessing at someone else's config format.
public enum AssistantSetup {
    public static let serverName = ClaudeConfig.serverName
    /// The same arguments `ClaudeConfig.connect()` writes.
    public static let arguments = ["--refresh", "granola"]

    /// Quote for a POSIX shell. The app is called "Meeting Archive", so the
    /// helper's path always has a space in it; unquoted, the pasted command
    /// would register a server called `/Applications/Meeting`.
    public static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// One line for a terminal: registers the helper with Claude Code for
    /// every project (`--scope user`), not just the folder it is run in.
    public static func claudeCodeCommand(helperPath: String) -> String {
        "claude mcp add --scope user \(serverName) -- \(shellQuoted(helperPath)) " + arguments.joined(separator: " ")
    }

    /// A message for the user to paste to their assistant, which then adds the
    /// tool itself. Written for the reader who will act on it (the assistant),
    /// but sent by someone who should never have to know what a config file
    /// is: they copy, paste, and the assistant does the rest. Claude Code can
    /// run the command it is given; any other agent gets the same facts in the
    /// form its own settings want.
    public static func agentMessage(helperPath: String) -> String {
        """
        Use this new tool: Meeting Archive. It lets you search and read my meeting notes and transcripts, \
        which are kept in a file on this Mac.

        Please add it to your tools as a local MCP server (stdio) named "\(serverName)":

        command: \(helperPath)
        arguments: \(arguments.joined(separator: " "))

        If you are Claude Code, run this and then tell me to start a new session:

        \(claudeCodeCommand(helperPath: helperPath))

        If your settings are a JSON file, this is the entry to add:

        \(configSnippet(helperPath: helperPath))

        Once it is added you will have three tools: search_meetings, list_meetings and get_meeting. \
        They only read; nothing in my archive can be changed through them.
        """
    }

    /// The `mcpServers` entry as JSON, for any client configured by file.
    public static func configSnippet(helperPath: String) -> String {
        let entry: JSONValue = ["command": .string(helperPath), "args": .array(arguments.map { .string($0) })]
        let root: JSONValue = ["mcpServers": .object(JSONObject([(serverName, entry)]))]
        return root.serialized(indent: 2)
    }
}

extension AssistantSetup {
    /// Whether a client's own name (MCP `clientInfo.name`) is Claude Code's.
    public static func isClaudeCode(_ client: String) -> Bool {
        let name = client.lowercased()
        return name.contains("claude") && name.contains("code")
    }

    /// Whether it is the Claude desktop app's ("claude-ai").
    public static func isClaudeDesktop(_ client: String) -> Bool {
        client.lowercased().contains("claude") && !isClaudeCode(client)
    }
}

/// Which cloud service, if any, keeps a copy of everything in a folder.
///
/// The app promises that meetings stay on this Mac. A backup folder inside a
/// synced drive is the one place the app itself puts a copy somewhere else, so
/// it has to be able to say so by name rather than leave it to be inferred.
public enum CloudService {
    public static func name(forPath path: String) -> String? {
        let components = (path as NSString).standardizingPath.split(separator: "/").map(String.init)
        // Where macOS mounts File Provider drives: "GoogleDrive-you@example.com".
        if let index = components.firstIndex(of: "CloudStorage"), index + 1 < components.count,
           index > 0, components[index - 1] == "Library" {
            let folder = components[index + 1]
            switch folder.split(separator: "-").first.map(String.init) ?? folder {
            case "GoogleDrive": return "Google Drive"
            case "OneDrive": return "OneDrive"
            case "Dropbox": return "Dropbox"
            case "Box": return "Box"
            case let other: return other
            }
        }
        // iCloud Drive's folder on disk: ~/Library/Mobile Documents/com~apple~CloudDocs.
        if components.contains("Mobile Documents") { return "iCloud Drive" }
        // The older clients' folders in the home directory.
        if components.contains("Dropbox") { return "Dropbox" }
        if components.contains("Google Drive") { return "Google Drive" }
        if components.contains(where: { $0.hasPrefix("OneDrive") }) { return "OneDrive" }
        return nil
    }
}

/// Telling a paste from typing in the API-key field.
public enum KeyEntry {
    /// True when the field gained a key's worth of text in one change. Nobody
    /// types an API key, so a paste is the user's whole answer and the app
    /// checks it at once instead of waiting for a click on Connect. Twelve
    /// characters is far more than a keystroke or an autocorrection adds and
    /// far less than any key.
    ///
    /// What counts is the text that is new, not how much longer the field
    /// got: a key pasted over a selected one of the same length adds nothing
    /// to the length and is still a paste.
    public static func isPaste(old: String, new: String) -> Bool {
        let before = Array(old.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars)
        let after = Array(new.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars)
        var prefix = 0
        while prefix < min(before.count, after.count), before[prefix] == after[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(before.count, after.count) - prefix,
              before[before.count - 1 - suffix] == after[after.count - 1 - suffix] { suffix += 1 }
        return after.count - prefix - suffix >= 12
    }
}
