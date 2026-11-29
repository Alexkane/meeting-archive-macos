import AppKit
import ArchiveCore
import SwiftUI

/// First run: one window, three things to do and a finish (MACOS_APP §5.1).
///
/// Laid out like a page of a Tufte handout: the thing to do on the left, and
/// in the margin beside it the answers to what a careful person asks before
/// doing it (where does my key go? what can Claude see? who holds the copy?).
/// The privacy promises are therefore on screen at the moment they matter,
/// not on a page nobody opens.
///
/// Two targets shape the steps. Connecting a note-taker should take under
/// thirty seconds: the key field has the cursor, and a pasted key is checked
/// at once with no button to find. Connecting an assistant should take under
/// forty-five: one click writes Claude's settings, one more restarts Claude,
/// and the page then says "connected" only when Claude really has.
struct OnboardingView: View {
    @Environment(Syncer.self) private var syncer

    enum Step: Int, CaseIterable {
        case welcome, granola, claude, backups, done
    }

    /// 3:2, the proportion of a landscape page, wide enough for a text column
    /// of about sixty characters and a margin beside it.
    static let size = CGSize(width: 780, height: 520)

    @State private var step: Step
    /// The furthest step reached, so the page numbers can take you back to
    /// any page you have seen (and forward again), but never past one you haven't.
    @State private var furthest: Step

    init(start: Step = .welcome) {
        _step = State(initialValue: start)
        _furthest = State(initialValue: start)
    }

    // Archive
    @State private var archiveFolder = AppEnvironment.current.defaultArchiveURL.deletingLastPathComponent()
    @State private var found: [SourceStats]?
    @State private var archiveProblem: String?
    @State private var archiveImported = false
    @State private var archiveImportResult: String?

    // Granola
    @State private var key = ""
    @FocusState private var keyFocused: Bool
    @State private var checkingKey = false
    @State private var keyResult: Syncer.KeyCheck?
    @State private var granolaDone = false

    // Jamie
    @State private var importProgress: (done: Int, total: Int)?
    @State private var importResult: String?
    @State private var importProblem: String?

    // Claude
    /// When this window wrote Claude's settings; nil until it has.
    @State private var claudeConnectedAt: Date?
    @State private var restartPressedAt: Date?
    @State private var claudeConfirmed = false
    @State private var claudeTimedOut = false
    @State private var claudeProblem: String?
    @State private var copied: String?
    /// Assistants that have opened a session since this window appeared,
    /// by the name each gave (lowercased).
    @State private var connectedClients: Set<String> = []
    private let openedAt = Date()

    // Backups
    /// Found in the background when the window opens (`CloudFolder.detect`).
    @State private var detected: CloudFolder?
    /// A backup in that folder, offered on the first page when there is no
    /// archive here yet: a new Mac, or this one after a reinstall.
    @State private var backupToBringBack: ArchiveStore.FoundBackup?
    @State private var bringingBack = false
    @State private var backupTarget: CloudFolder?
    @State private var backupStarted = false

