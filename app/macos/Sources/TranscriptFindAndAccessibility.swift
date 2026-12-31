import AppKit
import Foundation

/// Flat UTF-16 search index mapping contiguous character offsets across virtualized
/// `TranscriptItem`s for `NSTextFinderClient` (`⌘F`, `⌘G`, `⌘⇧G`).
struct TranscriptSearchIndex: Equatable {
    struct Entry: Equatable {
        let itemIndex: Int
        /// Start offset in the flat UTF-16 search buffer.
        let utf16Location: Int
        /// UTF-16 length of this item's plain text (excluding the 1-char `"\n"` separator).
        let utf16Length: Int

        var utf16End: Int { utf16Location + utf16Length }
    }

    let entries: [Entry]
    let totalUTF16Length: Int

    init(itemUTF16Lengths: [Int]) {
        var built: [Entry] = []
        built.reserveCapacity(itemUTF16Lengths.count)
        var cursor = 0
        for (idx, len) in itemUTF16Lengths.enumerated() {
            let clamped = max(0, len)
            built.append(Entry(itemIndex: idx, utf16Location: cursor, utf16Length: clamped))
            cursor += clamped
            if idx + 1 < itemUTF16Lengths.count {
                cursor += 1 // single "\n" boundary separator
            }
        }
        self.entries = built
        self.totalUTF16Length = cursor
    }

