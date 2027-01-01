import AppKit
import Combine
import SwiftUI

extension TranscriptItem {
    var inlineQuestions: [AskedQuestion] {
        guard case .tool(let call, _) = payload else { return [] }
        return call.questions
    }

    /// What a message does to the questions before it, as the host settles them (`message_arrived`
    /// in `src/pcode/notifications.py`).
    enum QuestionReply {
        case answers([AnsweredQuestion])
        /// It takes them down unanswered.
        case passes
    }

    /// Nil for what leaves questions be: a schedule, a finished job or a `!command`.
    var questionReply: QuestionReply? {
        guard case .prompt(_, let text, false) = payload else { return nil }
        if let batch = AnsweredQuestion.parse(text) { return .answers(batch) }
        let isMessage = promptSource.isEmpty || PromptOrigin(promptSource).kind == "conductor"
        return isMessage && !ComposerSession.isShellCommand(text) ? .passes : nil
    }
}

extension [TranscriptItem] {
    /// The reader's answers to the questions in row `index`, including batches delivered on
    /// later turns or after another card, and whether they moved on from the rest.
    func replies(toQuestionsAt index: Int) -> (answers: [AnsweredQuestion], movedOn: Bool) {
        var answers: [AnsweredQuestion] = []
        var askedSince: Set<String> = []
        for row in indices.dropFirst(index + 1) {
            askedSince.formUnion(self[row].inlineQuestions.map(\.question))
            switch self[row].questionReply {
            case .answers(let batch):
                let own = batch.filter { !askedSince.contains($0.question) }
                answers += own
                if own.count < batch.count { return (answers, true) }
            case .passes: return (answers, true)
            case nil: continue
            }
        }
        return (answers, false)
    }
}

/// The card lives on the tool row. Only its location, not a second copy of the
/// form, belongs in the composer. Keep the draft in the watcher across unmounts.
final class InlineQuestions: ObservableObject {
    enum Location { case above, visible, below }
    @Published private(set) var location: Location?
    weak var document: TranscriptDocumentView?
    weak var pane: SessionPane?
    weak var store: SessionAttentionStore?
    weak var watcher: NotificationWatcher?
    private(set) var event: SessionAttention?
    private(set) var rowID: String?
    private var observation: AnyCancellable?
    private var sessionID: String?
    private var queued = false
    private var landing = false
    private var expanded: Set<String> = []

    static func decode(_ arguments: String) -> [AskedQuestion]? {
        struct Arguments: Decodable { let questions: [AskedQuestion] }
        guard let args = try? JSONDecoder().decode(Arguments.self, from: Data(arguments.utf8)) else { return nil }
        // Match AskedQuestion.clean, including the limits on the one-line wire fields.
        func line(_ value: String, limit: Int) -> String {
            String(value.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(limit))
                .trimmingCharacters(in: .whitespaces)
        }
        return args.questions.map {
            AskedQuestion(line($0.question, limit: 500), header: line($0.header, limit: 24),
                          options: $0.options, multiSelect: $0.multiSelect)
        }
    }

