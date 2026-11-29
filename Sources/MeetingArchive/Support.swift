import AppKit
import ArchiveCore
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI
import UserNotifications

// MARK: - Look
//
// The app is designed after Edward Tufte's books: warm paper, black ink, serif
// text, notes in the margin, small word-sized graphics, and one red used only
// where it means something. No gradients, glows, shadowed cards or decorative
// icons; if a mark doesn't tell the reader something, it isn't drawn.
//
// Controls that do something a Mac user already knows (text fields, toggles,
// pickers, the Settings form, menus, find bar) are the system's own, untouched.
// Only the surfaces that are the app's own writing (setup, the reading window)
// carry the paper-and-ink look.

enum Brand {
    private static func dynamic(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let c = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }

    /// #fffff8, the off-white of Tufte's pages; in dark mode a warm near-black
    /// rather than the system's blue-grey.
    static let paper = dynamic(light: (1.0, 1.0, 0.973), dark: (0.086, 0.084, 0.078))
    /// A shade darker, for the list beside the reading pane.
    static let paperShade = dynamic(light: (0.965, 0.961, 0.925), dark: (0.118, 0.115, 0.106))
    static let ink = dynamic(light: (0.067, 0.067, 0.067), dark: (0.878, 0.870, 0.840))
    /// Secondary text: ink, thinned. 0.62 keeps 12 pt text above 4.5:1 on
    /// paper. With "Increase contrast" on in Accessibility it is thinned much
    /// less, and hairlines are drawn firmly: that setting is someone saying
    /// grey-on-cream is hard for them to read.
    static var faded: Color { ink.opacity(moreContrast ? 0.88 : 0.62) }
    static var rule: Color { ink.opacity(moreContrast ? 0.5 : 0.16) }
    private static var moreContrast: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    /// The one colour. Marks the current step, the newest point of a sparkline
    /// and a failure: places where the eye should land first.
    static let red = dynamic(light: (0.63, 0.07, 0.07), dark: (0.90, 0.38, 0.33))
}

extension Font {
    /// New York, the system's serif, at a fixed size. Fixed, because the
    /// setup page is a composed page (a column and a margin in a window that
    /// doesn't resize), and macOS has no system-wide text size for it to follow.
    static func serif(size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .serif)
    }
}

/// A letterspaced capital label: the run-in heading of a margin note.
struct SmallCaps: View {
    let text: String
    var color: Color = Brand.faded

    init(_ text: String, color: Color = Brand.faded) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text.uppercased())
            .font(.serif(size: 10.5, .medium))
            .tracking(1.3)
            .foregroundStyle(color)
    }
}

/// A note set in the margin beside what it explains, where Tufte puts them:
/// the reader finds the answer to "where does this go?" next to the question,
/// not behind a link.
struct MarginNote: View {
    let label: String
    let text: String

    init(_ label: String, _ text: String) {
        self.label = label
        self.text = text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SmallCaps(label)
            Text(text)
                .font(.serif(size: 12))
                .lineSpacing(3)
                .foregroundStyle(Brand.ink.opacity(0.78))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A word-sized line of numbers: the last half-year of meetings per week, say.
/// The newest point is marked in red, and nothing else is drawn: no axes, no
/// frame, no fill.
struct Sparkline: View {
    let values: [Int]
    var width: CGFloat = 96
    var height: CGFloat = 14

    var body: some View {
        Canvas { context, size in
            guard values.count > 1, let top = values.max(), top > 0 else { return }
            let step = size.width / CGFloat(values.count - 1)
            // Inset by the dot's radius so the newest point isn't clipped.
            func point(_ index: Int) -> CGPoint {
                CGPoint(x: min(CGFloat(index) * step, size.width - 2),
                        y: 2 + (size.height - 4) * (1 - CGFloat(values[index]) / CGFloat(top)))
            }
            var line = Path()
            line.move(to: point(0))
            for index in values.indices.dropFirst() { line.addLine(to: point(index)) }
            context.stroke(line, with: .color(Brand.ink.opacity(0.7)), style: StrokeStyle(lineWidth: 0.9, lineJoin: .round))
            let last = point(values.count - 1)
            context.fill(Path(ellipseIn: CGRect(x: last.x - 1.8, y: last.y - 1.8, width: 3.6, height: 3.6)),
                         with: .color(Brand.red))
        }
        .frame(width: width, height: height)
        .accessibilityLabel("Meetings per week, last \(values.count) weeks; \(values.last ?? 0) this week")
    }
}

/// The one thing to do next: ink on paper, the shape of the system's large
/// buttons. Its own style rather than `.borderedProminent` because that takes
/// the user's accent colour, and in this design colour is reserved for meaning.
struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Brand.paper)
            .padding(.horizontal, 18)
            .frame(minWidth: 96, minHeight: 32)
            .background(Brand.ink, in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.3)
            .contentShape(Capsule())
    }
}