    /// `O(log N)` lookup of the entry owning `flatOffset` (or the preceding entry if `flatOffset`
    /// lands on the `"\n"` separator between items).
    func entryIndex(for flatOffset: Int) -> Int? {
        guard !entries.isEmpty, flatOffset >= 0, flatOffset < totalUTF16Length else { return nil }
        var lo = 0
        var hi = entries.count - 1
        while lo < hi {
            let mid = lo + (hi - lo + 1) / 2
            if entries[mid].utf16Location <= flatOffset {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return lo
    }

    /// Convert a flat UTF-16 `NSRange` into a model-owned `TranscriptSelection`.
    func selection(for flatRange: NSRange) -> TranscriptSelection? {
        guard !entries.isEmpty, flatRange.location != NSNotFound else { return nil }
        let clampedStart = min(max(0, flatRange.location), max(0, totalUTF16Length))
        let clampedEnd = min(max(clampedStart, NSMaxRange(flatRange)), max(0, totalUTF16Length))
        guard let startPos = position(forFlatOffset: clampedStart),
              let endPos = position(forFlatOffset: clampedEnd)
        else { return nil }
        return TranscriptSelection(anchor: startPos, focus: endPos)
    }

    /// Convert a model-owned `TranscriptSelection` into a flat UTF-16 `NSRange`.
    func flatRange(for selection: TranscriptSelection) -> NSRange {
        guard !entries.isEmpty else { return NSRange(location: 0, length: 0) }
        let start = flatOffset(for: selection.lower)
        let end = flatOffset(for: selection.upper)
        return NSRange(location: start, length: max(0, end - start))
    }

    func position(forFlatOffset flatOffset: Int) -> TranscriptSelection.Position? {
        guard !entries.isEmpty else { return nil }
        if flatOffset <= 0 {
            return .init(itemIndex: 0, utf16Offset: 0)
        }
        if flatOffset >= totalUTF16Length {
            let last = entries[entries.count - 1]
            return .init(itemIndex: last.itemIndex, utf16Offset: last.utf16Length)
        }
        guard let idx = entryIndex(for: flatOffset) else { return nil }
        let entry = entries[idx]
        let local = min(max(0, flatOffset - entry.utf16Location), entry.utf16Length)
        return .init(itemIndex: entry.itemIndex, utf16Offset: local)
    }

    func flatOffset(for pos: TranscriptSelection.Position) -> Int {
        guard !entries.isEmpty else { return 0 }
        let idx = min(max(0, pos.itemIndex), entries.count - 1)
        let entry = entries[idx]
        return entry.utf16Location + min(max(0, pos.utf16Offset), entry.utf16Length)
    }
}

// MARK: - NSTextFinderClient (In-Transcript Find: ⌘F / ⌘G / ⌘⇧G)

extension TranscriptDocumentView: NSTextFinderClient {
    var isSelectable: Bool { true }
    var allowsMultipleSelection: Bool { false }

    func currentSearchIndex() -> TranscriptSearchIndex {
        find.index(rowCount: items.count) { index in
            // A row out of scope is there with no text, so row numbers still line up.
            findScope.covers(items[index]) ? copyTextLength(at: index) : 0
        }
    }

    func stringLength() -> Int {
        currentSearchIndex().totalUTF16Length
    }

    func string(
        at characterIndex: Int,
        effectiveRange outRange: NSRangePointer,
        endsWithSearchBoundary outFlag: UnsafeMutablePointer<ObjCBool>
    ) -> String {
        let index = currentSearchIndex()
        guard let entryIdx = index.entryIndex(for: characterIndex) else {
            outRange.pointee = NSRange(location: characterIndex, length: 0)
            outFlag.pointee = true
            return ""
        }
        let entry = index.entries[entryIdx]
        if characterIndex < entry.utf16End {
            outRange.pointee = NSRange(location: entry.utf16Location, length: entry.utf16Length)
            outFlag.pointee = true
            return plainTextForCopy(at: entry.itemIndex)
        }
        // Single "\n" boundary separator between adjacent items.
        outRange.pointee = NSRange(location: entry.utf16End, length: 1)
        outFlag.pointee = true
        return "\n"
    }

    var firstSelectedRange: NSRange {
        guard let selection = textSelection.selection else { return NSRange(location: 0, length: 0) }
        return currentSearchIndex().flatRange(for: selection)
    }

    var selectedRanges: [NSValue] {
        get {
            [NSValue(range: firstSelectedRange)]
        }
        set {
            guard let first = newValue.first?.rangeValue, first.length > 0 else {
                textSelection.select(nil)
                return
            }
            if let sel = currentSearchIndex().selection(for: first) {
                textSelection.select(sel)
            }
        }
    }

    func scrollRangeToVisible(_ range: NSRange) {
        let index = currentSearchIndex()
        guard let sel = index.selection(for: range) else { return }
        let idx = sel.lower.itemIndex
        let localRange: NSRange?
        if items.indices.contains(idx) {
            let itemLen = copyTextLength(at: idx)
            localRange = sel.localRange(forItem: idx, utf16Length: itemLen)
        } else {
            localRange = nil
        }
        scrollItemToVisible(at: idx, localRange: localRange)
    }

    func contentView(at index: Int, effectiveCharacterRange outRange: NSRangePointer) -> NSView {
        // All text is hosted in `self`; unconditionally cover the entire range so
        // `NSLocationInRange(index, outRange)` always holds, including on item separators.
        outRange.pointee = NSRange(location: 0, length: currentSearchIndex().totalUTF16Length)
        return self
    }

    func rects(forCharacterRange range: NSRange) -> [NSValue]? {
        let searchIndex = currentSearchIndex()
        guard let sel = searchIndex.selection(for: range) else { return nil }
        var rects: [NSValue] = []
        for idx in sel.lower.itemIndex...sel.upper.itemIndex where items.indices.contains(idx) {
            let itemLen = copyTextLength(at: idx)
            guard let local = sel.localRange(forItem: idx, utf16Length: itemLen), local.length > 0 else { continue }
            for rect in characterRects(forItemAt: idx, localRange: local) {
                rects.append(NSValue(rect: rect))
            }
        }
        return rects.isEmpty ? nil : rects
    }

    var activeTextFinder: NSTextFinder? {
        (enclosingScrollView as? TranscriptScrollView)?.textFinder
    }

    /// Whether the transcript currently has a selection that can seed Find (`⌘E`).
    var canUseSelectionForFind: Bool {
        find.validates(tag: NSTextFinder.Action.setSearchString.rawValue) || !selectedPlainText().isEmpty
    }

    func validatesFindAction(_ action: NSTextFinder.Action) -> Bool {
        find.validates(tag: action.rawValue)
    }

    func performFindAction(_ action: NSTextFinder.Action) {
        guard let textFinder = activeTextFinder, textFinder.validateAction(action) else { return }
        textFinder.performAction(action)
    }

    /// Validate `Edit > Find > *` menu actions (both Ghostty-named selectors from `MainMenu.xib`
    /// and standard `performFindPanelAction:`). Returns `nil` for unrelated actions.
    func validateFindMenuItem(_ item: any NSValidatedUserInterfaceItem) -> Bool? {
        switch item.action {
        case #selector(performFindPanelAction(_:)):
            return find.validates(tag: item.tag)
        case #selector(find(_:)):
            return validatesFindAction(.showFindInterface)
        case #selector(findNext(_:)):
            return validatesFindAction(.nextMatch)
        case #selector(findPrevious(_:)):
            return validatesFindAction(.previousMatch)
        case #selector(findHide(_:)):
            guard let scrollView = enclosingScrollView as? TranscriptScrollView,
                  scrollView.isFindBarVisible else { return false }
            return validatesFindAction(.hideFindInterface)
        case #selector(selectionForFind(_:)):
            return canUseSelectionForFind
        case #selector(scrollToSelection(_:)):
            return textSelection.hasSelectedText
        default:
            return nil
        }
    }

    @objc func performFindPanelAction(_ sender: Any?) {
        find.perform(from: sender)
    }

    @objc func find(_ sender: Any?) {
        performFindAction(.showFindInterface)
    }

    @objc func findNext(_ sender: Any?) {
        performFindAction(.nextMatch)
    }

    @objc func findPrevious(_ sender: Any?) {
        performFindAction(.previousMatch)
    }

    @objc func findHide(_ sender: Any?) {
        performFindAction(.hideFindInterface)
    }

    @objc func selectionForFind(_ sender: Any?) {
        if validatesFindAction(.setSearchString) {
            performFindAction(.setSearchString)
            return
        }
        // Fallback when the selection sits inside a row outside the current `findScope`
        // (e.g. a tool row while scope is `.conversation`), where `firstSelectedRange` has length 0.
        let text = selectedPlainText()
        guard !text.isEmpty else { return }
        let pb = NSPasteboard(name: .find)
        pb.clearContents()
        pb.setString(text, forType: .string)
        (enclosingScrollView as? TranscriptScrollView)?.syncFindBarSearchStringIfVisible(text)
    }

    @objc func scrollToSelection(_ sender: Any?) {
        guard let sel = textSelection.selection, !sel.isEmpty else { return }
        let idx = sel.lower.itemIndex
        guard items.indices.contains(idx) else { return }
        let localRange = sel.localRange(forItem: idx, utf16Length: copyTextLength(at: idx))
        scrollItemToVisible(at: idx, localRange: localRange)
    }
}

// MARK: - Find Menu Actions on TranscriptScrollView & WorkspaceController

extension TranscriptScrollView: NSUserInterfaceValidations {
    @objc func performFindPanelAction(_ sender: Any?) {
        transcriptDocumentView.performFindPanelAction(sender)
    }

    @objc func find(_ sender: Any?) {
        transcriptDocumentView.find(sender)
    }

    @objc func findNext(_ sender: Any?) {
        transcriptDocumentView.findNext(sender)
    }

    @objc func findPrevious(_ sender: Any?) {
        transcriptDocumentView.findPrevious(sender)
    }

    @objc func findHide(_ sender: Any?) {
        transcriptDocumentView.findHide(sender)
    }

    @objc func selectionForFind(_ sender: Any?) {
        transcriptDocumentView.selectionForFind(sender)
    }

    @objc func scrollToSelection(_ sender: Any?) {
        transcriptDocumentView.scrollToSelection(sender)
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if let valid = transcriptDocumentView.validateFindMenuItem(item) {
            return valid
        }
        return false
    }
}

extension WorkspaceController: NSUserInterfaceValidations {
    /// The visible native transcript in this window that currently owns Find (either directly
    /// focused or paired with the focused composer in the same pane). Ghostty surfaces handle
    /// these selectors themselves earlier in the responder chain.
    fileprivate var activeFindTranscript: TranscriptScrollView? {
        guard let window else { return nil }
        if let selected = workspace.selectedPane?.transcriptScrollView,
           selected.window === window,
           selected.canHandleFindShortcut?() == true
        {
            return selected
        }
        return workspace.panes.compactMap(\.transcriptScrollView).first {
            $0.window === window && $0.canHandleFindShortcut?() == true
        }
    }

    private func composerSelectionForFind(relativeTo scroll: TranscriptScrollView) -> String? {
        guard let textView = window?.firstResponder as? NSTextView,
              !textView.isDescendant(of: scroll)
        else { return nil }
        let range = textView.selectedRange()
        let content = textView.string as NSString
        guard range.length > 0, NSMaxRange(range) <= content.length else { return nil }
        let selected = content.substring(with: range)
        return selected.isEmpty ? nil : selected
    }

    @IBAction func find(_ sender: Any?) {
        activeFindTranscript?.find(sender)
    }

    @IBAction func findNext(_ sender: Any?) {
        activeFindTranscript?.findNext(sender)
    }

    @IBAction func findPrevious(_ sender: Any?) {
        activeFindTranscript?.findPrevious(sender)
    }

    @IBAction func findHide(_ sender: Any?) {
        activeFindTranscript?.findHide(sender)
    }

    @IBAction func selectionForFind(_ sender: Any?) {
        guard let scroll = activeFindTranscript else { return }
        if let text = composerSelectionForFind(relativeTo: scroll) {
            let pb = NSPasteboard(name: .find)
            pb.clearContents()
            pb.setString(text, forType: .string)
            scroll.syncFindBarSearchStringIfVisible(text)
            return
        }
        scroll.selectionForFind(sender)
    }

    @IBAction func scrollToSelection(_ sender: Any?) {
        activeFindTranscript?.scrollToSelection(sender)
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(find(_:)),
             #selector(findNext(_:)),
             #selector(findPrevious(_:)),
             #selector(findHide(_:)),
             #selector(scrollToSelection(_:)):
            guard let scroll = activeFindTranscript else { return false }
            return scroll.validateUserInterfaceItem(item)
        case #selector(selectionForFind(_:)):
            guard let scroll = activeFindTranscript else { return false }
            if composerSelectionForFind(relativeTo: scroll) != nil { return true }
            return scroll.validateUserInterfaceItem(item)
        default:
            return true
        }
    }
}

// MARK: - Accessibility Proxies (`NSAccessibilityElement`)

/// Lightweight VoiceOver proxy for one visible row in `TranscriptDocumentView`.
/// Cached by stable `itemID` so VoiceOver preserves focus identity across updates,
/// and computes `accessibilityValue()` lazily on demand.
final class TranscriptAccessibilityRowElement: NSAccessibilityElement {
    private weak var documentView: TranscriptDocumentView?
    let itemID: String
    var isExpandable: Bool

