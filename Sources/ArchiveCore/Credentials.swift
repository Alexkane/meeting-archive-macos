import Foundation
import Security

public struct KeychainError: Error, LocalizedError, Equatable {
    public let status: OSStatus
    public var errorDescription: String? {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)"
    }
}

/// Where the Granola key is kept. Secrets never go in the archive, a config
/// file or a log (SPEC §7).
public protocol CredentialStore: Sendable {
    /// Whether a key is stored, without reading it. Never prompts.
    func hasGranolaKey() -> Bool
    /// The key. May make macOS ask the user for access (see `KeychainCredentialStore`).
    func granolaKey() throws -> String?
    func setGranolaKey(_ key: String) throws
    func removeGranolaKey() throws
}

/// The login Keychain's generic-password item with service `granola-api-key`:
/// the same item the CLI reads (`security find-generic-password -s granola-api-key -w`),
/// so a key added by either works for both.
///
/// An item created by the `security` tool lists only that tool as trusted, so
/// the first read from the app makes macOS ask once whether to allow it. The
/// app uses `hasGranolaKey()` (attributes only, no prompt) to find that out and
/// explain the dialog before it appears (MACOS_APP §7).
public struct KeychainCredentialStore: CredentialStore {
    public static let service = "granola-api-key"

    public init() {}

    private var base: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service]
    }

    public func hasGranolaKey() -> Bool {
        var query = base
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnAttributes as String] = true
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    public func granolaKey() throws -> String? {
        var query = base
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
        // Trimmed, as the CLI trims `security`'s output: a key pasted with a
        // trailing newline must still authenticate.
        let key = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    public func setGranolaKey(_ key: String) throws {
        let data = Data(key.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        // Update in place when the item exists, so an item the CLI created
        // stays the one item both read, rather than gaining a twin.
        var status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = base
            // Same account the README's `security add-generic-password -a "$USER"` uses.
            item[kSecAttrAccount as String] = NSUserName()
            item[kSecAttrLabel as String] = Self.service
            item[kSecValueData as String] = data
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    public func removeGranolaKey() throws {
        let status = SecItemDelete(base as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

/// A key in a plain file. Used ONLY with `MEETING_ARCHIVE_HOME` (see
/// `AppEnvironment`), where the key is a made-up one for a stand-in server and
/// the point is to leave the real Keychain alone.
public struct FileCredentialStore: CredentialStore {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func hasGranolaKey() -> Bool { (try? granolaKey()) != nil }

    public func granolaKey() throws -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    public func setGranolaKey(_ key: String) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try key.write(to: url, atomically: true, encoding: .utf8)
    }

    public func removeGranolaKey() throws {
        try? FileManager.default.removeItem(at: url)
    }
}

public enum Credentials {
    public static func store(for environment: AppEnvironment = .current) -> any CredentialStore {
        environment.usesTestHome
            ? FileCredentialStore(url: environment.home.appendingPathComponent("granola-api-key.txt"))
            : KeychainCredentialStore()
    }

    /// The Granola key, in SPEC §7's order: the `GRANOLA_API_KEY` environment
    /// variable, then the stored item.
    ///
    /// The variable is ignored with a test home, whose key is a made-up one in
    /// a file: a real key exported in the developer's shell must never be sent
    /// to the stand-in server a drill points at.
    public static func granolaKey(_ environment: AppEnvironment = .current) throws -> String? {
        if let key = fromVariable(environment) { return key }
        return try store(for: environment).granolaKey()
    }

    public static func hasGranolaKey(_ environment: AppEnvironment = .current) -> Bool {
        if fromVariable(environment) != nil { return true }
        return store(for: environment).hasGranolaKey()
    }

    private static func fromVariable(_ environment: AppEnvironment) -> String? {
        guard !environment.usesTestHome, let key = environment.variables["GRANOLA_API_KEY"], !key.isEmpty
        else { return nil }
        return key
    }
}
