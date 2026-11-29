import AppKit
import ArchiveCore
import SwiftUI

/// Settings: everything first-run set up, changeable later (MACOS_APP §5.4),
/// plus the licence. Each tab leads with its status in one plain sentence.
struct SettingsView: View {
    @Environment(Syncer.self) private var syncer

    var body: some View {
        @Bindable var syncer = syncer
        TabView(selection: $syncer.settingsTab) {
            SourcesTab().tabItem { Label("Sources", systemImage: "tray.and.arrow.down") }.tag(SettingsTab.sources)
            BackupsTab().tabItem { Label("Backups", systemImage: "externaldrive.badge.checkmark") }.tag(SettingsTab.backups)
            ClaudeTab().tabItem { Label("Assistant", systemImage: "text.bubble") }.tag(SettingsTab.claude)
            PrivacyTab().tabItem { Label("Privacy", systemImage: "hand.raised") }.tag(SettingsTab.privacy)
            GeneralTab().tabItem { Label("General", systemImage: "gearshape") }.tag(SettingsTab.general)
            // Bought from the App Store there is no key to enter or remove.
            if !syncer.environment.isAppStoreBuild {
                LicenseTab().tabItem { Label("Licence", systemImage: "checkmark.seal") }.tag(SettingsTab.license)
            }
        }
        .frame(width: 560)
        .task { await syncer.refresh() }
    }
}

/// The problem that belongs to a tab, shown at its top when there is one.
private struct ProblemBanner: View {
    @Environment(Syncer.self) private var syncer
    let tab: SettingsTab