    init(documentView: TranscriptDocumentView, itemID: String, isExpandable: Bool) {
        self.documentView = documentView
        self.itemID = itemID
        self.isExpandable = isExpandable
        super.init()
    }

    override func accessibilityParent() -> Any? {
        documentView
    }

    override func accessibilityValue() -> Any? {
        guard let doc = documentView, let idx = doc.indexOfItem(id: itemID) else { return "" }
        var text = doc.plainTextForCopy(at: idx)
        let item = doc.items[idx]
        guard case .prompt(_, let prompt, _) = item.payload else { return text }
        if item.eventCard == nil, !TranscriptItem.usesMarkdown(forSource: item.promptSource),
           let split = QuotedPrompt.split(of: prompt)
        {
            let quoted = split.quotes.map { "\($0.label)\n\($0.text)" }.joined(separator: "\n\n")
            text = text.isEmpty ? quoted : quoted + "\n\n" + text
        } else if item.eventCard == nil, !TranscriptItem.usesMarkdown(forSource: item.promptSource),
                  let answers = AnsweredQuestion.parse(prompt)
        {
            text = answers.map { "\($0.headingLine): \($0.plainAnswer)" }.joined(separator: "\n")
        }
        guard item.promptSource.isEmpty else { return text }
        // The text may not name the pictures shown below it.
        let images = PromptImages.files(in: prompt).count
        guard images > 0 else { return text }
        return (text.isEmpty ? "" : text + "\n") + (images == 1 ? "1 image" : "\(images) images")
    }

