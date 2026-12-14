import SwiftUI

struct PCodeInAppNotificationOverlay: View {
    @ObservedObject var watcher: PCodeNotificationWatcher
    @AppStorage(PCodeNotificationSettings.positionKey) private var position = PCodeNotificationSettings.Position.topRight
    @State private var hovering = false
    @State private var editing: Set<String> = []
    @State private var paused: Set<String> = []
    @State private var height: CGFloat = 1

    private var bottom: Bool { position == .bottomLeft || position == .bottomRight }
    private var alignment: Alignment {
        switch position {
        case .topRight: return .topTrailing
        case .topLeft: return .topLeading
        case .bottomRight: return .bottomTrailing
        case .bottomLeft: return .bottomLeading
        }
    }

    private var expanded: Bool { hovering || !editing.isEmpty }
    private var visible: [PCodeSessionAttention] {
        // Keep drafts mounted even if several other sessions finish at once.
        var slots = expanded ? max(0, 3 - editing.count) : 1
        let events = watcher.activeToasts.filter { event in
            if editing.contains(event.id) { return true }
            guard slots > 0 else { return false }
            slots -= 1
            return true
        }
        return bottom ? Array(events.reversed()) : events
    }

    var body: some View {
        if !watcher.activeToasts.isEmpty {
            GeometryReader { proxy in
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(spacing: 8) {
                            if bottom { overflow }
                            ForEach(visible) { event in
                                NotificationCard(watcher: watcher, event: event, toast: true) { active in
                                    if active { editing.insert(event.id) } else { editing.remove(event.id) }
                                }
                                .background(alignment: bottom ? .top : .bottom) { backs }
                                .padding(bottom ? .top : .bottom, CGFloat(backCount) * 7)
                            }
                            if !bottom { overflow }
                        }
                        .padding(6)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(width: min(402, proxy.size.width), height: min(height, proxy.size.height))
                    .contentShape(Rectangle())
                    .onHover { hovering = $0 }
                    .onChange(of: height) {
                        if bottom, editing.isEmpty, let newest = watcher.activeToasts.first {
                            reader.scrollTo(newest.id, anchor: .bottom)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                }
            }
            .padding(10)
            .onChange(of: pausedIDs) { _, ids in
                for id in paused.symmetricDifference(ids) {
                    watcher.setToastHovered(id: id, hovered: ids.contains(id))
                }
                paused = ids
            }
            .onDisappear {
                for id in paused { watcher.setToastHovered(id: id, hovered: false) }
                paused.removeAll()
                hovering = false
                editing.removeAll()
            }
        }
    }

    private var pausedIDs: Set<String> {
        hovering ? Set(watcher.activeToasts.map(\.id)) : editing
    }

    private var backCount: Int { expanded ? 0 : min(2, max(0, watcher.activeToasts.count - 1)) }

    private var backs: some View {
        ForEach((0..<backCount).reversed(), id: \.self) { index in
            RoundedRectangle(cornerRadius: 12)
                .fill(.regularMaterial)
                .frame(height: 36)
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.12)))
                .padding(.horizontal, CGFloat(index + 1) * 9)
                .offset(y: CGFloat(index + 1) * (bottom ? -7 : 7))
        }
    }

    @ViewBuilder private var overflow: some View {
        let extra = watcher.activeToasts.count - 3
        if extra > 0 {
            Button("+\(extra) more") { watcher.showHistory = true }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(.regularMaterial, in: Capsule())
                .help("Open notification history")
        }
    }
}

private struct NotificationCard: View {
    @ObservedObject var watcher: PCodeNotificationWatcher
    let event: PCodeSessionAttention
    let toast: Bool
    var editingChanged: (Bool) -> Void = { _ in }
    @State private var hovering = false
    @State private var answer = ""
    @State private var sent = false
    @State private var failed = false
    @FocusState private var focused: Bool

