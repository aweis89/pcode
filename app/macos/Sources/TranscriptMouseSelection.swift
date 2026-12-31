import AppKit

/// Selecting transcript text with the mouse, and asking about what is selected.
extension TranscriptDocumentView {
    override func mouseDown(with event: NSEvent) {
        rowPeek.cancel()
        searchMark = nil
        questionClick?.cancel()
        // A click that only puts a selection away, or moves its end, asks nothing.
        pressMayAsk = !textSelection.hasSelectedText && event.clickCount == 1
            && event.modifierFlags.isDisjoint(with: [.shift, .command, .option, .control])
        let wasDwelling = following.mode == .resumingDwell
        if focusesOnClick { window?.makeFirstResponder(self) }
        if wasDwelling {
            unpinFromBottom()
        }
        let point = convert(event.locationInWindow, from: nil)
        // Quick clicks on a heading each sort, rather than select its words.
        let unit = tableHeading(at: point) == nil ? TranscriptSelectionController.Unit(clickCount: event.clickCount) : .character
        textSelection.press(
            at: selectionPosition(at: point, by: unit),
            unit: unit,
            extending: event.modifierFlags.contains(.shift),
            text: plainTextForCopy(at:))
    }

    override func mouseDragged(with event: NSEvent) {
        guard textSelection.dragMoved() else { return }
        hoverQuestion(nil)
        hoverHeading(nil)
        hoverBox(nil)
        if following.isPaused {
            unpinFromBottom()
        }
        if autoscroll(with: event) {
            unpinFromBottom()
        }
        if let position = selectionPosition(at: convert(event.locationInWindow, from: nil), by: textSelection.unit) {
            textSelection.extend(to: position, text: plainTextForCopy(at:))
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            textSelection.release()
            offerToAsk()
        }
        if textSelection.pressIsClick {
            let point = convert(event.locationInWindow, from: nil)
            if let url = linkURL(at: point) {
                openLink(url)
            } else {
                // Plain click with no dragged selection: hand keyboard focus back to the composer.
                textSelection.select(nil)
                onReturnFocusToComposer?()
                if let heading = tableHeading(at: point), event.modifierFlags.isDisjoint(with: [.shift, .command, .option, .control]) {
                    sortTable(by: heading)
                }
                // The second click of two is a different press: a drawing takes its mouse down.
                let mayAsk = pressMayAsk && event.clickCount == 1
                if mayAsk, let question = answerQuestion(at: point) {
                    askAfterClick { [weak self] in self?.ask(about: question) }
                } else if mayAsk, let found = drawingBox(at: point) {
                    askAfterClick { [weak self] in self?.ask(about: found) }
                }
            }
        }
    }

    /// The position to select from at `point`. By character that is the nearest gap between
    /// two; a word or line is found from the character under the pointer, whichever half.
    private func selectionPosition(
        at point: CGPoint, by unit: TranscriptSelectionController.Unit
    ) -> TranscriptSelection.Position? {
        guard let position = selectionPosition(at: point) else { return nil }
        guard unit != .character, position.utf16Offset > 0,
              mountedRow(forItemID: items[position.itemIndex].id)?.primaryTextView != nil,
              characterRects(
                  forItemAt: position.itemIndex,
                  localRange: NSRange(location: position.utf16Offset - 1, length: 1)
              ).contains(where: { $0.contains(point) })
        else { return position }
        return .init(itemIndex: position.itemIndex, utf16Offset: position.utf16Offset - 1)
    }

    // MARK: Asking about the selection

    /// The selected text and where it is from, or nil without any.
    func selectedQuote() -> ComposerQuote? {
        guard let selection = textSelection.selection, !selection.isEmpty else { return nil }
        let last = min(selection.upper.itemIndex, items.count - 1)
        guard selection.lower.itemIndex <= last else { return nil }
        // A drag often ends at the very start of the next row, which adds no text of it.
        let rows = (selection.lower.itemIndex...last).filter {
            selection.localRange(forItem: $0, utf16Length: copyTextLength(at: $0)) != nil
        }
        guard let first = rows.first else { return nil }
        let origins = Set(rows.map { Self.quoteOrigin(of: items[$0]) })
        return ComposerQuote(
            text: selectedPlainText(),
            origin: origins.count == 1 ? origins.first ?? .mixed : .mixed,
            turnPrompt: TranscriptRowTurn.owning(itemAt: first, in: items)?.promptText ?? "")
    }