    override func accessibilityFrame() -> NSRect {
        guard let doc = documentView,
              let idx = doc.indexOfItem(id: itemID),
              doc.items.indices.contains(idx),
              doc.layoutEngine.entries.indices.contains(idx),
              let window = doc.window
        else { return .zero }
        let entry = doc.layoutEngine.entries[idx]
        let span = doc.rowSpan(at: idx)
        var localRect = CGRect(x: span.x, y: entry.yOffset, width: span.width, height: entry.height)
        // Clip to unobstructed visible viewport so VoiceOver focus boxes never cover the composer.
        if let scrollView = doc.enclosingScrollView {
            var vis = doc.pcodeClipViewportRect
            let bottomInset = scrollView.contentInsets.bottom
            if bottomInset > 0 {
                vis.size.height = max(0, vis.size.height - bottomInset)
            }
            let clipped = localRect.intersection(vis)
            if !clipped.isNull {
                localRect = clipped
            }
        }
        let windowRect = doc.convert(localRect, to: nil)
        return window.convertToScreen(windowRect)
    }

    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(accessibilityPerformPress) {
            return isExpandable
        }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    override func accessibilityPerformPress() -> Bool {
        guard isExpandable, let doc = documentView else { return false }
        doc.toggleExpansionForAccessibility(id: itemID)
        return true
    }
}

extension TranscriptDocumentView {
    override func isAccessibilityElement() -> Bool {
        true
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .list
    }