    // Done
    /// Ticked to start with in the direct download, whose buyers came for an
    /// app that keeps running; unticked in the App Store build, where App
    /// Review reads a pre-ticked box as the app deciding for the user.
    @State private var openAtLogin = !AppEnvironment.current.isAppStoreBuild
    @State private var backupProblem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 36) {
                VStack(alignment: .leading, spacing: 0) {
                    SmallCaps("Meeting Archive")
                    Text(title)
                        .font(.serif(size: 30))
                        .foregroundStyle(Brand.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 10)
                    Text(lede)
                        .font(.serif(size: 15))
                        .lineSpacing(4)
                        .foregroundStyle(Brand.ink.opacity(0.82))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 8)
                    content
                        .padding(.top, 22)
                }
                .frame(width: 452, alignment: .leading)

                VStack(alignment: .leading, spacing: 18) { margin }
                    .frame(width: 204, alignment: .leading)
                    // Level with the lede, so the first note reads beside it.
                    .padding(.top, 70)
            }
            // A page turn, not a cross-fade: two pages of text dissolving
            // through each other is a moment of unreadable overprint.
            .id(step)
            Spacer(minLength: 0)
            footer
        }
        .padding(.leading, 52)
        .padding(.trailing, 36)
        .padding(.top, 56)
        .padding(.bottom, 24)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .background(Brand.paper.ignoresSafeArea())
        .task(id: archiveFolder) {
            found = await syncer.peek(at: archiveFolder.appendingPathComponent("meetings.db"))
            if detected == nil { detected = await CloudFolder.detect(syncer.environment) }
            // Only where there is nothing to lose: offered over an archive
            // that has meetings, "bring it back" would be a restore.
            let here = found?.reduce(0) { $0 + $1.meetings } ?? 0
            backupToBringBack = here == 0 ? detected.flatMap {
                ArchiveStore.newestBackup(in: $0.url, stem: "meetings")
            } : nil
        }
        // Keyed on both moments. Keyed only on the first, a watcher that had
        // run its five minutes was not there when Restart was pressed later,
        // and the "waiting" spinner then turned for ever.
        .task(id: [claudeConnectedAt, restartPressedAt]) { await watchForClaude() }
        .task(id: step) { await watchForOtherAssistants() }
        .onChange(of: step) { keyFocused = step == .granola }
        .onAppear { keyFocused = step == .granola }
        // A Jamie export can be dropped anywhere on the note-taker step.
        .dropDestination(for: URL.self) { urls, _ in
            guard step == .granola, let url = urls.first, url.pathExtension.lowercased() == "csv" else { return false }
            importJamie(url)
            return true
        }
    }

    // MARK: - Words per step

    private var title: String {
        switch step {
        case .welcome: return "Every meeting,\nin one file you own."
        case .granola: return "Connect Granola."
        case .claude: return "Connect your assistant."
        case .backups: return "Keep a second copy."
        case .done: return "You're set."
        }
    }

    private var lede: String {
        switch step {
        case .welcome:
            return "Meeting Archive copies your notes and transcripts out of your note-taker into a single file on this Mac, and lets your assistant read from it."
        case .granola:
            return "Paste an API key, and your meetings start copying into your archive."
        case .claude:
            return syncer.canDriveOtherApps
                ? "Let Claude search your meetings and read what was said. One click does it."
                : "Let Claude search your meetings and read what was said. One button, then one restart."
        case .backups:
            return "A checked copy of your archive in a folder you choose, never more than an hour behind."
        case .done:
            return "Meeting Archive lives in your menu bar and keeps working on its own."
        }
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .welcome: welcomeStep
        case .granola: granolaStep
        case .claude: claudeStep
        case .backups: backupsStep
        case .done: doneStep
        }
    }

    @ViewBuilder private var margin: some View {
        switch step {
        case .welcome:
            VStack(alignment: .leading, spacing: 5) {
                MarginNote("Where it's kept", Format.path(archiveFolder.appendingPathComponent("meetings.db").path))
                if let found { Text(foundText(found)).font(.serif(size: 12)).foregroundStyle(Brand.ink.opacity(0.78))
                    .fixedSize(horizontal: false, vertical: true) }
                // "It stays here" is only true of a folder nothing syncs. If
                // the one chosen is inside a cloud drive, say who else gets it.
                if let service = CloudService.name(forPath: archiveFolder.path) {
                    Text("\(service) syncs this folder, so \(service) will hold a copy of your archive too.")
                        .font(.serif(size: 12)).foregroundStyle(Brand.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // Only before the archive is in use. Changed after Begin, the
                // meetings already copied would be left behind in the first
                // folder; moving it later is in Settings → General, which copies.
                if syncer.environment.isAppStoreBuild {
                    // The App Store build keeps the archive in its own folder
                    // (`AppEnvironment.shared`). What it can do is take in the
                    // command-line version's, once.
                    if (found?.reduce(0) { $0 + $1.meetings } ?? 0) == 0, !archiveImported {
                        Button("Used the command-line version? Bring its archive in…") { importCLIArchive() }
                            .buttonStyle(QuietButtonStyle(size: 12))
                    }
                } else if furthest == .welcome, !archiveImported {
                    // Not after a backup was brought back here either: the
                    // restored archive would be left behind in this folder.
                    Button("Choose another folder…") {
                        if let folder = Panels.chooseFolder(prompt: "Use This Folder",
                                                            message: "Choose where to keep your archive.") {
                            archiveFolder = folder
                        }
                    }
                    .buttonStyle(QuietButtonStyle(size: 12))
                }
            }
            if let backup = backupToBringBack, let folder = detected, !archiveImported {
                VStack(alignment: .leading, spacing: 5) {
                    MarginNote("A backup was found",
                               "In \(folder.service), from \(backup.date.formatted(date: .abbreviated, time: .omitted)).")
                    if bringingBack {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Bringing it back…").font(.serif(size: 12)).foregroundStyle(Brand.faded)
                        }
                    } else {
                        Button("Bring it back") { bringBack(backup, from: folder) }
                            .buttonStyle(QuietButtonStyle(size: 12))
                    }
                }
            }
            if let archiveImportResult {
                Text(archiveImportResult).font(.serif(size: 12)).foregroundStyle(Brand.ink.opacity(0.78))
                    .fixedSize(horizontal: false, vertical: true)
            }
            MarginNote("Setup", "About a minute. Every step can be skipped, and changed later in Settings.")
        case .granola:
            MarginNote("Your key", "Saved in this Mac's Keychain, where your passwords are kept. It is sent to Granola and to nobody else.")
            MarginNote("What is fetched", "Your notes, summaries and transcripts, downloaded over an encrypted connection. Nothing is uploaded.")
            MarginNote("Plans", "Granola issues API keys on its Business and Enterprise plans.")
        case .claude:
            MarginNote("What an assistant sees", "Only what it asks for: a search, a list, or one meeting at a time. What it reads becomes part of your conversation, so it goes to the assistant's maker (Anthropic, for Claude), like anything you type.")
            MarginNote("Read-only", "It can never change or delete a meeting.")
            MarginNote("A record", "Every request is written down on this Mac. Settings → Assistant shows the list.")
        case .backups:
            MarginNote("Where copies go", "Only into the folder you pick. If a cloud drive syncs that folder, that service holds a copy too.")
            MarginNote("How many", "One copy kept up to date through the day, plus seven daily, four weekly and twelve monthly ones; older ones are removed.")
            MarginNote("Checked", "Each copy is opened and verified before it is kept.")
        case .done:
            if case .trial(let days) = syncer.entitlement {
                MarginNote("Free for \(days) days", "After that a licence keeps new meetings and backups coming. Your archive stays yours to search, read and export either way.")
            }
            MarginNote("Privacy", "Settings → Privacy lists everything that leaves this Mac. It is a short list.")
        }
    }

    // MARK: - Welcome

    private var welcomeStep: some View {
        VStack(alignment: .leading, spacing: 13) {
            promise("It stays here.", "One file on this Mac. There is no account to create and no Meeting Archive server.")
            promise("Nothing is uploaded.", "The only connection the app makes is to your note-taker, to download your own meetings.")
            promise("You decide who else sees it.", "Backups go only where you choose. An assistant reads your meetings only once you connect it, and what it reads goes to its maker as part of your conversation.")
            if let archiveProblem { ResultLine(ok: false, text: archiveProblem) }
        }
    }

    /// A promise with its heading run into the sentence, as Tufte opens a paragraph.
    private func promise(_ head: String, _ body: String) -> some View {
        (Text(head).font(.serif(size: 14, .semibold)) + Text(" " + body).font(.serif(size: 14)))
            .lineSpacing(3.5)
            .foregroundStyle(Brand.ink)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// App Store build: take in `~/MeetingArchive/meetings.db` (or any archive
    /// the user picks). The archive is created here, as Begin would.
    private func importCLIArchive() {
        guard let file = Panels.chooseFile(prompt: "Bring In",
                                           message: "Choose the command-line version's archive, meetings.db. It is copied in; the original stays where it is.",
                                           extensions: ["db"],
                                           start: syncer.environment.realHome.appendingPathComponent("MeetingArchive"))
        else { return }
        guard syncer.useArchive(folder: archiveFolder) else {
            archiveProblem = syncer.archiveError ?? "The archive couldn't be opened."
            return
        }
        Task {
            do {
                let count = try await syncer.importArchive(from: file)
                archiveImported = true
                archiveImportResult = "\(Format.count(count, "meeting")) brought in from the command-line version."
                archiveProblem = nil
                found = await syncer.peek(at: syncer.archiveURL)
            } catch {
                archiveProblem = "That archive couldn't be brought in. \(errorText(error))"
            }
        }
    }

    /// A new Mac (or a reinstall): put the newest backup back, and keep
    /// backing up to the same folder, so setting up again is one click.
    private func bringBack(_ backup: ArchiveStore.FoundBackup, from folder: CloudFolder) {
        guard syncer.useArchive(folder: archiveFolder) else {
            archiveProblem = syncer.archiveError ?? "The archive couldn't be opened."
            return
        }
        bringingBack = true
        Task {
            defer { bringingBack = false }
            do {
                // A new Mac knows the backup's name before it has its contents.
                try await CloudFolder.ensureDownloaded(backup.url)
                let count = try await syncer.importArchive(from: backup.url)
                archiveImported = true
                archiveImportResult = "\(Format.count(count, "meeting")) brought back from your backup in \(folder.service)."
                archiveProblem = nil
                found = await syncer.peek(at: syncer.archiveURL)
                try? syncer.setBackupFolder(folder.url)
                backupTarget = folder
                backupStarted = true
            } catch {
                archiveProblem = "The backup couldn't be brought back. \(errorText(error))"
            }
        }
    }

    /// "Found 95 meetings from Jamie." — the CLI's archive, picked up with no migration.
    private func foundText(_ stats: [SourceStats]) -> String {
        let total = stats.reduce(0) { $0 + $1.meetings }
        guard total > 0 else { return "An archive is already here and will be used as it is." }
        let names = stats.filter { $0.meetings > 0 }.map { $0.source.prefix(1).uppercased() + $0.source.dropFirst() }
        return "\(total) meeting\(total == 1 ? "" : "s") from \(names.formatted(.list(type: .and))) already here, ready to use."
    }

    // MARK: - Granola (and Jamie)

    private var granolaStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            if granolaDone {
                ResultLine(ok: true, text: granolaCountText)
            } else {
                if Credentials.hasGranolaKey(syncer.environment) {
                    VStack(alignment: .leading, spacing: 6) {
                        // Said before it happens (MACOS_APP §7): the dialog is
                        // macOS's, and unexplained it looks alarming.
                        Text("A Granola key is already saved on this Mac. If macOS asks whether Meeting Archive may use it, choose Always Allow.")
                            .font(.serif(size: 13))
                            .lineSpacing(3)
                            .foregroundStyle(Brand.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("Or paste a different one:").font(.serif(size: 13)).foregroundStyle(Brand.faded)
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            numbered(1, "In Granola, open Settings → Connectors → API keys.")
                            if syncer.granolaInstalled {
                                Button("Open Granola") { syncer.openGranola() }
                                    .buttonStyle(QuietButtonStyle())
                            }
                        }
                        numbered(2, "Create a key (a long password for apps like this one) and copy it.")
                        numbered(3, "Paste it here. It is checked the moment you paste.")
                    }
                }
                SecureField("Granola API key", text: $key)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .focused($keyFocused)
                    .onSubmit { connect(saved: false) }
                    .onChange(of: key) { old, new in
                        // Nobody types an API key. A paste is the whole answer,
                        // so don't make them find a button as well.
                        if KeyEntry.isPaste(old: old, new: new) { connect(saved: false) }
                    }
                if checkingKey {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Checking with Granola…").font(.serif(size: 13)).foregroundStyle(Brand.faded)
                    }
                } else if case .failed(let why) = keyResult {
                    ResultLine(ok: false, text: why)
                }
            }

            jamieLine.padding(.top, 6)
        }
    }

    private func numbered(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number)").font(.serif(size: 13)).foregroundStyle(Brand.faded).frame(width: 10, alignment: .leading)
            Text(text).font(.serif(size: 13.5)).foregroundStyle(Brand.ink).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Jamie has no key to paste: its history arrives as one exported file. It
    /// shares this step rather than having a screen of its own, because most
    /// people have nothing to import and should not be asked to skip twice.
    @ViewBuilder private var jamieLine: some View {
        if let importResult {
            ResultLine(ok: true, text: importResult)
        } else if let importProgress {
            HStack(spacing: 8) {
                ProgressView(value: Double(importProgress.done), total: Double(max(importProgress.total, 1)))
                    .frame(width: 140)
                Text("Importing \(importProgress.done) of \(importProgress.total)…")
                    .font(.serif(size: 13)).foregroundStyle(Brand.faded)
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("Coming from Jamie?").font(.serif(size: 13)).foregroundStyle(Brand.faded)
                Button("Import its export…") {
                    if let url = Panels.chooseFile(prompt: "Import", message: "Choose the CSV file Jamie sent you.",
                                                   extensions: ["csv"]) {
                        importJamie(url)
                    }
                }
                .buttonStyle(QuietButtonStyle())
                Text("or drop the file here.").font(.serif(size: 13)).foregroundStyle(Brand.faded)
            }
        }
        if let importProblem { ResultLine(ok: false, text: importProblem) }
    }

    /// A key is already in the Keychain and nothing has been typed over it:
    /// the one button then uses it, so a returning user connects with Return.
    private var usesSavedKey: Bool {
        key.trimmingCharacters(in: .whitespaces).isEmpty && Credentials.hasGranolaKey(syncer.environment)
    }

    private var granolaCountText: String {
        let count = syncer.sources.first { $0.source == "granola" }?.meetings ?? 0
        // Not "being copied in now" once the first copy has stopped on an error.
        if !syncer.isSyncing, count == 0, let problem = syncer.lastSyncError ?? syncer.granolaKeyProblem {
            return "Connected, but the first copy didn't finish. \(problem)"
        }
        if syncer.isSyncing || count == 0 { return "Connected. Your meetings are being copied in now; there's no need to wait." }
        return "Connected. \(Format.count(count, "meeting")) copied so far."
    }

    private func connect(saved: Bool) {
        guard !checkingKey else { return }
        checkingKey = true
        keyResult = nil
        Task {
            let result = saved ? await syncer.adoptExistingKey() : await syncer.connectGranola(key: key)
            checkingKey = false
            keyResult = result
            // Cleared either way: a secret has no business staying in view
            // state, and a rejected key left in the field made the next paste
            // land on the END of it, which was rejected too, and so on. With
            // the field empty and the cursor in it, pasting again just works.
            key = ""
            if result == .ok {
                granolaDone = true
                // The page has done its job; don't make them find Continue.
                // A beat first, so "Connected" is seen.
                try? await Task.sleep(nanoseconds: 1_100_000_000)
                if step == .granola { advance() }
            } else {
                keyFocused = true
            }
        }
    }

    private func importJamie(_ url: URL) {
        guard importProgress == nil else { return }
        importProblem = nil
        importProgress = (0, 0)
        Task {
            do {
                let result = try await syncer.importJamie(url) { done, total in
                    Task { @MainActor in importProgress = (done, total) }
                }
                importResult = "\(Format.count(result.seen, "meeting")) from Jamie \(result.seen == 1 ? "is" : "are") in your archive"
                    + (result.unchanged > 0 ? " (\(result.unchanged) already there)." : ".")
                    + (result.skipped.isEmpty ? "" : " \(Format.count(result.skipped.count, "row")) couldn't be read and \(result.skipped.count == 1 ? "was" : "were") left out.")
            } catch {
                importProblem = "That file couldn't be imported. \(errorText(error))"
            }
            importProgress = nil
        }
    }

    // MARK: - Claude

    private enum ClaudePhase {
        case unavailable, offer, needsRestart, waiting, connected, timedOut
    }

    private var claudePhase: ClaudePhase {
        if claudeConfirmed { return .connected }
        guard claudeConnectedAt != nil else {
            return syncer.claudeInstalled && !syncer.isTranslocated ? .offer : .unavailable
        }
        if claudeTimedOut { return .timedOut }
        return restartPressedAt == nil ? .needsRestart : .waiting
    }

    private var claudeStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch claudePhase {
            case .unavailable:
                if syncer.isTranslocated {
                    ResultLine(ok: false, text: "Move Meeting Archive into your Applications folder first, then connect Claude in Settings → Assistant.")
                } else {
                    paragraph("Claude isn't installed on this Mac. You can connect it at any time in Settings → Assistant.")
                }
            case .offer:
                paragraph(syncer.canRestartOtherApps
                    ? "One click adds Meeting Archive to Claude's settings and \(syncer.claudeRunning ? "restarts" : "opens") Claude, which is when it takes effect. Nothing else in the settings is changed, and a copy of the file is kept first."
                    : syncer.environment.isAppStoreBuild
                    ? "One click adds Meeting Archive to Claude's settings. macOS first asks you to allow that: click Allow. Nothing else in the settings is changed, and a copy of the file is kept first."
                    : "One click adds Meeting Archive to Claude's settings. Nothing else in them is changed, and a copy of the file is kept first.")
                if case .otherCommand = syncer.claudeStatus {
                    paragraph("Claude currently uses the command-line version. Connecting switches it to this app; both read the same archive.")
                }
            case .needsRestart:
                ResultLine(ok: true, text: "Added to Claude's settings.")
                paragraph(syncer.canRestartOtherApps
                    ? "Claude reads its settings when it opens, so one restart finishes the job."
                    : "Claude reads its settings when it opens. Quit Claude (⌘Q) and open it again to finish; this page will say when it has connected.")
            case .waiting:
                ResultLine(ok: true, text: "Added to Claude's settings.")
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for Claude to open…").font(.serif(size: 13)).foregroundStyle(Brand.faded)
                }
            case .connected:
                ResultLine(ok: true, text: "Claude is connected and can read your archive.")
                paragraph("Try asking it: “What did we decide in my last meeting?”")
            case .timedOut:
                ResultLine(ok: true, text: "Added to Claude's settings.")
                paragraph("Claude hasn't connected yet. It will the next time it opens, and Settings → Assistant will show when it does.")
            }
            if let claudeProblem { ResultLine(ok: false, text: claudeProblem) }

            otherAssistants.padding(.top, 6)
        }
    }

    private func paragraph(_ text: String) -> some View {
        Text(text)
            .font(.serif(size: 14))
            .lineSpacing(3.5)
            .foregroundStyle(Brand.ink)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Claude's desktop app is the one assistant whose settings the app edits
    /// itself. The others are one copy and one paste: the user hands the
    /// assistant a message, and the assistant adds the tool. No commands, no
    /// settings files, nothing to understand.
    private var otherAssistants: some View {
        VStack(alignment: .leading, spacing: 7) {
            Rectangle().fill(Brand.rule).frame(height: 0.5).padding(.bottom, 3)
            SmallCaps("Using something else?")
            if syncer.isTranslocated {
                // The message names where this app is, and from Downloads or a
                // disk image that place is temporary: the assistant would be
                // given a path that stops existing.
                Text("Move Meeting Archive into your Applications folder first, then open it from there.")
                    .font(.serif(size: 13)).foregroundStyle(Brand.faded)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                assistantRow("Claude Code", connected: connectedClients.contains { AssistantSetup.isClaudeCode($0) }) {
                    Button("Copy a message to paste into it") { copyAgentMessage("Claude Code") }
                        .buttonStyle(QuietButtonStyle())
                }
                assistantRow("Another assistant", connected: connectedClients.contains {
                    !AssistantSetup.isClaudeCode($0) && !AssistantSetup.isClaudeDesktop($0)
                }) {
                    Button("Copy a message to paste into it") { copyAgentMessage("your assistant") }
                        .buttonStyle(QuietButtonStyle())
                }
            }
            assistantRow("ChatGPT", connected: false) {
                Text("Not possible yet. It only connects to tools on the internet, and your meetings stay on this Mac.")
                    .font(.serif(size: 13)).foregroundStyle(Brand.faded)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let copied {
                ResultLine(ok: true, text: copied)
            }
        }
    }

    private func assistantRow<Action: View>(_ name: String, connected: Bool,
                                            @ViewBuilder action: () -> Action) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(name).font(.serif(size: 13.5, .semibold)).foregroundStyle(Brand.ink)
                .lineLimit(1)
                .frame(width: 136, alignment: .leading)
            if connected {
                Text("✓ Connected").font(.serif(size: 13)).foregroundStyle(Brand.ink)
            } else {
                action()
            }
        }
    }

    private func copyAgentMessage(_ whom: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(AssistantSetup.agentMessage(helperPath: syncer.helperPath), forType: .string)
        copied = "Copied. Paste it into \(whom) and send it; it will add Meeting Archive itself."
    }

    /// Wait for Claude itself to say hello to the helper. Keyed on the moment
    /// the settings were written, so it also notices someone who restarts
    /// Claude by hand instead of with the button.
    private func watchForClaude() async {
        guard let since = claudeConnectedAt else { return }
        // Five minutes covers a slow start; after that the page has long been left.
        for _ in 0..<300 {
            if syncer.assistantConnected(since: since) {
                claudeConfirmed = true
                return
            }
            // Don't leave a spinner turning for ever: if Claude hasn't shown
            // up 45 seconds after its restart, say so and let the user go on.
            if let pressed = restartPressedAt, Date().timeIntervalSince(pressed) > 45 { claudeTimedOut = true }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if Task.isCancelled { return }
        }
    }

    /// While the assistant page is showing, notice any assistant that connects
    /// after being given the message, and tick its row.
    private func watchForOtherAssistants() async {
        while step == .claude, !Task.isCancelled {
            let recent = syncer.activityLog.entries(limit: 30).filter {
                $0.event == ActivityEntry.connected && ($0.date ?? .distantPast) >= openedAt.addingTimeInterval(-1)
            }
            connectedClients = Set(recent.compactMap { $0.client?.lowercased() })
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
    }

    // MARK: - Backups

    private var backupsStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let target = backupTarget ?? detected {
                VStack(alignment: .leading, spacing: 3) {
                    Text(target.display).font(.serif(size: 15, .semibold)).foregroundStyle(Brand.ink).lineLimit(2)
                    if let service = CloudService.name(forPath: target.url.path) {
                        Text("\(service) syncs this folder, so \(service) will hold a copy too.")
                            .font(.serif(size: 13)).foregroundStyle(Brand.faded)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("A folder on this Mac or a drive attached to it.")
                            .font(.serif(size: 13)).foregroundStyle(Brand.faded)
                    }
                }
            } else {
                paragraph("Pick any folder: an external drive, or one your cloud drive syncs if you want a copy somewhere other than this Mac.")
            }
            if backupStarted {
                if syncer.isBackingUp {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Making the first backup…").font(.serif(size: 13)).foregroundStyle(Brand.faded)
                    }
                } else if let error = syncer.backupError {
                    ResultLine(ok: false, text: error)
                } else if syncer.lastBackup != nil {
                    ResultLine(ok: true, text: "First backup done"
                               + (syncer.lastBackupSize.map { ", \(Format.bytes($0))" } ?? "") + ". It has been checked and can be restored.")
                }
            }
            // Also after a failed first backup: that is exactly when another
            // folder is wanted, and it was the one time the link went away.
            if backupTarget != nil || detected != nil,
               !backupStarted || (!syncer.isBackingUp && syncer.backupError != nil) {
                Button("Choose another folder…") { chooseBackupFolder() }
                    .buttonStyle(QuietButtonStyle())
            }
            if let backupProblem { ResultLine(ok: false, text: backupProblem) }
        }
    }

    private func chooseBackupFolder() {
        // Opened at the cloud drives: the App Store build can't find them by
        // itself (`CloudFolder.detect`), and that is where a copy away from
        // this Mac comes from.
        guard let folder = Panels.chooseFolder(prompt: "Back Up Here", message: "Choose a folder for your backups.",
                                               start: syncer.environment.cloudStorageURL)
        else { return }
        backupTarget = CloudFolder(display: Format.path(folder.path), url: folder,
                                   service: CloudService.name(forPath: folder.path) ?? "")
    }

    private func startBackup() {
        guard let target = backupTarget ?? detected else {
            chooseBackupFolder()
            return
        }
        do {
            try syncer.setBackupFolder(target.url)
            backupStarted = true
            backupProblem = nil
        } catch {
            backupProblem = "That folder can't be used: \(errorText(error))"
        }
    }

    private var backupFinished: Bool {
        backupStarted && !syncer.isBackingUp && syncer.lastBackup != nil && syncer.backupError == nil
    }

    // MARK: - Done

    private var doneStep: some View {
        VStack(alignment: .leading, spacing: 7) {
            paragraph(syncer.granolaConnected ? "It checks for new meetings every hour, and whenever Claude asks."
                      : "Connect a note-taker in Settings and it will check for new meetings every hour.")
            paragraph(syncer.backupFolder == nil ? "Backups are off. Turn them on in Settings whenever you like."
                      : syncer.backupError != nil ? "The first backup didn't work. Settings → Backups says why; it will try again tonight."
                      : "It backs up within the hour of any change, and keeps a copy for each night.")
            paragraph("It stays quiet in your menu bar unless something needs you.")
            // Asked, not assumed. Opening at login (and being reopened by an
            // assistant if it stops) is the user's choice to make, here, with
            // the reason beside it: macOS's App Store rules (2.4.5(iii)) refuse
            // an app that starts at login without consent, and a setting
            // turned on behind a sentence is not consent.
            Toggle(isOn: $openAtLogin) {
                Text("Open Meeting Archive when I log in. Recommended: it keeps new meetings and backups coming without you having to remember.")
                    .font(.serif(size: 14)).foregroundStyle(Brand.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.checkbox)
            .padding(.top, 4)
            if syncer.totalMeetings > 0 {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(Format.count(syncer.totalMeetings, "meeting")) archived")
                        .font(.serif(size: 14, .semibold)).foregroundStyle(Brand.ink)
                    if syncer.weeklyMeetings.contains(where: { $0 > 0 }) {
                        Sparkline(values: syncer.weeklyMeetings)
                        Text("per week, last six months").font(.serif(size: 12)).foregroundStyle(Brand.faded)
                    }
                }
                .padding(.top, 8)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("Search your meetings at any time with").font(.serif(size: 14)).foregroundStyle(Brand.ink)
                Text("⌥ ⌘ M")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .overlay { RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Brand.rule) }
            }
            .padding(.top, 8)
        }
    }

    // MARK: - Footer: where you are, and the one thing to do next

    private var footer: some View {
        HStack(alignment: .center, spacing: 14) {
            // Page numbers rather than dots: they say how many are left.
            HStack(alignment: .firstTextBaseline, spacing: 11) {
                ForEach(Step.allCases, id: \.self) { s in
                    // Checked here as well as by allowsHitTesting below, which
                    // stops the mouse but not VoiceOver or Full Keyboard Access.
                    Button("\(s.rawValue + 1)") { if s.rawValue <= furthest.rawValue { step = s } }
                        .buttonStyle(.plain)
                        .font(.serif(size: 12.5, s == step ? .semibold : .regular))
                        .foregroundStyle(s == step ? Brand.red : Brand.ink.opacity(s.rawValue <= furthest.rawValue ? 0.6 : 0.28))
                        // Not .disabled, which would grey the numbers a second time.
                        .allowsHitTesting(s.rawValue <= furthest.rawValue && s != step)
                        .accessibilityLabel("Step \(s.rawValue + 1) of \(Step.allCases.count)\(s == step ? ", current" : "")")
                        .help(s.rawValue <= furthest.rawValue && s != step ? "Go back to step \(s.rawValue + 1)" : "")
                }
            }
            Spacer()
            if showsSkip {
                Button("Skip") { advance() }
                    .buttonStyle(QuietButtonStyle())
            }
            Button(primaryTitle, action: primaryAction)
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(primaryDisabled)
        }
    }

    /// True while the step's own action is still on offer. Once it is done (or
    /// can't be done here) the primary button itself moves on, so Skip goes away.
    private var stepHasAction: Bool {
        switch step {
        case .welcome, .done: return false
        case .granola: return !granolaDone
        case .claude:
            switch claudePhase {
            case .offer: return true
            case .needsRestart: return syncer.canRestartOtherApps
            default: return false
            }
        case .backups: return !backupFinished
        }
    }

    private var showsSkip: Bool { stepHasAction }

    private var primaryTitle: String {
        guard stepHasAction else {
            switch step {
            case .welcome: return "Begin"
            case .done: return "Done"
            default: return "Continue"
            }
        }
        switch step {
        case .granola: return usesSavedKey ? "Use Saved Key" : "Connect"
        case .claude:
            if claudePhase == .offer {
                guard syncer.canRestartOtherApps else { return "Connect Claude" }
                return syncer.claudeRunning ? "Connect and Restart Claude" : "Connect and Open Claude"
            }
            return syncer.claudeRunning ? "Restart Claude" : "Open Claude"
        case .backups:
            guard let target = backupTarget ?? detected else { return "Choose Folder…" }
            // Named, because Return on this page sends a copy of every
            // transcript to that company's servers.
            return CloudService.name(forPath: target.url.path).map { "Back Up to \($0)" } ?? "Back Up Here"
        default: return "Continue"
        }
    }

    private var primaryDisabled: Bool {
        switch step {
        case .granola:
            return !granolaDone && (checkingKey || (!usesSavedKey && key.trimmingCharacters(in: .whitespaces).isEmpty))
        case .backups: return syncer.isBackingUp
        default: return false
        }
    }

    private func primaryAction() {
        guard stepHasAction else {
            if step == .welcome {
                // The archive is created (or adopted) only now, once the user
                // has seen where it goes.
                guard syncer.useArchive(folder: archiveFolder) else {
                    archiveProblem = syncer.archiveError ?? "The archive couldn't be opened there."
                    return
                }
                syncer.refreshClaude(autoRepair: false)
            }
            if step == .done {
                syncer.finishOnboarding(openAtLogin: openAtLogin)
                WindowManager.shared.closeOnboarding()
                return
            }
            advance()
            return
        }
        switch step {
        case .granola:
            connect(saved: usesSavedKey)
        case .claude:
            if claudePhase == .offer {
                do {
                    try syncer.connectClaude()
                    claudeConnectedAt = Date()
                    claudeProblem = nil
                } catch is FolderAccess.Cancelled {
                    return
                } catch {
                    claudeProblem = errorText(error)
                    return
                }
                // One click, not two: the settings only take effect when
                // Claude starts, and the button said it would restart it.
                guard syncer.canRestartOtherApps else { return }
            }
            restartPressedAt = Date()
            Task {
                if await !syncer.restartClaude() {
                    // Claude has a question of its own up, or wouldn't quit.
                    // Back to "needs a restart", with the reason, instead of
                    // waiting for a connection that can't come.
                    restartPressedAt = nil
                    claudeProblem = "Claude didn't restart. Quit Claude and open it again to finish."
                }
            }
        case .backups:
            startBackup()
        default:
            advance()
        }
    }

    private func advance() {
        guard let next = Step(rawValue: step.rawValue + 1) else { return }
        step = next
        if next.rawValue > furthest.rawValue { furthest = next }
    }
}
