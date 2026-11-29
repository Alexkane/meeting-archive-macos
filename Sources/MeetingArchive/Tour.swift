import AppKit
import ArchiveCore
import SwiftUI

/// A scripted run through the app that saves a picture of every screen.
///
///   MEETING_ARCHIVE_HOME=/tmp/ma-home MEETING_ARCHIVE_GRANOLA_URL=http://127.0.0.1:18765 \
///   MEETING_ARCHIVE_TOUR=/tmp/ma-shots "build/Meeting Archive.app/Contents/MacOS/MeetingArchive"
///
/// It exists because a menu-bar app is awkward to look at from a script, and
/// because setup is the part of this app that must not regress: the tour goes
/// through the real `Syncer` (archive, Granola via scripts/fake-granola.py,
/// first backup, Claude's config) exactly as the setup window does, then quits.
/// It only runs with a test home, so it can never touch a real archive, the
/// Keychain or Claude's real config.
@MainActor
enum Tour {
    static var folder: URL? {
        let environment = AppEnvironment.current
        guard environment.usesTestHome, let path = environment.variables["MEETING_ARCHIVE_TOUR"], !path.isEmpty
        else { return nil }
        return URL(fileURLWithPath: path)
    }

    static func run(into folder: URL) async {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let syncer = Syncer.shared
        let environment = syncer.environment
        let setupSize = NSSize(width: OnboardingView.size.width, height: OnboardingView.size.height)

        // 1. Setup as a new user first sees it.
        await capture(OnboardingView(start: .welcome), "1-setup-welcome", in: folder, size: setupSize)
        _ = syncer.useArchive(folder: environment.defaultArchiveURL.deletingLastPathComponent())
        syncer.refreshClaude(autoRepair: false)
        await capture(OnboardingView(start: .granola), "2-setup-granola", in: folder, size: setupSize)
        await capture(OnboardingView(start: .claude), "3-setup-claude", in: folder, size: setupSize)
        await capture(OnboardingView(start: .backups), "4-setup-backups", in: folder, size: setupSize)

        // 2. Do what the buttons do.
        var log: [String] = []
        log.append("bad key: \(await syncer.connectGranola(key: "grn_wrong"))")
        log.append("no plan: \(await syncer.connectGranola(key: "grn_noplan"))")
        log.append("good key: \(await syncer.connectGranola(key: "grn_test"))")
        await wait { !syncer.isSyncing && syncer.sources.contains { $0.source == "granola" && $0.lastOK != nil } }
        if let cloud = await CloudFolder.detect(environment) {
            log.append("backup folder: \(cloud.display)")
            do { try syncer.setBackupFolder(cloud.url) } catch { log.append("backup folder failed: \(errorText(error))") }
            await wait { !syncer.isBackingUp && (syncer.lastBackup != nil || syncer.backupError != nil) }
        }
        do { try syncer.connectClaude() } catch { log.append("claude failed: \(errorText(error))") }
        syncer.finishOnboarding(openAtLogin: true)
        await syncer.refresh()
        log.append("sources: \(syncer.sourceLines)")
        log.append("problems: \(syncer.problems.map(\.title))")
        log.append("backup: \(String(describing: syncer.lastBackup)) error: \(String(describing: syncer.backupError))")
        log.append("claude: \(syncer.claudeStatus)")
        log.append("entitlement: \(syncer.entitlement)")

        // 3. The app in use.
        await capture(OnboardingView(start: .done), "5-setup-done", in: folder, size: setupSize)
        await capture(SearchView(), "6-search-recent", in: folder, size: NSSize(width: 1040, height: 680))
        await capture(SearchView(initialQuery: "budget"), "7-search-results", in: folder, size: NSSize(width: 1040, height: 680))
        for (tab, name) in [(SettingsTab.sources, "sources"), (.backups, "backups"), (.claude, "assistant"),
                            (.privacy, "privacy"), (.general, "general"), (.license, "licence")] {
            syncer.settingsTab = tab
            await capture(SettingsView(), "8-settings-\(name)", in: folder, size: nil)
        }
        for state in [IconState.normal, .syncing, .attention] {
            if let png = MenuBarIcon.image(state, pulse: state == .syncing).tiffRepresentation
                .flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:]) {
                try? png.write(to: folder.appendingPathComponent("icon-\(state).png"))
            }
        }
        try? log.joined(separator: "\n").write(to: folder.appendingPathComponent("tour.log"), atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }

    private static func wait(seconds: Double = 30, until done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { try? await Task.sleep(nanoseconds: 100_000_000) }
    }

    private static func capture<Content: View>(_ view: Content, _ name: String, in folder: URL, size: NSSize?) async {
        let hosting = NSHostingView(rootView: view.environment(Syncer.shared))
        let size = size ?? hosting.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.center()
        window.orderFrontRegardless()
        // Let .task and .onAppear work run, and the first layout settle.
        try? await Task.sleep(nanoseconds: 900_000_000)
        hosting.layoutSubtreeIfNeeded()
        if let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("\(name).png"))
        }
        window.close()
    }
}
