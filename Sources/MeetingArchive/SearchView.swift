import AppKit
import ArchiveCore
import SwiftUI
import UniformTypeIdentifiers

/// The search window's state. The one place outside `Syncer` where the UI
/// reads the archive (MACOS_APP §4), and it only reads.
@MainActor
@Observable
final class SearchModel {
    struct Row: Identifiable, Equatable {
        let id: String
        let source: String
        let title: String
        let startUTC: String
        /// Search results: a snippet with matches in « ». Recent list: the one-line summary.
        let excerpt: String
    }

    var query = ""
    private(set) var rows: [Row] = []
    private(set) var meeting: MeetingRecord?
    private(set) var loaded = false
    @ObservationIgnored private var pending: Task<Void, Never>?

    var isSearching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    /// How many rows the list holds. Enough to scroll through without the
    /// window building thousands of rows; the label above the list says when
    /// there are more (`countLabel`), and searching reaches all of them.
    static let listLimit = 200
    static let searchLimit = 50

    func reload(_ store: ArchiveStore?, debounce: Bool = true) {
        pending?.cancel()
        let text = query.trimmingCharacters(in: .whitespaces)
        pending = Task {
            // Wait for a pause in typing, so each keystroke isn't its own query.
            if debounce { try? await Task.sleep(nanoseconds: 140_000_000) }
            guard !Task.isCancelled, let store else { return }
            var found: [Row] = []
            if text.isEmpty {
                // No search: the most recent meetings.
                found = ((try? await store.list(limit: Self.listLimit)) ?? []).map(Self.row)
            } else if text.contains("@"), !text.contains(" ") {
                // An email address finds every meeting with that person.
                found = ((try? await store.list(attendee: text, limit: Self.listLimit)) ?? []).map(Self.row)
            } else {
                found = ((try? await store.search(text, limit: Self.searchLimit)) ?? []).map {
                    Row(id: $0.id, source: $0.source, title: $0.title, startUTC: $0.startUTC, excerpt: $0.excerpt)
                }
            }
            guard !Task.isCancelled else { return }
            rows = found
            loaded = true
        }
    }

    private static func row(_ m: MeetingSummary) -> Row {
        Row(id: m.id, source: m.source, title: m.title, startUTC: m.startUTC, excerpt: m.shortSummary)
    }

    func select(_ id: String?, _ store: ArchiveStore?) {
        guard let id, let store else {
            meeting = nil
            return
        }
        Task { meeting = try? await store.meeting(id: id) }
    }
}

/// Find any meeting and read it (MACOS_APP §5.3). Read-only: there is no editing.
struct SearchView: View {
    @Environment(Syncer.self) private var syncer
    @State private var model: SearchModel
    @State private var selection: String?
    @FocusState private var searchFocused: Bool

