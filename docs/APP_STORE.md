# The Mac App Store version

The App Store build is the same app, sandboxed as every App Store app must be, and sold as a paid download. This page is what it took, what is left to do (mostly in your Apple account), and the text the listing and the reviewer need.

## How it differs from the direct download

The code is one codebase; the differences follow from Apple's sandbox, detected at run time (`AppEnvironment.sandboxed`):

| | Direct download | App Store |
|---|---|---|
| Where the archive is | `~/MeetingArchive/meetings.db`, shared with the free CLI; can be moved | In the app's App Group folder, the one place the app and the helper Claude starts can both reach. The CLI's archive is brought in once, from setup or Settings → Backups → Restore |
| Connecting Claude | One click edits Claude's settings and restarts Claude | One click, after macOS asks once for permission to Claude's settings folder (an Open panel opened at it: click Allow). Then the user quits and reopens Claude: a sandboxed app may not quit another |
| Backups | The cloud drive is found and offered | The Open panel opens at the cloud drives; the user picks the folder once, and the permission is kept |
| Sync when Claude asks | The app syncs; with the app closed, the helper syncs itself | The app syncs; with the app closed, the helper answers from the archive and tells the assistant if that is behind. The helper has no network permission and never reads the Keychain |
| Paying | 14-day trial, then a licence key | Paid download: no trial, no key, no Licence tab |
| Updates | None built in yet | The App Store |

Run on this Mac with a development signature (`make store-drill`, 2026-11-29): the sandboxed app synced 28 meetings from the stand-in Granola into the shared folder; the helper, in its own sandbox, read them, asked the app for a sync that then ran, and with the app quit answered without reaching Granola. The sandbox logged no refusals. Not yet run sandboxed: the setup window's Open panels for Claude and backups (they need a person to click Allow, and would touch the real Claude settings), and anything on macOS 14.

## What you do

Steps 1 to 4 are once. Steps 5 and 6 are every release.

