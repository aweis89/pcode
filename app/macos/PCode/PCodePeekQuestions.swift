import SwiftUI

/// The questions that led to the latest one, above it in Peek: "do #1" alone doesn't say what
/// the session was about. Each is a line or two until opened, which shows it in full with the
/// answer it got. Answers are looked up only then, so the card never waits for them.
struct PCodeEarlierQuestionsView: View {
    /// Shown without asking. The final answer has to stay in view below them.
    static let shownCount = 3

    let questions: [PCodeSessionResults.Question]
    let theme: PCodeTranscriptTheme
    let directory: String
    var openFile: @MainActor (_ path: String, _ line: Int?, _ endLine: Int?) -> Void = { _, _, _ in }
    let loadAnswer: @MainActor (PCodeSessionResults.Question) async -> PCodeEarlierAnswer

    @State private var showsAll = false

    /// The newest few, or everything: the ones nearest the final question explain it best.
    static func visible(
        _ questions: [PCodeSessionResults.Question], showsAll: Bool
    ) -> ArraySlice<PCodeSessionResults.Question> {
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
                    .padding(.leading, PCodeEarlierQuestionRow.indent)
                }
                ForEach(visible) { question in
                    PCodeEarlierQuestionRow(
                        question: question, theme: theme, directory: directory,
                        openFile: openFile, loadAnswer: loadAnswer)
                }
            }
        }
    }
}

enum PCodeEarlierAnswer {
    case loading
    case found(PCodeSessionResults.Answer)
    /// The turn ended without one.
    case missing
    /// The journal couldn't be read; opening the question again retries.
    case unreadable

    init(to question: PCodeSessionResults.Question, in tree: PCodeConversationTree) {
        self = PCodeSessionResults.answer(to: question, in: tree).map { .found($0) } ?? .missing
    }
}

private struct PCodeEarlierQuestionRow: View {
    static let indent: CGFloat = 16

    let question: PCodeSessionResults.Question
    let theme: PCodeTranscriptTheme
    let directory: String
    let openFile: @MainActor (_ path: String, _ line: Int?, _ endLine: Int?) -> Void
    let loadAnswer: @MainActor (PCodeSessionResults.Question) async -> PCodeEarlierAnswer

    @ObservedObject private var typography = PCodeTypography.shared
    @State private var expanded = false
    @State private var lookup = PCodeEarlierAnswer.loading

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
                        : PCodeConversationTurnNode.singleLineExcerpt(question.prompt, limit: 300))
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
            PCodeResultMarkdown(
                markdown: answer.fullText, typography: typography.snapshot,
                background: theme.background, foreground: theme.foreground,
                isDark: theme.isDark, directory: directory, openFile: openFile)
                .equatable()
        case .missing: note("This turn ended without a final answer.")
        case .unreadable: note("Couldn't read this session's transcript.")
        }
    }
}

private extension PCodeEarlierQuestionRow {
    func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
    }
}

/// What an open session's Peek shows above the answer: the brief, when on, and the earlier
/// questions. Its tree already holds their answers.
struct PCodePanePeekLead: View {
    let pane: PCodeSessionPane
    @ObservedObject var treeStore: PCodeConversationTreeStore
    let theme: PCodeTranscriptTheme

    var body: some View {
        let questions = PCodeSessionResults.earlierQuestions(in: treeStore.tree)
        VStack(alignment: .leading, spacing: 16) {
            PCodePeekBrief(questions: questions.count, version: treeStore.tree.activeID) { [weak treeStore] in
                treeStore?.tree
            }
            PCodeEarlierQuestionsView(
                questions: questions,
                theme: theme, directory: pane.directory,
                openFile: { [weak pane] path, line, endLine in
                    pane?.openFileInInspector(path: path, line: line, endLine: endLine)
                }
            ) { [weak treeStore] question in
                treeStore.map { PCodeEarlierAnswer(to: question, in: $0.tree) } ?? .unreadable
            }
        }
    }
}

/// The session brief where it applies: turned on, a model to write it, and more than one request.
struct PCodePeekBrief: View {
    let questions: Int
    let version: AnyHashable
    let loadTree: @MainActor () async -> PCodeConversationTree?
    @ObservedObject private var preferences = PCodeTranscriptPreferences.shared

    var body: some View {
        if preferences.sessionBrief, questions > 0, PCodeSpeechCleanup.isAvailable {
            PCodeSessionBriefView(version: version, loadTree: loadTree)
        }
    }
}

/// Peek of a closed session: its result read from disk (the digest of its journal, tracked
/// work and the review item), with no host and no transcript rows built.
struct PCodeClosedPeekResultView: View {
    let sessionID: String
    let digest: PCodePeekDigest
    let directory: String
    @ObservedObject var workspace: PCodeWorkspace
    let theme: PCodeTranscriptTheme
    let onShowTranscript: () -> Void
    /// The commit the session's worktree is on now, so a pull request that merged before later
    /// commits isn't shown as theirs. Nil in a main checkout, or once the worktree is gone.
    @State private var head: String?

    var body: some View {
        let item = workspace.reviewItems[sessionID]
        let questions = PCodeSessionResults.earlierQuestions(in: digest.tree)
        let results = PCodeSessionResults.build(
            tree: digest.tree,
            plan: digest.plan,
            review: item?.snapshot,
            reviewCheckedAt: item?.checkedAt,
            head: head,
            trackedWork: workspace.resources.taskBoard.trackedWork(for: sessionID))
        var actions = PCodeResultCardActions()
        if let item {
            actions.refreshReview = { [weak workspace] in try await workspace?.refreshReview(item) }
        }
        return PCodePeekResultScroll(theme: theme, onShowTranscript: onShowTranscript) {
            PCodeResultCard(
                results: results, showsAnswer: true, theme: theme, directory: directory, actions: actions,
                attention: workspace.resources.attention.event(for: sessionID),
                lead: questions.isEmpty ? nil : AnyView(VStack(alignment: .leading, spacing: 16) {
                    PCodePeekBrief(
                        questions: questions.count, version: [sessionID, results.latest?.id ?? ""]
                    ) { [sessionID] in await PCodePeekDigestCache.shared.loadFullTree(sessionID) }
                    PCodeEarlierQuestionsView(
                        questions: questions, theme: theme, directory: directory
                    ) { [sessionID] question in
                        // The digest leaves earlier answers out: read them once one is asked for.
                        guard let tree = await PCodePeekDigestCache.shared.loadFullTree(sessionID)
                        else { return .unreadable }
                        return PCodeEarlierAnswer(to: question, in: tree)
                    }
                }))
        }
        .task(id: directory) {
            let checkout = await PCodeGitDiffProvider().worktreeCheckout(in: directory)
            guard !Task.isCancelled else { return }
            head = checkout?.split(separator: " ").last.map(String.init)
        }
    }
}