    init(initialQuery: String = "") {
        let model = SearchModel()
        model.query = initialQuery
        _model = State(initialValue: model)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 330)
                .background(Brand.paperShade.ignoresSafeArea())
            Rectangle().fill(Brand.rule).frame(width: 0.5).ignoresSafeArea()
            Group {
                if let meeting = model.meeting {
                    MeetingDetail(meeting: meeting).id(meeting.id)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        let empty = model.rows.isEmpty && model.loaded && !model.isSearching
                        Text(empty ? "No meetings yet." : "Choose a meeting.")
                            .font(.serif(size: 27)).foregroundStyle(Brand.ink)
                        Text(empty ? "Connect Granola or import from Jamie in Settings, and your meetings will appear here."
                             : "Its summary and full transcript will show here.")
                            .font(.serif(size: 15)).lineSpacing(4).foregroundStyle(Brand.faded)
                            .frame(maxWidth: 420, alignment: .leading)
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 46)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Brand.paper.ignoresSafeArea())
        }
        .ignoresSafeArea(edges: .top)
        .onAppear {
            model.reload(syncer.store, debounce: false)
            searchFocused = true
        }
        .onChange(of: model.query) { model.reload(syncer.store) }
        .onChange(of: syncer.totalMeetings) { model.reload(syncer.store, debounce: false) }
        .onChange(of: selection) { model.select(selection, syncer.store) }
        .onChange(of: model.rows) {
            // Keep something on screen: the best match, or the newest meeting.
            if selection == nil || !model.rows.contains(where: { $0.id == selection }) {
                selection = model.rows.first?.id
            }
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search meetings, or type an email", text: $model.query)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    // Arrow keys walk the results without leaving the field:
                    // type, arrow down, read.
                    .onKeyPress(.downArrow) { move(1) }
                    .onKeyPress(.upArrow) { move(-1) }
                if !model.query.isEmpty {
                    Button {
                        model.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Brand.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .padding(.horizontal, 14)
            .padding(.top, 44)   // clear of the window's traffic lights
            .padding(.bottom, 12)

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                SmallCaps(countLabel)
                Spacer()
                // The archive's last half-year at a glance: how many meetings
                // a week, with this week in red.
                if !model.isSearching, syncer.weeklyMeetings.contains(where: { $0 > 0 }) {
                    Sparkline(values: syncer.weeklyMeetings, width: 84, height: 12)
                        .help("Meetings per week over the last six months")
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 6)

            if model.rows.isEmpty, model.loaded, model.isSearching {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Nothing found.").font(.serif(size: 15, .semibold)).foregroundStyle(Brand.ink)
                    Text("Search covers titles, summaries, notes and every word of every transcript.")
                        .font(.serif(size: 13))
                        .lineSpacing(3)
                        .foregroundStyle(Brand.faded)
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                // Rows draw their own selection instead of using List's. The
                // system sidebar style dims every title when the window isn't
                // frontmost, and this window is often read beside another app.
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 1) {
                            ForEach(model.rows) { row in
                                ResultRow(row: row, highlight: model.isSearching, selected: row.id == selection)
                                    .contentShape(Rectangle())
                                    .onTapGesture { selection = row.id }
                                    .id(row.id)
                                    // A tap gesture on a stack is invisible
                                    // to VoiceOver: no role, no action, and
                                    // each line read as a separate fragment.
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel("\(row.title), \(Format.meetingDate(row.startUTC))")
                                    .accessibilityAddTraits(row.id == selection ? [.isButton, .isSelected] : .isButton)
                                    .accessibilityAction { selection = row.id }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 12)
                    }
                    .onChange(of: selection) {
                        if let selection { proxy.scrollTo(selection) }
                    }
                }
            }
        }
    }

    /// What the list is showing, including when it isn't everything. The list
    /// holds the newest 200 meetings, or the best 50 matches; unlabelled, an
    /// archive of 3,000 looked as if it ended last spring.
    private var countLabel: String {
        if model.isSearching {
            return model.rows.count >= SearchModel.searchLimit ? "Best \(SearchModel.searchLimit) matches"
                : Format.count(model.rows.count, "result")
        }
        if syncer.totalMeetings > model.rows.count, model.rows.count >= SearchModel.listLimit {
            return "Newest \(SearchModel.listLimit) of \(syncer.totalMeetings.formatted())"
        }
        return Format.count(syncer.totalMeetings, "meeting")
    }

    private func move(_ by: Int) -> KeyPress.Result {
        guard !model.rows.isEmpty else { return .ignored }
        let current = model.rows.firstIndex { $0.id == selection } ?? -1
        selection = model.rows[min(max(current + by, 0), model.rows.count - 1)].id
        return .handled
    }
}

private struct ResultRow: View {
    let row: SearchModel.Row
    let highlight: Bool
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(row.title)
                    .font(.serif(size: 14.5, selected ? .semibold : .regular))
                    .foregroundStyle(Brand.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(Format.shortDate(row.startUTC))
                    .font(.serif(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(Brand.faded)
            }
            if !row.excerpt.isEmpty {
                Text(Self.excerpt(row.excerpt, highlight: highlight))
                    .font(.serif(size: 12.5))
                    .lineSpacing(2)
                    .foregroundStyle(Brand.faded)
                    .lineLimit(2)
            }
            SourceBadge(source: row.source)
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? Brand.ink.opacity(0.07) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        // The one mark of selection besides the tint: a red rule in the margin.
        .overlay(alignment: .leading) {
            if selected { Rectangle().fill(Brand.red).frame(width: 2).padding(.vertical, 7) }
        }
    }

    /// Turn the store's «match» markers into highlighted text.
    static func excerpt(_ text: String, highlight: Bool) -> AttributedString {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        guard highlight else { return AttributedString(flat) }
        var out = AttributedString()
        for (n, piece) in flat.components(separatedBy: "«").enumerated() {
            guard n > 0, let close = piece.range(of: "»") else {
                out += AttributedString(piece)
                continue
            }
            var match = AttributedString(String(piece[..<close.lowerBound]))
            // The found words in ink among grey: emphasis by weight, the way
            // print does it, with no highlighter.
            match.foregroundColor = Brand.ink
            match.font = .serif(size: 12.5, .semibold)
            out += match
            out += AttributedString(String(piece[close.upperBound...]))
        }
        return out
    }
}

private struct MeetingDetail: View {
    let meeting: MeetingRecord