    private var resolved: Bool { watcher.resolvedIDs.contains(event.id) }
    private var muted: Bool { watcher.mutedSessions.contains(event.sessionID) }
    private var source: String {
        let project = (event.workspace as NSString).lastPathComponent
        let session = event.title.isEmpty ? String(event.sessionID.prefix(8)) : event.title
        return [project, session].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: event.symbolName).foregroundStyle(event.tintColor)
                    .accessibilityLabel(event.label)
                if !toast && !watcher.readIDs.contains(event.id) {
                    Circle().fill(Color.accentColor).frame(width: 6, height: 6).accessibilityLabel("Unread")
                }
                Text(source.isEmpty ? event.label : source)
                    .lineLimit(1).truncationMode(.middle).help(source)
                Spacer(minLength: 0)
                if let date = PCodeWorkspace.parseISO8601(event.createdAt) {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(PCodeWorkspace.relativeTime(date, now: context.date) ?? "now")
                            .lineLimit(1).help(date.formatted())
                    }
                }
                if toast {
                    Button { watcher.closeCard(id: event.id) } label: {
                        Image(systemName: "xmark").frame(width: 22, height: 22)
                            .background(.primary.opacity(hovering ? 0.1 : 0), in: Circle())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss notification").help("Dismiss notification")
                }
            }
            .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)

            Button { watcher.open(event) } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(event.question.isEmpty ? event.message : event.question)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(toast ? 4 : nil)
                    if !event.question.isEmpty && !event.message.isEmpty && event.message != event.question {
                        Text(event.message).font(.system(size: 12)).foregroundStyle(.secondary)
                            .lineLimit(toast ? 3 : nil)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("Open session")

            if sent {
                Label("Reply sent", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else if resolved {
                Label("Resolved", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            } else if event.isPersistentAttention {
                replyControls.disabled(watcher.replyingIDs.contains(event.id))
            }
            actions
        }
        .font(.system(size: 12))
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.12)))
        .shadow(color: .black.opacity(toast ? 0.15 : 0), radius: 4, y: 2)
        .onHover { hovering = $0 }
        .onChange(of: !resolved && (focused || !answer.isEmpty)) { _, active in editingChanged(active) }
        .onDisappear { editingChanged(false) }
    }

    private var replyControls: some View {
        VStack(alignment: .leading, spacing: 7) {
            if !event.options.isEmpty {
                PCodeChipFlowLayout {
                    ForEach(Array(event.options.enumerated()), id: \.offset) { _, option in
                        Button(option) { send(option) }.help("Reply with “\(option)”")
                    }
                }
            }
            HStack {
                TextField("Reply…", text: $answer)
                    .focused($focused).onSubmit { send(answer) }
                Button { send(answer) } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 18))
                }
                .buttonStyle(.borderless).accessibilityLabel("Send reply").help("Send reply")
                .disabled(answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if failed {
                Text("Couldn’t send. Try again or open the session.").foregroundStyle(.red)
            }
        }
    }

    private func send(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        Task {
            sent = await watcher.reply(event, answer: text)
            failed = !sent
            if sent {
                focused = false
                answer = ""
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 12) {
            Button("Peek") { watcher.peek(event) }
            Button("Open") { watcher.open(event) }
            Spacer()
            if !resolved {
                Menu("Snooze") {
                    ForEach([5, 15, 60], id: \.self) { minutes in
                        Button("\(minutes) minutes") { watcher.snooze(event, minutes: minutes) }
                    }
                }.fixedSize()
            }
            if !event.sessionID.isEmpty {
                Button { watcher.toggleMute(event) } label: {
                    Image(systemName: muted ? "bell.slash.fill" : "bell")
                }
                .accessibilityLabel(muteLabel).help(muteLabel)
            }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
    }

    private var muteLabel: String {
        "\(muted ? "Unmute" : "Mute") nonessential notifications for this session"
    }
}

struct PCodeNotificationBell: View {
    @ObservedObject var watcher: PCodeNotificationWatcher

    var body: some View {
        let unread = watcher.history.filter { !watcher.readIDs.contains($0.id) }.count
        Button { watcher.showHistory.toggle() } label: {
            Image(systemName: unread > 0 ? "bell.fill" : "bell")
                .font(PCodeChromeStyle.titleBarIconFont)
                .frame(width: PCodeChromeStyle.titleBarIconWidth, height: PCodeChromeStyle.titleBarControlHeight)
                .overlay(alignment: .topTrailing) {
                    if let label = PCodeUnread.badgeLabel(unread) {
                        Text(label).font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 3).frame(minWidth: 13, minHeight: 13)
                            .background(Color.accentColor, in: Capsule())
                            .offset(x: 1, y: 0)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(PCodeTitleBarButtonStyle(active: watcher.showHistory, accented: unread > 0))
        .help("Notifications (\(unread) unread)")
        .accessibilityLabel("Notifications, \(unread) unread")
        .popover(isPresented: $watcher.showHistory) { NotificationHistory(watcher: watcher) }
    }
}

private struct NotificationHistory: View {
    enum Filter: String, CaseIterable { case all = "All", needs = "Needs you", activity = "Activity" }
    @ObservedObject var watcher: PCodeNotificationWatcher
    @State private var filter = Filter.all

    private var events: [PCodeSessionAttention] {
        watcher.history.filter { event in
            let needs = event.isActionable && !watcher.resolvedIDs.contains(event.id)
            return filter == .all || (filter == .needs ? needs : !needs)
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Notifications").font(.headline)
                Spacer()
                Button("Mark all read") { watcher.markAllRead() }
                    .disabled(watcher.history.allSatisfy { watcher.readIDs.contains($0.id) })
                Button {
                    watcher.showHistory = false
                    PCodeNotificationSettings.openPane()
                } label: {
                    Image(systemName: "gearshape")
                }.accessibilityLabel("Notification settings").help("Notification settings")
            }.buttonStyle(.borderless)
            Picker("Notifications", selection: $filter) {
                ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented)
            if events.isEmpty {
                Text("No notifications").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(events) { event in
                            NotificationCard(watcher: watcher, event: event, toast: false)
                        }
                    }
                }
            }
        }
        .padding(14).frame(width: 418, height: 500)
    }
}
