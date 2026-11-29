import Foundation
import Testing
@testable import ArchiveCore

@Suite struct Licences {
    private let pair = License.generateKeyPair()
    private let day: TimeInterval = 86_400
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func aSignedKeyVerifiesAndCarriesItsDetails() throws {
        let key = try License.issue(email: "pat@example.com", id: "abc", issued: "2026-11-28", privateKey: pair.privateKey)
        #expect(key.hasPrefix("MA1."))
        #expect(try License.verify(key, publicKey: pair.publicKey)
                == License(email: "pat@example.com", issued: "2026-11-28", id: "abc"))
        // Pasted from an email: wrapped lines and stray spaces.
        let half = key.index(key.startIndex, offsetBy: key.count / 2)
        let wrapped = "  " + key[..<half] + "\n   " + key[half...] + " \n"
        #expect(try License.verify(wrapped, publicKey: pair.publicKey).email == "pat@example.com")
    }

    @Test func aKeyCannotBeForgedOrEdited() throws {
        let key = try License.issue(email: "pat@example.com", privateKey: pair.privateKey)
        let parts = key.split(separator: ".").map(String.init)

        // Signed by someone else's key.
        let other = License.generateKeyPair()
        #expect(throws: License.Invalid.badSignature) { try License.verify(key, publicKey: other.publicKey) }

        // The payload swapped for another (a different email) under the old signature.
        let forgedPayload = Data(#"{"email": "mallory@example.com", "issued": "2026-11-28", "id": "x"}"#.utf8).base64URL
        #expect(throws: License.Invalid.badSignature) {
            try License.verify("MA1.\(forgedPayload).\(parts[2])", publicKey: pair.publicKey)
        }

        // One character of the signature changed.
        var signature = Array(parts[2])
        signature[10] = signature[10] == "A" ? "B" : "A"
        #expect(throws: License.Invalid.self) {
            try License.verify("MA1.\(parts[1]).\(String(signature))", publicKey: pair.publicKey)
        }
    }

    @Test(arguments: ["", "hello", "MA1.only-two", "MA2.a.b", "MA1.!!!.???", "MA1.."])
    func rejectsWhatIsNotAKey(text: String) {
        #expect(throws: License.Invalid.self) { try License.verify(text, publicKey: pair.publicKey) }
    }

    @Test func theBuiltInPublicKeyIsARealKey() {
        // A placeholder left in Licensing.publicKey would reject every customer.
        #expect(Data(base64Encoded: Licensing.publicKey)?.count == 32)
    }

    @Test func trialCountsDownThenExpires() {
        func at(_ days: Double) -> Entitlement {
            Entitlement.evaluate(licenseKey: nil, trialStarted: start, now: start.addingTimeInterval(days * day),
                                 publicKey: pair.publicKey, trialDays: 14)
        }
        #expect(at(0) == .trial(daysLeft: 14))
        #expect(at(0.5) == .trial(daysLeft: 14))
        #expect(at(13.01) == .trial(daysLeft: 1))      // an hour left is still "1 day left"
        #expect(at(13.99) == .trial(daysLeft: 1))
        #expect(at(14) == .expired)
        #expect(at(400) == .expired)
        #expect(at(3).allowsSync && !at(14).allowsSync)
        // Never launched: the trial hasn't started.
        #expect(Entitlement.evaluate(licenseKey: nil, trialStarted: nil, publicKey: pair.publicKey, trialDays: 14)
                == .trial(daysLeft: 14))
    }

    @Test func settingTheClockBackDoesNotExtendATrial() {
        let lastSeen = start.addingTimeInterval(20 * day)
        let rewound = Entitlement.evaluate(licenseKey: nil, trialStarted: start, lastSeen: lastSeen,
                                           now: start.addingTimeInterval(2 * day), publicKey: pair.publicKey)
        #expect(rewound == .expired)
    }

    @Test func aLicenceOutlastsTheTrialAndABadOneDoesNot() throws {
        let key = try License.issue(email: "pat@example.com", privateKey: pair.privateKey)
        let late = start.addingTimeInterval(500 * day)
        let licensed = Entitlement.evaluate(licenseKey: key, trialStarted: start, now: late, publicKey: pair.publicKey)
        guard case .licensed(let license) = licensed else {
            Issue.record("a valid key should license the app")
            return
        }
        #expect(license.email == "pat@example.com" && licensed.allowsSync)
        // A key that doesn't verify counts for nothing: it must not unlock, and
        // must not shorten a trial that is still running either.
        #expect(Entitlement.evaluate(licenseKey: "MA1.junk.junk", trialStarted: start, now: late, publicKey: pair.publicKey) == .expired)
        #expect(Entitlement.evaluate(licenseKey: "MA1.junk.junk", trialStarted: start, now: start, publicKey: pair.publicKey)
                == .trial(daysLeft: Licensing.trialDays))
    }

    @Test func deletingPreferencesDoesNotRestartTheTrial() throws {
        let scratch = try Scratch()
        let env = AppEnvironment(variables: ["MEETING_ARCHIVE_HOME": scratch.url.path])
        let suite = "ma-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let anchor = TrialAnchor(environment: env)

        anchor.touch(settings, now: start)
        #expect(settings.entitlement(now: start.addingTimeInterval(10 * day)) == .trial(daysLeft: 4))

        // The user wipes the app's preferences on day 20 and relaunches.
        defaults.removePersistentDomain(forName: suite)
        #expect(settings.date(AppSettings.LicenseKey.trialStarted) == nil)
        anchor.touch(settings, now: start.addingTimeInterval(20 * day))
        #expect(settings.date(AppSettings.LicenseKey.trialStarted) == start)   // restored from the anchor
        #expect(settings.entitlement(now: start.addingTimeInterval(20 * day)) == .expired)
    }
}