/// A lesser action, set as an underlined word the way a link is in print.
struct QuietButtonStyle: ButtonStyle {
    /// 13 beside body text; 12 in a margin note.
    var size: CGFloat = 13
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.serif(size: size))
            // 0.6: the underline is what says "this is a link" (there is no
            // blue), so it has to be visible in its own right.
            .underline(true, color: Brand.ink.opacity(0.6))
            .foregroundStyle(Brand.ink.opacity(isEnabled ? (configuration.isPressed ? 0.5 : 0.85) : 0.35))
            .contentShape(Rectangle())
    }
}

/// A source's name, in small capitals. No coloured pill: the name is the information.
struct SourceBadge: View {
    let source: String

    var body: some View {
        SmallCaps(source)
    }
}

/// A result in one line: what happened, with a tick, or what went wrong, in red.
struct ResultLine: View {
    /// True inside the Settings form, which is set in the system's own type
    /// and colours like every other Mac's settings.
    var system = false
    let ok: Bool
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(ok ? "✓" : "✕")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(ok ? (system ? Color.primary : Brand.ink) : Brand.red)
            Text(text)
                .font(system ? .callout : .serif(size: 13))
                .foregroundStyle(ok ? (system ? Color.primary : Brand.ink) : Brand.red)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Words

enum Format {
    /// "just now", "4 min ago", "2 hr ago", then the weekday, then the date.
    static func relative(_ date: Date, now: Date = Date()) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60)) min ago" }
        if seconds < 86_400 { return "\(Int(seconds / 3600)) hr ago" }
        if seconds < 6 * 86_400 { return weekday(date) }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    /// "1 meeting", "2,941 meetings": the number grouped, the noun agreeing.
    static func count(_ n: Int, _ noun: String) -> String {
        "\(n.formatted()) \(noun)\(n == 1 ? "" : "s")"
    }

    /// For "hasn't synced since …": "Monday" within the week, then "Nov 8".
    /// A bare weekday stops meaning anything once there has been another one.
    static func since(_ date: Date, now: Date = Date()) -> String {
        now.timeIntervalSince(date) < 6 * 86_400
            ? date.formatted(.dateTime.weekday(.wide))
            : date.formatted(.dateTime.month(.abbreviated).day())
    }

    static func weekday(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated))
    }

    static func date(utc: String) -> Date? { Timestamp(iso: utc)?.date }

    /// "Thu, Mar 5, 2026 at 1:30 PM"
    static func meetingDate(_ utc: String) -> String {
        guard let date = date(utc: utc) else { return utc }
        return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year().hour().minute())
    }

    /// "Mar 5" this year, "Mar 5, 2025" otherwise: for result rows.
    static func shortDate(_ utc: String) -> String {
        guard let date = date(utc: utc) else { return utc }
        let sameYear = Calendar.current.component(.year, from: date) == Calendar.current.component(.year, from: Date())
        return sameYear ? date.formatted(.dateTime.month(.abbreviated).day())
            : date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    static func duration(from start: String, to end: String?) -> String? {
        guard let end, let a = date(utc: start), let b = date(utc: end), b > a else { return nil }
        let minutes = Int((b.timeIntervalSince(a) / 60).rounded())
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) hr \(minutes % 60) min"
    }

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    /// A path with the home folder shown as ~.
    static func path(_ path: String) -> String {
        (path as NSString).abbreviatingWithTildeInPath
    }
}

