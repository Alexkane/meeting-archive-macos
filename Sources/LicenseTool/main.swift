// license-tool: for the seller, not shipped in the app.
//
//   swift run license-tool keygen [PRIVATE_KEY_FILE]
//       Make a new signing key pair. The private key is written to the file
//       (default: license-private-key.txt, which is gitignored) and the public
//       key is printed, to paste into Licensing.publicKey in License.swift.
//
//   swift run license-tool issue EMAIL [PRIVATE_KEY_FILE]
//       Print a licence key for a customer.
//
//   swift run license-tool verify KEY
//       Check a key against the public key built into this checkout.
//
// The private key is the business: anyone who has it can mint licences. It is
// never printed, never committed, and the app only ever holds the public half.

import ArchiveCore
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("license-tool: \(message)\n".utf8))
    exit(1)
}

let arguments = Array(CommandLine.arguments.dropFirst())
let defaultKeyFile = "license-private-key.txt"

switch arguments.first {
case "keygen":
    let file = arguments.count > 1 ? arguments[1] : defaultKeyFile
    // Refuse to overwrite: replacing the private key silently invalidates
    // nothing today and every future licence tomorrow.
    guard !FileManager.default.fileExists(atPath: file) else { fail("\(file) already exists; move it away first") }
    let pair = License.generateKeyPair()
    guard FileManager.default.createFile(atPath: file, contents: Data((pair.privateKey + "\n").utf8),
                                         attributes: [.posixPermissions: 0o600])
    else { fail("couldn't write \(file)") }
    print("private key written to \(file) (keep it safe, never commit it)")
    print("public key: \(pair.publicKey)")
case "issue":
    guard arguments.count >= 2 else { fail("usage: license-tool issue EMAIL [PRIVATE_KEY_FILE]") }
    let file = arguments.count > 2 ? arguments[2] : defaultKeyFile
    guard let privateKey = try? String(contentsOfFile: file, encoding: .utf8) else { fail("can't read \(file)") }
    do {
        let key = try License.issue(email: arguments[1],
                                    privateKey: privateKey.trimmingCharacters(in: .whitespacesAndNewlines))
        // A key signed with a private key that doesn't match the app's public
        // key would be rejected by every customer's copy. Catch that here.
        guard (try? License.verify(key)) != nil else {
            fail("\(file) doesn't match Licensing.publicKey in this checkout; the key would not be accepted")
        }
        print(key)
    } catch {
        fail(errorText(error))
    }
case "verify":
    guard arguments.count == 2 else { fail("usage: license-tool verify KEY") }
    do {
        let license = try License.verify(arguments[1])
        print("valid: \(license.email), issued \(license.issued), id \(license.id)")
    } catch {
        fail(errorText(error))
    }
default:
    fail("usage: license-tool keygen|issue|verify …")
}