    @MainActor func connect(_ doc: TranscriptDocumentView, pane: SessionPane, store: SessionAttentionStore) {
        guard document !== doc || sessionID != pane.sessionID || watcher !== store.notificationWatcher else { return }
        document = doc
        self.pane = pane
        self.store = store
        watcher = store.notificationWatcher
        sessionID = pane.sessionID
        doc.inlineQuestions = self
        landing = store.question(for: sessionID) != nil
        observation = store.$bySession.map { [id = pane.sessionID] events in
            id.flatMap { events[$0] }.flatMap { $0.kind == "question" ? $0 : nil }
        }.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] event in
            guard let self else { return }
            let previous = self.rowID
            let submitted = self.event.flatMap { self.watcher?.draft(for: $0) }?.isBusy == true
            if self.event?.id != event?.id { self.rowID = nil }
            self.event = event
            self.refresh()
            if let previous { self.document?.resizeQuestion(previous, reader: submitted) }
        }
    }

    @MainActor func refresh(returning: Bool = false) {
        if returning && event != nil { landing = true }
        guard !queued, event != nil || location != nil else { return }
        queued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.queued = false
            self.update()
        }
    }

    @MainActor private func update() {
        guard let doc = document, doc.inlineQuestions === self else { return }
        guard let event else {
            if location != nil { location = nil }
            landing = false
            return
        }
        let id = event.toolCallID.map { "call-" + $0 } ?? rowID ?? doc.items.last(where: {
            !$0.inlineQuestions.isEmpty && $0.inlineQuestions.map(\.question) == event.asks.map(\.question)
        })?.id
        guard let id, let index = doc.itemIndexByID[id], doc.items.indices.contains(index),
              !doc.items[index].inlineQuestions.isEmpty, doc.layoutEngine.entries.indices.contains(index) else {
            if location != nil { location = nil }
            return
        }
        let arrived = rowID != id
        if arrived {
            rowID = id
            doc.resizeQuestion(id, reader: false)
        }
        if (landing || (arrived && doc.following.followsBottom)) && !doc.following.isLiveScrolling {
            reveal()
        }
        landing = false
        guard let scroll = doc.enclosingScrollView else { return }
        let row = doc.layoutEngine.entries[index]
        let clip = scroll.contentView.bounds
        let next: Location = row.yOffset + row.height <= clip.minY + scroll.contentInsets.top ? .above
            : row.yOffset >= clip.maxY - scroll.contentInsets.bottom ? .below : .visible
        if location != next { location = next }
    }

    /// Rows whose card the reader dismissed, of which the transcript has no record.
    private(set) var dismissed: Set<String> = []

    @MainActor func dismiss() {
        guard let event else { return }
        if let rowID { dismissed.insert(rowID) }
        store?.dismiss(event.sessionID)
        document?.knownOutline = nil
        (document?.enclosingScrollView as? TranscriptScrollView)?.marks.refresh()
    }

    @MainActor func reveal() {
        guard let doc = document, let id = rowID, let index = doc.itemIndexByID[id],
              let scroll = doc.enclosingScrollView, doc.layoutEngine.entries.indices.contains(index) else { return }
        let clip = scroll.contentView.bounds
        let row = doc.layoutEngine.entries[index]
        let top = clip.minY + scroll.contentInsets.top
        if row.yOffset >= top && row.yOffset + row.height <= clip.maxY - scroll.contentInsets.bottom { return }
        doc.unpinFromBottom()
        doc.places.dropNewLanding()
        for _ in 0..<2 {
            let entry = doc.layoutEngine.entries[index]
            let context = min(96, max(12, clip.height - entry.height - 24))
            doc.scrollClip(toY: entry.yOffset - scroll.contentInsets.top - context, in: scroll)
            doc.mountViews(in: doc.pcodeClipViewportRect)
        }
        doc.refreshJumpToBottomVisibility()
    }

    /// Pair each reply once. Two questions can have identical wording under
    /// different topics, and the last batch needn't answer the last question.
    static func matched(_ answers: [AnsweredQuestion], to questions: [AskedQuestion]) -> [AnsweredQuestion?] {
        var remaining = answers
        return questions.map { question in
            let header = question.header.contains("]") ? "" : question.header
            guard let index = remaining.firstIndex(where: { $0.question == question.question && $0.header == header })
            else { return nil }
            return remaining.remove(at: index)
        }
    }

    @MainActor func history(_ id: String, questions: [AskedQuestion], answers: [AnsweredQuestion]) -> some View {
        QuestionHistory(questions: questions, answers: Self.matched(answers, to: questions), expanded: expanded.contains(id)) { [weak self] in
            guard let self else { return }
            if !self.expanded.insert(id).inserted { self.expanded.remove(id) }
            self.document?.resizeQuestion(id, reader: true)
        }
    }
}

extension TranscriptTarget {
    /// The terminal prints the options as a transient note. It is redundant only
    /// when this transcript already has the corresponding interactive row.
    func hasQuestionNote(_ text: String) -> Bool {
        guard text.hasPrefix("Question: ") else { return false }
        return rawItems.suffix(12).contains { item in
            guard let first = item.inlineQuestions.first else { return false }
            return text.hasPrefix("Question: " + first.question)
        }
    }
}

