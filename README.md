# Meeting Archive for macOS

The native macOS version of [meeting-archive](https://github.com/Alexkane/meeting-archive): a menu-bar app that keeps every meeting in one SQLite file you own, serves it to Claude, and backs it up off the machine.

The source is public so that what the app says about privacy can be checked, not just believed: it is free software under the [GPL-3.0](LICENSE). See [Licence](#licence).

What it must be is defined in the reference repository, not here:

- `MACOS_APP.md` is the brief (what to build, how it should feel).
- `SPEC.md` is the contract (file format, sync, MCP, backups) shared with the Python CLI. The app and the CLI read and write the same `meetings.db`.

![Setup](docs/screenshots/1-setup-welcome.png)

## Backups

The archive itself always stays on the Mac: a live SQLite file in a synced folder gets uploaded mid-write, overwritten by another Mac's copy, or evicted to save space. The cloud gets checked copies instead (see CHANGELOG 1.1.0):

- **iCloud Drive by default.** Setup suggests iCloud Drive first. The App Store version uses its own iCloud Drive folder (iCloud Drive › Meeting Archive › Backups), which needs no permission dialog. Any other folder is one click away.
- **Never more than an hour behind.** After meetings are added or changed, `meetings-latest.db.gz` is refreshed within the hour; dated nightly copies are the history (7 daily, 4 weekly, 12 monthly).
- **A new Mac sets itself up.** If setup finds a backup and there is no archive yet, it offers to bring the newest one back, and keeps backing up to the same place. Run in a real window with a stand-in iCloud Drive: 28 meetings came back intact.

## Which Macs

- **macOS 14 Sonoma or later**, so the last three releases: 14, 15 Sequoia and 26 Tahoe.
- **Apple silicon and Intel**, in one download.
- **Checked on every change, not once.** Each push builds the app and runs all 171 tests on macOS 15 and on macOS 26, then builds the universal app as a release would and runs both its Apple silicon and its Intel half through a real session (`.github/workflows/ci.yml`).
- **Not yet run on macOS 14.** It is the version the app is built for, and nothing in the code needs a later one, but GitHub has retired its macOS 14 machines and nobody has opened the app on one. Until someone has, "runs on 14" is a claim, not a result.
- **Alongside the free command-line version.** The app and the [Python CLI](https://github.com/Alexkane/meeting-archive) read and write the same archive file at the same time. A test suite runs recorded sessions through both and requires their replies to match byte for byte, in a time zone far from UTC.

## Two ways to get it

- **Direct download**: a notarized disk image (`make release`, [docs/RELEASE.md](docs/RELEASE.md)), with a 14-day trial and a licence key.
- **Mac App Store**: the same code, sandboxed, as a paid download (`make store`). What the sandbox changes, what is left to do in the Apple account, and the listing and review text are in [docs/APP_STORE.md](docs/APP_STORE.md). Its privacy policy is [docs/PRIVACY.md](docs/PRIVACY.md).

## Design

The app is designed after Edward Tufte's books, and deliberately not like other AI apps: warm paper, black ink, serif text (New York, the system serif), notes in the margin, a word-sized sparkline, and one red used only where it means something (the current step, the newest point, a failure). There are no gradients, glows, shadowed cards or decorative icons. `Brand` and the comment above it in `Sources/MeetingArchive/Support.swift` are the whole system.

Things a Mac user already knows how to use are the system's own, untouched: text fields, toggles, the Settings form and its toolbar tabs, menus, the find bar. Only the app's own writing (setup and the reading window) carries the paper-and-ink look. Both follow light and dark mode.

Setup is one landscape page per step, laid out like a Tufte handout: the thing to do on the left, and beside it in the margin the answers a careful person wants first (where does my key go, what can Claude see, who holds the copy).

| | |
|---|---|
| ![Connect Granola](docs/screenshots/2-setup-granola.png) | ![Connect Claude](docs/screenshots/3-setup-claude.png) |
| ![Reading window](docs/screenshots/6-search-recent.png) | ![What assistants have asked](docs/screenshots/8-settings-assistant.png) |

**Who it is for:** non-technical professionals, people who use a note-taker and an AI assistant and never open Terminal. (The Python CLI already serves everyone else.) So the app's screens avoid the words MCP, SQLite, config and command line, one-click paths come first, and anything to paste is a message to give an assistant, never a command to run.

Two speed targets shape setup:

- **A note-taker in under 30 seconds.** The key field has the cursor when the step opens, a pasted key is checked at once with no button to press, and the page turns by itself once Granola accepts it. A rejected key is cleared, so pasting again just works. What the app cannot shorten is the trip into Granola to create the key.
- **An assistant in under 45 seconds.** For Claude's desktop app, one click writes its settings and restarts it (the button says "Connect and Restart Claude"). For Claude Code or any other assistant, one click copies a message ("Use this new tool: Meeting Archive…") that the user pastes to the assistant, which then adds the tool itself. Either way the page says "connected" only when that assistant has really opened a session with the helper, which it learns from the activity log below.
- **ChatGPT is listed as not possible yet.** Its developer mode connects only to tools hosted on the internet, and local tools reach it only as plugins OpenAI approves, so there is no route that keeps the meetings on the Mac.

`make mcpb` also packs the helper as `build/Meeting Archive.mcpb`, the file Claude's desktop app installs with a double-click. It follows the published format but has not been installed into a real Claude, so the app does not offer it yet.

## Left running

Claude starts the helper itself, so searching works whether or not the app is open. The app is what keeps new meetings and backups coming, and it is meant to be left on. `make measure` reports what that costs on a 3,000-meeting, 280 MB archive (figures from this Mac, 2026-11-29):

| | Memory | Processor |
|---|---|---|
| The app, idle in the menu bar | 16 MB | 0.04 s in two minutes |
| The helper, idle | about 3 MB | none: it sleeps until asked |
| The helper, 700 tool calls | 7 MB peak | 5.6 s in all, 8 ms a call |
| A nightly backup | 24 MB peak | 8.6 s, once a night (it now reads the compressed copy back and waits for the disk) |

Two things the first measurement found, both fixed:

- **A backup held the whole archive in memory** (288 MB for a 281 MB archive, every night). Two causes: file buffers that were never released during compression, and SQLite keeping up to 80 MB of the copy in memory before writing any of it. It now peaks near 23 MB whatever the archive's size, and a test fails if it ever grows with the archive again.
- **Sync-on-read could hold a question up for seconds** (7.4 s with 28 changed notes, because requests are spaced a quarter-second apart; 24 s once behind a Keychain prompt). A tool call now waits at most 2.5 s; after that it is answered from the archive and the refresh finishes behind it.
- **That Keychain prompt named a program nobody has heard of.** macOS lets only the program that saved a key read it unasked, and the helper Claude starts (`meeting-archive-mcp`) is not the app. So the helper no longer reads the key at all: it asks the running app to sync (`AppRefresher`, a notification on this Mac) and answers from the archive. Run with real processes in a throwaway home: the app synced on request and the helper answered in 2.7 s. Only when the app is closed does the helper sync by itself, and that is the one case where macOS may still ask.

What keeps it running without the user thinking about it:

- **Asked once, at the end of setup:** "Open Meeting Archive when I log in", ticked to start with in the direct download and unticked in the App Store version (whose rules require consent). The answer is the one switch, Settings → General → Keep Meeting Archive running: it opens at login, and if it stops without being asked to (a crash, a force-quit), the helper reopens it quietly the next time an assistant starts. It is never reopened after the user chose Quit, or with the switch off, or before setup.
- **Quit says what stops.** A menu-bar app has no window whose absence would show it, so quitting explains once that new meetings and backups pause while searching still works.
- **If macOS won't open it at login** (the login item is waiting for approval, or the app isn't in Applications), the menu shows it as a problem with the fix, instead of failing silently after the next restart.
- **Only one copy runs.** A second one quits at launch rather than sync and back up over the first.

## Privacy, and the record of what assistants ask

What the app says about privacy is written from what the code does:

- The only network client in the app is `GranolaClient`, and it only sends GET requests. There is no account, no analytics, no update check and no crash reporting, and licence keys are verified offline.
- A new archive, every backup, every working copy made along the way, the safety copy a restore makes and the activity log are created readable by their owner only (mode 600). An archive that already exists keeps the permissions it has. Claude's settings file keeps whatever permissions it had when the app adds its entry.
- Three things do put meeting text somewhere else, and the app says so in place instead of claiming otherwise: a backup folder inside a synced drive (setup and Settings name the service, e.g. "Google Drive syncs this folder, so Google Drive will hold a copy too", and the button reads "Back Up to Google Drive"); an archive kept in a synced folder (named the same way where the folder is chosen); and an assistant, which receives whatever it reads and sends it to its maker as part of the conversation. **Settings → Privacy** lists all of it for this Mac as it is set up, from Claude's settings and from the record of which assistants have actually asked.
- An assistant is told when the archive is behind (SPEC §8.2): a note beside its results says a note-taker hasn't synced since a date, or that the last check failed. Without it a stale archive answers "no meetings" as confidently as a current one.

The helper keeps a log of every interaction an assistant has with it: when, which client, what it searched, listed or read, and how much came back; never the content. It is JSON Lines at `~/Library/Application Support/Meeting Archive/assistant-activity.jsonl` (SPEC §8.1), the same file the Python CLI's server writes since 0.6.0, so **Settings → Assistant** shows what an assistant asked whichever of the two served it. A conformance test runs every recorded session through both servers and requires the two logs to match line for line. It is a file of its own and not a table in the archive, because the archive's schema is shared with the CLI and the helper opens the archive read-only. A helper run with an explicit `--db` (a script, or these tests) writes no log.

## Build, test, run

Needs Xcode 16 or later (Swift 6) and, for the conformance tests, a checkout of the reference repository beside this one (`../meeting-archive`, or set `MEETING_ARCHIVE_REFERENCE`) with Python 3.10+.

```sh
make test      # 171 tests: unit + conformance against the Python reference
make app       # build/Meeting Archive.app (ad-hoc signed)
make preview   # open the real app at first-run setup, in a throwaway home (preview-dark for dark mode)
make tour      # drive the real setup flow in a throwaway home; pictures in build/tour
make release   # the notarized disk image that gets published; see docs/RELEASE.md
```

`make app` produces a working app for this Mac. To run it for real, move it to `/Applications` and open it; setup takes it from there.

### Trying it without touching anything real

`MEETING_ARCHIVE_HOME` points the app and its helper at a stand-in home folder: archive, Claude config, cloud-drive scan, settings and credentials (kept in a file there, never the Keychain). With it set, `MEETING_ARCHIVE_GRANOLA_URL` may name a stand-in Granola (`scripts/fake-granola.py`; any key starting `grn_test`), `MEETING_ARCHIVE_DOCK=1` gives the app a Dock icon so screenshot and automation tools can see its windows, `MEETING_ARCHIVE_SHOW=search` opens the reading window at launch, and `MEETING_ARCHIVE_APPEARANCE=dark` shows dark mode without changing the Mac's. In a test home the app never opens, quits or restarts another app. `make preview` and `make tour` use these. This is also how to rehearse the failure drills in `MACOS_APP.md` §8.5.

## Layout

```
Sources/ArchiveCore      everything that touches the archive; no UI
  ArchiveStore.swift       the one gateway to the database (all SQL lives here and in Backup.swift)
  Adapters/                MeetingSource (Target) + Jamie and Granola adaptee/adapter pairs
  Backup.swift, Gzip.swift, Retention.swift     SPEC §9
  Sync.swift               sync-on-read (the Proxy)
  ClaudeConfig.swift       reads/repairs Claude Desktop's config
  AssistantSetup.swift     the line to paste for any other assistant; which cloud service syncs a folder
  ActivityLog.swift        what assistants asked the helper for (JSON Lines, not in the archive)
  Presence.swift           how the helper knows the app is running, and the rule for reopening it
  License.swift            trial + signed licence keys
Sources/MCPServer        meeting-archive-mcp → Contents/Helpers (SPEC §8)
Sources/MeetingArchive   the app: Syncer (the one observable), menu, setup, search, settings
Sources/LicenseTool      for the seller: make signing keys, issue licence keys
Tests/ArchiveCoreTests   unit tests
Tests/ConformanceTests   same inputs through Python and Swift; results must match
```

It is a SwiftPM package rather than an `.xcodeproj` (open `Package.swift` in Xcode); `scripts/build-app.sh` assembles and signs the bundle.

## Tests

- **Golden fixtures:** the reference's Jamie CSV and Granola note produce identical rows in both implementations, `raw_json` byte for byte, in a file with the identical schema.
- **Round trip:** Python writes → Swift reads, searches, backs up → Python reads the backup; and the reverse, ending with Swift restoring Python's snapshot.
- **MCP conformance:** five recorded JSON-RPC sessions (`Tests/ConformanceTests/Sessions`) run against both servers; every reply line must match byte for byte (bar the version number).
- **Unit tests** for timestamps, retention, the CSV reader, both adapters (413 fallback, retries, paging), backups (staging, integrity failure, pruning, restore), schema refusal, Claude's config, notifications, licences, file permissions, the activity log and the text handed to other assistants.
- **`make measure` is the only guard on memory.** The backup's memory fix shows only on an archive of tens of megabytes, so `make test` cannot see it regress; the measurement asserts it (under 64 MB of growth) and should be run before a release.
- **The helper's activity log** is checked on the real binary in a throwaway home: a session is written down, and a `--db` run writes nothing.

If the reference repository is missing the conformance tests **fail** rather than skip; `MEETING_ARCHIVE_SKIP_CONFORMANCE=1` skips them on purpose.

## Where the helper differs from the Python server, on purpose

Found while matching it reply for reply. Each is outside what SPEC.md defines:

| Input | Python server | This helper |
|---|---|---|
| `limit` outside 1–50 / 1–200 | passed to SQL (a negative limit returns everything) | clamped to the schema's range |
| A JSON line that isn't an object (`[1]`) | crashes | error `-32600` |
| `limit: null` | protocol error `-32603` | the default |
| Provider failing during sync-on-read | six tries, up to 63 s before answering | two tries, about a second |
| Sync-on-read taking a long time (many changed notes) | the tool call waits for all of it | waits 2.5 s, then answers from the archive while the sync finishes |
| Who syncs on read | the server itself | the app, when it is running (see [Left running](#left-running)) |

The helper may also reopen the app; that is not in the reference.

Several differences found in review were settled in SPEC.md instead, and both implementations now do the same thing, held there by the conformance sessions: date ranges are days where the user is, not UTC days; a date that isn't one, or a negative transcript offset, is an error and not an empty answer; one unreadable note is skipped rather than failing every later sync; a sync fetches before it opens its transaction; the schema is applied once, in one transaction; and an update never clears a meeting's "incomplete" flag.

## Restoring a backup

Settings → Backups → Restore from a Backup. What it guarantees, each of which the first version got wrong and a test now holds:

- **Only a real backup is accepted.** The file must be a sound Meeting Archive database; an empty database, another program's file or a cut-off download is refused and nothing changes. A backup with no meetings never replaces an archive that has some.
- **The current archive is kept**, beside the archive, as `meetings-before-restore-….db`. It is copied while the archive is locked against every other program, so nothing can land between the copy and the restore, and it is a plain copy, so it works on a damaged archive too (the commonest reason to restore).
- **Other programs carry on.** The content is replaced inside the same file. The first version swapped the file itself; Claude's helper and the CLI, which had the old one open, then went on writing to a file that no longer had a name, and what they archived was lost without an error.

## Free trial and licences

Not in `MACOS_APP.md`; added on request. The decisions are recorded at the top of `Sources/ArchiveCore/License.swift`:

- 14 days of full use (`Licensing.trialDays`).
- When the trial lapses, syncing, sync-on-read and scheduled backups pause. Searching, reading, exporting, restoring, manual backups and Claude's access to what is already archived never stop.
- A licence key is a signed statement (Ed25519) checked offline. No licence server, so the app still talks only to the providers the user connected.

To issue a licence:

```sh
swift run license-tool issue buyer@example.com
```

The key built in is the production key; its private half (`license-private-key.txt`, gitignored) exists only with the seller. `Licensing.purchaseURL` is nil, so the app says purchasing isn't open yet.

## Not done

- **A release of this code.** `make release` builds, signs, notarizes and packages a universal disk image, and on 2026-11-29 produced a notarized 1.0.0 that passes Gatekeeper. That build predates the review fixes described above, so it must be made again before anything is published. See [docs/RELEASE.md](docs/RELEASE.md).
- **A store.** There is nowhere to buy a licence yet (`Licensing.purchaseURL` is nil).
- **A week of real use.** Everything was run against stand-ins: a pretend Granola, a throwaway home, a scripted client in place of Claude. The app has not yet done its job on real accounts for real days.
- **macOS 14.** See [Which Macs](#which-macs).
- **Things only a real Mac session can show.** Each has its decision tested, and none has been run for real, because a test must not log the developer out, quit their Claude or register a login item:
  - Logging out, restarting and shutting down with the app open (it must not stop to ask about quitting).
  - "Connect and Restart Claude" against a real Claude. If Claude won't quit, the page now says so instead of waiting.
  - The login item, and the helper reopening the app after a crash.
  - A scheduled backup into a Google Drive, Dropbox or iCloud folder with the app in the background: macOS may ask for permission to that folder, or refuse it, and a menu-bar app's prompt is easy to miss.
  - A locked login keychain. Keychain calls are now made off the main thread so the menu can't freeze behind an "unlock" dialog, which has not been seen happening.
- **A key shared with the command-line version.** macOS lets only the program that saved a key read it unasked. A key the app saves can't be used by the CLI's unattended nightly job; a key the CLI saved works in the app after one "Always Allow". Both READMEs now say so; nothing makes it seamless.
- **A first sync that can pick up where it stopped.** A sync fetches every changed meeting, then writes them in one step (SPEC §5.1). A dropped connection is now retried rather than fatal, and one unreadable note is skipped, but a first sync of years of history that is interrupted for longer (the lid closed for an hour) still starts again, and it holds that history in memory while it runs. Not measured.
- **A shorter transcript replacing a longer one.** If a provider later serves less of a meeting than it did (a plan change), the update overwrites what was archived. Keeping the longer text is a change to the shared rules that hasn't been decided.
- **The trial clock.** It never runs backwards, which stops a trial being extended by setting the date back. The other side of that: a Mac whose clock was once far in the future has used its trial up.
- **Encrypted backups.** A backup is a plain gzip of the archive. In a synced folder that is readable by the sync service; the app says so, but does not yet offer to encrypt.
- **`MACOS_APP.md` is behind.** The brief in the reference repository still describes the earlier six-step setup and look.
- **Granola without an API key.** Keys need Granola's Business or Enterprise plan; anyone else cannot connect, and the app can only say so.

## Licence

Copyright (C) 2026 Alex Kane.

This program is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License, version 3, as published by the Free Software Foundation. It is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. The full text is in [LICENSE](LICENSE).

Two things follow from that, said plainly:

- **You may build it yourself and use it without paying.** The trial and licence key in the app apply to the signed builds that are sold, which is how the work is paid for. Nothing in the GPL obliges you to buy one.
- **If you distribute a version of it, you must publish your source under the same licence.**

The Python tool in [meeting-archive](https://github.com/Alexkane/meeting-archive) is separate and stays under the MIT licence.

