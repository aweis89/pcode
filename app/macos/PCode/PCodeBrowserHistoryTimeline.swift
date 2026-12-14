import AppKit
import Combine
import SwiftUI

// MARK: - Model

/// The History window's timeline: a profile's history, most recent first, grouped by the
/// calendar day of each page's last visit. History keeps one entry per URL, so a page shows
/// once, under the day it was last visited. Pure, so grouping and search are testable.
enum PCodeBrowserHistoryTimeline {
    struct Day: Identifiable, Equatable {
        /// Midnight at the start of the day, in the calendar used to group.
        let start: Date
        let title: String
        let entries: [PCodeBrowserHistoryEntry]
        var id: Date { start }
    }

    /// Entries matching `query`, newest first, in one group per day.
    static func days(_ entries: [PCodeBrowserHistoryEntry], query: String = "", now: Date = Date(),
                     calendar: Calendar = .current, locale: Locale = .current) -> [Day] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let sorted = entries
            .filter { matches($0, terms: terms) }
            .sorted { ($0.lastVisit, $1.url) > ($1.lastVisit, $0.url) }
        var days: [Day] = []
        var current: (start: Date, entries: [PCodeBrowserHistoryEntry])?
        for entry in sorted {
            let start = calendar.startOfDay(for: entry.lastVisit)
            if let open = current, open.start == start {
                current?.entries.append(entry)
                continue
            }
            if let open = current {
                days.append(Day(start: open.start, title: dayTitle(open.start, now: now, calendar: calendar, locale: locale),
                                entries: open.entries))
            }
            current = (start, [entry])
        }
        if let open = current {
            days.append(Day(start: open.start, title: dayTitle(open.start, now: now, calendar: calendar, locale: locale),
                            entries: open.entries))
        }
        return days
    }

    /// "Today", "Yesterday", "Monday, December 8", or with the year once it isn't this year's.
    static func dayTitle(_ day: Date, now: Date = Date(), calendar: Calendar = .current,
                         locale: Locale = .current) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(day, inSameDayAs: yesterday) { return "Yesterday" }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = locale
        let sameYear = calendar.component(.year, from: day) == calendar.component(.year, from: now)
        formatter.setLocalizedDateFormatFromTemplate(sameYear ? "EEEEMMMMd" : "EEEEMMMMdy")
        return formatter.string(from: day)
    }

    /// Every term must appear in the title or the address (scheme and `www.` aside).
    static func matches(_ entry: PCodeBrowserHistoryEntry, terms: [String]) -> Bool {
        let fields = [entry.title, PCodeBrowserHistory.displayURL(entry.url)]
        return terms.allSatisfy { term in fields.contains { $0.localizedCaseInsensitiveContains(term) } }
    }

    /// The host shown under a row's title, without `www.`.
    static func host(_ url: String) -> String {
        PCodeBrowserRegistry.siteFolder(url) ?? PCodeBrowserHistory.displayURL(url)
    }

    static func displayTitle(_ entry: PCodeBrowserHistoryEntry) -> String {
        let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? PCodeBrowserHistory.displayURL(entry.url) : title
    }
}

// MARK: - Window

/// The History window (⌘Y): one per app, showing one browser profile's history at a time.
@MainActor
final class PCodeBrowserHistoryWindow: NSObject, NSWindowDelegate {
    private static var current: PCodeBrowserHistoryWindow?

    private let window: NSWindow
    let model: PCodeBrowserHistoryModel

    /// Opens (or brings forward) the History window on `profileID`'s history.
    static func show(workspace: PCodeWorkspace, profileID: UUID? = nil) {
        let profile = profileID ?? workspace.displayedBrowserStore.activeTab.historyProfileID
        if let current {
            current.model.profileID = profile
            current.window.makeKeyAndOrderFront(nil)
            return
        }
        let controller = PCodeBrowserHistoryWindow(workspace: workspace, profileID: profile)
        current = controller
        controller.window.center()
        controller.window.makeKeyAndOrderFront(nil)
    }

    private init(workspace: PCodeWorkspace, profileID: UUID) {
        model = PCodeBrowserHistoryModel(workspace: workspace, profileID: profileID)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 640),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "History"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 420, height: 360)
        window.setFrameAutosaveName("PCodeBrowserHistory")
        window.contentViewController = NSHostingController(rootView: PCodeBrowserHistoryView(model: model))
        window.delegate = self
    }

    func windowWillClose(_ notification: Notification) {
        if Self.current === self { Self.current = nil }
    }
}

/// What the History window shows and does, apart from layout.
@MainActor
final class PCodeBrowserHistoryModel: ObservableObject {
    @Published var profileID: UUID { didSet { if profileID != oldValue { reload() } } }
    @Published var query = ""
    @Published private(set) var entries: [PCodeBrowserHistoryEntry] = []

    private weak var workspace: PCodeWorkspace?
    private let history: PCodeBrowserHistory
    private var observer: NSObjectProtocol?