**1. Two certificates.** At [developer.apple.com → Certificates](https://developer.apple.com/account/resources/certificates/list), choose **+** and create an **Apple Distribution** certificate, then do it again for **Mac Installer Distribution**. Each asks for a certificate signing request: make it in Keychain Access → Certificate Assistant → Request a Certificate from a Certificate Authority, saved to disk, as for the Developer ID certificate. Download each certificate and double-click it to install. Check with `security find-identity -v`: both should be listed (the installer one may be called "3rd Party Mac Developer Installer").

**2. The app's identifier.** At [Identifiers](https://developer.apple.com/account/resources/identifiers/list), choose **+** → App IDs → App, platform **macOS**, Bundle ID explicit: `com.kanetechgroup.MeetingArchive`, description "Meeting Archive". Under Capabilities tick **App Groups**. (The group the app uses, `5H57QN2QSF.com.kanetechgroup.MeetingArchive`, is prefixed with your team ID, which on macOS needs no separate registration.)

**3. The provisioning profile.** At [Profiles](https://developer.apple.com/account/resources/profiles/list), choose **+** → Distribution → **Mac App Store Connect**, type Mac, the App ID from step 2, the Apple Distribution certificate from step 1, name it "Meeting Archive App Store". Download it, then move it into the repository's build folder:

```bash
mv ~/Downloads/Meeting_Archive_App_Store.provisionprofile ~/workspace/meeting-archive-macos/build/MeetingArchive_AppStore.provisionprofile
```

**4. The App Store Connect record.** At [App Store Connect → Apps](https://appstoreconnect.apple.com/apps), **+** → New App: platform macOS, name "Meeting Archive", language English (U.S.), bundle ID `com.kanetechgroup.MeetingArchive`, SKU `meeting-archive-mac`. Then:
- **Agreements:** the Paid Apps agreement must be Active, with banking and tax filled in (Business → Agreements). Selling anything needs it.
- **Pricing:** $29 (or your choice), all countries.
- **App Privacy:** "Data Not Collected". The privacy policy URL is `https://github.com/Alexkane/meeting-archive-macos/blob/main/docs/PRIVACY.md`.
- **The listing:** the text below, and the five screenshots in `docs/app-store-screenshots/` (2880 × 1800).
- **Age rating:** answer No throughout (4+).

**5. Build and upload.** From a clean checkout of `main`:

```bash
ASC_KEY_ID=<your API key ID> ASC_ISSUER_ID=<your issuer ID> UPLOAD=1 make store
```

It refuses with a reason if a certificate, the profile, a clean checkout or passing tests is missing. It builds a universal sandboxed app, packages and signs it, has App Store Connect check it, and uploads it. Both IDs are on App Store Connect's Users and Access → Integrations page, beside the key notarization already uses; the script uses that key's file and never reads it.

**6. Submit.** When the build shows under the app's TestFlight tab (10–30 minutes), add it to the version, paste the review notes below into App Review Information, attach `docs/review/sample-jamie-export.csv` zipped (App Review takes no .csv), and submit for review.

### Done on 2026-11-29

Steps 1 to 4 were done in Alex's account on 2026-11-29:

- **Certificates:** an Apple Distribution certificate and a Mac Installer Distribution certificate, both expiring 2027-11-29. Their keys were made on this Mac and imported straight into the login keychain; the key files were deleted.
- **App ID and profile:** the App ID `com.kanetechgroup.MeetingArchive` with App Groups, and the profile "Meeting Archive App Store", expiring 2027-11-29.
- **App record "Meeting Archive"** (Apple ID 6840580082): version 1.0.0, the listing text and five screenshots below, category Productivity, age rating 4+, and content rights "accesses third-party content, with the rights" (the user's own Granola notes, through Granola's API).
- **Privacy:** "Data Not Collected", published, with the privacy policy URL.
- **Pricing and availability:** $29.99 in 174 countries or regions. China mainland is left out: a listing there now needs a security assessment and an AI-content filing.
- **Release:** manual, set on the version page.

The App Review contact details (name, phone, email) are left for Alex. App Store Connect won't save the review notes, the "no sign-in" choice or the manual-release setting until they are filled in.

## The listing

**Name:** Meeting Archive

**Subtitle (30):** Every meeting, a file you own

**Promotional text (170):** Keep every transcript from your note-taker in one file on your Mac: searchable in an instant, readable by your AI assistant, and yours if you ever switch tools.

**Keywords (100):** transcript,meeting notes,minutes,archive,backup,search,ai assistant,mcp,note taker,calls,offline

Other apps' names (Granola, Jamie, Claude) are kept out of the keywords: App Review rejects them there (guideline 2.3.7). The description may name them, because it says what the app works with.

**Category:** Productivity. **Support URL:** `https://github.com/Alexkane/meeting-archive-macos/issues`. **Copyright:** © 2026 Kane Technology Group.

**Description:**

> Your meeting notes live inside your note-taker, on its terms. Switch tools, change plans, or lose access, and your history goes with it. Meeting Archive keeps your own copy.
>
> ONE FILE, ON YOUR MAC
> Meeting Archive copies your notes, summaries and full transcripts from Granola into a single file on your Mac, and imports your history from Jamie's export. There is no account and no Meeting Archive server: your meetings are nowhere else unless you put them there.
>
> SEARCH EVERY WORD
> Press ⌥⌘M and search every title, summary, note and transcript at once, or type a colleague's email to see every meeting with them.
>
> YOUR AI ASSISTANT CAN READ IT
> Connect Claude in one click, and it can search your meetings and read what was said, whichever note-taker recorded them. It can only read: it can never change or delete a meeting. Every request it makes is listed in Settings, so you can see exactly what it looked at.
>
> A SECOND COPY, EVERY NIGHT
> Choose a folder, such as one your cloud drive syncs, and a checked copy of your archive is saved there every night, with older copies kept on a daily, weekly and monthly schedule.
>
> BUILT TO BE LEFT ON
> It lives in your menu bar, uses almost no memory or power, and says something only when something needs you.
>
> PRIVATE BY DESIGN
> Nothing is collected. Settings → Privacy lists everything that leaves your Mac, written from how your Mac is set up. The source code is public.
>
> Connecting Granola needs a Granola API key, available on Granola's Business and Enterprise plans.

## Notes for App Review

Paste into App Review Information → Notes, and attach `docs/review/sample-jamie-export.csv` as a .zip.

> Meeting Archive keeps the user's meeting transcripts in one file on their Mac and lets their AI assistant read them.
>
> HOW TO TRY IT WITHOUT A NOTE-TAKER ACCOUNT
> Granola, the live source, issues API keys only on paid business plans, so we attach a sample export from Jamie, the other supported source. In the setup window choose Begin, then on the Granola page "Import its export…" (or later: Settings → Sources → Import Jamie Export) and choose the attached file. Three sample meetings appear; press Option-Command-M to search them.
>
> THE HELPER TOOL
> Contents/Helpers/meeting-archive-mcp is a command-line tool that AI assistants (Claude's desktop app, Claude Code) start themselves, using the Model Context Protocol over standard input and output. Because the assistant starts it, not this app, it cannot inherit the app's sandbox, so it has its own: only the App Sandbox and the app's App Group, the folder where the archive is. It answers every request through a read-only database connection. It has no network permission and never reads the Keychain; when it needs new meetings it asks the running app, which is the only part that connects to Granola.
>
> CONNECTING CLAUDE
> Settings → Assistant → Connect Claude (Claude's free desktop app must be installed and opened once). The app asks for permission to Claude's settings folder with an Open panel; after the user clicks Allow it adds one entry for the helper to Claude's settings file, leaving everything else in it unchanged and keeping a copy of the original first. The user then quits and reopens Claude and can ask it, for example, "What did we decide in my last meeting?". Settings → Assistant lists every request Claude makes.
>
> USER-SELECTED FILES
> Folders and files outside the sandbox are opened only after the user picks them: the backup folder, Claude's settings folder, an export to import, a backup to restore. Security-scoped bookmarks keep the backup folder's permission so the nightly backup can run.
>
> NETWORK AND DATA
> The only server the app contacts is Granola's public API, with the user's own key, to download their meetings. Nothing is collected by us. The app's source is public at github.com/Alexkane/meeting-archive-macos.

## What could stop review

- **The helper.** A sandboxed tool with its own sandbox, started by another app, is unusual. Apple's documentation describes helper tools that inherit the app's sandbox; that can't work here, because Claude, not the app, starts the helper (a tool that inherits crashes when anything else launches it). If review objects, the fallback is the `.mcpb` file (`make mcpb`), which Claude installs itself.
- **Editing Claude's settings file.** It is done only with the user's explicit permission through an Open panel, which is the sandbox's own mechanism, but review may still ask why.
- **Reviewers without Granola.** The sample export is there so they can see the app work at all.
