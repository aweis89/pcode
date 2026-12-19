import AppKit
import SwiftUI

// MARK: - Model

/// Pure presentation model for the Browser sidebar's Agent activity section.
/// Active requests stay on top; finished requests can be dismissed individually or cleared
/// without touching the saved conversation.
struct PCodeBrowserActivityFeed: Equatable {
    struct TabItem: Identifiable, Equatable {
        let id: UUID
        let title: String
        let host: String
        /// True when group cleanup may close this tab (loose, unpinned, non-favourite, non-session).
        let closable: Bool
    }

    struct Entry: Identifiable, Equatable {
        let id: String
        let title: String
        let state: PCodeBrowserAssistant.Activity.State
        let tabs: [TabItem]

        var isActive: Bool {
            switch state {
            case .running, .waitingApproval, .paused, .needsHuman: return true
            case .done, .cancelled, .failed: return false
            }
        }

        var needsAttention: Bool {
            state == .waitingApproval || state == .needsHuman
        }

        var closableTabIDs: [UUID] {
            tabs.filter(\.closable).map(\.id)
        }

        var statusLabel: String {
            switch state {
            case .running: return "Working"
            case .waitingApproval: return "Needs approval"
            case .paused: return "Paused"
            case .needsHuman: return "Waiting for sign-in"
            case .done: return "Done"
            case .cancelled: return "Stopped"
            case .failed: return "Failed"
            }
        }
    }

    let entries: [Entry]
    /// Every non-dismissed finished request id (including ones beyond `maxFinished`), so Clear clears all of them.
    let finishedIDs: [String]

    var isEmpty: Bool { entries.isEmpty }
    var hasActive: Bool { entries.contains(where: \.isActive) }
    var hasAttention: Bool { entries.contains(where: \.needsAttention) }
    var hasFinished: Bool { !finishedIDs.isEmpty }

    init(
        activities: [PCodeBrowserAssistant.Activity],
        tabsByID: [UUID: TabItem],
        dismissedIDs: Set<String> = [],
        maxFinished: Int = 5
    ) {
        var active: [Entry] = []
        var finished: [Entry] = []
        // `activities` is oldest-first; reverse so the newest request leads each group.
        for item in activities.reversed() {
            var seen = Set<UUID>()
            let tabs = item.tabIDs.compactMap { id -> TabItem? in
                guard seen.insert(id).inserted else { return nil }
                return tabsByID[id]
            }
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let entry = Entry(id: item.id, title: title.isEmpty ? "Browser request" : title, state: item.state, tabs: tabs)
            if entry.isActive {
                active.append(entry)
            } else if !dismissedIDs.contains(entry.id) {
                finished.append(entry)
            }
        }
        finishedIDs = finished.map(\.id)
        entries = active + finished.prefix(max(0, maxFinished))
    }
}

// MARK: - View

