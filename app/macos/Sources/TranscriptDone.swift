import AppKit
import Combine

/// Mark Done, or its reverse, as an answer's row shows it.
struct AnswerDone {
    let action: DoneAction
    let perform: () -> Void
}

/// The done button beside an answer's other actions: the check on the session's sidebar row.
@MainActor
final class AnswerDoneControl: NSObject {
    let button = BlockActionButton(
        title: "",
        symbol: DoneAction.markDone.symbol(hovered: false),
        accessibilityTitle: DoneAction.markDone.title,
        symbolPointSize: 12)
    private var done: AnswerDone?
    /// Clicked and still under the pointer: it shows what the click did, not what another would.
    private var showsResult = false

    var isShown: Bool { done != nil }
    /// A session that is done says so without being pointed at.
    var isDone: Bool { done?.action == .reopen }

    override init() {
        super.init()
        button.isHidden = true
        button.target = self
        button.action = #selector(pressed)
        button.layer?.cornerRadius = 5
    }

    func show(_ done: AnswerDone?) {
        self.done = done
        button.isHidden = done == nil
        if done == nil {
            button.frame = .zero
            showsResult = false
        }
    }

    /// Bring the symbol up to date and return its color.
    func style(isHovered: Bool, idle: NSColor) -> NSColor {
        guard let action = done?.action else { return idle }
        if !isHovered { showsResult = false }
        let previews = isHovered && !showsResult
        button.setIdle(symbol: action.symbol(hovered: previews), label: action.title)
        return isDone != previews ? .pcodeSuccess : idle
    }

    @objc private func pressed() {
        showsResult = true
        done?.perform()
    }
}

extension TranscriptDocumentView {
    /// What the done button under the latest answer does; nil shows none.
    var doneAction: DoneAction? {
        get { doneSync.action }
        set {
            guard doneSync.action != newValue else { return }
            doneSync.action = newValue
            mountViews(in: pcodeClipViewportRect)
        }
    }

    /// The row with the done button.
    var doneRowID: String? {
        doneAction == nil || isTurnLive ? nil : doneSync.latestAnswerRowID(in: items)
    }

    /// The row that ends the latest answer, once its turn is over: where reading ends.
    static func latestAnswerRowID(in items: [TranscriptItem]) -> String? {
        for item in items.reversed() {
            switch item.payload {
            case .answerActions, .prose(_, _, _, true, _, _):
                if item.depth == 0 { return item.id }
            case .prompt where item.isMainTurnPrompt || item.id.hasPrefix(LocalPrompt.idPrefix):
                return nil
            default:
                break
            }
        }
        return nil
    }

    func answerDone(forRow id: String) -> AnswerDone? {
        guard let doneAction, id == doneRowID else { return nil }
        return AnswerDone(action: doneAction) { [weak self] in self?.doneSync.onDone?(doneAction) }
    }
}

/// Keeps the done button under a session's latest answer the same as the one on its sidebar row.
@MainActor
final class TranscriptDoneSync {
    fileprivate(set) var action: DoneAction?
    var onDone: ((DoneAction) -> Void)?
    /// `latestAnswerRowID` as of the current rows.
    private var latestRow: (isKnown: Bool, id: String?) = (false, nil)
    private weak var document: TranscriptDocumentView?
    private weak var pane: SessionPane?
    private weak var workspace: Workspace?
    private var observation: AnyCancellable?
    private var isQueued = false

    init(document: TranscriptDocumentView) {
        self.document = document
    }

    func rowsChanged() { latestRow = (false, nil) }

    fileprivate func latestAnswerRowID(in items: [TranscriptItem]) -> String? {
        if !latestRow.isKnown { latestRow = (true, TranscriptDocumentView.latestAnswerRowID(in: items)) }
        return latestRow.id
    }

    func connect(pane: SessionPane, workspace: Workspace) {
        guard self.pane !== pane || self.workspace !== workspace else { return }
        self.pane = pane
        self.workspace = workspace
        onDone = { [weak pane, weak workspace] action in
            guard let pane else { return }
            workspace?.setDone(action == .markDone, row: .pane(pane))
        }
        // The first two are what the sidebar's rows are drawn from.
        observation = Publishers.Merge3(
            workspace.sidebarList.objectWillChange, workspace.resources.objectWillChange, pane.objectWillChange
        ).sink { [weak self] in self?.queueRefresh() }
        queueRefresh()
    }

    func disconnect() {
        observation = nil
        pane = nil
        workspace = nil
        onDone = nil
        document?.doneAction = nil
    }

    /// These say that a change is coming, so read it afterwards, once for all of them.
    private func queueRefresh() {
        guard !isQueued else { return }
        isQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            isQueued = false
            guard let pane, let workspace else { return }
            document?.doneAction = workspace.sidebarList.doneAction(for: .pane(pane))
        }
    }
}