    enum Section: String, CaseIterable, Identifiable {
        case summary = "Summary", notes = "Notes", tasks = "Tasks", transcript = "Transcript"
        var id: String { rawValue }
    }

    @State private var section: Section = .transcript
    @State private var finder = TextFinder()
    @State private var copied = false

    private var sections: [Section] {
        Section.allCases.filter { !text(for: $0).isEmpty }
    }

    private func text(for section: Section) -> String {
        switch section {
        case .summary:
            return [meeting.shortSummary, meeting.summary]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                .joined(separator: "\n\n")
        case .notes: return meeting.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        case .tasks: return meeting.tasks.trimmingCharacters(in: .whitespacesAndNewlines)
        case .transcript: return meeting.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle().fill(Brand.rule).frame(height: 0.5)
            if sections.isEmpty {
                Text("Nothing was recorded for this meeting: no summary, notes or transcript.")
                    .font(.serif(size: 15)).foregroundStyle(Brand.faded)
                    .padding(28)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                MeetingTextView(text: MeetingText.render(text(for: section), transcript: section == .transcript),
                                finder: finder)
            }
        }
        .onAppear { section = sections.first ?? .transcript }
        // ⌘F opens the find bar over whatever is showing (MACOS_APP §5.3). A
        // menu-bar app shows no Edit menu to carry the shortcut, so it's here.
        .background {
            Button("Find") { finder.show() }
                .keyboardShortcut("f", modifiers: .command)
                .hidden()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(meeting.title)
                .font(.serif(size: 27))
                .foregroundStyle(Brand.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            // One line of facts in words, with no icons: when, how long, from where.
            Text(facts)
                .font(.serif(size: 13.5).italic())
                .foregroundStyle(Brand.faded)
                .fixedSize(horizontal: false, vertical: true)
            if !meeting.attendees.isEmpty {
                Text("With " + meeting.attendees.map { $0.name ?? $0.email }.joined(separator: ", "))
                    .font(.serif(size: 13.5))
                    .foregroundStyle(Brand.faded)
                    .lineLimit(2)
                    .help(meeting.attendees.map(\.display).joined(separator: "\n"))
            }
            if meeting.incomplete {
                // SPEC's note for meetings the provider shortened.
                Text("The provider withheld part of this meeting (for example because of plan limits), so content may be shortened.")
                    .font(.serif(size: 13))
                    .foregroundStyle(Brand.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // One line when there is room; the actions drop to a line of
            // their own when there isn't (a narrow window, or a note-taker
            // with a long name), instead of being pushed out of sight.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    sectionTabs
                    Spacer()
                    actions
                }
                VStack(alignment: .leading, spacing: 8) {
                    sectionTabs
                    HStack(alignment: .firstTextBaseline, spacing: 16) { actions }
                }
            }
            .padding(.top, 10)
        }
        .padding(.horizontal, 28)
        .padding(.top, 46)
        .padding(.bottom, 14)
    }

    @ViewBuilder private var sectionTabs: some View {
                if sections.count > 1 {
                    // Words, with a red rule under the one being read. A
                    // segmented control here would be the only blue on the page.
                    HStack(alignment: .firstTextBaseline, spacing: 18) {
                        ForEach(sections) { item in
                            Button(item.rawValue) { section = item }
                                .buttonStyle(.plain)
                                .font(.serif(size: 14))
                                .foregroundStyle(section == item ? Brand.ink : Brand.faded)
                                .padding(.bottom, 4)
                                .overlay(alignment: .bottom) {
                                    if section == item { Rectangle().fill(Brand.red).frame(height: 1.5) }
                                }
                                .contentShape(Rectangle())
                                .accessibilityAddTraits(section == item ? .isSelected : [])
                        }
                    }
                    .fixedSize()
                }
    }

    @ViewBuilder private var actions: some View {
                if let url = meeting.url.flatMap(URL.init(string:)), url.scheme == "https" {
                    Button("Open in \(meeting.source.prefix(1).uppercased() + meeting.source.dropFirst())") {
                        NSWorkspace.shared.open(url)
                    }
                    .buttonStyle(QuietButtonStyle())
                }
                Button(copied ? "Copied" : "Copy transcript") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(meeting.transcript, forType: .string)
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_600_000_000)
                        copied = false
                    }
                }
                .buttonStyle(QuietButtonStyle())
                .disabled(meeting.transcript.isEmpty)
                Button("Export…") { export() }
                    .buttonStyle(QuietButtonStyle())
                    .help("Export as Markdown")
    }

    private var facts: String {
        var parts = [Format.meetingDate(meeting.startUTC)]
        if let duration = Format.duration(from: meeting.startUTC, to: meeting.endUTC) { parts.append(duration) }
        parts.append("from " + meeting.source.prefix(1).uppercased() + meeting.source.dropFirst())
        parts.append(contentsOf: meeting.tags)
        return parts.joined(separator: " · ")
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = MarkdownExport.fileName(for: meeting) + ".md"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? MarkdownExport.render(meeting).write(to: url, atomically: true, encoding: .utf8)
    }
}