/// Shows what the Browser agent is working on (and its live tabs) above the space bar,
/// so the user can inspect, pause, stop, or clean up tabs without reopening the assistant.
@MainActor
struct PCodeBrowserAgentActivityView: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var registry: PCodeBrowserRegistry
    @ObservedObject var assistant: PCodeBrowserAssistant
    let selectedID: UUID?

    @State private var dismissedIDs: Set<String> = []
    @State private var expandedFinishedIDs: Set<String> = []
    @State private var collapsedActiveIDs: Set<String> = []
    @State private var sectionCollapsed = false

    private var feed: PCodeBrowserActivityFeed {
        let tabsByID = Dictionary(uniqueKeysWithValues: registry.entries.map { entry in
            let title = entry.title.isEmpty ? entry.tab.displayTitle : entry.title
            let host = URL(string: entry.url)?.host ?? ""
            let closable = entry.sessionID == nil && !entry.pinned && entry.favoriteID == nil
            return (entry.id, PCodeBrowserActivityFeed.TabItem(id: entry.id, title: title, host: host, closable: closable))
        })
        return PCodeBrowserActivityFeed(
            activities: assistant.activity, tabsByID: tabsByID, dismissedIDs: dismissedIDs)
    }

    var body: some View {
        let current = feed
        if !current.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Divider().padding(.bottom, 2)
                header(current)
                if !sectionCollapsed {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(current.entries) { entry in
                                ActivityRow(
                                    entry: entry,
                                    selectedTabID: selectedID,
                                    expanded: isExpanded(entry),
                                    toggleExpand: { toggleExpand(entry) },
                                    openAssistant: { open(entry) },
                                    openTab: { workspace.showBrowserTab($0) },
                                    pause: { assistant.pause() },
                                    resume: { assistant.resume() },
                                    stop: { assistant.cancel() },
                                    closeTabs: { closeTabs(for: entry) },
                                    dismiss: { dismissedIDs.insert(entry.id) }
                                )
                            }
                        }
                    }
                    .frame(maxHeight: 170)
                }
            }
            .padding(.top, 4)
            .onChange(of: assistant.activity.map(\.id)) { _, ids in
                let live = Set(ids)
                dismissedIDs = dismissedIDs.intersection(live)
                expandedFinishedIDs = expandedFinishedIDs.intersection(live)
                collapsedActiveIDs = collapsedActiveIDs.intersection(live)
            }
        }
    }

    private func header(_ current: PCodeBrowserActivityFeed) -> some View {
        HStack(spacing: 5) {
            Button { sectionCollapsed.toggle() } label: {
                HStack(spacing: 4) {
                    Image(systemName: sectionCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 9)
                    Image(systemName: "sparkles")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(current.hasAttention ? Color.orange : (current.hasActive ? Color.accentColor : Color.secondary))
                    Text("Agent activity")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    if sectionCollapsed && (current.hasActive || current.hasAttention) {
                        Circle()
                            .fill(current.hasAttention ? Color.orange : Color.accentColor)
                            .frame(width: 6, height: 6)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if current.hasFinished && !sectionCollapsed {
                Button("Clear") {
                    dismissedIDs.formUnion(current.finishedIDs)
                }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .help("Dismiss finished agent activity from the sidebar")
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
    }

    private func isExpanded(_ entry: PCodeBrowserActivityFeed.Entry) -> Bool {
        guard !entry.tabs.isEmpty else { return false }
        return entry.isActive ? !collapsedActiveIDs.contains(entry.id) : expandedFinishedIDs.contains(entry.id)
    }

    private func toggleExpand(_ entry: PCodeBrowserActivityFeed.Entry) {
        if entry.isActive {
            if !collapsedActiveIDs.remove(entry.id).isNil { return }
            collapsedActiveIDs.insert(entry.id)
        } else {
            if !expandedFinishedIDs.remove(entry.id).isNil { return }
            expandedFinishedIDs.insert(entry.id)
        }
    }

    private func open(_ entry: PCodeBrowserActivityFeed.Entry) {
        if entry.state == .needsHuman {
            if let waiting = entry.tabs.first(where: { tab in
                registry.entries.first(where: { $0.id == tab.id })?.tab.isLocallyPausedOrWaiting == true
            }) ?? entry.tabs.first {
                workspace.showBrowserTab(waiting.id)
            }
        }
        assistant.isPresented = true
    }

    private func closeTabs(for entry: PCodeBrowserActivityFeed.Entry) {
        let ids = entry.closableTabIDs
        guard !ids.isEmpty else { return }
        workspace.closeBrowserTabs(ids)
        if !entry.isActive {
            dismissedIDs.insert(entry.id)
        }
    }
}

@MainActor
private struct ActivityRow: View {
    let entry: PCodeBrowserActivityFeed.Entry
    let selectedTabID: UUID?
    let expanded: Bool
    let toggleExpand: () -> Void
    let openAssistant: () -> Void
    let openTab: (UUID) -> Void
    let pause: () -> Void
    let resume: () -> Void
    let stop: () -> Void
    let closeTabs: () -> Void
    let dismiss: () -> Void

    @State private var hovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                if !entry.tabs.isEmpty {
                    Button(action: toggleExpand) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 10, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Button(action: openAssistant) {
                    HStack(spacing: 6) {
                        statusIcon
                        VStack(alignment: .leading, spacing: 1) {
                            Text(entry.title)
                                .font(.system(size: 11.5, weight: entry.isActive ? .medium : .regular))
                                .lineLimit(1)
                            if let subtitle {
                                Text(subtitle)
                                    .font(.system(size: 10))
                                    .foregroundStyle(subtitleColor)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(entry.title)\n\(entry.statusLabel) · Click to open Browser Agent")

                controls
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                (entry.needsAttention ? Color.orange.opacity(0.12) : Color.primary.opacity(hovered ? 0.06 : 0)),
                in: RoundedRectangle(cornerRadius: 6)
            )
            .onHover { hovered = $0 }
            .contextMenu { menu }

            if expanded && !entry.tabs.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(entry.tabs) { tab in
                        let selected = tab.id == selectedTabID
                        Button { openTab(tab.id) } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(selected ? Color.accentColor : Color.secondary.opacity(0.45))
                                    .frame(width: 4, height: 4)
                                Text(tab.title.isEmpty ? (tab.host.isEmpty ? "Tab" : tab.host) : tab.title)
                                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? .primary : .secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(selected ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(tab.host.isEmpty ? tab.title : "\(tab.title)\n\(tab.host)")
                    }
                }
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(Color.primary.opacity(0.12))
                        .frame(width: 1)
                        .padding(.leading, 5)
                        .padding(.vertical, 2)
                }
                .padding(.leading, 6)
            }
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch entry.state {
        case .running:
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.68)
                .frame(width: 13, height: 13)
        case .waitingApproval:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .frame(width: 13)
        case .needsHuman:
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .frame(width: 13)
        case .paused:
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .frame(width: 13)
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.green)
                .frame(width: 13)
        case .cancelled:
            Image(systemName: "stop.circle")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 13)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .frame(width: 13)
        }
    }

    private var subtitle: String? {
        let count = entry.tabs.count
        let tabNote = count > 0 ? "\(count) \(count == 1 ? "tab" : "tabs")" : nil
        switch entry.state {
        case .running, .waitingApproval, .paused, .needsHuman, .failed:
            return [entry.statusLabel, expanded ? nil : tabNote].compactMap { $0 }.joined(separator: " · ")
        case .done, .cancelled:
            return expanded ? nil : tabNote
        }
    }

    private var subtitleColor: Color {
        switch entry.state {
        case .waitingApproval, .needsHuman, .paused: return .orange
        case .failed: return .red
        default: return .secondary
        }
    }

    @ViewBuilder
    private var controls: some View {
        HStack(spacing: 4) {
            if entry.state == .paused {
                Button(action: resume) {
                    Image(systemName: "play.fill").frame(width: 14, height: 14)
                }
                .help("Resume agent")
                Button(action: stop) {
                    Image(systemName: "stop.fill").frame(width: 14, height: 14)
                }
                .help("Stop agent")
            } else if entry.isActive {
                if hovered {
                    if entry.state != .needsHuman {
                        Button(action: pause) {
                            Image(systemName: "pause.fill").frame(width: 14, height: 14)
                        }
                        .help("Pause agent")
                    }
                    Button(action: stop) {
                        Image(systemName: "stop.fill").frame(width: 14, height: 14)
                    }
                    .help("Stop agent")
                }
            } else if hovered {
                if !entry.closableTabIDs.isEmpty {
                    let count = entry.closableTabIDs.count
                    Button(action: closeTabs) {
                        Image(systemName: "xmark.square").frame(width: 14, height: 14)
                    }
                    .help(count == 1 ? "Close tab" : "Close \(count) tabs")
                }
                Button(action: dismiss) {
                    Image(systemName: "xmark").frame(width: 14, height: 14)
                }
                .help("Dismiss")
            }
        }
        .font(.system(size: 9.5, weight: .semibold))
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var menu: some View {
        Button("Show in Browser Agent", action: openAssistant)
        if entry.state == .paused {
            Button("Resume Agent", action: resume)
            Button("Stop Agent", action: stop)
        } else if entry.isActive {
            if entry.state != .needsHuman {
                Button("Pause Agent", action: pause)
            }
            Button("Stop Agent", action: stop)
        }
        if !entry.isActive {
            if !entry.closableTabIDs.isEmpty {
                Divider()
                let count = entry.closableTabIDs.count
                Button(count == 1 ? "Close Tab" : "Close \(count) Tabs", action: closeTabs)
            }
            Divider()
            Button("Dismiss", action: dismiss)
        }
    }
}

private extension Optional {
    var isNil: Bool { self == nil }
}