    override func accessibilityLabel() -> String? {
        "Conversation transcript"
    }

    override func accessibilitySelectedText() -> String? {
        selectedPlainText()
    }

    /// The `.list` role exposes no flat `AXValue` to index into, so report the
    /// range relative to the selected text itself. That keeps its length equal
    /// to `accessibilitySelectedText()` and avoids rebuilding the whole-transcript
    /// search index (`firstSelectedRange`) on every AX query.
    override func accessibilitySelectedTextRange() -> NSRange {
        NSRange(location: 0, length: (selectedPlainText() as NSString).length)
    }

    override func accessibilityChildren() -> [Any]? {
        guard !items.isEmpty else {
            accessibilityRowProxies.removeAll(keepingCapacity: false)
            return []
        }
        let range = layoutEngine.visibleRange(in: pcodeClipViewportRect)
        let indices: Range<Int> = range.isEmpty ? (0..<min(items.count, 16)) : range
        var activeIDs = Set<String>()
        activeIDs.reserveCapacity(indices.count)
        var children: [TranscriptAccessibilityRowElement] = []
        children.reserveCapacity(indices.count)

        for idx in indices where items.indices.contains(idx) {
            let item = items[idx]
            activeIDs.insert(item.id)
            let (role, roleDesc, label, expandable) = accessibilityMetadata(for: item)
            let element: TranscriptAccessibilityRowElement
            if let cached = accessibilityRowProxies[item.id] {
                cached.isExpandable = expandable
                element = cached
            } else {
                let created = TranscriptAccessibilityRowElement(
                    documentView: self,
                    itemID: item.id,
                    isExpandable: expandable)
                accessibilityRowProxies[item.id] = created
                element = created
            }
            element.setAccessibilityEnabled(true)
            element.setAccessibilityRole(role)
            element.setAccessibilityRoleDescription(roleDesc)
            element.setAccessibilityLabel(label)
            element.setAccessibilityCustomActions(rowAccessibilityActions(at: idx))
            children.append(element)
        }
        // Prune proxies that scrolled out of the visible range.
        if accessibilityRowProxies.count > activeIDs.count {
            for key in accessibilityRowProxies.keys where !activeIDs.contains(key) {
                accessibilityRowProxies.removeValue(forKey: key)
            }
        }
        return children
    }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard let window else { return super.accessibilityHitTest(point) }
        let windowPt = window.convertPoint(fromScreen: point)
        let localPt = convert(windowPt, from: nil)
        guard let idx = layoutEngine.itemIndex(atY: localPt.y),
              items.indices.contains(idx)
        else { return self }
        let id = items[idx].id
        if let proxy = accessibilityRowProxies[id] {
            return proxy
        }
        _ = accessibilityChildren()
        return accessibilityRowProxies[id] ?? self
    }