    private static func quoteOrigin(of item: TranscriptItem) -> ComposerQuote.Origin {
        switch item.payload {
        // Another agent's prompt is not the user's message.
        case .prompt: return item.promptSource.isEmpty ? .prompt : .mixed
        case .prose, .codeBlock, .table, .answerActions, .narration: return .reply
        case .tool, .toolGroup, .diff, .thinking: return .activity
        case .note, .status, .continuation, .fork, .editFold: return .mixed
        }
    }

    func askAboutSelection() {
        guard let onAskAbout, let quote = selectedQuote() else { return }
        textSelection.select(nil)
        onAskAbout(quote)
    }

    /// The mouse finished selecting: show the button beside the text.
    private func offerToAsk() {
        guard onAskAbout != nil, selectedQuote() != nil else { return }
        if askButton == nil {
            askButton = SelectionAskButton { [weak self] in self?.askAboutSelection() }
        }
        placeAskButton()
    }

    /// Keep the button by the selection as rows move, and drop it with the selection.
    func placeAskButton() {
        guard let button = askButton else { return }
        guard textSelection.hasSelectedText, !textSelection.isDragging else {
            button.removeFromSuperview()
            askButton = nil
            return
        }
        guard let anchor = askAnchor() else {
            button.isHidden = true
            return
        }
        button.isHidden = false
        // Rows mounted since are above it otherwise.
        if subviews.last !== button { addSubview(button) }
        button.applyTheme(theme)
        button.frame.origin = SelectionAskButton.origin(
            for: button.frame.size, beside: anchor, in: visibleRect)
    }

    /// The line the selection ends on, or nil while that is scrolled away.
    private func askAnchor() -> CGRect? {
        guard let end = textSelection.selection?.upper, items.indices.contains(end.itemIndex) else { return nil }
        // An end at the start of a row belongs to the text before it.
        var index = end.itemIndex
        var offset = end.utf16Offset
        while offset == 0, index > 0 {
            index -= 1
            offset = copyTextLength(at: index)
        }
        guard offset > 0, mountedRow(forItemID: items[index].id) != nil,
              let line = characterRects(
                  forItemAt: index, localRange: NSRange(location: offset - 1, length: 1)).last,
              line.intersects(visibleRect)
        else { return nil }
        return line
    }
}

/// "Add to Message", floating beside text just selected with the mouse.
final class SelectionAskButton: NSButton {
    private static let gap: CGFloat = 6
    private let onPress: () -> Void

    init(onPress: @escaping () -> Void) {
        self.onPress = onPress
        super.init(frame: .zero)
        title = "Add to Message"
        image = NSImage(systemSymbolName: "text.quote", accessibilityDescription: nil)
        imagePosition = .imageLeading
        imageHugsTitle = true
        symbolConfiguration = .init(pointSize: 11, weight: .medium)
        // Drawn on its own layer: a system bezel lets the text underneath show through.
        isBordered = false
        font = .systemFont(ofSize: 12, weight: .medium)
        // The keyboard stays with the selection, so Cmd+C still copies it.
        refusesFirstResponder = true
        toolTip = "Quote this above the editor, to go with your next message"
        target = self
        action = #selector(pressed)
        setFrameSize(CGSize(width: ceil(intrinsicContentSize.width) + 22, height: 26))
        wantsLayer = true
        layer?.cornerRadius = 13
        layer?.borderWidth = 1
        let dropShadow = NSShadow()
        dropShadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
        dropShadow.shadowBlurRadius = 6
        dropShadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow = dropShadow
        // Over the rows, whose own layers may be raised.
        layer?.zPosition = 50
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func applyTheme(_ theme: TranscriptTheme) {
        appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        layer?.backgroundColor = theme.floatingFill.cgColor
        layer?.borderColor = theme.floatingBorder.cgColor
        contentTintColor = theme.foreground
    }

    @objc private func pressed() { onPress() }

    // Handled here rather than by NSButton, which can pass a press on to the transcript
    // underneath; that would clear the selection this is about.
    override func mouseDown(with event: NSEvent) { highlight(true) }

    override func mouseDragged(with event: NSEvent) { highlight(isUnder(event)) }

    override func mouseUp(with event: NSEvent) {
        highlight(false)
        if isUnder(event) { onPress() }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func isUnder(_ event: NSEvent) -> Bool {
        bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    /// Under the end of `line`, or over it where there is no room below; inside `visible`.
    static func origin(for size: CGSize, beside line: CGRect, in visible: CGRect) -> CGPoint {
        let below = line.maxY + gap
        let y = below + size.height <= visible.maxY ? below : line.minY - gap - size.height
        let x = min(max(visible.minX + gap, line.maxX - size.width / 2), visible.maxX - size.width - gap)
        return CGPoint(x: x, y: max(visible.minY, y))
    }
}