    var body: some View {
        ForEach(syncer.problems.filter { syncer.tab(for: $0) == tab }) { problem in
            Section {
                Label {
                    Text(problem.message).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
        }
    }
}

/// A status sentence with a coloured dot.
private struct StatusRow: View {
    enum Tone { case good, idle, bad }
    let tone: Tone
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(tone == .good ? Color.green : tone == .bad ? Color.orange : Color.secondary.opacity(0.5))
                .frame(width: 8, height: 8)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Sources

private struct SourcesTab: View {
    @Environment(Syncer.self) private var syncer
    @AppStorage(AppSettings.Key.syncOnRead, store: Syncer.shared.settings.defaults) private var syncOnRead = true
    @State private var changingKey = false
    @State private var markingIncomplete = false
    @State private var confirmingDisconnect = false
    @State private var importMessage: String?
    @State private var importFailed = false

    private var granola: SourceStats? { syncer.sources.first { $0.source == "granola" } }
    private var jamie: SourceStats? { syncer.sources.first { $0.source == "jamie" } }

    var body: some View {
        Form {
            ProblemBanner(tab: .sources)
            Section("Granola") {
                StatusRow(tone: granolaTone, text: granolaStatus)
                HStack {
                    Button(syncer.granolaConnected ? "Change Key…" : "Connect…") { changingKey = true }
                    if syncer.granolaConnected {
                        Button("Sync Now") { syncer.syncNow() }
                            .disabled(syncer.isSyncing || !syncer.entitlement.allowsSync)
                        Button("Full Resync") { syncer.syncNow(full: true) }
                            .disabled(syncer.isSyncing || !syncer.entitlement.allowsSync)
                            .help("Fetch every meeting again, not just recent changes.")
                        Spacer()
                        Button("Disconnect", role: .destructive) { confirmingDisconnect = true }
                    }
                }
            }
            Section {
                Toggle("Fetch new meetings when an assistant asks", isOn: $syncOnRead)
            } footer: {
                Text("Before answering a question, your assistant's connection checks Granola for anything new, at most every five minutes. It never waits long: the answer comes from your archive either way.")
            }

            Section("Jamie") {
                StatusRow(tone: jamie == nil ? .idle : .good, text: jamieStatus)
                HStack {
                    Button(jamie == nil ? "Import Jamie Export…" : "Import Another Export…") { importCSV() }
                    if jamie != nil {
                        Button("Mark Incomplete…") { markingIncomplete = true }
                            .help("Mark meetings Jamie's plan limits shortened.")
                    }
                }
                if let importMessage { ResultLine(system: true, ok: !importFailed, text: importMessage) }
            }
        }
        .formStyle(.grouped)
        .frame(height: 392)
        .sheet(isPresented: $changingKey) { GranolaKeySheet() }
        .sheet(isPresented: $markingIncomplete) { IncompleteSheet() }
        .confirmationDialog("Disconnect Granola?", isPresented: $confirmingDisconnect) {
            Button("Disconnect", role: .destructive) { syncer.disconnectGranola() }
        } message: {
            Text("The key is removed from your Keychain and syncing stops. Every meeting already in your archive stays.")
        }
    }

    private var granolaTone: StatusRow.Tone {
        if !syncer.granolaConnected { return .idle }
        return syncer.granolaKeyRejected || syncer.lastSyncError != nil ? .bad : .good
    }

    private var granolaStatus: String {
        guard syncer.granolaConnected else { return "Not connected. Connect with a Granola API key to sync new meetings." }
        if syncer.isSyncing { return "Syncing…" }
        let meetings = Format.count(granola?.meetings ?? 0, "meeting")
        if syncer.granolaKeyRejected {
            return "\(syncer.granolaKeyProblem ?? "Granola no longer accepts your key.") \(meetings) archived so far."
        }
        let synced = granola?.lastOK.flatMap { Timestamp(iso: $0)?.date }.map { "Synced \(Format.relative($0))" }
            ?? "Waiting for the first sync"
        if let error = syncer.lastSyncError { return "\(synced) · \(meetings). The last try didn't work. \(error)" }
        // A note Granola lists but won't hand over (it was unshared, say) is
        // left out so the rest can be copied. Said, so it isn't a silent gap.
        let skipped = syncer.lastSyncSkipped == 0 ? ""
            : " \(Format.count(syncer.lastSyncSkipped, "note")) couldn't be copied (Granola wouldn't hand \(syncer.lastSyncSkipped == 1 ? "it" : "them") over)."
        return "\(synced) · \(meetings)." + skipped
    }

    private var jamieStatus: String {
        guard let jamie else { return "Nothing imported. Jamie's export brings in your past meetings." }
        let incomplete = jamie.incomplete > 0 ? " · \(jamie.incomplete) marked incomplete" : ""
        return "\(Format.count(jamie.meetings, "meeting")) imported\(incomplete)"
    }

    private func importCSV() {
        guard let url = Panels.chooseFile(prompt: "Import", message: "Choose the CSV file Jamie sent you.",
                                          extensions: ["csv"]) else { return }
        importMessage = "Importing…"
        importFailed = false
        Task {
            do {
                let result = try await syncer.importJamie(url) { _, _ in }
                importMessage = "\(result.inserted) new, \(result.updated) updated, \(result.unchanged) already there."
                    + (result.skipped.isEmpty ? "" : " \(Format.count(result.skipped.count, "row")) couldn't be read and \(result.skipped.count == 1 ? "was" : "were") left out.")
            } catch {
                importMessage = "That file couldn't be imported. \(errorText(error))"
                importFailed = true
            }
        }
    }
}

private struct GranolaKeySheet: View {
    @Environment(Syncer.self) private var syncer
    @Environment(\.dismiss) private var dismiss
    @State private var key = ""
    @FocusState private var keyFocused: Bool
    @State private var checking = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Granola API key").font(.title3.weight(.semibold))
            SecureField("Paste your Granola API key", text: $key)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($keyFocused)
                .onSubmit(connect)
                // A pasted key is checked at once, as in setup.
                .onChange(of: key) { old, new in if KeyEntry.isPaste(old: old, new: new) { connect() } }
                .onAppear { keyFocused = true }
            Text("In Granola, open Settings → Connectors → API keys. API access needs a Business plan or higher. The key is stored in this Mac's Keychain and sent to Granola only.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let problem { ResultLine(system: true, ok: false, text: problem) }
            HStack {
                if checking {
                    ProgressView().controlSize(.small)
                    Text("Checking with Granola…").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Connect", action: connect)
                    .keyboardShortcut(.defaultAction)
                    .disabled(checking || key.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 440)
    }

    private func connect() {
        guard !checking else { return }
        checking = true
        problem = nil
        Task {
            let result = await syncer.connectGranola(key: key)
            checking = false
            // Emptied on failure: a rejected key left in the field made the
            // next paste land on the end of it, which was rejected too.
            key = ""
            if case .failed(let why) = result {
                problem = why
                keyFocused = true
            } else {
                dismiss()
            }
        }
    }
}

private struct IncompleteSheet: View {
    @Environment(Syncer.self) private var syncer
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var result: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Mark incomplete meetings").font(.title3.weight(.semibold))
            Text("Jamie doesn't say which meetings its plan limits shortened. Paste their meeting IDs (the first column of Jamie's export file), one per line, and they'll be labelled so you and your assistant know the content is partial.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text)
                .font(.body.monospaced())
                .frame(height: 120)
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.secondary.opacity(0.3)) }
            if let result { ResultLine(system: true, ok: true, text: result) }
            HStack {
                Spacer()
                Button(result == nil ? "Cancel" : "Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Mark") {
                    let ids = text.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == ";" }).map(String.init)
                    Task {
                        let changed = (try? await syncer.markJamieIncomplete(ids: ids)) ?? 0
                        result = "\(Format.count(changed, "meeting")) marked incomplete"
                            + (changed < ids.count ? " (\(ids.count - changed) were unknown or already marked)." : ".")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 440)
    }
}

// MARK: - Backups

private struct BackupsTab: View {
    @Environment(Syncer.self) private var syncer
    @State private var retention = Syncer.shared.settings.retention
    @State private var restoreCandidate: URL?
    @State private var restoreMessage: String?
    @State private var restoreFailed = false
    @State private var folderProblem: String?

    var body: some View {
        Form {
            ProblemBanner(tab: .backups)
            Section {
                StatusRow(tone: tone, text: status)
                LabeledContent("Folder") {
                    HStack {
                        Text(syncer.backupFolder.map(Format.path) ?? "Not set")
                            .foregroundStyle(syncer.backupFolder == nil ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(syncer.backupFolder ?? "")
                        Button("Choose…") { chooseFolder() }
                    }
                }
                if let folderProblem { ResultLine(system: true, ok: false, text: folderProblem) }
                HStack {
                    Button(syncer.isBackingUp ? "Backing Up…" : "Back Up Now") { syncer.backUpNow() }
                        .disabled(syncer.isBackingUp || syncer.backupFolder == nil)
                    Button("Reveal in Finder") { syncer.backupFolder.map(Panels.reveal) }
                        .disabled(syncer.backupFolder == nil)
                }
            } footer: {
                Text("A checked copy of your archive is saved here within the hour of any change, and a dated one every night. Pick a folder a cloud service syncs, so a copy exists away from this Mac.")
            }
            Section {
                Stepper("Daily copies: \(retention.daily)", value: $retention.daily, in: 1...60)
                Stepper("Weekly copies: \(retention.weekly)", value: $retention.weekly, in: 0...52)
                Stepper("Monthly copies: \(retention.monthly)", value: $retention.monthly, in: 0...120)
            } header: {
                Text("Keep")
            } footer: {
                // Lowering a number deletes backups, at the next backup, with
                // no further question. Said where the numbers are.
                Text("Older copies beyond these are removed the next time a backup is made. The newest copy is always kept.")
            }
            Section {
                Button("Restore from a Backup…") { chooseSnapshot() }
                    .disabled(syncer.store == nil)
                if let restoreMessage { ResultLine(system: true, ok: !restoreFailed, text: restoreMessage) }
            } footer: {
                Text("Restoring replaces your archive with a backup, after checking the backup is sound. Your current archive is saved beside it first, so nothing is lost.")
            }
        }
        .formStyle(.grouped)
        .frame(height: 566)
        .onChange(of: retention) { syncer.setRetention(retention) }
        .confirmationDialog("Replace your archive with this backup?", isPresented: .init(
            get: { restoreCandidate != nil }, set: { if !$0 { restoreCandidate = nil } })) {
            Button("Restore", role: .destructive) { restore() }
        } message: {
            Text("\(restoreCandidate?.lastPathComponent ?? "")\n\nYour current archive is saved as a safety copy next to it before anything changes.")
        }
    }

    private var tone: StatusRow.Tone {
        if syncer.backupFolder == nil { return .idle }
        return syncer.backupError == nil ? .good : .bad
    }

    private var status: String {
        guard syncer.backupFolder != nil else { return "Backups are off. Choose a folder to turn them on." }
        if syncer.isBackingUp { return "Backing up…" }
        let last = syncer.lastBackup.map { date in
            "Last backup \(date.formatted(date: .abbreviated, time: .shortened))"
                + (syncer.lastBackupSize.map { " · \(Format.bytes($0))" } ?? "")
        }
        if syncer.backupError != nil { return last.map { "\($0). The latest try failed." } ?? "No backup has succeeded yet." }
        return last ?? "The first backup will run shortly."
    }

    private func chooseFolder() {
        guard let folder = Panels.chooseFolder(prompt: "Back Up Here", message: "Choose a folder for your backups.",
                                               start: syncer.backupFolder.map { URL(fileURLWithPath: $0) }
                                                   ?? syncer.environment.cloudStorageURL) else { return }
        do {
            try syncer.setBackupFolder(folder)
            folderProblem = nil
        } catch {
            folderProblem = "That folder can't be used: \(errorText(error))"
        }
    }

    private func chooseSnapshot() {
        restoreCandidate = Panels.chooseFile(prompt: "Choose", message: "Choose a backup to restore.",
                                             extensions: ["gz", "db"],
                                             start: syncer.backupFolder.map { URL(fileURLWithPath: $0) })
    }

    private func restore() {
        guard let snapshot = restoreCandidate else { return }
        restoreCandidate = nil
        Task {
            do {
                let restored = try await syncer.restore(from: snapshot)
                restoreMessage = "Restored \(Format.count(restored.meetings, "meeting")). "
                    + "Your previous archive (\(Format.count(restored.previousMeetings, "meeting"))) was saved as \(restored.safetyCopy.lastPathComponent)."
                restoreFailed = false
            } catch {
                restoreMessage = "Nothing was changed. \(errorText(error))"
                restoreFailed = true
            }
        }
    }
}

// MARK: - Assistant

private struct ClaudeTab: View {
    @Environment(Syncer.self) private var syncer
    @State private var problem: String?
    @State private var connectedAt: Date?
    @State private var entries: [ActivityEntry] = []
    @State private var copied: String?
    @State private var confirmingClear = false

    var body: some View {
        Form {
            Section {
                StatusRow(tone: tone, text: status)
                // Only when there is something to press: an empty row in a
                // form reads as a control that failed to load.
                if action != nil || (needsRestart && syncer.canRestartOtherApps) {
                    HStack {
                        if let action {
                            Button(action) {
                                do {
                                    try syncer.connectClaude()
                                    connectedAt = Date()
                                    problem = nil
                                } catch is FolderAccess.Cancelled {
                                    problem = nil
                                } catch {
                                    problem = errorText(error)
                                }
                            }
                            .disabled(syncer.isTranslocated)
                        }
                        if needsRestart, syncer.canRestartOtherApps {
                            Button(syncer.claudeRunning ? "Restart Claude" : "Open Claude") {
                                Task {
                                    problem = await syncer.restartClaude() ? nil
                                        : "Claude didn't restart. Quit Claude and open it again to finish."
                                }
                            }
                        }
                    }
                }
                if syncer.isTranslocated {
                    ResultLine(system: true, ok: false, text: "Move Meeting Archive into your Applications folder first. From where it is now, its location changes every time it opens.")
                }
                if needsRestart {
                    Text(syncer.canRestartOtherApps
                         ? "Claude reads its settings when it opens. Restart it to finish connecting."
                         : "Claude reads its settings when it opens. Quit Claude (⌘Q) and open it again to finish connecting.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if let problem { ResultLine(system: true, ok: false, text: problem) }
            } header: {
                Text("Claude")
            } footer: {
                Text("Claude can do three things: search your meetings, list them by date or person, and read one with its transcript. It can never change or delete anything.")
            }

            Section {
                if entries.isEmpty {
                    Text("Nothing yet. Each request appears here as it is made.")
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(entries.enumerated()), id: \.offset) { index, entry in
                                if index > 0 { Divider() }
                                ActivityRow(entry: entry)
                            }
                        }
                    }
                    .frame(height: 148)
                    HStack {
                        Button("Reveal Log in Finder") { Panels.reveal(syncer.activityLog.url.path) }
                        Spacer()
                        Button("Clear…") { confirmingClear = true }
                    }
                }
            } header: {
                Text("What assistants have asked")
            } footer: {
                Text("Written on this Mac and kept only here. It records what was asked and how much came back, never the content of a meeting.")
            }
            Section {
                // The message names where this app is. From Downloads or a
                // disk image that place is temporary (see the note above).
                LabeledContent("Claude Code") {
                    Button("Copy Message") { copyMessage(for: "Claude Code") }.disabled(syncer.isTranslocated)
                }
                LabeledContent("Another assistant") {
                    Button("Copy Message") { copyMessage(for: "your assistant") }.disabled(syncer.isTranslocated)
                }
                LabeledContent("ChatGPT") {
                    Text("Not possible yet").foregroundStyle(.secondary)
                }
                if let copied { Text(copied).font(.callout).foregroundStyle(.secondary) }
            } header: {
                Text("Other assistants")
            } footer: {
                Text("Paste the message to your assistant and it adds Meeting Archive itself. ChatGPT only connects to tools on the internet, and your meetings stay on this Mac.")
            }
        }
        .formStyle(.grouped)
        // Sized for what is showing: the list of requests adds its own height
        // once there is one, and an empty tab shouldn't be a tall blank one.
        .frame(height: entries.isEmpty ? 506 : 704)
        .onAppear { syncer.refreshClaude(autoRepair: false) }
        // The helper is another process writing a file; re-read it while this
        // tab is showing so a request appears within a couple of seconds.
        .task {
            while !Task.isCancelled {
                entries = syncer.activityLog.entries(limit: 200)
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        .confirmationDialog("Clear the record of what assistants have asked?", isPresented: $confirmingClear) {
            Button("Clear", role: .destructive) {
                syncer.activityLog.clear()
                entries = []
            }
        } message: {
            Text("Your meetings are not affected.")
        }
    }

    private func copyMessage(for whom: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(AssistantSetup.agentMessage(helperPath: syncer.helperPath), forType: .string)
        copied = "Copied. Paste it into \(whom) and send it."
    }

    /// Settings were written here and Claude has not come back to read them.
    private var needsRestart: Bool {
        guard let connectedAt else { return false }
        return !entries.contains {
            $0.event == ActivityEntry.connected && ($0.date ?? .distantPast) >= connectedAt.addingTimeInterval(-1) && isClaude($0)
        }
    }

    /// From the Claude desktop app (or a client that gave no name). The list
    /// holds every assistant's requests; this section is about one of them.
    private func isClaude(_ entry: ActivityEntry) -> Bool {
        entry.client.map(AssistantSetup.isClaudeDesktop) ?? true
    }

    private var tone: StatusRow.Tone {
        switch syncer.claudeStatus {
        case .registered: return .good
        case .notInstalled, .notRegistered: return .idle
        default: return .bad
        }
    }

    private var status: String {
        switch syncer.claudeStatus {
        case .registered:
            // Proof over assumption: say when Claude last actually asked.
            if let last = entries.first(where: isClaude)?.date { return "Connected. Last request \(Format.relative(last))." }
            return "Added to Claude's settings. It connects the next time Claude opens."
        case .pathOutOfDate: return "Claude is pointed at an old copy of this app."
        case .otherCommand: return "Claude is using the command-line version. Both read the same archive."
        case .notRegistered: return "Not connected."
        case .invalid(let reason): return reason
        case .notInstalled: return "Claude isn't installed on this Mac."
        }
    }

    private var action: String? {
        switch syncer.claudeStatus {
        case .registered, .invalid: return nil
        case .pathOutOfDate: return "Repair"
        case .otherCommand: return "Switch to This App"
        case .notRegistered, .notInstalled: return syncer.claudeInstalled ? "Connect Claude" : nil
        }
    }
}

/// One request: when, who, what, and how much came back. A table without
/// rules or zebra stripes; the alignment does the work.
private struct ActivityRow: View {
    let entry: ActivityEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(entry.date.map { Format.relative($0) } ?? "")
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 78, alignment: .leading)
            Text(entry.who)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 86, alignment: .leading)
                .lineLimit(1)
            Text(entry.what)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(entry.what)
            Spacer(minLength: 8)
            if let outcome = entry.outcome {
                Text(outcome)
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(entry.error == nil ? Color.secondary : Brand.red)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Privacy

/// Everything that leaves this Mac, on one short page. Each line is written
/// from the app's actual state (which folder, which service, connected or
/// not), so it is a description of this Mac and not a policy.
private struct PrivacyTab: View {
    @Environment(Syncer.self) private var syncer

    var body: some View {
        Form {
            Section {
                fact("Your meetings", meetings)
            } header: {
                Text("What stays here")
            }
            Section {
                fact("Granola", granola)
                fact("Backups", backups)
                fact("Assistant", assistant)
                fact("Nothing else", syncer.environment.isAppStoreBuild
                     ? "No analytics and no crash reports of its own. Purchases and updates are handled by the Mac App Store."
                     : "No analytics, no crash reports and no update checks. A licence key is checked on this Mac, not online.")
            } header: {
                Text("What leaves this Mac")
            } footer: {
                Text("This page describes this Mac as it is set up now, and changes when your settings do.")
            }
        }
        .formStyle(.grouped)
        .frame(height: 610)
    }

    private func fact(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.body.weight(.medium))
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    private var granola: String {
        guard syncer.granolaConnected else {
            return "Not connected. With no note-taker connected, the app makes no network connections at all."
        }
        let url = URL(string: syncer.environment.granolaBaseURL)
        let host = url?.host ?? "Granola"
        // Said only when true: a stand-in server in a test home is plain http.
        let how = url?.scheme == "https" ? ", over an encrypted connection," : ""
        return "The app connects to \(host)\(how) to download your meetings. It sends your API key so Granola knows whose meetings to return, and it never uploads a meeting. The key is stored in this Mac's Keychain."
    }

    private var backups: String {
        guard let folder = syncer.backupFolder else { return "Off. No copies are made." }
        if let service = CloudService.name(forPath: folder) {
            return "A copy is written to \(Format.path(folder)) within the hour of any change, and a dated one every night. \(service) syncs that folder, so \(service) holds those copies too."
        }
        return "A copy is written to \(Format.path(folder)) within the hour of any change, and a dated one every night. and nowhere else."
    }

    private var meetings: String {
        let path = Format.path(syncer.archiveURL.path)
        // "It stays on this Mac" is only true of a folder nothing syncs.
        if let service = CloudService.name(forPath: syncer.archiveURL.path) {
            return "One file: \(path). \(service) syncs that folder, so \(service) holds a copy of your archive too. There is no account and no Meeting Archive server."
        }
        return "One file on this Mac: \(path). There is no account and no Meeting Archive server, and the app itself sends your meetings nowhere."
    }

    /// Who can read the archive, from what is true rather than from one
    /// setting: Claude's settings file, and the record of who has actually
    /// asked. The first version looked only at "did this app connect Claude",
    /// and told someone using Claude Code that no assistant could read anything.
    private var assistant: String {
        var names: [String] = []
        switch syncer.claudeStatus {
        case .registered, .otherCommand, .pathOutOfDate: names.append("Claude")
        case .notRegistered, .notInstalled, .invalid: break
        }
        for entry in syncer.activityLog.entries(limit: 200) where !names.contains(entry.who) && entry.who != "An assistant" {
            names.append(entry.who)
        }
        guard !names.isEmpty else {
            return "No assistant is connected, and none has asked for anything. Nothing is read by an assistant unless you connect one."
        }
        let who = names.formatted(.list(type: .and))
        return "\(who) can search your archive and read meetings from it. What an assistant reads becomes part of your conversation with it, so it is sent to the company that makes it (Anthropic, for Claude) like anything you type. Every request is listed under Assistant."
    }
}

// MARK: - General

private struct GeneralTab: View {
    @Environment(Syncer.self) private var syncer
    @AppStorage(AppSettings.Key.syncEveryHours, store: Syncer.shared.settings.defaults) private var syncEveryHours = 1
    @AppStorage(AppSettings.Key.notifyProblems, store: Syncer.shared.settings.defaults) private var notifyProblems = true
    @State private var archiveProblem: String?
    @State private var nightlyOff = Syncer.shared.cliNightlyTurnedOff

    var body: some View {
        Form {
            ProblemBanner(tab: .general)
            Section {
                LabeledContent("Archive") {
                    Text(Format.path(syncer.archiveURL.path))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(syncer.archiveURL.path)
                }
                HStack {
                    Button("Reveal in Finder") { Panels.reveal(syncer.archiveURL.path) }
                    // In the App Store build the archive must stay where the
                    // helper Claude starts can reach it (`AppEnvironment.shared`).
                    if !syncer.environment.isAppStoreBuild { Button("Move…") { moveArchive() } }
                }
                if let archiveProblem { ResultLine(system: true, ok: false, text: archiveProblem) }
            } footer: {
                Text(syncer.environment.isAppStoreBuild
                     ? "One file with every meeting, in Meeting Archive's own folder so Claude can reach it. It's yours: you can copy it, other tools can open it, and Backups → Restore takes an archive from the command-line version too."
                     : "One file with every meeting. It's yours: you can copy it or move it, other tools can open it, and removing this app doesn't remove it.")
            }
            Section {
                Toggle("Keep Meeting Archive running", isOn: Binding(
                    get: { syncer.keepRunning }, set: { syncer.setKeepRunning($0) }))
                // What macOS really did, not what was asked for.
                switch syncer.loginState {
                case .on:
                    Text("It opens when you log in, and comes back by itself if it ever stops unexpectedly.")
                        .font(.callout).foregroundStyle(.secondary)
                case .needsApproval:
                    ResultLine(system: true, ok: false, text: "macOS is waiting for your OK to open it at login.")
                    Button("Open Login Items…") { LoginItem.openSystemSettings() }
                case .off where syncer.keepRunning:
                    ResultLine(system: true, ok: false, text: "macOS wouldn't add it to your login items. Move Meeting Archive to your Applications folder, then turn this on again.")
                case .off:
                    Text("It runs only while you have it open. Nothing is copied or backed up while it is closed.")
                        .font(.callout).foregroundStyle(.secondary)
                case .notApplicable:
                    Text("Not registered with macOS in a test home.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Claude can search your archive whether or not this app is open. The app is what keeps new meetings and backups coming, so it is built to be left on: it sleeps between checks, and uses almost no power while it does.")
            }
            Section {
                Picker("Check for new meetings", selection: $syncEveryHours) {
                    Text("Every hour").tag(1)
                    Text("Every 4 hours").tag(4)
                }
                Toggle("Notify me about problems", isOn: $notifyProblems)
            } footer: {
                Text("You're only ever told when something needs you: a sync that has been failing, a backup that didn't run, a key that stopped working.")
            }
            if syncer.cliNightlyInstalled {
                Section {
                    if nightlyOff {
                        StatusRow(tone: .idle, text: "The command-line nightly job is turned off. This app does its work.")
                    } else {
                        StatusRow(tone: .idle, text: "The command-line nightly job is also installed. Running both is harmless, just redundant.")
                        Button("Turn It Off") {
                            nightlyOff = syncer.turnOffCLINightly()
                            archiveProblem = nightlyOff ? nil : "macOS wouldn't turn the nightly job off. To remove it yourself, run: meeting-archive uninstall-nightly"
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 494)
    }

    private func moveArchive() {
        guard let folder = Panels.chooseFolder(prompt: "Use This Folder",
                                               message: "Choose a folder for your archive. If it has no archive yet, yours is copied there; the original stays where it is.")
        else { return }
        // Two things worth a question before anything changes: switching to
        // an archive that is already there (yours is NOT copied over it), and
        // putting every transcript in a folder a cloud service uploads.
        let target = folder.appendingPathComponent("meetings.db")
        var cautions: [String] = []
        if FileManager.default.fileExists(atPath: target.path) {
            let count = try? ArchiveStore.meetingCount(inArchiveAt: target)
            cautions.append(count.map { "That folder already has an archive with \(Format.count($0, "meeting")). Meeting Archive will switch to it; your current archive is left where it is and is not copied." }
                            ?? "That folder already has a file called meetings.db.")
        }
        if let service = CloudService.name(forPath: folder.path) {
            cautions.append("\(service) syncs that folder, so \(service) will hold a copy of your whole archive.")
        }
        if !cautions.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Use this folder for your archive?"
            alert.informativeText = cautions.joined(separator: "\n\n")
            alert.addButton(withTitle: "Use This Folder")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        Task {
            do {
                try await syncer.moveArchive(to: folder)
                archiveProblem = nil
            } catch {
                archiveProblem = errorText(error)
            }
        }
    }
}

// MARK: - Licence

private struct LicenseTab: View {
    @Environment(Syncer.self) private var syncer
    @State private var key = ""
    @State private var problem: String?
    @State private var confirmingRemoval = false

    var body: some View {
        Form {
            Section {
                switch syncer.entitlement {
                case .appStore:
                    StatusRow(tone: .good, text: "Bought from the Mac App Store. Thank you.")
                case .licensed(let license):
                    StatusRow(tone: .good, text: "Licensed to \(license.email). Thank you.")
                case .trial(let days):
                    StatusRow(tone: .idle, text: "Free trial: \(days) day\(days == 1 ? "" : "s") left.")
                case .expired:
                    StatusRow(tone: .bad, text: "Your free trial has ended. Syncing and backups are paused.")
                }
            } footer: {
                Text("Without a licence your archive is still yours: search it, read it, export it and let Claude use what's already in it, for as long as you like. A licence keeps new meetings and backups flowing.")
            }
            if case .licensed = syncer.entitlement {
                Section {
                    Button("Remove Licence from This Mac…", role: .destructive) { confirmingRemoval = true }
                }
            } else {
                Section("Have a licence key?") {
                    TextField("Licence key", text: $key, prompt: Text("MA1.…"), axis: .vertical)
                        .lineLimit(2...4)
                        .font(.body.monospaced())
                        .labelsHidden()
                    HStack {
                        Button("Activate") {
                            do {
                                try syncer.applyLicense(key)
                                key = ""
                                problem = nil
                            } catch {
                                problem = errorText(error)
                            }
                        }
                        .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Spacer()
                        if let url = Licensing.purchaseURL {
                            Button("Buy Meeting Archive…") { NSWorkspace.shared.open(url) }
                                .buttonStyle(PrimaryButtonStyle())
                        } else {
                            Text("Purchasing isn't open yet.").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    if let problem { ResultLine(system: true, ok: false, text: problem) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 264)
        .confirmationDialog("Remove the licence from this Mac?", isPresented: $confirmingRemoval) {
            Button("Remove Licence", role: .destructive) { syncer.removeLicense() }
        } message: {
            Text("New meetings and backups stop until a key is entered again. Keep a copy of your key: it isn't stored anywhere else. Your archive is not affected.")
        }
    }
}
