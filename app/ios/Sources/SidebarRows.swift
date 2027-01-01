import SwiftUI

/// A section's name and counts. Pressing it folds the section, except what needs the user.
struct SidebarHeader: View {
    let group: SessionGroup
    let count: Int
    let unread: Int
    let isFolded: Bool
    /// Nil when the section can't fold.
    let toggle: (() -> Void)?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let toggle {
            Button(action: toggle) { label }
                .buttonStyle(.plain)
                .accessibilityLabel(spoken)
                .accessibilityValue(isFolded ? "Collapsed" : "Expanded")
                .accessibilityHint(isFolded ? "Shows these sessions" : "Hides these sessions")
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("group-\(group.rawValue)")
        } else {
            label
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private var label: some View {
        HStack(spacing: 6) {
            Text(group.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(titleColor)
            Text(count, format: .number)
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(Color.primary.opacity(0.58))
            if group == .pinned, unread > 0 {
                HStack(spacing: 3) {
                    Circle().frame(width: 6, height: 6)
                    Text(unread, format: .number).font(.caption.weight(.semibold).monospacedDigit())
                }
                .foregroundStyle(SessionGroupTint.unreadText(for: scheme))
            }
            Spacer(minLength: 0)
            if toggle != nil {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Color.primary.opacity(0.58))
                    .rotationEffect(.degrees(isFolded ? 0 : 90))
            }
        }
        .textCase(nil)
        .frame(minHeight: toggle == nil ? 32 : 44)
        .contentShape(Rectangle())
    }

    private var spoken: String {
        let subtotal = group == .pinned && unread > 0 ? ", \(unread) unread" : ""
        return "\(group.title), \(count)\(subtotal)"
    }

    private var titleColor: Color {
        switch group {
        case .needs: SessionGroupTint.needsText(for: scheme)
        case .unread: SessionGroupTint.unreadText(for: scheme)
        case .pinned, .todo, .running, .read, .done: Color.primary.opacity(0.78)
        }
    }
}

enum SessionGroupTint {
    static func unreadText(for scheme: ColorScheme) -> Color {
        scheme == .dark ? .accentColor : Color(red: 0.0, green: 0.38, blue: 0.84)
    }

    static func needsText(for scheme: ColorScheme) -> Color {
        scheme == .dark ? .orange : Color(red: 0.72, green: 0.34, blue: 0.0)
    }
}

struct SessionRow: View {
    let session: Session
    let group: SessionGroup
    let isUnread: Bool
    let isPinned: Bool
    let isLive: Bool
    let showProject: Bool
    let compactWidth: Bool
    @Environment(Gateway.self) private var gateway
    @Environment(\.colorScheme) private var scheme
    private var model: String { ModelShorthand.name(session.model) }
    private var hasFailed: Bool { session.state == "failed" }
    private var question: PendingQuestion? { gateway.sessionQuestion(session) }
    private var questionSettled: Bool { gateway.isQuestionSettled(session) }
    /// Read or done.
    private var isPutAway: Bool { group == .read || group == .done }
    private var isEmphasized: Bool { isUnread || group == .needs }

    var body: some View {
        let titleFont: Font = compactWidth ? .body : .callout
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            StateMark(group: group, isUnread: isUnread, hasFailed: hasFailed,
                      hasQuestion: question != nil, questionSettled: questionSettled,
                      isLive: isLive, activity: session.activity)
                .accessibilityHidden(isPutAway)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title)
                    .font(isEmphasized ? titleFont.weight(.semibold) : titleFont)
                    .foregroundStyle(titleColor)
                    .lineLimit(2)
                if let question, !isPutAway {
                    SessionQuestionPreview(question: question)
                }
                HStack(spacing: 4) {
                    if session.isFork {
                        Image(systemName: "arrow.triangle.branch")
                            .imageScale(.small)
                            .accessibilityLabel("Forked")
                    }
                    // Only the project gives way when the line is full.
                    if showProject { Text(session.project).truncationMode(.middle) }
                    if !model.isEmpty {
                        Text(showProject ? "· \(model)" : model).layoutPriority(1)
                    }
                    Spacer(minLength: 8)
                    DraftMark(session: session.id)
                    if isPinned, group != .pinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Pinned")
                    }
                    TimelineView(.periodic(from: session.updatedAt, by: 60)) { tick in
                        Text(Sidebar.age(since: session.updatedAt, now: tick.date))
                            .accessibilityLabel(Text(session.updatedAt, style: .relative))
                    }
                        .font(isEmphasized ? .caption.weight(.medium) : .caption)
                        .foregroundStyle(timeColor)
                        .monospacedDigit()
                        .layoutPriority(1)
                }
                .font(.caption)
                .foregroundStyle(metadataColor)
                .lineLimit(1)
            }
        }
        .opacity(isLive ? 1 : 0.78)
        .animation(.easeInOut(duration: 0.25), value: isLive)
        .accessibilityElement(children: .combine)
        .accessibilityValue(isPutAway ? group.title : "")
    }

    private var titleColor: Color {
        isPutAway ? Color.primary.opacity(scheme == .dark ? 0.72 : 0.75) : .primary
    }

    private var metadataColor: Color {
        Color.primary.opacity(0.64)
    }

    private var timeColor: Color {
        if isUnread { return SessionGroupTint.unreadText(for: scheme) }
        switch group {
        case .needs: return hasFailed ? .red : SessionGroupTint.needsText(for: scheme)
        case .pinned, .todo, .unread, .running, .read, .done: return metadataColor
        }
    }
}

