import SwiftUI

/// A table in the first layout that suits it: one line per row, one column wrapped, scrolling
/// sideways for figures, or else a record per row.
struct TableBlock: View, Equatable {
    let table: MarkdownBlock.Table
    /// More rows may still come.
    var isGrowing = false
    var offersChart = true
    @Environment(\.sourceLinks) private var links
    @State private var chart: ChartSpec?
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo: .subheadline) private var wrappedWidth: CGFloat = 150

    nonisolated static func == (a: Self, b: Self) -> Bool { a.table == b.table && a.isGrowing == b.isGrowing }

    var body: some View {
        let layout = TableLayout(table)
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                grid(layout).fixedSize()
                if let column = layout.wrapping { grid(layout, wrapping: column) }
                // At the largest text sizes a pinned column of long names would cover the figures.
                if layout.isForComparing, !(layout.hasLongNames && textSize.isAccessibilitySize) {
                    SidewaysScroll { grid(layout, isPinned: true).fixedSize() }
                } else {
                    records
                }
            }
            // Read out a row at a time, each figure with its column's name.
            .accessibilityRepresentation {
                if table.rows.isEmpty { Text(table.headers.joined(separator: ", ")) } else { records }
            }
            // Later it would push down what was already being read below.
            if offersChart, !isGrowing, let spec = layout.chart {
                Button("View as Chart", systemImage: "chart.bar") { chart = spec }
                    .font(.footnote.weight(.medium))
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .frame(minHeight: 32)
                    .contentShape(.rect)
            }
        }
        .font(.subheadline)
        .padding(12)
        // No wider than the table, which on an iPad can be far narrower than the answer.
        .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: $chart) { ChartSheet(spec: $0) }
    }

    private func grid(_ layout: TableLayout, wrapping: Int? = nil, isPinned: Bool = false) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 8) {
            GridRow {
                ForEach(table.headers.indices, id: \.self) { column in
                    cell(table.headers[column], column, layout, wrapping: wrapping, isPinned: isPinned)
                        .fontWeight(.semibold)
                        .gridColumnAlignment(layout.alignments[column].horizontal)
                }
            }
            ForEach(table.rows.indices, id: \.self) { row in
                Divider()
                GridRow {
                    ForEach(table.headers.indices, id: \.self) { column in
                        cell(text(row, column), column, layout, wrapping: wrapping, isPinned: isPinned)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func cell(
        _ text: String, _ column: Int, _ layout: TableLayout, wrapping: Int?, isPinned: Bool
    ) -> some View {
        let content = linked(text)
        // Empty text that can be selected has no baseline, which pushed its row up into the line above.
        let words = Text(content.characters.isEmpty ? "\u{A0}" : content).monospacedDigit()
        if column == wrapping {
            words.fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: wrappedWidth, idealWidth: wrappedWidth, maxWidth: .infinity, alignment: .leading)
        } else if isPinned, column == 0 {
            // Stays while the figures scroll, so a row keeps its name.
            // A long one wraps, to leave room for the figures.
            words.lineLimit(layout.hasLongNames ? 3 : 1)
                .truncationMode(.middle)
                // No language, so no hyphens put into file and test names.
                .typesettingLanguage(.init(identifier: "zxx"))
                .frame(width: layout.hasLongNames ? wrappedWidth : nil, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 8)
                .background(Color(.secondarySystemBackground))
                .visualEffect { content, place in
                    content.offset(x: max(0, -place.frame(in: .scrollView(axis: .horizontal)).minX))
                }
                .zIndex(1)
        } else {
            words.lineLimit(1).fixedSize()
        }
    }

    private var records: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(table.rows.indices, id: \.self) { row in
                if row > 0 { Divider() }
                VStack(alignment: .leading, spacing: 4) {
                    Text(linked(text(row, 0))).fontWeight(.semibold)
                    ForEach(table.headers.indices.dropFirst().filter { !text(row, $0).isEmpty }, id: \.self) { column in
                        Text("\(Text(linked(table.headers[column] + ": ")).foregroundStyle(.secondary))\(Text(linked(text(row, column))))")
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func linked(_ text: String) -> AttributedString {
        links.applied(to: MarkdownText.inline(text, codeFont: .footnote.monospaced()))
    }

    private func text(_ row: Int, _ column: Int) -> String {
        table.rows[row].indices.contains(column) ? table.rows[row][column] : ""
    }
}

/// Scrolls sideways, with an arrow at the edge while there is more that way: columns can end
/// just where the screen does.
private struct SidewaysScroll<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var hasMore = false

    var body: some View {
        ScrollView(.horizontal) { content }
            .onScrollGeometryChange(for: Bool.self) { place in
                place.contentOffset.x + place.containerSize.width < place.contentSize.width - 8
            } action: { _, new in
                hasMore = new
            }
            .overlay(alignment: .topTrailing) {
                if hasMore {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 3)
                        .padding(.leading, 20)
                        .background(LinearGradient(
                            colors: [Color(.secondarySystemBackground).opacity(0), Color(.secondarySystemBackground)],
                            startPoint: .leading, endPoint: .center))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

/// What a table's cells say about how to lay it out.
struct TableLayout {
    let alignments: [ColumnAlignment]
    /// The one column of longer text, which can wrap beside the others.
    let wrapping: Int?
    /// Mostly figures, which are read down a column.
    let isForComparing: Bool
    /// The first column's names are too long to stay on one line beside figures.
    let hasLongNames: Bool
    let chart: ChartSpec?

    init(_ table: MarkdownBlock.Table) {
        func plain(_ text: String) -> String { String(MarkdownText.inline(text).characters) }
        let headers = table.headers.map(plain), rows = table.rows.map { $0.map(plain) }
        let alignments = ColumnAlignment.resolved(table.alignments, rows: rows, count: headers.count)
        self.alignments = alignments
        chart = ChartSpec(headers: headers, rows: rows)
        let lengths = headers.indices.map { column in
            rows.reduce(headers[column].count) { max($0, column < $1.count ? $1[column].count : 0) }
        }
        let long = lengths.indices.filter { lengths[$0] > 20 }
        // More than about five lines reads better as a record.
        wrapping = long.count == 1 && lengths[long[0]] <= 100 ? long[0] : nil
        let figures = headers.indices.dropFirst().filter { column in
            alignments[column] == .right
                || ColumnAlignment.isNumeric(rows.compactMap { column < $0.count ? $0[column] : nil })
        }
        // With no rows yet there are no records to show, only names.
        isForComparing = rows.isEmpty || figures.count >= 2 && figures.count * 2 >= headers.count - 1 && lengths[0] <= 50
            && long.allSatisfy { $0 == 0 }
        hasLongNames = long.contains(0)
    }
}

private extension ColumnAlignment {
    var horizontal: HorizontalAlignment {
        switch self {
        case .right: .trailing
        case .center: .center
        case .left, .natural: .leading
        }
    }
}
