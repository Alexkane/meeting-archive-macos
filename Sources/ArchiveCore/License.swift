import CryptoKit
import Foundation

/// The free trial and paid licence.
///
/// Decisions recorded here because none of them is visible in the code:
///
/// * **What a lapsed trial takes away.** Only what keeps the archive growing:
///   syncing, sync-on-read and scheduled backups pause. Searching, reading,
///   exporting, restoring and Claude's access to what is already archived work
///   forever. The product's promise is "a file you own"; a paywall in front of
///   someone's own meeting history would break it.
/// * **Licences are verified offline.** A key is a small signed statement
///   (Ed25519); the app holds only the public key. There is no licence server,
///   so "the app talks only to the providers you connected" (MACOS_APP §7)
///   stays true, and a licence keeps working if the seller's site is down.
/// * **One seam for the store.** Everything else asks `Entitlement` what is
///   allowed. A Mac App Store build would compute the same value from
///   StoreKit instead of from a key, and nothing else would change.
public enum Licensing {
    /// Days of full use from first launch.
    public static let trialDays = 14

    /// Where to buy. Nil until a store exists: the app then says purchasing
    /// isn't open yet instead of sending people to a dead link.
    public static let purchaseURL: URL? = nil

    /// The public half of the key licences are signed with (raw Ed25519, base64).
    ///
    /// The production key, made with `swift run license-tool keygen` on
    /// 2026-11-29. Its private half is not in this repository and never was:
    /// whoever holds it can issue licences, and if it is lost no more can be
    /// issued without shipping a build with a new key here. (The key this
    /// replaced was a development one; scripts/release.sh still knows it by
    /// sight and refuses to release a build that carries it.)
    public static let publicKey = "bdNH6QIJUp0Leag5TqzpZ+a9baE7bXHxoU/uzmmVWVs="
}

/// What a licence key says, once its signature has checked out.
public struct License: Sendable, Equatable {
    public var email: String
    /// Date of issue, `YYYY-MM-DD`.
    public var issued: String
    public var id: String

    /// A key is `MA1.<payload>.<signature>`, both parts base64url without
    /// padding. The payload is a JSON object; the signature is Ed25519 over the
    /// payload's exact bytes.
    public static let prefix = "MA1"

    public enum Invalid: Error, LocalizedError, Equatable {
        case malformed
        case badSignature

        public var errorDescription: String? {
            switch self {
            case .malformed: return "That doesn't look like a Meeting Archive licence key."
            case .badSignature: return "That licence key isn't valid. Check that you pasted all of it."
            }
        }
    }

    /// Verify a key against a public key and read it.
    public static func verify(_ key: String, publicKey: String = Licensing.publicKey) throws -> License {
        // People paste keys out of emails: tolerate surrounding and embedded whitespace.
        let compact = key.components(separatedBy: .whitespacesAndNewlines).joined()
        let parts = compact.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == Substring(prefix),
              let payload = Data(base64URL: String(parts[1])),
              let signature = Data(base64URL: String(parts[2]))
        else { throw Invalid.malformed }
        guard let keyData = Data(base64Encoded: publicKey),
              let verifier = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              verifier.isValidSignature(signature, for: payload)
        else { throw Invalid.badSignature }
        guard let fields = try? JSONValue.parse(payload), let email = fields.text("email") else {
            throw Invalid.malformed
        }
        return License(email: email, issued: fields.text("issued") ?? "", id: fields.text("id") ?? "")
    }

    /// Sign a new key. Used by `license-tool`; the app never holds a private key.
    public static func issue(email: String, id: String = UUID().uuidString.lowercased(),
                             issued: String = String(Timestamp.now().canonical.prefix(10)),
                             privateKey: String) throws -> String {
        guard let keyData = Data(base64Encoded: privateKey),
              let signer = try? Curve25519.Signing.PrivateKey(rawRepresentation: keyData)
        else { throw Invalid.malformed }
        let payload = Data((["email": .string(email), "issued": .string(issued), "id": .string(id)] as JSONValue)
            .serialized().utf8)
        let signature = try signer.signature(for: payload)
        return "\(prefix).\(payload.base64URL).\(signature.base64URL)"
    }

    /// A fresh key pair as (private, public), base64.
    public static func generateKeyPair() -> (privateKey: String, publicKey: String) {
        let key = Curve25519.Signing.PrivateKey()
        return (key.rawRepresentation.base64EncodedString(), key.publicKey.rawRepresentation.base64EncodedString())
    }
}

extension Data {
    init?(base64URL text: String) {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        self.init(base64Encoded: s)
    }

    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// What the app may do right now. The single question the rest of the app asks.
public enum Entitlement: Sendable, Equatable {
    case licensed(License)
    /// Bought from the Mac App Store, which is a paid download: having the
    /// app at all means it was paid for, and Apple keeps the record. No key,
    /// no trial (the App Store has none for a paid app).
    case appStore
    case trial(daysLeft: Int)
    case expired