// MARK: - Text

/// Opens the find bar of the text view currently showing.
@MainActor
final class TextFinder {
    weak var textView: NSTextView?

    func show() {
        guard let textView else { return }
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        textView.window?.makeFirstResponder(textView)
        textView.performTextFinderAction(item)
    }
}

/// A text view that keeps its lines to a readable length. Past about seventy
/// characters the eye loses its place returning to the next line, so in a wide
/// window the text stays a column and the rest is left as margin.
private final class MeasureTextView: NSTextView {
    static let measure: CGFloat = 660

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard let container = textContainer else { return }
        let width = min(Self.measure, max(200, newSize.width - 2 * textContainerInset.width))
        if abs(container.size.width - width) > 0.5 {
            container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        }
    }
}

/// An AppKit text view for meeting text. SwiftUI's `Text` lays out an hour-long
/// transcript slowly and has no find bar; NSTextView handles both.
private struct MeetingTextView: NSViewRepresentable {
    let text: NSAttributedString
    let finder: TextFinder

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        let view = MeasureTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        // The view tracks the window; the container (the lines) does not.
        view.textContainer?.widthTracksTextView = false
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 23, height: 18)
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        scroll.documentView = view
        finder.textView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.attributedString() != text else { return }
        view.textStorage?.setAttributedString(text)
        view.scroll(.zero)
        finder.textView = view
    }
}

/// Builds the styled text for a section.
@MainActor
enum MeetingText {
    /// New York at a given size and weight: the system font, serif design.
    private static func serif(_ size: CGFloat, _ weight: NSFont.Weight = .regular, italic: Bool = false) -> NSFont {
        var descriptor = NSFont.systemFont(ofSize: size, weight: weight).fontDescriptor
        descriptor = descriptor.withDesign(.serif) ?? descriptor
        if italic { descriptor = descriptor.withSymbolicTraits(.italic) }
        return NSFont(descriptor: descriptor, size: size) ?? .systemFont(ofSize: size, weight: weight)
    }

