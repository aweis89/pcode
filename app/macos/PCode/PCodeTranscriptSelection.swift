import Foundation

/// Model-owned, cross-item text selection for `PCodeTranscriptView`.
///
/// Storing selection as `(itemIndex, utf16Offset)` decouples selection state from
/// recycled `NSView` instances so scrolling offscreen or streaming into the tail
/// never drops the user's selection.
struct PCodeTranscriptSelection: Equatable {
    struct Position: Equatable, Comparable {
        let itemIndex: Int
        let utf16Offset: Int

        static func < (lhs: Position, rhs: Position) -> Bool {
            if lhs.itemIndex != rhs.itemIndex {
                return lhs.itemIndex < rhs.itemIndex
            }
            return lhs.utf16Offset < rhs.utf16Offset
        }
    }

    var anchor: Position
    var focus: Position

    var lower: Position { min(anchor, focus) }
    var upper: Position { max(anchor, focus) }
    var isEmpty: Bool { anchor == focus }

    /// Local UTF-16 `NSRange` selected inside item `index` (whose text has `utf16Length`),
    /// or `nil` if the item is outside the selection.
    func localRange(forItem index: Int, utf16Length: Int) -> NSRange? {
        guard !isEmpty, utf16Length >= 0 else { return nil }
        let start = lower
        let end = upper
        guard index >= start.itemIndex && index <= end.itemIndex else { return nil }

        let loc = (index == start.itemIndex) ? min(max(0, start.utf16Offset), utf16Length) : 0
        let endLoc = (index == end.itemIndex) ? min(max(0, end.utf16Offset), utf16Length) : utf16Length
        guard endLoc > loc else { return nil }
        return NSRange(location: loc, length: endLoc - loc)
    }

    /// Extract plain text across all selected items, joining with `separatorBetween` (default `"\n\n"`).
    /// `wholeItemText` can stand in for an item the selection covers end to end (a
    /// collapsed note copies its whole message, not just the lines it shows).
    func extractText(
        itemCount: Int,
        separatorBetween: (Int, Int) -> String = { _, _ in "\n\n" },
        textForItem: (Int) -> String,
        wholeItemText: (Int) -> String? = { _ in nil }
    ) -> String {
        guard !isEmpty, itemCount > 0 else { return "" }
        let startIdx = max(0, lower.itemIndex)
        let endIdx = min(itemCount - 1, upper.itemIndex)
        guard startIdx <= endIdx else { return "" }

        var out = ""
        var prevIncluded: Int?
        for i in startIdx...endIdx {
            let full = textForItem(i) as NSString
            guard let range = localRange(forItem: i, utf16Length: full.length) else { continue }
            if let prev = prevIncluded {
                out.append(separatorBetween(prev, i))
            }
            if range.location == 0, range.length == full.length, let whole = wholeItemText(i) {
                out.append(whole)
            } else {
                out.append(full.substring(with: range))
            }
            prevIncluded = i
        }
        return out
    }

    /// Every row from start to end, or nil without rows. `textLength` is a row's UTF-16 length.
    static func all(rowCount: Int, textLength: (Int) -> Int) -> Self? {
        guard rowCount > 0 else { return nil }
        return Self(
            anchor: .init(itemIndex: 0, utf16Offset: 0),
            focus: .init(itemIndex: rowCount - 1, utf16Offset: textLength(rowCount - 1)))
    }

    /// The selection kept inside the rows there are, or nil if nothing is left of it.
    func clamped(rowCount: Int, textLength: (Int) -> Int) -> Self? {
        guard rowCount > 0 else { return nil }
        func clamp(_ position: Position) -> Position {
            let last = rowCount - 1
            if position.itemIndex > last {
                return .init(itemIndex: last, utf16Offset: textLength(last))
            }
            return .init(
                itemIndex: position.itemIndex,
                utf16Offset: min(max(0, position.utf16Offset), textLength(position.itemIndex)))
        }
        let clamped = Self(anchor: clamp(anchor), focus: clamp(focus))
        return clamped.isEmpty ? nil : clamped
    }

    /// A selection's ends by stable row ID, so it never jumps onto the wrong rows when some
    /// are inserted or removed above it.
    struct Endpoints: Equatable {
        let anchorID: String
        let anchorOffset: Int
        let focusID: String
        let focusOffset: Int

        /// Nil when either end is outside `items`.
        init?(of selection: PCodeTranscriptSelection, in items: [PCodeTranscriptItem]) {
            guard items.indices.contains(selection.anchor.itemIndex),
                  items.indices.contains(selection.focus.itemIndex)
            else { return nil }
            anchorID = items[selection.anchor.itemIndex].id
            anchorOffset = selection.anchor.utf16Offset
            focusID = items[selection.focus.itemIndex].id
            focusOffset = selection.focus.utf16Offset
        }