// MARK: - Menu-bar icon

enum IconState {
    case normal, syncing, attention
}

enum MenuBarIcon {
    /// A monochrome template glyph with three states and nothing else
    /// (MACOS_APP §5.2): the box; the box pulsing while work is in flight; the
    /// box with a small badge when something needs attention.
    static func image(_ state: IconState, pulse: Bool) -> NSImage {
        let name = state == .syncing && pulse ? "archivebox.fill" : "archivebox"
        let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: AppInfo.name)?
            .withSymbolConfiguration(configuration) else { return NSImage() }
        guard state == .attention else {
            base.isTemplate = true
            return base
        }
        let size = NSSize(width: base.size.width + 4, height: base.size.height + 3)
        let image = NSImage(size: size)
        image.lockFocus()
        base.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
        let dot = NSRect(x: size.width - 7.5, y: size.height - 7.5, width: 7, height: 7)
        // Clear a ring around the badge first, so it reads as separate from
        // the box at menu-bar size.
        NSGraphicsContext.current?.compositingOperation = .clear
        NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        NSColor.black.setFill()
        NSBezierPath(ovalIn: dot).fill()
        image.unlockFocus()
        image.isTemplate = true
        return image
    }
}

// MARK: - Notifications

/// Posts the few notifications the app ever sends (MACOS_APP §6.5).
enum Notifier {
    /// UNUserNotificationCenter needs a real app bundle; it traps when the
    /// binary is run straight from the build folder.
    /// With a test home (drills, UI checks) nothing may reach the real system:
    /// no permission prompt, no real notification.
    private static var available: Bool {
        Bundle.main.bundleIdentifier != nil && !AppEnvironment.current.usesTestHome
    }

    static func requestPermission() {
        guard available else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(_ body: String) {
        guard available else {
            NSLog("Meeting Archive: %@", body)
            return
        }
        let content = UNMutableNotificationContent()
        content.title = AppInfo.name
        content.body = body
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

// MARK: - Launch at login

enum LoginItem {
    /// Never with a test home: a drill must not register a real login item.
    private static var available: Bool {
        Bundle.main.bundleIdentifier != nil && !AppEnvironment.current.usesTestHome
    }

    static var isEnabled: Bool {
        available && SMAppService.mainApp.status == .enabled
    }

    enum State: Equatable {
        /// macOS will open the app at login.
        case on
        /// Registered, but switched off in System Settings → Login Items, or
        /// waiting there for the user's approval.
        case needsApproval
        case off
        /// A test home: nothing is ever registered.
        case notApplicable
    }

    /// What is true, as opposed to what was asked for.
    static var state: State {
        guard available else { return .notApplicable }
        switch SMAppService.mainApp.status {
        case .enabled: return .on
        case .requiresApproval: return .needsApproval
        default: return .off
        }
    }

    static func openSystemSettings() {
        guard available else { return }
        SMAppService.openSystemSettingsLoginItems()
    }

    static func setEnabled(_ enabled: Bool) {
        guard available else { return }
        // Best effort. Registration fails for an app that isn't properly signed
        // or isn't in Applications yet; the toggle in Settings then simply
        // stays off, which is the truth.
        if enabled {
            try? SMAppService.mainApp.register()
        } else {
            try? SMAppService.mainApp.unregister()
        }
    }
}

// MARK: - Global shortcut

/// ⌥⌘M opens search from anywhere (MACOS_APP §5.3).
///
/// Carbon's RegisterEventHotKey, old as it is, remains the only way to get a
/// global shortcut without asking for Accessibility permission, which a
/// "five minutes to set up" app must not ask for.
@MainActor
final class HotKey {
    static let shared = HotKey()
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    var action: (() -> Void)?

    func register() {
        guard hotKey == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            // Carbon delivers hot keys on the main thread.
            MainActor.assumeIsolated { HotKey.shared.action?() }
            return noErr
        }, 1, &spec, nil, &handler)
        let id = EventHotKeyID(signature: OSType(0x4D41_5243), id: 1)   // 'MARC'
        RegisterEventHotKey(UInt32(kVK_ANSI_M), UInt32(optionKey | cmdKey), id, GetApplicationEventTarget(), 0, &hotKey)
    }
}

// MARK: - Windows

/// The setup and search windows. Plain AppKit windows hosting SwiftUI, because
/// a menu-bar app has to open them from places a SwiftUI scene can't be opened
/// from: at launch, and from the global shortcut.
@MainActor
final class WindowManager {
    static let shared = WindowManager()
    private var onboarding: NSWindow?
    private var search: NSWindow?