/// An unsent message waits here. Its own view, so typing redraws this and not the list.
private struct DraftMark: View {
    let session: String
    @Environment(Gateway.self) private var gateway

    var body: some View {
        if gateway.hasDraft(session) {
            Image(systemName: "pencil")
                .font(.caption.weight(.semibold))
                .accessibilityLabel("Draft")
        }
    }
}

private struct SessionQuestionPreview: View {
    let question: PendingQuestion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 5) {
            previewText
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
            if question.questions.count > 1 {
                let extra = question.questions.count - 1
                Text("+\(extra)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        Color.accentColor.opacity(scheme == .dark ? 0.22 : 0.14),
                        in: Capsule()
                    )
                    .fixedSize()
                    .accessibilityLabel("\(extra) more \(extra == 1 ? "question" : "questions")")
            }
        }
        .padding(.vertical, 1)
    }

    private var previewText: Text {
        let header = question.summaryHeader
        let text = question.summaryQuestion
        if header.isEmpty {
            return Text(text).foregroundStyle(.secondary)
        }
        let topic = Text(header).fontWeight(.semibold).foregroundStyle(Color.accentColor)
        let dot = Text(" · ").foregroundStyle(.tertiary)
        let body = Text(text).foregroundStyle(.secondary)
        return Text("\(topic)\(dot)\(body)")
    }
}

private struct StateMark: View {
    let group: SessionGroup
    let isUnread: Bool
    let hasFailed: Bool
    let hasQuestion: Bool
    var questionSettled = false
    let isLive: Bool
    /// `active`, `quiet` or `command` while running (`Session.activity`).
    let activity: String?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size))
            .foregroundStyle(color)
            .overlay { if isSpinning { RunningDot(quiet: activity == "quiet") } }
            .frame(width: 14)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
    }

    /// Not while disconnected: it may have finished since.
    private var isSpinning: Bool { group == .running && isLive && !isCommand }

    /// The turn is over and a command it started is not.
    private var isCommand: Bool { group == .running && activity == "command" }

    private var size: CGFloat {
        switch group {
        case .pinned: 11
        case .needs: 13
        case .todo, .unread: 10
        case .running: isCommand ? 12 : 9
        case .read, .done: 9
        }
    }

    private var symbol: String {
        switch group {
        case .pinned: "pin.fill"
        case .needs: hasFailed ? "xmark.circle.fill"
            : (hasQuestion || questionSettled) ? "questionmark.circle.fill" : "exclamationmark.circle.fill"
        case .running: isCommand ? "hourglass" : activity == "quiet" ? "circle" : "circle.fill"
        case .todo, .unread, .read, .done: "circle.fill"
        }
    }

    private var color: Color {
        switch group {
        case .pinned: isUnread ? .accentColor : .secondary
        case .needs: hasFailed ? .red
            : questionSettled ? .clear : SessionGroupTint.needsText(for: scheme)
        case .todo: isUnread ? .accentColor : .clear
        case .unread: .accentColor
        case .running: isSpinning ? .clear : isCommand && isLive ? RunningDot.ink(for: scheme) : .secondary
        case .read, .done: .clear
        }
    }

    private var label: String {
        switch group {
        case .pinned: isUnread ? "Pinned, not read" : "Pinned"
        case .needs: hasFailed ? "Failed" : questionSettled ? "" : hasQuestion ? "Has a question" : "Waiting for you"
        case .todo: isUnread ? "Finished, not read" : ""
        case .unread: "Finished, not read"
        case .running:
            switch activity {
            case "command": "Waiting for a command"
            case "quiet": "Working, quiet for a while"
            default: "Working"
            }
        case .read: "Read"
        case .done: "Done"
        }
    }
}

