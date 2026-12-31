import AppKit

/// Sorting a table by clicking a heading: up, down, then as written again. The answer keeps the
/// written order, so copying it copies that, and the row keeps its height.
extension TranscriptDocumentView {
    struct TableHeading: Equatable {
        let rowID: String
        let column: Int
    }

    func tableHeading(at point: CGPoint) -> TableHeading? {
        guard let index = rowIndex(under: point), let table = mountedViews[items[index].id] as? TableBlockView,
              let column = table.heading(at: table.convert(point, from: self)) else { return nil }
        return TableHeading(rowID: items[index].id, column: column)
    }

    func hoverHeading(_ heading: TableHeading?) {
        let table = heading.flatMap { mountedViews[$0.rowID] as? TableBlockView }
        if headingHover !== table { headingHover?.setHoveredHeading(nil) }
        headingHover = table
        table?.setHoveredHeading(heading?.column)
    }

    func sortTable(by heading: TableHeading) {
        guard let index = indexOfItem(id: heading.rowID), case .table(let table) = items[index].payload,
              table.isSortable, table.headers.indices.contains(heading.column) else { return }
        // Both hold places in the text as it was.
        textSelection.select(nil)
        find.contentWillChange()
        tableSorts[heading.rowID] = .after(tableSorts[heading.rowID], clicking: heading.column)
        find.contentDidChange()
        mountViews(in: pcodeClipViewportRect)
        if let row = accessibilityRowProxies[heading.rowID] {
            row.setAccessibilityLabel(accessibilityMetadata(for: items[index]).label)
            NSAccessibility.post(element: row, notification: .valueChanged)
        }
    }

    /// A row that arrives in a sorted table lands among the others, and what was selected is no
    /// longer where it was.
    func dropSelection(inSortedTable old: TranscriptItem, at index: Int, becoming new: TranscriptItem) {
        guard let sort = tableSorts[old.id], let selection = textSelection.selection,
              [selection.lower.itemIndex, selection.upper.itemIndex].contains(index),
              case .table(let before) = old.payload, case .table(let after) = new.payload, before != after,
              !after.sorted(by: sort).plainText.hasPrefix(before.sorted(by: sort).plainText) else { return }
        textSelection.select(nil)
    }

    /// What a click on each heading would do, for VoiceOver.
    func tableSortActions(for table: MarkdownTable, row id: String) -> [(String, () -> Void)] {
        guard table.isSortable else { return [] }
        return table.headers.indices.map { column in
            let name = table.name(ofColumn: column)
            let title = TableSort.after(tableSorts[id], clicking: column).map { "Sort by \(name), \($0.direction)" }
                ?? "Show in written order"
            return (title, { [weak self] in self?.sortTable(by: TableHeading(rowID: id, column: column)) })
        }
    }
}

/// The marks on the headings.
extension TableGridView {
    private static let sortMarkWidth: CGFloat = 8, sortMarkGap: CGFloat = 4
    /// Room a lone column needs beside it for the mark. Others have the gaps between them.
    static let sortMarkRoom = sortMarkGap + sortMarkWidth

    /// Which way the sorted column goes, and faintly, what a click on another would do.
    func drawSortMarks(in ctx: CGContext) {
        var marks: [(column: Int, isDescending: Bool, alpha: CGFloat)] = []
        if let sort { marks.append((sort.column, sort.isDescending, 1)) }
        if let hoveredHeading, hoveredHeading != sort?.column { marks.append((hoveredHeading, false, 0.45)) }
        for mark in marks {
            guard let frame = sortMarkFrame(ofColumn: mark.column) else { continue }
            let tip = mark.isDescending ? frame.maxY : frame.minY, base = mark.isDescending ? frame.minY : frame.maxY
            ctx.setStrokeColor(sortMarkColor.withAlphaComponent(mark.alpha).cgColor)
            ctx.setLineWidth(1.5)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.addLines(between: [
                CGPoint(x: frame.minX + 0.75, y: base), CGPoint(x: frame.midX, y: tip), CGPoint(x: frame.maxX - 0.75, y: base),
            ])
            ctx.strokePath()
        }
    }

    /// Beside the first line of the heading: after it, or before it where its text ends at the
    /// column's right edge. It takes no room of its own, so sorting never rewraps the table.
    func sortMarkFrame(ofColumn column: Int) -> CGRect? {
        guard hasHeader, let heading = cells.first, heading.indices.contains(column), columnWidths.indices.contains(column)
        else { return nil }
        let line = heading[column].firstLine
        let start = columnX(column) + line.minX, end = columnX(column) + line.maxX
        let after = end + Self.sortMarkGap, before = start - Self.sortMarkRoom
        let isAfter = heading[column].alignment != .right || column == 0
        let x = isAfter && after + Self.sortMarkWidth <= bounds.width || column == 0
            ? min(after, bounds.width - Self.sortMarkWidth) : before
        return CGRect(x: x, y: rowTextY(0) + line.midY - 2, width: Self.sortMarkWidth, height: 4)
    }

    /// The column whose heading is under `point`.
    func heading(at point: CGPoint) -> Int? {
        guard hasHeader, cells.count > 2, bounds.contains(point), let height = rowHeights.first, point.y < height else { return nil }
        return column(near: point.x)
    }
}

extension TableGridView.CellText {
    /// Where its first line's letters are, relative to the text's origin.
    var firstLine: CGRect {
        layoutManager.ensureLayout(for: container)
        guard layoutManager.numberOfGlyphs > 0 else { return CGRect(x: 0, y: 0, width: 0, height: 14) }
        var glyphs = NSRange()
        layoutManager.lineFragmentRect(forGlyphAt: 0, effectiveRange: &glyphs)
        return layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
    }
}
