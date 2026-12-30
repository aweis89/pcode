import AppKit

/// The conversation turn a transcript row belongs to.
struct TranscriptRowTurn {
    let turnID: String
    let promptText: String
    let isPromptRow: Bool

    /// Resolve the conversation turn owning `items[index]`, if it belongs to a main turn with a `turnID`.
    /// Walks backward to the nearest prompt so side turns (`/btw`), `!command` shell rows, and
    /// untagged in-flight turns never inherit an earlier turn's ID.
    static func owning(itemAt index: Int, in items: [TranscriptItem]) -> Self? {
        guard items.indices.contains(index) else { return nil }
        if case .prompt(_, let text, let isSide) = items[index].payload {
            guard !isSide, items[index].isMainTurnPrompt, let tid = items[index].turnID, !tid.isEmpty else {
                return nil
            }
            return Self(turnID: tid, promptText: text, isPromptRow: true)
        }
        var continuationTurnID: String?
        if case .continuation = items[index].payload {
            guard let tid = items[index].turnID, !tid.isEmpty else { return nil }
            continuationTurnID = tid
        }
        var cursor = index - 1
        while cursor >= 0 {
            let item = items[cursor]
            if case .continuation = item.payload {
                if continuationTurnID == nil {
                    guard let tid = item.turnID, !tid.isEmpty else { return nil }
                    continuationTurnID = tid
                }
                cursor -= 1
                continue
            }
            if case .prompt(_, let text, let isSide) = item.payload {
                if isSide {
                    if continuationTurnID != nil {
                        cursor -= 1
                        continue
                    }
                    return nil
                }
                if !item.isMainTurnPrompt {
                    // `!command` runs outside a turn; mid-turn steering continues the enclosing turn.
                    if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("!") {
                        if continuationTurnID != nil {
                            cursor -= 1
                            continue
                        }
                        return nil
                    }
                    cursor -= 1
                    continue
                }
                guard let tid = continuationTurnID ?? item.turnID, !tid.isEmpty else {
                    return nil
                }
                return Self(turnID: tid, promptText: text, isPromptRow: false)
            }
            cursor -= 1
        }
        if let tid = continuationTurnID {
            return Self(turnID: tid, promptText: "", isPromptRow: false)
        }
        return nil
    }
}

/// Builds the transcript's right-click menu and the turn actions on its rows, and carries out
/// what they choose. Menu items hold their target weakly, so the transcript keeps this alive.
@MainActor
final class TranscriptMenus: NSObject, NSUserInterfaceValidations {
    /// What the transcript itself does for its menus.
    struct ViewActions {
        let copyText: (String) -> Void
        let openLink: (URL) -> Void
        let promptStyle: () -> PromptStyle
        let setPromptStyle: (PromptStyle) -> Void
        let groupTools: () -> Bool
        let setGroupTools: (Bool) -> Void
        let askAboutSelection: () -> Void
    }

    /// What was under the pointer when the right-click menu opened.
    struct Click {
        var link: URL?
        /// The tool group under the pointer, when it has something to inspect.
        var toolGroup: ToolGroupCardView?
        var quote: String?
        var workerMessage: String?
        var table: MarkdownTable?
        var answerMarkdown: String?
        var turn: TranscriptRowTurn?
        var canAskAboutSelection = false
    }

    private final class TurnForkPayload: NSObject {
        let turnID: String
        let turnNumber: Int?
        let promptExcerpt: String

        init(turnID: String, turnNumber: Int?, promptExcerpt: String) {
            self.turnID = turnID
            self.turnNumber = turnNumber
            self.promptExcerpt = promptExcerpt
        }
    }

    /// Puts the prompt that started `turnID` in the composer, to send in its place.
    var onEditTurn: ((_ turnID: String, _ prompt: String) -> Void)?
    /// The same for a main prompt with no turn ID yet: it waits to run, or has just started.
    var onEditWaitingPrompt: ((String) -> Void)?
    private final class TurnEditPayload: NSObject {
        let turnID: String
        let prompt: String

        init(turnID: String, prompt: String) {
            self.turnID = turnID
            self.prompt = prompt
        }
    }

    /// Restores context after `turnID` so the next message branches from there.
    var onBranchFromTurn: ((String) -> Void)?
    /// Switches the active branch to `targetNodeID` (from the inline sibling branch switcher).
    var onSwitchBranchTarget: ((String) -> Void)?
    /// Opens the Fork-into-new-session sheet anchored to `turnID`.
    var onForkSessionFromTurn: ((_ turnID: String, _ turnNumber: Int?, _ promptExcerpt: String) -> Void)?
    /// Opens the Conversation Tree popup focused on `turnID`.
    var onShowTurnInTree: ((String) -> Void)?
    /// Latest conversation-tree snapshot (active head, sibling switchers, busy flag). Set it with
    /// the transcript's `applyTreeSnapshot`, which also refreshes the rows that show it.
    var treeSnapshot = TranscriptTreeSnapshot()
    /// The turn whose prompt is being edited. Set it with the transcript's `setEditingTurn`.
    var editingTurnID: String?

