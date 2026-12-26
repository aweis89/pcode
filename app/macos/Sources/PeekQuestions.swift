import SwiftUI

/// The questions that led to the latest one, above it in Peek: "do #1" alone doesn't say what
/// the session was about. Each is a line or two until opened, which shows it in full with the
/// answer it got. Answers are looked up only then, so the card never waits for them.
struct EarlierQuestionsView: View {
    /// Shown without asking. The final answer has to stay in view below them.
    static let shownCount = 3

    let questions: [SessionResults.Question]
    let theme: TranscriptTheme
    let directory: String
    var openFile: @MainActor (_ path: String, _ line: Int?, _ endLine: Int?) -> Void = { _, _, _ in }
    let loadAnswer: @MainActor (SessionResults.Question) async -> EarlierAnswer

    @State private var showsAll = false

    /// The newest few, or everything: the ones nearest the final question explain it best.
    static func visible(
        _ questions: [SessionResults.Question], showsAll: Bool
    ) -> ArraySlice<SessionResults.Question> {
        // A button that reveals a single row would only take that row's place.
        showsAll || questions.count <= shownCount + 1 ? questions[...] : questions.suffix(shownCount)
    }

    var body: some View {
        let visible = Self.visible(questions, showsAll: showsAll)
        let hidden = questions.count - visible.count
        if !questions.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("EARLIER QUESTIONS")
                    .font(.system(size: 10.5, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                if hidden > 0 {
                    Button { showsAll = true } label: {
                        Text("Show \(hidden) more")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, EarlierQuestionRow.indent)
                }
                ForEach(visible) { question in
                    EarlierQuestionRow(
                        question: question, theme: theme, directory: directory,
                        openFile: openFile, loadAnswer: loadAnswer)
                }
            }
        }
    }
}

enum EarlierAnswer {
    case loading
    case found(SessionResults.Answer)
    /// The turn ended without one.
    case missing
    /// The journal couldn't be read; opening the question again retries.
    case unreadable

    init(to question: SessionResults.Question, in tree: ConversationTree) {
        self = SessionResults.answer(to: question, in: tree).map { .found($0) } ?? .missing
    }
}

private struct EarlierQuestionRow: View {
    static let indent: CGFloat = 16

    let question: SessionResults.Question
    let theme: TranscriptTheme
    let directory: String
    let openFile: @MainActor (_ path: String, _ line: Int?, _ endLine: Int?) -> Void
    let loadAnswer: @MainActor (SessionResults.Question) async -> EarlierAnswer

    @ObservedObject private var typography = Typography.shared
    @State private var expanded = false
    @State private var lookup = EarlierAnswer.loading

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { expanded.toggle() } label: {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: Self.indent, alignment: .leading)
                    Text(verbatim: expanded
                        ? question.prompt
                        : ConversationTurnNode.singleLineExcerpt(PromptImages.displayText(question.prompt), limit: 300))
                        .font(.system(size: 12))
                        .foregroundStyle(expanded ? .primary : .secondary)
                        .lineLimit(expanded ? nil : 2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(expanded ? "Hide the answer" : "Show the answer")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            if expanded {
                answerView
                    .padding(.leading, Self.indent)
                    .padding(.bottom, 8)
                    .task {
                        switch lookup {
                        case .found, .missing: return
                        case .loading, .unreadable: break
                        }
                        lookup = .loading
                        let answer = await loadAnswer(question)
                        guard !Task.isCancelled else { return }
                        lookup = answer
                    }
            }
        }
    }

    @ViewBuilder private var answerView: some View {
        switch lookup {
        case .loading:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Loading answer…").font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
        case .found(let answer):
            ResultMarkdown(
                markdown: answer.fullText, typography: typography.snapshot,
                background: theme.background, foreground: theme.foreground,
                isDark: theme.isDark, directory: directory, openFile: openFile, palette: theme.palette)
                .equatable()
        case .missing: note("This turn ended without a final answer.")
        case .unreadable: note("Couldn't read this session's transcript.")
        }
    }
}

private extension EarlierQuestionRow {
    func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
    }
}

/// An open session's earlier questions. Its tree already holds their answers.
struct PaneEarlierQuestions: View {
    let pane: SessionPane
    @ObservedObject var treeStore: ConversationTreeStore
    let theme: TranscriptTheme

    var body: some View {
        EarlierQuestionsView(
            questions: SessionResults.earlierQuestions(in: treeStore.tree),
            theme: theme, directory: pane.directory,
            openFile: { [weak pane] path, line, endLine in
                pane?.openFileInInspector(path: path, line: line, endLine: endLine)
            }
        ) { [weak treeStore] question in
            treeStore.map { EarlierAnswer(to: question, in: $0.tree) } ?? .unreadable
        }
    }
}

/// Peek of a closed session: its result read from disk (the digest of its journal, tracked
/// work and the review item), with no host and no transcript rows built.
struct ClosedPeekResultView: View {
    let sessionID: String
    let digest: PeekDigest
    let directory: String
    @ObservedObject private var taskBoard: TaskBoardStore
    @ObservedObject private var attentionStore: SessionAttentionStore
    let theme: TranscriptTheme
    let onShowTranscript: () -> Void

    init(
        sessionID: String, digest: PeekDigest, directory: String, workspace: Workspace,
        theme: TranscriptTheme, onShowTranscript: @escaping () -> Void
    ) {
        self.sessionID = sessionID
        self.digest = digest
        self.directory = directory
        taskBoard = workspace.resources.taskBoard
        attentionStore = workspace.resources.attention
        self.theme = theme
        self.onShowTranscript = onShowTranscript
    }

    var body: some View {
        let results = SessionResults.build(
            tree: digest.tree,
            trackedWork: taskBoard.trackedWork(for: sessionID))
        return PeekResultScroll(theme: theme, onShowTranscript: onShowTranscript) {
            ResultCard(
                results: results, scope: .full, theme: theme, directory: directory,
                attention: attentionStore.event(for: sessionID),
                lead: AnyView(EarlierQuestionsView(
                    questions: SessionResults.earlierQuestions(in: digest.tree),
                    theme: theme, directory: directory
                ) { [sessionID] question in
                    // The digest leaves earlier answers out: read them once one is asked for.
                    guard let tree = await PeekDigestCache.shared.loadFullTree(sessionID)
                    else { return .unreadable }
                    return EarlierAnswer(to: question, in: tree)
                }))
        }
    }
}
