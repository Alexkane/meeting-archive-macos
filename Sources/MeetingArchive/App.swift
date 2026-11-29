// Meeting Archive: a menu-bar app that keeps every meeting in one SQLite file
// you own, serves it to Claude, and backs it up off the machine.
//
// What it must be is in the reference repository: MACOS_APP.md (the brief) and
// SPEC.md (the formats and behaviour shared with the Python CLI). This target
// is the UI; everything that touches the archive is in ArchiveCore.

import AppKit
import ArchiveCore
import SwiftUI

@main
struct MeetingArchiveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var syncer = Syncer.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContent().environment(syncer)
        } label: {
            Image(nsImage: MenuBarIcon.image(iconState, pulse: syncer.pulse))
        }
        .menuBarExtraStyle(.menu)

        Settings {
            SettingsView().environment(syncer)
        }
    }

    private var iconState: IconState {
        if !syncer.problems.isEmpty { return .attention }
        return syncer.isBusy ? .syncing : .normal
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Info.plist's LSUIElement already makes the bundled app menu-bar only;
        // this covers running the bare binary from the build folder.
        // A throwaway test home may ask for a Dock icon: screenshot and UI
        // automation tools only see regular apps, and reviewing the real
        // windows (materials, focus states) needs one of them.
        let inDock = AppEnvironment.current.usesTestHome
            && ProcessInfo.processInfo.environment["MEETING_ARCHIVE_DOCK"] == "1"
        NSApp.setActivationPolicy(inDock ? .regular : .accessory)
        // Also test-home only: look at the other appearance without changing
        // the whole Mac's.
        if AppEnvironment.current.usesTestHome,
           let wanted = ProcessInfo.processInfo.environment["MEETING_ARCHIVE_APPEARANCE"] {
            NSApp.appearance = NSAppearance(named: wanted == "dark" ? .darkAqua : .aqua)
        }
        // A second copy (opened from another folder, say) would sync and back
        // up over the first. The first one keeps the menu-bar icon; this one leaves.
        guard Syncer.shared.claimPresence() else {
            NSApp.terminate(nil)
            return
        }
        Syncer.shared.start()
        HotKey.shared.action = { WindowManager.shared.showSearch() }
        HotKey.shared.register()
        if let folder = Tour.folder {
            Task { await Tour.run(into: folder) }
        } else if !Syncer.shared.onboardingComplete {
            WindowManager.shared.showOnboarding()
        } else if inDock, ProcessInfo.processInfo.environment["MEETING_ARCHIVE_SHOW"] == "search" {
            // The menu-bar icon can't be clicked by a script; this opens the
            // reading window for review instead.
            WindowManager.shared.showSearch()
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Syncer.shared.confirmQuit() ? .terminateNow : .terminateCancel
    }

    /// Closing the search or setup window must not quit a menu-bar app.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

/// The menu, top to bottom as MACOS_APP §5.2 lays it out. Status lines are
/// plain text, one line each; only a problem is clickable.
struct MenuContent: View {
    @Environment(Syncer.self) private var syncer
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        if !syncer.onboardingComplete {
            Button("Finish Setting Up…") { WindowManager.shared.showOnboarding() }
            Divider()
        } else if let problem = syncer.problems.first {
            Button("▲ \(problem.title)") { showSettings(syncer.tab(for: problem)) }
        } else {
            Text("● All good · \(syncer.totalMeetings) meeting\(syncer.totalMeetings == 1 ? "" : "s")")
        }
        ForEach(syncer.sourceLines, id: \.self) { Text($0) }
        if case .trial(let days) = syncer.entitlement, syncer.onboardingComplete {
            Button("Free trial · \(days) day\(days == 1 ? "" : "s") left") { showSettings(.license) }
        }

        Divider()
        Button("Search Meetings…") { WindowManager.shared.showSearch() }
            .keyboardShortcut("m", modifiers: [.option, .command])
        Button(syncer.isSyncing ? "Syncing…" : "Sync Now") { syncer.syncNow() }
            .disabled(syncer.isSyncing || !syncer.granolaConnected || !syncer.entitlement.allowsSync)
        Button(syncer.isBackingUp ? "Backing Up…" : "Back Up Now") { syncer.backUpNow() }
            .disabled(syncer.isBackingUp || syncer.backupFolder == nil)

        Divider()
        Button("Settings…") { showSettings(nil) }
            .keyboardShortcut(",", modifiers: .command)
        Button("Quit \(AppInfo.name)") { NSApp.terminate(nil) }
            .keyboardShortcut("q", modifiers: .command)
    }

    private func showSettings(_ tab: SettingsTab?) {
        if let tab { syncer.settingsTab = tab }
        openSettings()
        NSApp.activate(ignoringOtherApps: true)
    }
}