    private let view: ViewActions

    init(view: ViewActions) {
        self.view = view
    }

    private var hasAnyTurnAction: Bool {
        onEditTurn != nil
            || onBranchFromTurn != nil
            || onForkSessionFromTurn != nil
            || onShowTurnInTree != nil
    }

    // MARK: Row actions

    func turnRowActions(
        forItemAt index: Int,
        in items: [TranscriptItem],
        copyMarkdown: String? = nil
    ) -> TurnRowActions? {
        guard hasAnyTurnAction else { return nil }
        guard let turn = TranscriptRowTurn.owning(itemAt: index, in: items) else {
            return waitingPromptActions(forItemAt: index, in: items)
        }
        let turnID = turn.turnID
        return TurnRowActions(
            turnID: turnID,
            promptText: turn.promptText,
            isActiveHead: treeSnapshot.activeHeadTurnID == turnID,
            isBusy: treeSnapshot.isBusy,
            onEdit: onEditTurn.map { cb in { cb(turnID, turn.promptText) } },
            onBranchFromHere: onBranchFromTurn.map { cb in { cb(turnID) } },
            onForkSession: onForkSessionFromTurn.map { cb in
                { [weak self] in
                    guard let payload = self?.forkPayload(for: turn) else { return }
                    cb(payload.turnID, payload.turnNumber, payload.promptExcerpt)
                }
            },
            onBuildMoreMenu: { [weak self] in
                self?.turnMoreMenu(for: turn, answerMarkdown: copyMarkdown)
            },
            isBeingEdited: turn.isPromptRow && editingTurnID == turnID)
    }

    /// Only Edit, for a prompt the user can see as sent before its turn has an ID.
    private func waitingPromptActions(forItemAt index: Int, in items: [TranscriptItem]) -> TurnRowActions? {
        guard let onEditWaitingPrompt, items.indices.contains(index),
              case .prompt(_, let text, isSide: false) = items[index].payload,
              items[index].isMainTurnPrompt || items[index].id.hasPrefix(LocalPrompt.idPrefix),
              items[index].promptSource.isEmpty
        else { return nil }
        return TurnRowActions(
            turnID: "", promptText: text, isActiveHead: false, isBusy: treeSnapshot.isBusy,
            onEdit: { onEditWaitingPrompt(text) }, onBranchFromHere: nil, onBuildMoreMenu: nil)
    }

    func promptSiblingActions(for turnID: String?) -> PromptSiblingActions? {
        guard let turnID,
              !turnID.isEmpty,
              let info = treeSnapshot.siblingInfoByTurnID[turnID],
              let onSwitchBranchTarget
        else { return nil }
        return PromptSiblingActions(
            info: info,
            isBusy: treeSnapshot.isBusy,
            onSelectTarget: onSwitchBranchTarget)
    }

    // MARK: Menus

    /// Overflow menu (`⋯`) anchored to a prompt or assistant answer's action row.
    func turnMoreMenu(for turn: TranscriptRowTurn, answerMarkdown: String?) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        // An answer has a button for Fork, beside this one.
        for item in branchItems(for: turn, offersFork: turn.isPromptRow) { menu.addItem(item) }

        let copyItem: NSMenuItem?
        if turn.isPromptRow {
            copyItem = copyPromptItem(for: turn)
        } else if let answerMarkdown, !answerMarkdown.isEmpty {
            copyItem = makeItem("Copy Answer as Markdown", #selector(copyTextFromMenu(_:)), answerMarkdown)
        } else {
            copyItem = nil
        }
        if let copyItem {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            menu.addItem(copyItem)
        }

        if let treeItem = showInTreeItem(for: turn) {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            menu.addItem(treeItem)
        }
        return menu.items.isEmpty ? nil : menu
    }