    init(workspace: PCodeWorkspace, profileID: UUID) {
        self.workspace = workspace
        self.profileID = profileID
        history = workspace.globalBrowserStore.history
        observer = NotificationCenter.default.addObserver(
            forName: PCodeBrowserHistory.didChangeNotification, object: history, queue: .main
        ) { [weak self] note in
            let changed = note.userInfo?["profileID"] as? UUID
            MainActor.assumeIsolated {
                guard let self, changed == nil || changed == self.profileID else { return }
                self.reload()
            }
        }
        reload()
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    var profiles: [PCodeBrowserProfile] { workspace?.globalBrowserStore.settings.profiles ?? [] }

    var days: [PCodeBrowserHistoryTimeline.Day] {
        PCodeBrowserHistoryTimeline.days(entries, query: query.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func reload() {
        entries = history.entries(profileID: profileID)
    }

    /// A click loads the page in the Browser's current tab when it browses as this profile;
    /// Cmd-click (or a tab in another profile) opens a new tab in this profile.
    func open(_ entry: PCodeBrowserHistoryEntry, newTab: Bool) {
        guard let workspace, let url = URL(string: entry.url) else { return }
        let current = workspace.displayedBrowserStore.activeTab
        if !newTab, !current.isClosed, current.historyProfileID == profileID {
            current.open(url)
            workspace.browserRegistry.refresh()
            workspace.showBrowserTab(current.id)
            return
        }
        let tab = workspace.globalBrowserStore.newTab(profileID: profileID)
        tab.open(url)
        workspace.browserRegistry.refresh()
        workspace.showBrowserTab(tab.id)
    }

    func delete(_ entries: [PCodeBrowserHistoryEntry]) {
        history.remove(urls: entries.map(\.url), profileID: profileID)
    }

    func clearAll() {
        history.clear(profileID: profileID)
    }
}

// MARK: - View

@MainActor
struct PCodeBrowserHistoryView: View {
    @ObservedObject var model: PCodeBrowserHistoryModel
    @State private var confirmingClear = false

    var body: some View {
        let days = model.days
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search history", text: $model.query).textFieldStyle(.plain)
                    if !model.query.isEmpty {
                        Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).help("Clear search")
                    }
                }
                .padding(6)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                if model.profiles.count > 1 {
                    Picker("Profile", selection: $model.profileID) {
                        ForEach(model.profiles) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden().fixedSize()
                    .help("Whose history to show")
                }
            }
            .padding(10)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1, pinnedViews: [.sectionHeaders]) {
                    ForEach(days) { day in
                        Section {
                            ForEach(day.entries, id: \.url) { entry in
                                PCodeBrowserHistoryRow(entry: entry) { newTab in
                                    model.open(entry, newTab: newTab)
                                } delete: {
                                    model.delete([entry])
                                }
                            }
                        } header: {
                            dayHeader(day)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            .overlay {
                if days.isEmpty {
                    Text(model.query.isEmpty ? "No history yet" : "No matching pages").foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack {
                Text(summary).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Clear History\u{2026}") { confirmingClear = true }
                    .disabled(model.entries.isEmpty)
            }
            .controlSize(.small)
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
        .frame(minWidth: 420, minHeight: 360)
        .confirmationDialog("Clear all history for this profile?", isPresented: $confirmingClear) {
            Button("Clear History", role: .destructive) { model.clearAll() }
        } message: {
            Text("Address bar suggestions forget these pages too. Tabs, pinned tabs and favourites stay.")
        }
    }

    private var summary: String {
        let count = model.entries.count
        return count == 1 ? "1 page" : "\(count) pages"
    }

    private func dayHeader(_ day: PCodeBrowserHistoryTimeline.Day) -> some View {
        HStack {
            Text(day.title).font(.system(size: 11.5, weight: .semibold))
            Spacer()
            Button("Delete Day") { model.delete(day.entries) }
                .buttonStyle(.plain).font(.system(size: 10.5)).foregroundStyle(.secondary)
                .help(model.query.isEmpty ? "Forget every page from this day" : "Forget the matching pages from this day")
        }
        .padding(.horizontal, 6).padding(.top, 10).padding(.bottom, 4)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

@MainActor
private struct PCodeBrowserHistoryRow: View {
    let entry: PCodeBrowserHistoryEntry
    let open: (_ newTab: Bool) -> Void
    let delete: () -> Void
    @State private var hovered = false

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    var body: some View {
        HStack(spacing: 8) {
            Text(Self.timeFormatter.string(from: entry.lastVisit))
                .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.secondary)
                .frame(width: 58, alignment: .trailing)
            PCodeBrowserSiteIcon(url: entry.url)
            VStack(alignment: .leading, spacing: 1) {
                Text(PCodeBrowserHistoryTimeline.displayTitle(entry)).font(.system(size: 12))
                Text(PCodeBrowserHistoryTimeline.host(entry.url)).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            Button(action: delete) { Image(systemName: "xmark").frame(width: 14, height: 14) }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .opacity(hovered ? 1 : 0)
                .help("Remove from History")
        }
        .padding(5)
        .background(Color.primary.opacity(hovered ? 0.06 : 0), in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture { open(NSEvent.modifierFlags.contains(.command)) }
        .onHover { hovered = $0 }
        .help([PCodeBrowserHistoryTimeline.displayTitle(entry), entry.url, "Click to open, \u{2318}-click for a new tab."]
            .joined(separator: "\n"))
        .contextMenu {
            Button("Open") { open(false) }
            Button("Open in New Tab") { open(true) }
            Button("Copy URL") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.url, forType: .string)
            }
            Divider()
            Button("Remove from History", action: delete)
        }
    }
}