        /// The selection between the same ends in the rows as they are now, or nil if either
        /// row is gone or nothing is left between them.
        func selection(rowIndex: (String) -> Int?, textLength: (Int) -> Int) -> PCodeTranscriptSelection? {
            guard let anchorIndex = rowIndex(anchorID), let focusIndex = rowIndex(focusID) else { return nil }
            func position(_ index: Int, _ offset: Int) -> Position {
                .init(itemIndex: index, utf16Offset: min(max(0, offset), textLength(index)))
            }
            let selection = PCodeTranscriptSelection(
                anchor: position(anchorIndex, anchorOffset), focus: position(focusIndex, focusOffset))
            return selection.isEmpty ? nil : selection
        }
    }
}

/// What copying puts on the clipboard, assembled from transcript items.
enum PCodeTranscriptCopyText {
    /// Plain text of `selection`. `textForItem` is a row's text as shown; `wholeNoteText` is a
    /// collapsed note's full message, for a selection covering the note end to end.
    static func text(
        of selection: PCodeTranscriptSelection,
        in items: [PCodeTranscriptItem],
        textForItem: (Int) -> String,
        wholeNoteText: (_ id: String, PCodeNarrationPayload) -> String?
    ) -> String {
        // Rendered Markdown keeps a code block or hard break in one paragraph by
        // breaking lines with U+2028; pasted into a shell or editor it must be `\n`.
        selection.extractText(
            itemCount: items.count,
            separatorBetween: { prev, next in
                if let g1 = items[prev].codeBlockGroupID,
                   let g2 = items[next].codeBlockGroupID,
                   g1 == g2
                {
                    return "\n"
                }
                return "\n\n"
            },
            textForItem: textForItem,
            wholeItemText: { idx in
                if case .narration(let note) = items[idx].payload, !note.isExpanded {
                    return wholeNoteText(items[idx].id, note)
                }
                // A whole note copies as written, so a shortened sign-in link copies whole.
                if case .note(let text, _) = items[idx].payload {
                    return text
                }
                return nil
            })
            .replacingOccurrences(of: "\u{2028}", with: "\n")
    }

    /// Plain text for a collapsed note's full message, matching what copying its expanded rows
    /// yields. `parts` are the ungrouped items the note stands for.
    @MainActor
    static func wholeText(
        of note: PCodeNarrationPayload,
        parts: some Sequence<PCodeTranscriptItem>,
        typography: PCodeTypographySnapshot,
        theme: PCodeTranscriptTheme
    ) -> String? {
        var out = ""
        var prevCodeGroup: String?
        var hasPart = false
        for part in parts {
            let piece: String
            let codeGroup: String?
            switch part.payload {
            case .prose(let markdown, let refDefs, _, _, let indent, _):
                piece = PCodeTranscriptMarkdown.attributedString(
                    forProse: markdown,
                    referenceDefinitions: refDefs,
                    indent: indent,
                    typography: typography,
                    theme: theme).string
                codeGroup = nil
            case .codeBlock(_, let code, _, _, let groupID, _):
                piece = code
                codeGroup = groupID
            case .table(let table):
                piece = table.plainText
                codeGroup = nil
            default:
                continue
            }
            if hasPart {
                let sameCode = (prevCodeGroup != nil && prevCodeGroup == codeGroup)
                out.append(sameCode ? "\n" : "\n\n")
            }
            out.append(piece)
            prevCodeGroup = codeGroup
            hasPart = true
        }
        if hasPart { return out }
        return note.markdown.isEmpty ? nil : note.markdown
    }

    /// The stripped, soft-unwrapped text of the quotable blockquote `items[index]` is part of, if any
    /// (including trailing slices or nested code blocks of a split blockquote).
    static func quote(at index: Int, in items: [PCodeTranscriptItem]) -> String? {
        // A split blockquote's text is on its entry row: walk back through the contiguous rows
        // belonging to it.
        var cursor = index
        while cursor >= 0 {
            switch items[cursor].payload {
            case .prose(_, _, _, _, let indent, let quoteCopyText):
                if let quoteCopyText, !quoteCopyText.isEmpty, cursor == index || indent.quoteDepth > 0 {
                    return quoteCopyText
                }
                guard indent.quoteDepth > 0 else { return nil }
            case .codeBlock(_, _, _, _, _, let indent):
                guard indent.quoteDepth > 0 else { return nil }
            default:
                return nil
            }
            cursor -= 1
        }
        return nil
    }

    /// The Markdown source of the answer `item` is prose or the footer of, if any.
    static func answerMarkdown(of item: PCodeTranscriptItem) -> String? {
        switch item.payload {
        case .prose(_, _, let copyMarkdown, _, _, _):
            guard let copyMarkdown, !copyMarkdown.isEmpty else { return nil }
            return copyMarkdown
        case .answerActions(let copyMarkdown):
            return copyMarkdown.isEmpty ? nil : copyMarkdown
        case .narration(let note):
            // A collapsed note copies the whole message, not just the lines it shows.
            return (note.isExpanded || note.markdown.isEmpty) ? nil : note.markdown
        default:
            return nil
        }
    }
}