    /// Syncing, sync-on-read and scheduled backups. Reading is never gated.
    public var allowsSync: Bool { self != .expired }

    /// Work out the entitlement from what is stored.
    ///
    /// - `trialStarted`: first launch; nil means the trial starts now.
    /// - `lastSeen`: the latest time the app has ever observed. Setting the
    ///   clock back doesn't extend a trial, because time is taken to be at
    ///   least `lastSeen`.
    public static func evaluate(licenseKey: String?, trialStarted: Date?, lastSeen: Date? = nil, now: Date = Date(),
                                publicKey: String = Licensing.publicKey,
                                trialDays: Int = Licensing.trialDays) -> Entitlement {
        if let licenseKey, !licenseKey.isEmpty, let license = try? License.verify(licenseKey, publicKey: publicKey) {
            return .licensed(license)
        }
        guard let trialStarted else { return .trial(daysLeft: trialDays) }
        let effectiveNow = max(now, lastSeen ?? now)
        let remaining = Double(trialDays) * 86_400 - effectiveNow.timeIntervalSince(trialStarted)
        // Rounded up: with an hour left it is still "1 day left", never "0 days left".
        return remaining > 0 ? .trial(daysLeft: Int((remaining / 86_400).rounded(.up))) : .expired
    }
}

extension AppSettings {
    public enum LicenseKey {
        public static let licenseKey = "licenseKey"
        public static let trialStarted = "trialStarted"
        public static let lastSeen = "lastSeen"
    }

    public var licenseKey: String? {
        get { defaults.string(forKey: LicenseKey.licenseKey) }
        nonmutating set { defaults.set(newValue, forKey: LicenseKey.licenseKey) }
    }

    /// The entitlement as stored settings describe it. The MCP helper calls
    /// this too (it reads the same defaults), which is how sync-on-read pauses
    /// along with the app's own syncing.
    public func entitlement(now: Date = Date()) -> Entitlement {
        if isAppStoreBuild { return .appStore }
        return Entitlement.evaluate(licenseKey: licenseKey, trialStarted: date(LicenseKey.trialStarted),
                             lastSeen: date(LicenseKey.lastSeen), now: now)
    }
}

/// Keeps the trial's start date somewhere that outlives the app's preferences.
///
/// Deleting the app's preferences (or the app) would otherwise restart the
/// trial. The date is also kept in the Keychain, in an item the app itself
/// creates (so reading it never prompts), and the earlier of the two wins.
/// This stops casual resets, not a determined person; the licence signature is
/// the real protection, and that can't be forged.
public struct TrialAnchor: Sendable {
    public static let service = AppInfo.bundleID + ".trial"

    let environment: AppEnvironment

    public init(environment: AppEnvironment = .current) {
        self.environment = environment
    }

    private var testFile: URL { environment.home.appendingPathComponent("trial-started.txt") }
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service]
    }

    private func read() -> Date? {
        var text: String?
        if environment.usesTestHome {
            text = try? String(contentsOf: testFile, encoding: .utf8)
        } else {
            var q = query
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            q[kSecReturnData as String] = true
            var result: CFTypeRef?
            if SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data {
                text = String(decoding: data, as: UTF8.self)
            }
        }
        return text.flatMap { Timestamp(iso: $0.trimmingCharacters(in: .whitespacesAndNewlines))?.date }
    }

    private func write(_ date: Date) {
        let text = Timestamp(date).secondsForm
        if environment.usesTestHome {
            try? FileManager.default.createDirectory(at: environment.home, withIntermediateDirectories: true)
            try? text.write(to: testFile, atomically: true, encoding: .utf8)
        } else {
            var item = query
            item[kSecAttrAccount as String] = "trial"
            item[kSecValueData as String] = Data(text.utf8)
            SecItemAdd(item as CFDictionary, nil)   // never overwritten: the first date stands
        }
    }

    /// Call at launch: starts the trial if it hasn't started, reconciles the
    /// two copies of its start date, and advances `lastSeen`.
    public func touch(_ settings: AppSettings, now: Date = Date()) {
        let stored = settings.date(AppSettings.LicenseKey.trialStarted)
        let anchored = read()
        let started = [stored, anchored].compactMap { $0 }.min() ?? now
        if stored != started { settings.set(started, for: AppSettings.LicenseKey.trialStarted) }
        if anchored == nil { write(started) }
        let seen = settings.date(AppSettings.LicenseKey.lastSeen) ?? now
        settings.set(max(seen, now), for: AppSettings.LicenseKey.lastSeen)
    }
}