    /// Right-click menu: Copy for the selection, the whole answer's Markdown when the
    /// pointer is on an answer's prose, and Select All. `textResponder` handles the standard
    /// Copy and Select All actions.
    func contextMenu(for click: Click, textResponder: NSResponder) -> NSMenu {
        let menu = NSMenu()
        if let link = click.link {
            addLinkItems(for: link, to: menu)
            menu.addItem(.separator())
        }
        if let group = click.toolGroup {
            menu.addItem(makeItem(
                group.inspectButton.toolTip ?? "Show in Activity",
                #selector(inspectToolGroupFromMenu(_:)),
                group))
            menu.addItem(.separator())
        }
        let copyItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "")
        copyItem.target = textResponder
        menu.addItem(copyItem)
        if click.canAskAboutSelection {
            menu.addItem(makeItem("Add to Message", #selector(askAboutSelectionFromMenu(_:))))
        }
        if let message = click.workerMessage {
            menu.addItem(makeItem("Copy Message", #selector(copyTextFromMenu(_:)), message))
        }
        if let quote = click.quote {
            menu.addItem(makeItem("Copy Quote", #selector(copyTextFromMenu(_:)), quote))
        }
        if let table = click.table {
            menu.addItem(makeItem("Copy Table as Markdown", #selector(copyTextFromMenu(_:)), table.markdown))
            menu.addItem(makeItem("Copy Table as CSV", #selector(copyTextFromMenu(_:)), table.csv))
            if let chart = ChartSpec(table: table), let document = textResponder as? TranscriptDocumentView {
                menu.addItem(BlockMenuItem(TableBlockView.chartActionTitle) { [weak document] in
                    guard let document else { return }
                    WorkspacePreview.showChart(chart, theme: document.theme, from: document)
                })
            }
        }
        if let markdown = click.answerMarkdown {
            menu.addItem(makeItem("Copy Answer as Markdown", #selector(copyTextFromMenu(_:)), markdown))
        }
        if hasAnyTurnAction, let turn = click.turn {
            if turn.isPromptRow, let copyPrompt = copyPromptItem(for: turn) {
                menu.addItem(copyPrompt)
            }
            var turnItems = branchItems(for: turn)
            if let treeItem = showInTreeItem(for: turn) { turnItems.append(treeItem) }
            if !turnItems.isEmpty {
                menu.addItem(.separator())
                for item in turnItems {
                    menu.addItem(item)
                }
            }
        }
        menu.addItem(.separator())
        let selectAllItem = NSMenuItem(
            title: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "")
        selectAllItem.target = textResponder
        menu.addItem(selectAllItem)
        menu.addItem(.separator())
        let groupItem = makeItem("Group Tool Calls", #selector(toggleGroupToolsFromMenu(_:)))
        groupItem.state = view.groupTools() ? .on : .off
        menu.addItem(groupItem)
        let styleMenu = NSMenu()
        let promptStyle = view.promptStyle()
        for style in PromptStyle.allCases {
            let item = makeItem(style.title, #selector(setPromptStyleFromMenu(_:)), style.rawValue)
            item.state = style == promptStyle ? .on : .off
            styleMenu.addItem(item)
        }
        let styleItem = NSMenuItem(title: "Prompt Style", action: nil, keyEquivalent: "")
        styleItem.submenu = styleMenu
        menu.addItem(styleItem)
        return menu
    }

    private func makeItem(_ title: String, _ action: Selector, _ payload: Any? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = payload
        return item
    }

    /// Edit or branch, then fork: whichever apply to `turn`.
    private func forkPayload(for turn: TranscriptRowTurn) -> TurnForkPayload {
        TurnForkPayload(
            turnID: turn.turnID,
            turnNumber: treeSnapshot.turnNumberByID[turn.turnID],
            promptExcerpt: ConversationTurnNode.singleLineExcerpt(turn.promptText, limit: 120))
    }

    private func branchItems(for turn: TranscriptRowTurn, offersFork: Bool = true) -> [NSMenuItem] {
        let isBusy = treeSnapshot.isBusy
        var items: [NSMenuItem] = []
        if turn.isPromptRow {
            if !turn.promptText.isEmpty, onEditTurn != nil {
                items.append(makeItem(
                    "Edit Prompt", #selector(editTurnFromMenu(_:)),
                    TurnEditPayload(turnID: turn.turnID, prompt: turn.promptText)))
            }
        } else if treeSnapshot.activeHeadTurnID != turn.turnID, onBranchFromTurn != nil {
            let item = makeItem("Branch from Here", #selector(branchFromTurnFromMenu(_:)), turn.turnID)
            item.isEnabled = !isBusy
            item.toolTip = isBusy
                ? TurnActionTooltips.busyBranch
                : "Continue from after this answer on a new branch"
            items.append(item)
        }
        if offersFork, onForkSessionFromTurn != nil {
            items.append(makeItem(
                "Fork into New Session…", #selector(forkSessionFromTurnFromMenu(_:)), forkPayload(for: turn)))
        }
        return items
    }

    private func copyPromptItem(for turn: TranscriptRowTurn) -> NSMenuItem? {
        guard !turn.promptText.isEmpty else { return nil }
        return makeItem("Copy Prompt", #selector(copyTextFromMenu(_:)), turn.promptText)
    }

    private func showInTreeItem(for turn: TranscriptRowTurn) -> NSMenuItem? {
        guard onShowTurnInTree != nil else { return nil }
        return makeItem("Show in Tree", #selector(showTurnInTreeFromMenu(_:)), turn.turnID)
    }

    /// Whether the context menu offers to open and copy `url`.
    static func hasLinkItems(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased()) || SystemURLHandler.isSessionLink(url)
    }

    private func addLinkItems(for url: URL, to menu: NSMenu) {
        menu.addItem(makeItem("Open Link", #selector(openLinkFromMenu(_:)), url))
        menu.addItem(makeItem("Copy Link", #selector(copyTextFromMenu(_:)), url.absoluteString))
    }

    // MARK: Handlers

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        let menuItem = item as? NSMenuItem
        switch item.action {
        case #selector(copyTextFromMenu(_:)):
            return menuItem?.representedObject is String
        case #selector(editTurnFromMenu(_:)):
            return onEditTurn != nil && menuItem?.representedObject is TurnEditPayload
        case #selector(branchFromTurnFromMenu(_:)):
            return !treeSnapshot.isBusy && onBranchFromTurn != nil && menuItem?.representedObject is String
        case #selector(forkSessionFromTurnFromMenu(_:)):
            return onForkSessionFromTurn != nil && menuItem?.representedObject is TurnForkPayload
        case #selector(showTurnInTreeFromMenu(_:)):
            return onShowTurnInTree != nil && menuItem?.representedObject is String
        case #selector(setPromptStyleFromMenu(_:)):
            menuItem?.state = menuItem?.representedObject as? String == view.promptStyle().rawValue ? .on : .off
            return true
        case #selector(toggleGroupToolsFromMenu(_:)):
            menuItem?.state = view.groupTools() ? .on : .off
            return true
        case #selector(openLinkFromMenu(_:)), #selector(inspectToolGroupFromMenu(_:)), #selector(askAboutSelectionFromMenu(_:)):
            // Only offered where there is a link, a tool group or a selection to act on.
            return true
        default:
            return false
        }
    }

    @objc func copyTextFromMenu(_ sender: Any?) {
        guard let text = (sender as? NSMenuItem)?.representedObject as? String else { return }
        view.copyText(text)
    }

    @objc private func askAboutSelectionFromMenu(_ sender: Any?) {
        view.askAboutSelection()
    }

    @objc private func openLinkFromMenu(_ sender: Any?) {
        guard let url = (sender as? NSMenuItem)?.representedObject as? URL else { return }
        view.openLink(url)
    }

    @objc private func inspectToolGroupFromMenu(_ sender: Any?) {
        guard let groupView = (sender as? NSMenuItem)?.representedObject as? ToolGroupCardView else {
            return
        }
        groupView.triggerInspect()
    }

    @objc func editTurnFromMenu(_ sender: Any?) {
        guard let payload = (sender as? NSMenuItem)?.representedObject as? TurnEditPayload else { return }
        onEditTurn?(payload.turnID, payload.prompt)
    }

    @objc func branchFromTurnFromMenu(_ sender: Any?) {
        guard !treeSnapshot.isBusy,
              let turnID = (sender as? NSMenuItem)?.representedObject as? String
        else { return }
        onBranchFromTurn?(turnID)
    }

    @objc func forkSessionFromTurnFromMenu(_ sender: Any?) {
        guard let payload = (sender as? NSMenuItem)?.representedObject as? TurnForkPayload else { return }
        onForkSessionFromTurn?(payload.turnID, payload.turnNumber, payload.promptExcerpt)
    }

    @objc func showTurnInTreeFromMenu(_ sender: Any?) {
        guard let turnID = (sender as? NSMenuItem)?.representedObject as? String else { return }
        onShowTurnInTree?(turnID)
    }

    @objc func setPromptStyleFromMenu(_ sender: Any?) {
        guard let raw = (sender as? NSMenuItem)?.representedObject as? String,
              let style = PromptStyle(rawValue: raw)
        else { return }
        TranscriptPreferences.shared.promptStyle = style
        view.setPromptStyle(style)
    }

    @objc func toggleGroupToolsFromMenu(_ sender: Any?) {
        let next = !view.groupTools()
        TranscriptPreferences.shared.groupTools = next
        view.setGroupTools(next)
    }
}