    func accessibilityMetadata(
        for item: TranscriptItem
    ) -> (role: NSAccessibility.Role, roleDescription: String, label: String, expandable: Bool) {
        switch item.payload {
        case .prompt(let label, _, _):
            if let card = shownEventCard(item) {
                let target = card.isRelay || card.target.isEmpty ? "" : " " + card.target
                if card.isThreadLine && onOpenEvent != nil && !eventIsExpanded(item) {
                    return (.link, "Thread", "\(card.directionPrefix)\(card.title)\(target), \(card.preview) (opens thread)", true)
                }
                let state = eventIsExpanded(item) ? "expanded" : "collapsed"
                return (.group, "Event", "\(card.title)\(target)\(card.spokenOutcome) (\(state))", true)
            }
            return (.staticText, "Prompt", label.isEmpty ? "You" : label, false)
        case .prose:
            return (.staticText, "Response", "Assistant response", false)
        case .codeBlock where item.figure != nil:
            if case .chart(let spec)? = item.figure { return (.image, "Chart", spec.summary, false) }
            if case .drawing(let drawing)? = item.figure {
                let isMissing = (mountedViews[item.id] as? FigureRowView)?.drawing?.isMissing == true
                return (.image, "Drawing", [isMissing ? "Couldn’t be drawn" : nil, drawing.title, drawing.words].compactMap { $0 }.joined(separator: ". "), false)
            }
            if case .pending? = item.figure { return (.image, "Drawing", "Being drawn", false) }
            let label: String
            if case .comparison(let spec)? = item.figure, spec.isDescribed {
                label = spec.sides.map(\.spoken).joined(separator: ". ")
            } else if case .comparison(let spec)? = item.figure, !spec.isPair {
                label = "Comparison (\(spec.sides.count))"
            } else {
                label = "Before and after"
            }
            let layout = (mountedViews[item.id] as? FigureRowView)?.comparison?.arrangement.title
            return (.image, "Figure", [label, layout].compactMap { $0 }.joined(separator: ", "), false)
        case .codeBlock(let lang, _, _, _, _, _):
            let name = (lang?.isEmpty == false) ? "\(lang!) code block" : "Code block"
            return (.group, "Code block", name, false)
        case .table(let table):
            let sort = tableSorts[item.id].map { ", sorted by \(table.name(ofColumn: $0.column)), \($0.direction)" }
            return (.table, "Table", "Table" + (sort ?? ""), false)
        case .tool(let call, let isExpanded):
            // The row's status lives in its glyph, so say it.
            let status = ToolCardView.statusLabel(for: call).lowercased()
            let card = isExpanded ? nil : agentCardLink(itemID: item.id, call: call)
            let shown = card.map { $0.isOpen ? "card open" : "card closed" } ?? (isExpanded ? "expanded" : "collapsed")
            let state = "\(status), \(shown)"
            return (.group, "Tool call", "\(call.spokenDisplayName) (\(state))",
                    call.canExpand || (call.isDelegate && onToggleAgentCard != nil))
        case .toolGroup(let payload) where payload.isLiveHeading:
            let phase = liveHeading.spokenPhase?() ?? "Working"
            guard !payload.entries.isEmpty else { return (.staticText, "Status", phase, false) }
            let state = payload.isExpanded ? "expanded" : "collapsed"
            return (.group, "Status", "\(phase), \(payload.fullSummaryText) (\(state))", true)
        case .toolGroup(let payload):
            let state = "\(ToolGroupCardView.statusLabel(for: payload).lowercased()), \(payload.isExpanded ? "expanded" : "collapsed")"
            let roleDesc = payload.sectionTitle
                ?? (payload.isWorkGroup ? "Work summary" : "Tool group")
            return (.group, roleDesc, "\(payload.fullSummaryText) (\(state))", true)
        case .diff(let payload, let isExpanded):
            let state = isExpanded ? "expanded" : "collapsed"
            return (.group, "Diff", "\(payload.displayToolName) \(payload.path) (\(state))", !payload.patch.isEmpty)
        case .thinking(let thinking):
            if let steps = thinking.steps {
                return (.button, "Steps", steps.isExpanded
                    ? "Collapse \(steps.label)" : "\(thinking.caption ?? ""), \(steps.label) (collapsed)", true)
            }
            let title = ThinkingCardView.accessibilityTitle(for: thinking)
            let look = thoughtLook(of: item)
            guard thinking.caption == nil, !thinking.isStreaming,
                  (mountedRow(forItemID: item.id) as? ThinkingCardView)?.isExpandable != false
            else { return (.group, "Thinking", title, false) }
            return (.group, "Thinking", "\(title) (\(look == .folded ? "collapsed" : "expanded"))", true)
        case .note(let text, let tone):
            switch tone {
            case .agentHeading: return (.staticText, "Sub-agents", text, false)
            case .commandHeading: return (.staticText, "Commands", text, false)
            case .timelineMarker: return (.staticText, "Timeline marker", text, false)
            case .info: return (.staticText, "Note", "System note", false)
            case .warning: return (.staticText, "Warning", "Warning", false)
            case .error: return (.staticText, "Error", "Error", false)
            case .resolvedError: return (.staticText, "Error", "Resolved error", false)
            }
        case .status(let status):
            return (.staticText, "Status", StatusRowView.displayLabel(for: status), false)
        case .continuation(let kind):
            return (.staticText, "Turn continuation", kind.label, false)
        case .fork(let mark):
            return (.staticText, "Fork point", mark.label, false)
        case .answerActions:
            return (.button, "Button", "Copy answer as Markdown", true)
        case .editFold(let mark):
            return (.button, "Folded turns", "\(mark.label). \(mark.tooltip)", true)
        case .narration(let note):
            if note.isExpanded {
                return (.button, "Button", "Collapse note", true)
            }
            let excerpt = note.excerpt.split(whereSeparator: \.isNewline).joined(separator: " ")
            return (.staticText, "Note", "Note: \(excerpt) (collapsed)", true)
        }
    }
}

