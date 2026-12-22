import SwiftUI

extension PCodeSessionResults {
    /// One fact in the line that leads Peek: where the session stands, before anything is read.
    /// Only what the app, Git or GitHub observed, or what a tracked item is asking for. What
    /// the model claims about its own work stays in the sections below, labelled as claims.
    struct StatusFact: Identifiable, Equatable {
        enum Tone: Equatable { case good, neutral, attention, merged }
        /// The kind of fact: a line has one of each at most.
        let id: String
        let text: String
        let symbol: String
        let tone: Tone
        var help = ""
    }

    /// - Parameter attention: what the session is flagged for in the Inbox, if anything.
    func statusFacts(attention: PCodeSessionAttention? = nil, now: Date = Date()) -> [StatusFact] {
        var facts: [StatusFact] = []
        switch pending {
        case nil:
            if latest != nil {
                facts.append(StatusFact(id: "turn", text: "Finished", symbol: "checkmark", tone: .neutral))
            }
        case .working:
            facts.append(StatusFact(id: "turn", text: "Working", symbol: "circle.dotted", tone: .neutral))
        case .noAnswer(let status):
            let text: String
            switch status {
            case .failed: text = "Failed"
            case .cancelled: text = "Cancelled"
            case .interrupted, .running: text = "Interrupted"
            case .completed: text = "No final answer"
            }
            facts.append(StatusFact(id: "turn", text: text, symbol: "exclamationmark.circle", tone: .attention))
        }
        if let item = trackedWork.first(where: \.needsInput) {
            facts.append(StatusFact(
                id: "attention", text: "Needs your input", symbol: "questionmark.circle", tone: .attention,
                help: item.question))
        } else if let attention, attention.isPersistentAttention {
            facts.append(StatusFact(
                id: "attention", text: attention.label, symbol: attention.symbolName, tone: .attention,
                help: attention.question.isEmpty ? attention.message : attention.question))
        }
        if let pr = work?.pullRequest { facts.append(Self.fact(for: pr, now: now)) }
        if let changes = work?.changes {
            let files = "\(changes.fileCount) file\(changes.fileCount == 1 ? "" : "s")"
            var tone = StatusFact.Tone.neutral
            if case .uncommitted = changes.mergeState { tone = .attention }
            if case .merged = changes.mergeState { tone = .good }
            facts.append(StatusFact(
                id: "changes", text: [files, changes.mergeState?.label].compactMap { $0 }.joined(separator: " · "),
                symbol: "doc.text", tone: tone, help: changes.mergeState?.detail ?? ""))
        }
        return facts
    }

    /// An open pull request can move on without the app, so an old look at one says its age.
    private static func fact(for pr: PullRequest, now: Date) -> StatusFact {
        let state: (text: String, tone: StatusFact.Tone)
        switch pr.state {
        case .merged: state = ("merged", .merged)
        case .closed: state = ("closed", .neutral)
        case .open: state = (pr.isDraft ? "draft" : "open", .neutral)
        case nil: state = ("", .neutral)
        }
        let settled = pr.state == .merged || pr.state == .closed
        var parts = [["PR #\(pr.number)", state.text].filter { !$0.isEmpty }.joined(separator: " ")]
        if !settled, !pr.checksLabel.isEmpty { parts.append(pr.checksLabel) }
        if !settled, let checkedAt = pr.checkedAt, now.timeIntervalSince(checkedAt) >= 3600 {
            let hours = Int(now.timeIntervalSince(checkedAt) / 3600)
            parts.append(hours < 48 ? "\(hours)h ago" : "\(hours / 24)d ago")
        }
        return StatusFact(
            id: "pr", text: parts.joined(separator: " · "),
            symbol: pr.state == .merged ? "arrow.triangle.merge" : "arrow.triangle.pull", tone: state.tone,
            help: pr.checkedAt.map { "\(pr.title)\nChecked \($0.formatted())" } ?? pr.title)
    }
}

/// The facts as one wrapping line of chips.
struct PCodeResultStatusLine: View {
    let facts: [PCodeSessionResults.StatusFact]
    let isDark: Bool

    var body: some View {
        PCodeChipFlowLayout(spacing: 6) {
            ForEach(facts) { fact in
                let tint = Self.tint(fact.tone)
                HStack(spacing: 4) {
                    Image(systemName: fact.symbol).font(.system(size: 9.5, weight: .semibold))
                    Text(fact.text).font(.system(size: 11, weight: .medium)).lineLimit(1)
                }
                .foregroundStyle(tint)
                .padding(.horizontal, 7)
                .frame(height: 19)
                .background(Capsule().fill(tint.opacity(isDark ? 0.18 : 0.12)))
                .help(fact.help)
                .accessibilityElement(children: .combine)
            }
        }
    }

    private static func tint(_ tone: PCodeSessionResults.StatusFact.Tone) -> Color {
        switch tone {
        case .good: return .green
        case .neutral: return .secondary
        case .attention: return .orange
        case .merged: return .purple
        }
    }
}

/// The other things said about the same request: what the model stopped on along the way, and
/// its replies to messages sent mid-turn. One line each until opened.
struct PCodeResultReplies: View {
    let replies: [PCodeSessionResults.Reply]
    let theme: PCodeTranscriptTheme
    let directory: String
    let openFile: @MainActor (_ path: String, _ line: Int?, _ endLine: Int?) -> Void

    @ObservedObject private var typography = PCodeTypography.shared
    @State private var expanded = false
    @State private var open: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            row(replies.count == 1 ? "1 earlier reply to this request" : "\(replies.count) earlier replies to this request",
                time: nil, isOpen: expanded) { expanded.toggle() }
            if expanded {
                ForEach(replies) { reply in
                    let isOpen = open.contains(reply.id)
                    VStack(alignment: .leading, spacing: 8) {
                        row(Self.label(reply), time: PCodeResultCard.relativeTime(reply.at), isOpen: isOpen) {
                            if isOpen { open.remove(reply.id) } else { open.insert(reply.id) }
                        }
                        if isOpen {
                            PCodeResultMarkdown(
                                markdown: reply.markdown, typography: typography.snapshot,
                                background: theme.background, foreground: theme.foreground,
                                isDark: theme.isDark, directory: directory, openFile: openFile)
                                .equatable()
                                .padding(.leading, 16)
                                .padding(.bottom, 8)
                        }
                    }
                    .padding(.leading, 16)
                }
            }
        }
    }

    /// A reply to a mid-turn message goes by that message, any other by how it starts.
    static func label(_ reply: PCodeSessionResults.Reply) -> String {
        if let question = reply.question {
            let sender: String
            switch reply.questionSource {
            case "": sender = "You"
            case "side": sender = "Side thread"
            case let source where source.hasPrefix("worker"): sender = "Sub-agent"
            case let source: sender = source.capitalized
            }
            return sender + ": " + PCodeConversationTurnNode.singleLineExcerpt(question, limit: 200)
        }
        return PCodeConversationTurnNode.singleLineExcerpt(
            PCodeConversationTurnNode.stripInlineMarkdown(reply.markdown), limit: 200)
    }

    private func row(_ text: String, time: String?, isOpen: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .frame(width: 16, alignment: .leading)
                Text(verbatim: text).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 8)
                if let time { Text(time).font(.system(size: 10.5)).foregroundStyle(.tertiary) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
    }
}