    private static let body = serif(15)
    private static let speakerFont = serif(15, .semibold)
    /// Times are figures to glance at, not read: smaller, grey, fixed-width so
    /// they line up down the page.
    private static let timeFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)

    static func render(_ text: String, transcript: Bool) -> NSAttributedString {
        transcript ? renderTranscript(text) : renderMarkdown(text)
    }

    /// Set like a script (MACOS_APP §5.3): times small and grey, speakers in
    /// semibold, so a long conversation can be scanned by who spoke when. The
    /// text itself is untouched, so Copy and ⌘F see exactly what is archived.
    private static func renderTranscript(_ text: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = 9
        paragraph.lineSpacing = 4
        // Wrapped lines hang under the speaker, not under the timestamp.
        paragraph.headIndent = 20
        let base: [NSAttributedString.Key: Any] = [.font: body, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph]
        for line in text.components(separatedBy: "\n") {
            if !out.string.isEmpty { out.append(NSAttributedString(string: "\n", attributes: base)) }
            // "[HH:MM:SS - HH:MM:SS] Speaker: text" (SPEC §4.2)
            guard line.hasPrefix("["), let close = line.range(of: "] "),
                  let colon = line.range(of: ": ", range: close.upperBound..<line.endIndex)
            else {
                out.append(NSAttributedString(string: line, attributes: base))
                continue
            }
            var dim = base
            dim[.font] = timeFont
            // Secondary, not tertiary: tertiary is under 2:1 on paper, and a
            // time is still something people look for.
            dim[.foregroundColor] = NSColor.secondaryLabelColor
            var speaker = base
            speaker[.font] = speakerFont
            out.append(NSAttributedString(string: String(line[..<close.upperBound]), attributes: dim))
            out.append(NSAttributedString(string: String(line[close.upperBound..<colon.upperBound]), attributes: speaker))
            out.append(NSAttributedString(string: String(line[colon.upperBound...]), attributes: base))
        }
        return out
    }

    /// Just enough Markdown for AI summaries: headings, bullets, checkboxes,
    /// bold, italic and code. Anything else is shown as written.
    private static func renderMarkdown(_ text: String) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for raw in text.components(separatedBy: "\n") {
            let indent = raw.prefix { $0 == " " || $0 == "\t" }.count
            var line = raw.trimmingCharacters(in: .whitespaces)
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 4
            paragraph.paragraphSpacing = 7
            var font = body

            let hashes = line.prefix { $0 == "#" }.count
            if (1...6).contains(hashes), line.dropFirst(hashes).hasPrefix(" ") {
                line = String(line.dropFirst(hashes + 1))
                // Headings as Tufte sets them: larger for the first level,
                // italic below it, and never bold.
                font = hashes <= 1 ? serif(21) : serif(hashes == 2 ? 17.5 : 15.5, italic: true)
                paragraph.paragraphSpacingBefore = out.length == 0 ? 0 : 14
                paragraph.paragraphSpacing = 6
            } else {
                var bullet: String?
                for (marker, glyph) in [("- [ ] ", "☐"), ("- [x] ", "☑"), ("- [X] ", "☑"), ("[ ] ", "☐"), ("[x] ", "☑"),
                                        ("- ", "•"), ("* ", "•"), ("+ ", "•")] where line.hasPrefix(marker) {
                    line = String(line.dropFirst(marker.count))
                    bullet = glyph
                    break
                }
                if let bullet {
                    let level = CGFloat(indent / 2)
                    line = "\(bullet)\t\(line)"
                    paragraph.firstLineHeadIndent = 4 + level * 18
                    paragraph.headIndent = 22 + level * 18
                    paragraph.tabStops = [NSTextTab(textAlignment: .left, location: 22 + level * 18)]
                    paragraph.paragraphSpacing = 3
                }
            }
            if out.length > 0 { out.append(NSAttributedString(string: "\n")) }
            out.append(inline(line, font: font, paragraph: paragraph))
        }
        return out
    }

    private static func inline(_ line: String, font: NSFont, paragraph: NSParagraphStyle) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard let parsed = try? NSAttributedString(markdown: line, options: options) else {
            return NSAttributedString(string: line, attributes: [.font: font, .foregroundColor: NSColor.labelColor,
                                                                 .paragraphStyle: paragraph])
        }
        let out = NSMutableAttributedString(string: parsed.string, attributes: [
            .font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph,
        ])
        // The parser marks emphasis as intents, which AppKit doesn't draw by
        // itself; turn them into fonts.
        parsed.enumerateAttribute(.inlinePresentationIntent, in: NSRange(location: 0, length: parsed.length)) { value, range, _ in
            guard let raw = value as? UInt else { return }
            let intent = InlinePresentationIntent(rawValue: raw)
            var styled = font
            if intent.contains(.code) {
                styled = NSFont.monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular)
            } else {
                var traits: NSFontDescriptor.SymbolicTraits = font.fontDescriptor.symbolicTraits
                if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
                if intent.contains(.emphasized) { traits.insert(.italic) }
                styled = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(traits), size: font.pointSize) ?? font
            }
            out.addAttribute(.font, value: styled, range: range)
        }
        return out
    }
}