    private func present(_ window: NSWindow) {
        // A menu-bar app is never frontmost on its own; without this the
        // window opens behind whatever the user was doing.
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func showOnboarding() {
        if onboarding == nil {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: OnboardingView.size),
                                  styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = "Set Up Meeting Archive"   // hidden, but read out by VoiceOver and shown in Mission Control
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isMovableByWindowBackground = true
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: OnboardingView().environment(Syncer.shared))
            window.center()
            onboarding = window
        }
        if let onboarding { present(onboarding) }
    }

    func closeOnboarding() {
        onboarding?.close()
        onboarding = nil
    }

    func showSearch() {
        if search == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 680),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.title = "Meetings"
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.minSize = NSSize(width: 780, height: 460)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: SearchView().environment(Syncer.shared))
            window.center()
            // Saved under the app's own settings, which a test home must leave alone.
            if !AppEnvironment.current.usesTestHome { window.setFrameAutosaveName("MeetingArchiveSearch") }
            search = window
        }
        if let search { present(search) }
    }
}

// MARK: - Folders

/// A cloud-synced folder found on this Mac, offered as the backup destination.
struct CloudFolder: Equatable {
    /// "Google Drive → My Drive/Meeting Archive Backups"
    let display: String
    let url: URL

    static let folderName = "Meeting Archive Backups"

    /// The first cloud drive under ~/Library/CloudStorage, where macOS mounts
    /// Google Drive, Dropbox, OneDrive and Box (MACOS_APP §5.1, step 4).
    static func detect(_ environment: AppEnvironment) -> CloudFolder? {
        // The App Store build can't look in another folder until the user
        // has picked it; setup then opens the Open panel there instead.
        guard !environment.sandboxed else { return nil }
        let root = environment.cloudStorageURL
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { !$0.hasPrefix(".") }.sorted()
        for name in names {
            let drive = root.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: drive.path, isDirectory: &isDirectory), isDirectory.boolValue
            else { continue }
            // The folder is "GoogleDrive-you@example.com"; show the service, not the account.
            let service: String
            switch name.split(separator: "-").first.map(String.init) ?? name {
            case "GoogleDrive": service = "Google Drive"
            case "OneDrive": service = "OneDrive"
            case "Dropbox": service = "Dropbox"
            case "Box": service = "Box"
            case let other: service = other
            }
            // Google Drive's own files live one level down, in "My Drive";
            // a folder beside it is not synced.
            let myDrive = drive.appendingPathComponent("My Drive")
            if FileManager.default.fileExists(atPath: myDrive.path) {
                return CloudFolder(display: "\(service) → My Drive/\(folderName)", url: myDrive.appendingPathComponent(folderName))
            }
            return CloudFolder(display: "\(service) → \(folderName)", url: drive.appendingPathComponent(folderName))
        }
        return nil
    }
}

@MainActor
enum Panels {
    static func chooseFolder(prompt: String, message: String, start: URL? = nil, canCreate: Bool = true) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = canCreate
        panel.prompt = prompt
        panel.message = message
        panel.directoryURL = start
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func chooseFile(prompt: String, message: String, extensions: [String], start: URL? = nil) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) }
        panel.prompt = prompt
        panel.message = message
        panel.directoryURL = start
        NSApp.activate(ignoringOtherApps: true)
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}

import UniformTypeIdentifiers
