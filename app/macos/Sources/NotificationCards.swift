import SwiftUI

struct InAppNotificationOverlay: View {
    @ObservedObject var watcher: NotificationWatcher
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    let position: NotificationSettings.Position
    private var insets: EdgeInsets {
        position == .topRight
            ? EdgeInsets(top: 4, leading: 14, bottom: 12, trailing: 4)
            : EdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14)
    }
    @State private var hovering = false
    @State private var editing: Set<String> = []
    @State private var paused: Set<String> = []
    @State private var height: CGFloat = 1

    private var surfaceIsDark: Bool { !NSColor(surfaceColors.background).isLightColor }
    private var surfaceColorScheme: ColorScheme { surfaceIsDark ? .dark : .light }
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
    private var visible: [SessionAttention] {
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
                        VStack(spacing: 10) {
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
                        .padding(insets)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(width: min(390 + insets.leading + insets.trailing, proxy.size.width),
                           height: min(height, proxy.size.height))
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
            .padding(4)
            .environment(\.colorScheme, surfaceColorScheme)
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
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return ForEach((0..<backCount).reversed(), id: \.self) { index in
            shape
                .fill(surfaceColors.background)
                .overlay(shape.fill(Color.accentColor.opacity(surfaceIsDark ? 0.06 : 0.035)))
                .frame(height: 36)
                .overlay(shape.strokeBorder(Color.accentColor.opacity(surfaceIsDark ? 0.22 : 0.16), lineWidth: 1))
                .padding(.horizontal, CGFloat(index + 1) * 10)
                .offset(y: CGFloat(index + 1) * (bottom ? -7 : 7))
        }
    }

    @ViewBuilder private var overflow: some View {
        let extra = watcher.activeToasts.count - 3
        if extra > 0 {
            Button {
                if let workspace = WorkspaceController.existing?.workspace {
                    watcher.setHistoryPresented(true, by: workspace)
                }
            } label: {
                Text("+\(extra) more")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .background(
                        Capsule()
                            .fill(surfaceColors.background)
                            .overlay(Capsule().fill(Color.accentColor.opacity(surfaceIsDark ? 0.08 : 0.045)))
                    )
                    .overlay(Capsule().strokeBorder(Color.accentColor.opacity(surfaceIsDark ? 0.22 : 0.16), lineWidth: 1))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Open notification history")
        }
    }
}

private struct NotificationCard: View {
    @ObservedObject var watcher: NotificationWatcher
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @Environment(\.colorScheme) private var colorScheme
    let event: SessionAttention
    let toast: Bool
    var editingChanged: (Bool) -> Void = { _ in }
    @State private var hovering = false
    @State private var answer = ""
    @State private var sent = false
    @State private var failed = false
    @State private var drafting = false
    @State private var typing = false
    @FocusState private var focused: Bool

    private var resolved: Bool { watcher.resolvedIDs.contains(event.id) }
    private var isReplying: Bool { watcher.replyingIDs.contains(event.id) }
    // Projection-only rows have no notification to mark read or cancel a reminder for.
    private var liveOnly: Bool { event.id.hasPrefix("live:") }
    private var muted: Bool { watcher.mutedSessions.contains(event.sessionID) }
    private var isUnread: Bool { !toast && !liveOnly && !watcher.readIDs.contains(event.id) }
    private var source: String {
        let label = watcher.sessionLabel?(event.sessionID)
        return event.cardSource(project: label?.project, sessionTitle: label?.title)
    }
    private var isDark: Bool {
        toast ? !NSColor(surfaceColors.background).isLightColor : (colorScheme == .dark)
    }
    private var cardShape: RoundedRectangle { RoundedRectangle(cornerRadius: 16, style: .continuous) }
    private var cardTint: Color {
        switch event.kind {
        case "blocked", "failed": return .pcodeError
        case "completed": return .pcodeSuccess
        case "question", "info": return .accentColor
        default: return event.tintColor
        }
    }
    private var hairline: Color { cardTint.opacity(isDark ? 0.18 : 0.14) }
    private var canSnooze: Bool {
        !resolved && !liveOnly && event.kind != "completed" && event.kind != "info"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 14)
                .padding(.top, 9)
                .padding(.bottom, 8)

            Rectangle().fill(hairline).frame(height: 1)
                .padding(.horizontal, 14)

            VStack(alignment: .leading, spacing: 8) {
                if event.kind != "question" || resolved || sent {
                    Button { watcher.open(event) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(event.question.isEmpty ? event.message : event.question)
                                .font(.system(size: 13.5, weight: .semibold))
                                .lineSpacing(1.5)
                                .foregroundStyle(.primary)
                                .lineLimit(toast ? 4 : nil)
                            if !event.question.isEmpty && !event.message.isEmpty && event.message != event.question {
                                Text(event.message)
                                    .font(.system(size: 12))
                                    .lineSpacing(1.5)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(toast ? 3 : nil)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Open session")
                }

                if sent {
                    Label("Reply sent", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.pcodeSuccess)
                } else if resolved {
                    Label("Resolved", systemImage: "checkmark.circle")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                } else if event.kind == "question" {
                    if let context = event.questionContext {
                        Text(verbatim: context)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(toast ? 3 : nil)
                    }
                    QuestionForm(
                        draft: watcher.draft(for: event), maxAnswersHeight: toast ? 260 : 320,
                        typingChanged: { typing = $0 })
                        .padding(.horizontal, -QuestionMetrics.inset)
                        .onReceive(watcher.draft(for: event).$answers) { answers in
                            drafting = answers.contains { !$0.isEmpty }
                        }
                } else if event.isPersistentAttention, event.kind != SessionAttention.handover {  // Answered in the browser.
                    replyControls
                        .disabled(isReplying)
                        .opacity(isReplying ? 0.55 : 1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 8)

            Rectangle().fill(Color.primary.opacity(isDark ? 0.08 : 0.06)).frame(height: 1)
                .padding(.horizontal, 14)

            actions
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
        }
        .font(.system(size: 12))
        .background(cardBackground)
        .clipShape(cardShape)
        .overlay(
            cardShape.strokeBorder(
                cardTint.opacity(isDark ? 0.28 : 0.20),
                lineWidth: 1
            )
        )
        .shadow(
            color: .black.opacity(toast ? (isDark ? 0.28 : 0.09) : 0),
            radius: toast ? 8 : 0,
            x: 0,
            y: toast ? 3 : 0
        )
        .environment(\.colorScheme, isDark ? .dark : .light)
        .onHover { hovering = $0 }
        .onChange(of: !resolved && (focused || drafting || typing || !answer.isEmpty)) { _, active in editingChanged(active) }
        .onDisappear { editingChanged(false) }
    }

    @ViewBuilder
    private var cardBackground: some View {
        if toast {
            cardShape
                .fill(surfaceColors.background)
                .overlay(cardShape.fill(cardTint.opacity(isDark ? 0.075 : 0.04)))
        } else {
            cardShape
                .fill(Color.primary.opacity(isDark ? 0.045 : 0.025))
                .overlay(cardShape.fill(cardTint.opacity(isDark ? 0.075 : 0.04)))
        }
    }

    private var header: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(cardTint)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Group {
                if !source.isEmpty {
                    let status = Text(verbatim: event.label)
                        .fontWeight(.semibold)
                        .foregroundStyle(cardTint)
                    let dot = Text(" · ")
                        .foregroundStyle(Color.secondary.opacity(0.6))
                    let origin = Text(verbatim: source)
                        .foregroundStyle(.secondary)
                    Text("\(status)\(dot)\(origin)")
                } else {
                    Text(verbatim: event.label)
                        .fontWeight(.semibold)
                        .foregroundStyle(cardTint)
                }
            }
            .font(.system(size: 11.5, weight: .medium))
            .lineLimit(1)
            .truncationMode(.middle)
            .help(source)
            Spacer(minLength: 4)
            if isUnread {
                Text("New")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(
                        Color.accentColor.opacity(isDark ? 0.20 : 0.12),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                    )
                    .accessibilityLabel("Unread")
            }
            if let date = TimeFormat.parseISO8601(event.createdAt) {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(TimeFormat.relative(date, now: context.date) ?? "now")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .help(date.formatted())
                }
            }
            if toast {
                Button { watcher.closeCard(id: event.id) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .background(
                            Color.primary.opacity(hovering ? 0.08 : 0),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss notification")
                .help("Dismiss notification")
            }
        }
    }

    private var replyControls: some View {
        let canSend = !isReplying && !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let inputShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            if !event.options.isEmpty {
                ChipFlowLayout(spacing: 6) {
                    ForEach(Array(event.options.enumerated()), id: \.offset) { _, option in
                        ActionOptionChip(label: option, tint: cardTint, isDark: isDark) { send(option) }
                    }
                }
            }
            HStack(spacing: 8) {
                TextField("Reply…", text: $answer)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($focused)
                    .onSubmit { send(answer) }
                Button { send(answer) } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(canSend ? Color.pcodeOnAccent : Color.secondary.opacity(0.6))
                        .frame(width: 22, height: 22)
                        .background(
                            canSend ? Color.accentColor : Color.primary.opacity(isDark ? 0.08 : 0.06),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Send reply")
                .help("Send reply")
                .disabled(!canSend)
            }
            .padding(.leading, 10)
            .padding(.trailing, 5)
            .padding(.vertical, 5)
            .background(
                Color.primary.opacity(isDark ? 0.045 : 0.03),
                in: inputShape
            )
            .overlay(
                inputShape.strokeBorder(
                    (focused || canSend)
                        ? Color.accentColor.opacity(0.5)
                        : cardTint.opacity(isDark ? 0.22 : 0.16),
                    lineWidth: 1
                )
            )
            .contentShape(inputShape)
            .onTapGesture { if !isReplying { focused = true } }
            if failed {
                Text("Couldn’t send. Try again or open the session.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.pcodeError)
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
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                NotificationQuietAction("Peek") { watcher.peek(event) }
                NotificationQuietAction("Open") { watcher.open(event) }
                Spacer(minLength: 8)
                secondaryActions
            }
            ChipFlowLayout(spacing: 6) {
                NotificationQuietAction("Peek") { watcher.peek(event) }
                NotificationQuietAction("Open") { watcher.open(event) }
                secondaryActions
            }
        }
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var secondaryActions: some View {
        if canSnooze {
            Menu {
                ForEach([5, 15, 60], id: \.self) { minutes in
                    Button("In \(minutes) minutes") { watcher.snooze(event, minutes: minutes) }
                }
            } label: {
                Text("Snooze")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .fixedSize()
        }
        if !event.sessionID.isEmpty {
            Button { watcher.toggleMute(event) } label: {
                Image(systemName: muted ? "bell.slash.fill" : "bell")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel(muteLabel)
            .help(muteLabel)
        }
    }

    private var muteLabel: String {
        "\(muted ? "Unmute" : "Mute") nonessential notifications for this session"
    }
}

private struct NotificationQuietAction: View {
    let title: String
    let action: () -> Void
    @State private var hovering = false

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .foregroundStyle(hovering ? Color.primary : Color.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onHover { hovering = $0 }
    }
}

/// Decisions, not a count of completed turns. A current question outranks a
/// work result for the same session; reading history never resolves either.
struct InboxProjection {
    let requests: [SessionAttention]
    let work: [ReviewItem]
    let trackedRequests: [TrackedWorkItem]
    var count: Int { requests.count + work.count + trackedRequests.count }

    // Use the pane's actual input signal, not sidebar .waiting (which also
    // includes persisted questions and paused browser tabs). No watcher delivery.
    struct Live {
        private(set) var requests: [String: SessionAttention] = [:]

        mutating func observe(id: String, title: String, workspace: String,
                              activity: SessionPane.Activity, unannouncedFailure: Bool = false) {
            guard !id.isEmpty, activity == .waiting || (activity == .failed && unannouncedFailure) else { return }
            let approval = activity == .waiting
            let kind = approval ? "approval" : "failed"
            requests[id] = SessionAttention(
                id: "live:\(kind):\(id)", sessionID: id, kind: kind,
                message: approval ? "Waiting for your input." : "The turn failed.",
                workspace: workspace, title: title)
        }

        mutating func observe(host: HostStatus, workspace: String) {
            guard host.waitingForUser else { return }
            observe(id: host.sessionID, title: host.title, workspace: workspace, activity: .waiting)
        }
    }

    @MainActor
    init(watcher: NotificationWatcher, workspace: Workspace) {
        var live = Live()
        for pane in workspace.panes {
            guard let id = pane.sessionID else { continue }
            let failed = pane.hasUnannouncedFailure && !pane.paneErrorDismissed
                && workspace.rowFacts.activity(for: .pane(pane)) == .failed
            live.observe(id: id, title: pane.title, workspace: workspace.info(for: pane)?.workspace ?? "",
                         activity: pane.activity, unannouncedFailure: failed)
        }
        for host in workspace.detachedHostStatuses.values where host.waitingForUser {
            live.observe(host: host, workspace: workspace.resources.sessionHistory.historyByID[host.sessionID]?.workspace ?? "")
        }
        // Dormant rows are excluded from the detached set even if a host is still attached elsewhere.
        for info in workspace.dormant {
            if let host = workspace.hostStatus(forSession: info.id) {
                live.observe(host: host, workspace: info.workspace)
            }
        }
        self.init(history: watcher.history, resolved: watcher.resolvedIDs,
                  persisted: workspace.resources.attention.bySession, queue: workspace.reviewQueue, live: live,
                  trackedRequests: workspace.resources.taskBoard.trackedWorkIndex.requests)
    }

    init(history: [SessionAttention], resolved: Set<String>,
         persisted: [String: SessionAttention], queue: [ReviewItem], live: Live = Live(),
         trackedRequests: [TrackedWorkItem] = []) {
        self.trackedRequests = trackedRequests
        var seen = Set<String>()
        let remaining = persisted.values.sorted { $0.createdAt > $1.createdAt }
        // A suppressed failure belongs to a new turn, not any earlier alert for this session.
        let current = live.requests.values.sorted { $0.id < $1.id }
        requests = (history + remaining + current).filter { event in
            let request = live.requests[event.sessionID]
            if event.kind == "approval" && request?.kind != "approval" { return false }
            if event.kind == "failed", let request, request.id != event.id { return false }
            guard event.isActionable, !resolved.contains(event.id),
                  persisted[event.sessionID].map({ $0.id == event.id }) ?? true else { return false }
            return seen.insert(event.sessionID).inserted
        }
        let tracked = Set(trackedRequests.map(\.id))
        // Don't resurrect a superseded decision through another session's copy of the PR.
        var superseded = Set<String>()
        let candidates = queue.filter { item in
            guard item.snapshot.status.needsAction else { return false }
            let linked = item.snapshot.workItemID.map(tracked.contains) ?? false
            if seen.contains(item.id) || linked {
                if let pr = PastPR.liveID(item.snapshot) { superseded.insert(pr) }
                return false
            }
            return true
        }
        work = ChangeDashboard.unique(candidates, excludingPRs: superseded)
    }
}

struct NotificationBell: View {
    @ObservedObject var watcher: NotificationWatcher
    @ObservedObject var workspace: Workspace

    var body: some View {
        let inbox = InboxProjection(watcher: watcher, workspace: workspace)
        let count = inbox.count
        let presented = Binding(
            get: { watcher.historyOwner == ObjectIdentifier(workspace) },
            set: { watcher.setHistoryPresented($0, by: workspace) })
        Button { presented.wrappedValue.toggle() } label: {
            Image(systemName: count > 0 ? "bell.fill" : "bell")
                .font(ChromeStyle.titleBarIconFont)
                .frame(width: ChromeStyle.titleBarIconWidth, height: ChromeStyle.titleBarControlHeight)
                .overlay(alignment: .topTrailing) {
                    if let label = Unread.badgeLabel(count) {
                        Text(label).font(.system(size: 9, weight: .bold)).foregroundStyle(Color.pcodeOnAccent)
                            .padding(.horizontal, 3).frame(minWidth: 13, minHeight: 13)
                            .background(Color.accentColor, in: Capsule())
                            .offset(x: 1, y: 0)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(TitleBarButtonStyle(active: presented.wrappedValue, accented: count > 0))
        .help("Inbox · \(count) need attention")
        .accessibilityLabel("Inbox, \(count) need attention")
        .popover(isPresented: presented) {
            NotificationHistory(watcher: watcher, workspace: workspace)
        }
    }
}

private struct InboxWorkCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let item: ReviewItem
    let open: () -> Void
    /// Only work that asks for a decision can be waved off from here.
    var markDone: (() -> Void)?

    private var work: WorkSnapshot { item.snapshot }
    private var cardShape: RoundedRectangle { RoundedRectangle(cornerRadius: 16, style: .continuous) }

    private var prSummary: String {
        let state = work.prDraft == true ? "Draft" : work.prState?.capitalized
        return [state, work.prAuthor, work.checksLabel, work.githubReviewLabel]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            details
            if let markDone {
                NotificationQuietAction("Mark Done", action: markDone)
                    .font(.system(size: 11.5, weight: .medium))
                    .help("Clear this without merging or changing anything. Reopen it from the Board.")
                    .accessibilityLabel("Mark \(item.title) done")
            }
        }
        .padding(14)
        .background(
            cardShape
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.045 : 0.025))
                .overlay(cardShape.fill(Color.accentColor.opacity(colorScheme == .dark ? 0.06 : 0.035)))
        )
        .clipShape(cardShape)
        .overlay(
            cardShape.strokeBorder(Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.16), lineWidth: 1)
        )
    }

    private var details: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Label(work.status.label, systemImage: work.status.symbol).foregroundStyle(work.status.tint)
                        Text((item.project as NSString).lastPathComponent).foregroundStyle(.secondary)
                        if work.number > 0 { Text(verbatim: "#\(work.number)").monospacedDigit() }
                        Spacer(minLength: 4)
                        Text(item.checkedAt, style: .relative).foregroundStyle(.secondary)
                            .help("Status changed \(item.checkedAt.formatted())")
                    }.font(.caption.weight(.medium)).lineLimit(1)
                    Text(work.title.isEmpty ? item.title : work.title)
                        .font(.system(size: 13, weight: .semibold)).lineLimit(2)
                    if !work.title.isEmpty, work.title != item.title {
                        Text(item.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Text(work.reason).foregroundStyle(.secondary).lineLimit(2)
                    if let paths = work.paths, !paths.isEmpty {
                        Text(paths.prefix(3).joined(separator: ", ") + (paths.count > 3 ? " +\(paths.count - 3)" : ""))
                            .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                            .help(paths.joined(separator: "\n"))
                    }
                    if work.source == .pullRequest, !prSummary.isEmpty {
                        Text(prSummary)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    if !work.branch.isEmpty {
                        Text("\(work.branch) → \(work.base)").font(.caption.monospaced())
                            .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    }
                }
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("Inspect session work · \(item.title)")
    }
}

private struct NotificationHistory: View {
    enum Filter: String, CaseIterable { case needs = "Needs you", work = "Session work", activity = "Activity" }
    @ObservedObject var watcher: NotificationWatcher
    @ObservedObject var workspace: Workspace
    @State private var filter = Filter.needs
    @State private var query = ""
    @State private var expanded = false

    private var inbox: InboxProjection {
        InboxProjection(watcher: watcher, workspace: workspace)
    }

    private var events: [SessionAttention] {
        switch filter {
        case .needs: return inbox.requests
        case .work: return []
        case .activity: return watcher.history.filter { !$0.isActionable || watcher.resolvedIDs.contains($0.id) }
        }
    }

    private var tracked: [TrackedWorkItem] {
        switch filter {
        case .needs: return inbox.trackedRequests
        case .activity: return []
        case .work:
            return workspace.resources.taskBoard.trackedWorkIndex.inbox.filter { item in
                item.matches(query) || item.sessionID.localizedCaseInsensitiveContains(query)
                    || workspace.resources.sessionHistory.historyByID[item.sessionID]?.projectPath.localizedCaseInsensitiveContains(query) == true
            }
        }
    }

    @ViewBuilder
    private func cards(_ items: [ReviewItem]) -> some View {
        ForEach(items, id: \.changeKey) { item in
            InboxWorkCard(item: item, open: {
                watcher.setHistoryPresented(false, by: workspace)
                DispatchQueue.main.async { workspace.openInboxReview(item) }
            }, markDone: item.snapshot.status.needsAction ? { workspace.markInboxWorkDone(item) } : nil)
        }
    }

    @ViewBuilder
    private func section(_ group: ChangeDashboard.Group, in dashboard: ChangeDashboard) -> some View {
        let items = dashboard[group]
        if !items.isEmpty {
            Text("\(group.rawValue) (\(items.count))").font(.headline)
            cards(items)
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Inbox").font(.headline)
                if inbox.count > 0 { Text("\(inbox.count)").font(.callout.monospacedDigit()).foregroundStyle(.secondary) }
                Spacer()
                Button { expanded.toggle() } label: {
                    Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                }.help("Resize Inbox").accessibilityLabel("Resize Inbox")
                Button("Mark all read") { watcher.markAllRead() }
                    .disabled(watcher.history.allSatisfy { watcher.readIDs.contains($0.id) })
                Button {
                    watcher.setHistoryPresented(false, by: workspace)
                    NotificationSettings.openPane()
                } label: {
                    Image(systemName: "gearshape")
                }.accessibilityLabel("Notification settings").help("Notification settings")
            }.buttonStyle(.borderless)
            Picker("Notifications", selection: $filter) {
                ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented)
            if filter == .work {
                TextField("Filter by session, project, file, branch, status or PR…", text: $query).textFieldStyle(.roundedBorder)
            }
            let messages = events
            let items = filter == .needs ? inbox.work : []
            let outcomes = tracked
            if filter != .work && messages.isEmpty && items.isEmpty && outcomes.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: filter == .needs ? "checkmark.circle" : "tray").font(.title2)
                    Text(filter == .needs ? "Nothing needs you right now" : "No matching items").font(.headline)
                    if filter == .needs { Text("See Session work for checks and completed changes.").font(.callout) }
                }.foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(messages) { event in
                            NotificationCard(watcher: watcher, event: event, toast: false)
                        }
                        if filter == .work, !outcomes.isEmpty { Text("Tracked work").font(.headline) }
                        TrackedWorkList(items: outcomes) { id in
                            watcher.setHistoryPresented(false, by: workspace)
                            DispatchQueue.main.async {
                                workspace.openSessionFromNotification(sessionID: id, allowWorkspaceFallback: false)
                            }
                        }
                        cards(items)
                    }
                    if filter == .work {
                        let dashboard = ChangeDashboard(items: workspace.deliveryItems, query: query)
                        LazyVStack(alignment: .leading, spacing: 8) {
                            section(.review, in: dashboard)
                            section(.intervention, in: dashboard)
                        }
                        InProgressSection(workspace: workspace, query: query) { pane in
                            guard let id = pane.sessionID else { return }
                            watcher.setHistoryPresented(false, by: workspace)
                            DispatchQueue.main.async {
                                guard pane.sessionID == id else { return }
                                let target = workspace.otherOwner(of: pane)
                                    ?? workspace.revealProject(workspace.projectPath(for: pane))
                                target.window?.makeKeyAndOrderFront(nil)
                                target.inspectInProgress(pane, sessionID: id)
                            }
                        }
                        LazyVStack(alignment: .leading, spacing: 8) {
                            section(.waiting, in: dashboard)
                            section(.delivered, in: dashboard)
                            let quiet = dashboard[.unverified]
                            if !quiet.isEmpty {
                                DisclosureGroup("Unverified (\(quiet.count))") { cards(quiet) }
                            }
                        }
                        PastPRSection(workspace: workspace, query: query) { row in
                            guard let saved = workspace.savedSession(row.sessionID),
                                  saved.normalizedProjectPath == row.project else { return }
                            watcher.setHistoryPresented(false, by: workspace)
                            DispatchQueue.main.async {
                                if let pane = workspace.open(saved) {
                                    pane.openForReview()
                                }
                            }
                        }
                    }
                }
            }
        }
        .padding(14).frame(width: expanded ? 650 : 428, height: expanded ? 650 : 508)
        .onAppear { workspace.refreshSessionWork() }
    }
}