// MARK: - Find Bar Scope Backdrop & Scope Refresh

/// Seamless backing strip filling the trailing end of the native AppKit find bar behind
/// `findScopeControl` so no background seam shows in Dark or Light mode.
final class FindScopeBackdropView: NSVisualEffectView {
    private let separatorLayer = CALayer()
    private let fallbackFillLayer = CALayer()
    private var usesVisualEffect = true

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .headerView
        blendingMode = .withinWindow
        state = .followsWindowActiveState
        wantsLayer = true
        fallbackFillLayer.actions = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "backgroundColor": NSNull()]
        separatorLayer.actions = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "backgroundColor": NSNull()]
        layer?.addSublayer(fallbackFillLayer)
        layer?.addSublayer(separatorLayer)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func match(findBar: NSView) {
        if let effect = Self.visualEffect(in: findBar) {
            material = effect.material
            blendingMode = effect.blendingMode
            state = effect.state
            usesVisualEffect = true
        } else {
            material = .headerView
            blendingMode = .withinWindow
            state = .followsWindowActiveState
            usesVisualEffect = false
        }
        updateColors()
    }

    private static func visualEffect(in view: NSView) -> NSVisualEffectView? {
        if let effect = view as? NSVisualEffectView { return effect }
        for subview in view.subviews {
            if let found = visualEffect(in: subview) { return found }
        }
        return nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2
        let hairline = 1 / max(1, scale)
        fallbackFillLayer.frame = bounds
        separatorLayer.frame = CGRect(x: 0, y: max(0, bounds.height - hairline), width: bounds.width, height: hairline)
    }

    func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            fallbackFillLayer.backgroundColor = usesVisualEffect
                ? NSColor.clear.cgColor
                : NSColor.windowBackgroundColor.cgColor
            separatorLayer.backgroundColor = NSColor.separatorColor.cgColor
        }
    }
}

