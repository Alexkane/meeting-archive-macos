# Releasing Meeting Archive

`make release` builds the file that goes on the website: a disk image holding a universal (Apple silicon and Intel), Developer ID signed, notarized and stapled app. It refuses to run until the things below are in place, and says which one is missing.

Rehearse at any time with `DRY_RUN=1 make release`. That does everything Apple isn't needed for (universal build, ad-hoc signature, disk image) and ships nothing.

## Once, before the first release

### 1. A Developer ID certificate on this Mac

Check what is installed:

```sh
security find-identity -v -p codesigning
```

A line starting `Developer ID Application:` is what is needed. `Apple Development` and `Apple Distribution` are different certificates and cannot sign an app for download.

- **If you already made one and downloaded it:** double-click the `.cer` file (usually `developerID_application.cer`), then run the check again. It only becomes a usable identity if its private key is on this Mac, which is the case when the certificate request was made here.
- **If it doesn't appear, or was made on another Mac:** create a new one in Xcode, which makes the key and the certificate together: Xcode > Settings > Accounts > your team > Manage Certificates > + > Developer ID Application. This needs the Account Holder role on the developer account.

### 2. Credentials for notarization

```sh
xcrun notarytool store-credentials meeting-archive-notary --apple-id YOUR_APPLE_ID --team-id YOUR_TEAM_ID
```

It asks for an app-specific password, made at account.apple.com under Sign-In and Security. The password is saved in the Keychain under that profile name; the release script only ever names the profile.

### 3. A production licence key

The key in the source is a development key whose private half has sat in a working folder. Nothing sold may be signed against it.

```sh
swift run license-tool keygen
```

Paste the public key it prints into `Licensing.publicKey` in `Sources/ArchiveCore/License.swift` and commit. The private key lands in `license-private-key.txt`, which is gitignored: move a copy into a password manager. Whoever has it can issue licences, and if it is lost no more can be issued without shipping a new build.

To issue a licence to a customer:

```sh
swift run license-tool issue customer@example.com
```

### 4. Somewhere to buy it

Set `Licensing.purchaseURL` in the same file to the checkout page. While it is nil the app says purchasing isn't open yet.

### 5. A week of real use

Everything in the test suite runs against stand-ins. Before anyone pays, install a build and use it on real accounts, and tick off what has never run for real:

- Granola connects with a real key and a real meeting arrives in the archive.
- Connect Claude, then Restart Claude, and the page turns to "connected".
- The message for Claude Code, pasted into Claude Code, adds the tool.
- A backup lands in a real Drive, Dropbox or iCloud folder, and restores.
- After a restart of the Mac the app is back in the menu bar.
- Force-quit the app, start Claude, and the app comes back by itself.
- Quit from the menu, start Claude, and it stays closed.

## Each release

1. Set `AppInfo.version` in `Sources/ArchiveCore/AppEnvironment.swift` and commit.
2. `make release`. It runs the tests, builds, signs, notarizes (a few minutes, twice: the app, then the disk image) and prints the file's name, size and SHA-256.
3. Open the disk image on a different Mac, drag the app to Applications and open it. Gatekeeper should say nothing.
4. `gh release create v1.0.0 "build/Meeting Archive 1.0.0.dmg" --draft --title "Meeting Archive 1.0.0"`, then publish the draft.

## What the script checks before it will build

| It refuses when | Because |
|---|---|
| there are uncommitted changes | a release is built from a commit, so it can be built again |
| the development licence key is still in the source | its private half is not secret |
| there is no Developer ID Application certificate | other Macs would refuse the app |
| no notarization credentials are saved | same |
| the tests fail | |
| either binary is not universal, or the shipped Info.plist still allows plain HTTP | a release has no use for the test-only allowance |

## Not covered

- **Updates.** The app does not check for them; that is one of its privacy promises. A new version is announced and downloaded by hand.
- **A website, a privacy policy and a checkout.** A merchant of record (Paddle, Lemon Squeezy) handles sales tax; licences can be issued by hand at first.
- **The Mac App Store.** It requires the sandbox, which this app cannot run in as designed (it writes Claude's settings and backs up to a folder you pick).