extension Workspace {
    @MainActor
    func openInboxReview(_ item: ReviewItem) {
        guard deliveryItems.contains(where: { $0.changeKey == item.changeKey && $0.project == item.project }) else { return }
        revealProject(item.project).showReview(item)
    }

    /// The Board's Mark Done, for the card this work belongs to.
    @MainActor
    func markInboxWorkDone(_ item: ReviewItem) {
        let cards = boardColumns(for: item.project).values.joined()
        guard let card = cards.first(where: { $0.canMarkDone(item) }) else {
            // It started another turn, or something tracked is still open.
            NSSound.beep()
            refreshSessionWork()
            return
        }
        if let task = card.task {
            setTaskDone(true, id: task.id, projectPath: item.project)
        } else {
            setSessionDone(true, card: card, project: item.project)
        }
    }

    /// The project and title the sidebar shows for `sessionID`, from memory only (a card
    /// header reads it on every redraw, so no disk reads).
    @MainActor
    func notificationCardLabel(sessionID: String) -> (project: String?, title: String?) {
        guard !sessionID.isEmpty else { return (nil, nil) }
        if let pane = panes.first(where: { $0.sessionID == sessionID }) {
            return (projectName(for: pane), displayTitle(for: pane))
        }
        guard let info = resources.sessionHistory.historyByID[sessionID] else { return (nil, nil) }
        let profiles = ProfileStore.shared.profiles
        let project = ProjectGroup.displayName(
            forPath: info.projectPath,
            profileName: { id in profiles.first { $0.id == id }?.name })
        let host = hostStatus(forSession: sessionID)
        return (project, SidebarRowFacts.displayTitle(paneTitle: host?.title ?? "", savedLabel: info.label))
    }
}