extension TranscriptScrollView {
    /// Re-run an active Find query immediately after `findScope` switches (`Conversation` ↔ `Everything`).
    func refreshFindForScopeChange() {
        findScopeControl.selectedSegment = FindScope.allCases.firstIndex(of: transcriptDocumentView.findScope) ?? 0
        guard isFindBarVisible else { return }
        let query = activeFindQuery()
        textFinder.cancelFindIndicator()
        textFinder.noteClientStringWillChange()
        guard !query.isEmpty else { return }

        let doc = transcriptDocumentView
        if let sel = doc.textSelection.selection, !sel.isEmpty {
            if doc.items.indices.contains(sel.lower.itemIndex),
               doc.findScope.covers(doc.items[sel.lower.itemIndex])
            {
                // Collapse to the start of the current match so `.nextMatch` re-selects it
                // in place instead of jumping forward past it.
                doc.textSelection.select(TranscriptSelection(anchor: sel.lower, focus: sel.lower))
            } else {
                doc.textSelection.select(nil)
            }
        }

        if textFinder.isIncrementalSearchingEnabled {
            textFinder.isIncrementalSearchingEnabled = false
            textFinder.isIncrementalSearchingEnabled = true
        }

        if let searchField = findBarSearchField(), searchField.stringValue.isEmpty {
            searchField.stringValue = query
        }
        let findPasteboard = NSPasteboard(name: .find)
        if findPasteboard.string(forType: .string) != query {
            findPasteboard.clearContents()
            findPasteboard.setString(query, forType: .string)
        }

        if hasInScopeMatch(for: query), textFinder.validateAction(.nextMatch) {
            textFinder.performAction(.nextMatch)
        }
    }

    func syncFindBarSearchStringIfVisible(_ query: String) {
        guard isFindBarVisible, !query.isEmpty else { return }
        if let searchField = findBarSearchField() {
            searchField.stringValue = query
        }
        textFinder.cancelFindIndicator()
        textFinder.noteClientStringWillChange()
        if textFinder.isIncrementalSearchingEnabled {
            textFinder.isIncrementalSearchingEnabled = false
            textFinder.isIncrementalSearchingEnabled = true
        }
    }

    private func findBarSearchField() -> NSSearchField? {
        guard let bar = findBarView else { return nil }
        return Self.firstSearchField(in: bar)
    }

    private static func firstSearchField(in view: NSView) -> NSSearchField? {
        if let field = view as? NSSearchField { return field }
        for subview in view.subviews {
            if let found = firstSearchField(in: subview) { return found }
        }
        return nil
    }

    private func activeFindQuery() -> String {
        if let field = findBarSearchField() {
            return field.stringValue
        }
        return NSPasteboard(name: .find).string(forType: .string) ?? ""
    }

    private func hasInScopeMatch(for query: String) -> Bool {
        guard !query.isEmpty else { return false }
        let doc = transcriptDocumentView
        for idx in doc.items.indices where doc.findScope.covers(doc.items[idx]) {
            if doc.plainTextForCopy(at: idx).range(of: query, options: .caseInsensitive) != nil {
                return true
            }
        }
        return false
    }
}
