import SwiftUI
import UIKit

/// A `chart` block drawn in an answer. Tap a bar or point for its values.
struct ChartBlock: View {
    let spec: ChartSpec
    /// The block's text, as written.
    let source: String
    @State private var large: ChartSpec?
    @Environment(\.isNearScreen) private var isNear

    var body: some View {
        Group {
            if isNear {
                PhoneChart(spec: spec)
            } else {
                Color.clear.accessibilityElement().accessibilityLabel(spec.summary)
            }
        }
        .frame(height: ChartFigure.height)
        .chartCard()
        .overlay(alignment: .topTrailing) {
            if isNear { menu }
        }
        .sheet(item: $large) { ChartSheet(spec: $0) }
    }

    private var menu: some View {
        Menu("Chart Options", systemImage: "ellipsis") {
            Button("Open Large View", systemImage: "arrow.up.left.and.arrow.down.right") { large = spec }
            Button("Copy Data as CSV", systemImage: "tablecells") { UIPasteboard.general.string = spec.csvWithUnits }
            Button("Copy Source", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = "```chart\n\(source)\n```"
            }
        }
        .labelStyle(.iconOnly)
        // The chart's own text stops growing about here too.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .foregroundStyle(.secondary)
        .frame(width: 44, height: 44)
        .contentShape(.rect)
    }
}

/// The place a chart will take, until all of its numbers are in. Drawn earlier, it would
/// turn between chart and code, and its axes would jump with every digit.
struct ChartPlaceholder: View {
    var body: some View {
        Label("Drawing a chart", systemImage: "chart.bar")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .frame(height: ChartFigure.height)
            .chartCard()
    }
}

/// A chart with more room, and its numbers below it.
struct ChartSheet: View {
    let spec: ChartSpec
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    PhoneChart(spec: spec, isLarge: true).frame(height: 380)
                    TableBlock(table: table, offersChart: false).equatable()
                }
                .padding(16)
            }
            .navigationTitle("Chart")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Copy CSV") { UIPasteboard.general.string = spec.csvWithUnits }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private var table: MarkdownBlock.Table {
        // Names and labels are text here, not Markdown.
        func literal(_ text: String) -> String {
            text.reduce(into: "") { $0 += ("\\`*_[]<>~&!".contains($1) ? "\\" : "") + String($1) }
        }
        return MarkdownBlock.Table(
            headers: ([spec.axis] + spec.series.map(\.name)).map(literal), alignments: [.left] + spec.series.map { _ in .right },
            rows: spec.labels.indices.map { row in
                [literal(spec.labels[row])] + spec.series.map { $0.values[row].map(spec.spoken) ?? "—" }
            })
    }
}

private struct PhoneChart: View {
    let spec: ChartSpec
    var isLarge = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ChartFigure(
            spec: spec,
            style: ChartStyle(foreground: .primary, secondary: .secondary, accent: .accentColor, isDark: scheme == .dark),
            isLarge: isLarge, isPhone: true)
        // A long press on its text would start selecting a label.
        .textSelection(.disabled)
    }
}

private extension View {
    func chartCard() -> some View {
        padding(12).background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12))
    }
}

extension ChartSpec: Identifiable {
    var id: String { "\(shape.rawValue)|\(title)|\(unit)|\(csv)\(markLines)" }
}
