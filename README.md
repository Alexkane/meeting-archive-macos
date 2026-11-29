# Meeting Archive for macOS

The native macOS version of [meeting-archive](https://github.com/Alexkane/meeting-archive): a menu-bar app that keeps every meeting in one SQLite file you own, serves it to Claude, and backs it up off the machine.

The source is public so that what the app says about privacy can be checked, not just believed: it is free software under the [GPL-3.0](LICENSE). See [Licence](#licence).

What it must be is defined in the reference repository, not here:

- `MACOS_APP.md` is the brief (what to build, how it should feel).
- `SPEC.md` is the contract (file format, sync, MCP, backups) shared with the Python CLI. The app and the CLI read and write the same `meetings.db`.

![Setup](docs/screenshots/1-setup-welcome.png)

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

- **A note-taker in under 30 seconds.** The key field has the cursor when the step opens, and a pasted key is checked at once with no button to press. What the app cannot shorten is the trip into Granola to create the key.
- **An assistant in under 45 seconds.** For Claude's desktop app, one click writes its settings and one more restarts it. For Claude Code or any other assistant, one click copies a message ("Use this new tool: Meeting Archive…") that the user pastes to the assistant, which then adds the tool itself. Either way the page says "connected" only when that assistant has really opened a session with the helper, which it learns from the activity log below.
- **ChatGPT is listed as not possible yet.** Its developer mode connects only to tools hosted on the internet, and local tools reach it only as plugins OpenAI approves, so there is no route that keeps the meetings on the Mac.

`make mcpb` also packs the helper as `build/Meeting Archive.mcpb`, the file Claude's desktop app installs with a double-click. It follows the published format but has not been installed into a real Claude, so the app does not offer it yet.

## Left running

Claude starts the helper itself, so searching works whether or not the app is open. The app is what keeps new meetings and backups coming, and it is meant to be left on. `make measure` reports what that costs on a 3,000-meeting, 280 MB archive (figures from this Mac, 2026-11-29):

| | Memory | Processor |
|---|---|---|
| The app, idle in the menu bar | 16 MB | 0.03 s in two minutes |
| The helper, idle | about 3 MB | none: it sleeps until asked |
| The helper, 700 tool calls | 7 MB peak | 5.3 s in all, under 8 ms a call |
| A nightly backup | 23 MB peak | 5.8 s, once a night |

Two things the first measurement found, both fixed:

- **A backup held the whole archive in memory** (288 MB for a 281 MB archive, every night). Two causes: file buffers that were never released during compression, and SQLite keeping up to 80 MB of the copy in memory before writing any of it. It now peaks near 23 MB whatever the archive's size, and a test fails if it ever grows with the archive again.
- **Sync-on-read could hold a question up for seconds** (7.4 s with 28 changed notes, because requests are spaced a quarter-second apart; 24 s once behind a Keychain prompt). A tool call now waits at most 2.5 s; after that it is answered from the archive and the refresh finishes behind it.

What keeps it running without the user thinking about it:

- **One switch**, Settings → General → Keep Meeting Archive running: it opens at login, and if it stops without being asked to (a crash, a force-quit), the helper reopens it quietly the next time an assistant starts. It is never reopened after the user chose Quit, or with the switch off, or before setup.
- **Quit says what stops.** A menu-bar app has no window whose absence would show it, so quitting explains once that new meetings and backups pause while searching still works.
- **If macOS won't open it at login** (the login item is waiting for approval, or the app isn't in Applications), the menu shows it as a problem with the fix, instead of failing silently after the next restart.
- **Only one copy runs.** A second one quits at launch rather than sync and back up over the first.

## Privacy, and the record of what assistants ask

What the app says about privacy is written from what the code does:

- The only network client in the app is `GranolaClient`, and it only sends GET requests. There is no account, no analytics, no update check and no crash reporting, and licence keys are verified offline.
- A new archive, every backup and the activity log are created readable by their owner only (mode 600). An archive that already exists keeps the permissions it has.
- Two things do put meeting text somewhere else, and the app says so in place instead of claiming otherwise: a backup folder inside a synced drive (setup and Settings name the service, e.g. "Google Drive syncs this folder, so Google Drive will hold a copy too"), and an assistant, which receives whatever it reads. **Settings → Privacy** lists all of it for this Mac as it is set up.

The helper keeps a log of every interaction an assistant has with it: when, which client, what it searched, listed or read, and how much came back; never the content. It is JSON Lines at `~/Library/Application Support/Meeting Archive/assistant-activity.jsonl` (SPEC §8.1), the same file the Python CLI's server writes since 0.6.0, so **Settings → Assistant** shows what an assistant asked whichever of the two served it. A conformance test runs every recorded session through both servers and requires the two logs to match line for line. It is a file of its own and not a table in the archive, because the archive's schema is shared with the CLI and the helper opens the archive read-only. A helper run with an explicit `--db` (a script, or these tests) writes no log.

## Build, test, run

Needs Xcode 16 or later (Swift 6) and, for the conformance tests, a checkout of the reference repository beside this one (`../meeting-archive`, or set `MEETING_ARCHIVE_REFERENCE`) with Python 3.10+.

```sh
make test      # 119 tests: unit + conformance against the Python reference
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

Found while matching it reply for reply. Each is outside what SPEC.md defines, and is worth settling in SPEC.md:

| Input | Python server | This helper |
|---|---|---|
| `limit` outside 1–50 / 1–200 | passed to SQL (a negative limit returns everything) | clamped to the schema's range |
| A JSON line that isn't an object (`[1]`) | crashes | error `-32600` |
| `limit: null` | protocol error `-32603` | the default |
| Provider failing during sync-on-read | six tries, up to 63 s before answering | two tries, about a second |
| Sync-on-read taking a long time (many changed notes) | the tool call waits for all of it | waits 2.5 s, then answers from the archive while the sync finishes |

The helper also keeps an activity log, makes new archives, backups and that log readable by their owner only, and may reopen the app; none of that is in the reference.

The store also differs in two ways that don't change the file: a sync fetches from the provider *before* opening its transaction (the reference holds the write lock across every network request), and the schema script runs only on a new file rather than on every open.

## Free trial and licences

Not in `MACOS_APP.md`; added on request. The decisions are recorded at the top of `Sources/ArchiveCore/License.swift`:

- 14 days of full use (`Licensing.trialDays`).
- When the trial lapses, syncing, sync-on-read and scheduled backups pause. Searching, reading, exporting, restoring, manual backups and Claude's access to what is already archived never stop.
- A licence key is a signed statement (Ed25519) checked offline. No licence server, so the app still talks only to the providers the user connected.

Before selling:

```sh
swift run license-tool keygen            # new signing key; put the printed public key in Licensing.publicKey
swift run license-tool issue buyer@example.com
```

The key built in now is a **development key** (its private half is `license-private-key.dev.txt`, gitignored). `Licensing.purchaseURL` is nil, so the app says purchasing isn't open yet.

## Not done

- **A real release.** `make release` builds, signs, notarizes and packages a universal disk image, and has been rehearsed end to end with `DRY_RUN=1` (both architectures run, the image mounts, the signature verifies). The parts that need Apple, the Developer ID signature and notarization, have not run: see [docs/RELEASE.md](docs/RELEASE.md) for what they need.
- **A store.** There is nowhere to buy a licence yet.
- **Hand-run failure drills** (§8.5) against real Granola, real Google Drive and real Claude. The equivalents were run against stand-ins.
- **Reopening the app from the helper, and the login item.** Both are refused in a test home, so the decision is tested (`KeepingTheAppRunning`) but the `open` and the registration with macOS have not been run.
- **The first full sync's memory.** A sync fetches every changed meeting before it writes (SPEC: one transaction per run), so connecting a note-taker with years of history holds that history in memory once. Not measured.
- **The Restart Claude button against a real Claude.** In a test home the app refuses to touch other apps, so the button's code path (quit, wait, reopen) has not been run. Everything after it, Claude's handshake turning the page to "connected", was run with a stand-in client.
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