/// Says a session was marked done, with the way back.
struct UndoBar: View {
    let undo: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle").foregroundStyle(.green)
            Text("Marked done")
            Spacer(minLength: 24)
            Button("Undo", action: undo)
                .fontWeight(.semibold)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .accessibilityIdentifier("undo done")
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: 380)
        .glassEffect()
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }
}

/// The Mac sidebar's RunningDot: a steady center and a fading arc, one orbit every 1.5s.
struct RunningDot: View {
    var size: CGFloat = 14
    /// Hollow: the turn is open, but nothing new has come for a while.
    var quiet = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var spinning = false

    private var ink: Color { Self.ink(for: scheme) }

    static func ink(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.60, green: 0.54, blue: 0.97)
            : Color(red: 0.42, green: 0.33, blue: 0.85)
    }

    var body: some View {
        ZStack {
            if quiet {
                Circle().strokeBorder(ink.opacity(0.85), lineWidth: 1.2)
                    .frame(width: size * 0.42, height: size * 0.42)
            } else {
                Circle().fill(ink.opacity(0.85)).frame(width: size * 0.4, height: size * 0.4)
            }
            if reduceMotion {
                Circle().strokeBorder(ink, lineWidth: 1.5)
            } else {
                Circle().trim(from: 0, to: 0.32)
                    .stroke(
                        AngularGradient(colors: [ink.opacity(0), ink], center: .center,
                                        startAngle: .zero, endAngle: .degrees(360 * 0.32)),
                        style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    .padding(0.8)
                    .rotationEffect(.degrees(spinning ? 360 : 0))
                    .animation(.linear(duration: 1.5).repeatForever(autoreverses: false), value: spinning)
                    .onAppear { spinning = true }
                    .onDisappear { spinning = false }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct ConnectingStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack {
            RunningDot(size: 24)
            configuration.label
        }
        .foregroundStyle(.secondary)
    }
}

/// Narrows the list, and steps through what is unread. Above the list, so a narrow iPad
/// sidebar's toolbar has room for Search.
struct SidebarFilterBar<More: View>: View {
    let projects: [SidebarProject]
    let unread: Int
    @Binding var project: SidebarProject?
    @Binding var unreadOnly: Bool
    @ViewBuilder let more: More
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 6) {
            Menu {
                Picker("Project", selection: $project) {
                    Text("All Projects").tag(SidebarProject?.none)
                    ForEach(projects) { Text($0.name).tag(SidebarProject?.some($0)) }
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "folder")
                    if let project {
                        Text(project.name).lineLimit(1).truncationMode(.middle)
                    } else {
                        ViewThatFits(in: .horizontal) {
                            Text("All Projects").fixedSize()
                            Text("All")
                        }
                    }
                    Image(systemName: "chevron.down").font(.caption2.weight(.bold))
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(project == nil ? Color.primary : SessionGroupTint.unreadText(for: scheme))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Project")
            .accessibilityValue(project?.name ?? "All Projects")
            .accessibilityIdentifier("project-filter")
            Spacer(minLength: 0)
            Button { unreadOnly.toggle() } label: {
                HStack(spacing: 5) {
                    Text("Unread")
                    if unread > 0 { Text(unread, format: .number).monospacedDigit() }
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(unreadOnly ? SessionGroupTint.unreadText(for: scheme) : .primary)
                .padding(.horizontal, 10)
                .frame(minHeight: 30)
                .background(unreadOnly ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.08), in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .layoutPriority(1)
            .accessibilityLabel("Unread Only")
            .accessibilityValue(unread == 1 ? "1 unread session" : "\(unread) unread sessions")
            .accessibilityAddTraits(unreadOnly ? .isSelected : [])
            .accessibilityIdentifier("unread-filter")
            Menu { more } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("More")
            .accessibilityIdentifier("sidebar-more")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .padding(.leading, 16)
        .padding(.trailing, 4)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .overlay(alignment: .bottom) { Divider() }
    }
}

/// Why no session is listed, and the way back.
struct SidebarEmptyState: View {
    let search: String
    /// The project or Space the list is narrowed to.
    let place: String?
    let unreadOnly: Bool
    let showAllTitle: String
    let showAll: () -> Void

    var body: some View {
        ContentUnavailableView {
            if !search.isEmpty {
                Label("No Results for \u{201C}\(search)\u{201D}", systemImage: "magnifyingglass")
            } else if unreadOnly {
                Label("Nothing Unread", systemImage: "checkmark.circle")
            } else {
                Label("No Sessions", systemImage: "folder")
            }
        } description: {
            if let place { Text("In \(place)") }
        } actions: {
            Button(showAllTitle, action: showAll)
                .buttonStyle(.bordered)
                .controlSize(.large)
        }
    }
}