extension TranscriptDocumentView {
    func resizeQuestion(_ id: String, reader: Bool) {
        guard itemIndexByID[id] != nil else { return }
        if reader { shrinkHolds.readerResized(id) }
        appliedStates.removeValue(forKey: id)
        mountViews(in: pcodeClipViewportRect)
    }

    /// The host may acknowledge submission before echoing the user prompt. In that
    /// order the newly collapsed row has already drawn without its answers.
    func refreshQuestionHistory(for item: TranscriptItem) {
        guard case .prompt(_, let text, false) = item.payload, text.contains("→ "),
              let id = items.last(where: { !$0.inlineQuestions.isEmpty })?.id,
              mountedRow(forItemID: id) != nil else { return }
        appliedStates.removeValue(forKey: id)
    }

    func answers(after index: Int) -> [AnsweredQuestion] { items.replies(toQuestionsAt: index).answers }
}

private struct QuestionHistory: View {
    let questions: [AskedQuestion]
    let answers: [AnsweredQuestion?]
    let expanded: Bool
    let toggle: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: toggle) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(questions.enumerated()), id: \.offset) { index, question in
                    QuestionAnswerLine(question: question.question, answer: answers[index], expanded: expanded)
                    if expanded {
                        ForEach(Array(question.options.enumerated()), id: \.offset) { _, option in
                            Text(option.detail.isEmpty ? option.label : "\(option.label) · \(option.detail)")
                                .font(.system(size: 12.5)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.leading, QuestionMetrics.mark + QuestionMetrics.markGap)
                        }
                    }
                }
            }
            .multilineTextAlignment(.leading)
            // The mark is centered in a wider slot: this puts its edge on the prose's.
            .padding(.leading, 4).padding(.trailing, 18).padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .topTrailing) {
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
                    .padding(.top, 8).opacity(hovering || expanded ? 1 : 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(expanded ? "Hide the choices" : "Show the choices")
    }
}

final class InlineQuestionRow: NSView, TranscriptRowHosting, TranscriptControl {
    let itemKind = TranscriptItem.Kind.tool
    var primaryTextView: TextKit2BlockView? { nil }
    var selectableTextLength: Int { 0 }
    func setSelectedRange(_ range: NSRange?) {}
    private let host = NSHostingView(rootView: AnyView(EmptyView()))
    private var height: CGFloat = 0

    func configure(_ item: TranscriptItem, index: Int, width: CGFloat, document: TranscriptDocumentView) -> CGFloat {
        if host.superview == nil { host.sizingOptions = [.intrinsicContentSize]; addSubview(host) }
        let theme = document.theme
        let nav = document.inlineQuestions
        let id = item.id
        let content: AnyView
        if nav.rowID == id, let event = nav.event, let watcher = nav.watcher, let pane = nav.pane {
            let draft = watcher.draft(for: event)
            content = AnyView(SessionQuestionCard(
                event: event, maxHeight: .infinity, composer: pane.composer, draft: draft, watcher: watcher,
                navigation: nav).id(event.id))
        } else {
            content = AnyView(nav.history(id, questions: item.inlineQuestions, answers: document.answers(after: index)))
        }
        host.rootView = AnyView(content
            .environment(\.colorScheme, theme.isDark ? .dark : .light)
            .environment(\.pcodeSurfaceColors, SurfaceColors(background: Color(theme.background), foreground: Color(theme.foreground), divider: Color(theme.floatingBorder)))
            .accentColor(Color(theme.accent))
            .frame(width: width).fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { [weak self, weak document] value in
                DispatchQueue.main.async {
                    guard let self, let document, document.mountedRow(forItemID: id) === self,
                          abs(self.height - value) > 0.5 else { return }
                    document.resizeQuestion(id, reader: true)
                }
            })
        height = ceil(host.fittingSize.height)
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        return height
    }
    override var isFlipped: Bool { true }
}
