import Charts
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The colours a chart takes from the app it is in.
struct ChartStyle {
    let foreground: Color
    let secondary: Color
    let accent: Color
    let isDark: Bool
}

/// A chart in the app's own look, on the Mac and the iPhone. The model picks the numbers,
/// never the colours or type.
struct ChartFigure: View {
    let spec: ChartSpec
    let style: ChartStyle
    /// Bigger type in the large view.
    var isLarge = false
    /// On a phone the heading and the legend don't fit on one line.
    var isPhone = false
    /// Trailing space reserved in the desktop header for an inline action button.
    var trailingHeaderReserve: CGFloat = 0

    /// In the transcript, whatever the data: a row must have its height before it is drawn.
    static let height: CGFloat = 268

    var body: some View {
        // Its size is set outside, so reading it moves nothing.
        GeometryReader { place in
            ChartDrawing(
                spec: spec, style: style, isLarge: isLarge, isPhone: isPhone,
                trailingHeaderReserve: trailingHeaderReserve, room: place.size)
        }
    }
}

/// A chart laid out for the room it has.
private struct ChartDrawing: View {
    let spec: ChartSpec
    let style: ChartStyle
    let isLarge: Bool
    let isPhone: Bool
    let trailingHeaderReserve: CGFloat
    let room: CGSize
    /// The label under the pointer, or the one tapped.
    @State private var hovered: String?
    /// The reader's text size. Always 1 on the Mac.
    @ScaledMetric private var textScale: CGFloat = 1

    private var foreground: Color { style.foreground }
    private var secondary: Color { style.secondary }
    private var small: Font { .system(size: size(isLarge ? 13 : 11)) }

    /// Larger with the reader's text, up to what the fixed height has room for.
    private func size(_ points: CGFloat) -> CGFloat { points * min(max(textScale, 1), 1.35) }

    var body: some View {
        // Placed once: pointing at the chart draws it again.
        let flags = flags
        VStack(alignment: .leading, spacing: liesDown ? 14 : 10) {
            header(unplaced(flags))
            chart(flags)
                .padding(.top, marksHeight(flags))
                .chartLegend(.hidden)
                .chartForegroundStyleScale(domain: spec.series.map(\.name), range: colors)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(spec.summary)
    }

    // MARK: Heading and legend

    @ViewBuilder private func header(_ unplaced: [ChartSpec.Mark]) -> some View {
        // Heights are reserved, so pointing at a bar moves nothing.
        if !isPhone {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                // In a narrow pane the values pointed at need the whole line.
                if hovered == nil || room.width > 560 {
                    heading
                    names(of: unplaced)
                }
                Spacer(minLength: 12)
                legend
            }
            .padding(.trailing, isLarge ? 0 : trailingHeaderReserve)
            .frame(height: isLarge ? 24 : 18)
        } else {
            // Too narrow for both on one line.
            VStack(alignment: .leading, spacing: 4) {
                if !spec.heading.isEmpty || !spec.unit.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 6) { heading }
                }
                ScrollView(.horizontal) {
                    HStack(spacing: 12) {
                        // Empty, it would still push the names along.
                        if spec.series.count > 1 || hovered != nil { legend }
                        names(of: unplaced)
                    }
                }
                .scrollIndicators(.hidden)
                .frame(height: size(isLarge ? 20 : 16))
            }
            // Beside the button in the corner.
            .padding(.trailing, isLarge ? 0 : 32)
        }
    }

    @ViewBuilder private var heading: some View {
        if !spec.heading.isEmpty {
            Text(spec.heading)
                .font(.system(size: size(isLarge ? 17 : 13), weight: .semibold))
                .foregroundStyle(foreground)
                .lineLimit(1)
                .layoutPriority(2)
        }
        if !spec.unit.isEmpty {
            Text(spec.unit).font(small).foregroundStyle(secondary).lineLimit(1).layoutPriority(1)
        }
    }

    @ViewBuilder private func names(of unplaced: [ChartSpec.Mark]) -> some View {
        if !unplaced.isEmpty {
            Text(unplaced.map { "\($0.at): \($0.text)" }.joined(separator: " · "))
                .font(small).foregroundStyle(secondary).lineLimit(1)
        }
    }

    /// What the colours mean, or the values under the pointer.
    private var legend: some View {
        HStack(spacing: 12) {
            if let hovered {
                Text(shortened(hovered)).font(small.weight(.semibold)).foregroundStyle(foreground).lineLimit(1)
            }
            if spec.series.count > 1 || hovered != nil {
                ForEach(Array(spec.series.enumerated()), id: \.offset) { index, series in
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2).fill(colors[index]).frame(width: 8, height: 8)
                        if spec.series.count > 1 {
                            Text(series.name).font(small).foregroundStyle(secondary).lineLimit(1)
                        }
                        if let row = hovered.flatMap(spec.labels.firstIndex(of:)) {
                            Text(series.values[row].map(spec.spoken) ?? "none")
                                .font(small.weight(.medium).monospacedDigit())
                                .foregroundStyle(foreground)
                                .fixedSize()
                        }
                    }
                }
            }
        }
    }

    /// `name` cut in the middle, so its values stay in sight beside it.
    private func shortened(_ name: String) -> String {
        let limit = max(12, Int(room.width / 3 / size(isLarge ? 8 : 7)))
        guard name.count > limit else { return name }
        return "\(name.prefix(limit / 2))…\(name.suffix(limit - limit / 2 - 1))"
    }

    /// One accent for a single series. A before beside an after recedes, so the eye goes to
    /// what changed; other series take colours that differ in lightness as well as hue.
    private var colors: [Color] {
        let accent = style.accent
        let quiet = style.secondary.opacity(0.45)
        if spec.series.count == 2, ["before", "old", "baseline", "control", "base", "previous", "main", "master"]
            .contains(spec.series[0].name.lowercased())
        {
            return [quiet, accent]
        }
        let others: [(dark: UInt32, light: UInt32)] = [
            (0xF2B35E, 0xB86A0B), (0x5CC8B8, 0x0B7A6E), (0xEE8FB2, 0xB23A6B), (0x9FB4C8, 0x5B7186), (0xC9D86A, 0x6E7D12),
        ]
        return ([accent] + others.map { pair in
            let hex = style.isDark ? pair.dark : pair.light
            return Color(
                .sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
                blue: Double(hex & 0xFF) / 255)
        }).prefix(spec.series.count).map { $0 }
    }

    // MARK: Marks

    private struct Point: Identifiable {
        let id: Int
        let label: String
        let series: String
        let value: Double
        /// Which unbroken run of its series it is in, and whether it is all there is of it.
        let run: Int
        let isAlone: Bool
    }

    private var points: [Point] {
        spec.series.enumerated().flatMap { column, series in
            let values = series.values
            var run = column * ChartSpec.maxLabels
            return spec.labels.indices.compactMap { row -> Point? in
                guard let value = values[row] else { run += 1; return nil }
                let isAlone = (row == 0 || values[row - 1] == nil) && (row == values.count - 1 || values[row + 1] == nil)
                return Point(
                    id: column * ChartSpec.maxLabels + row, label: spec.labels[row], series: series.name, value: value,
                    run: run, isAlone: isAlone)
            }
        }
    }

    /// Room for names along the bottom, beside the value axis.
    private var bottomRoom: CGFloat { max(0, room.width - 50) }

    /// Height for sideways rows, less the heading and the value axis.
    private var rowsHeight: CGFloat { room.height - (isLarge ? 80 : 63) }

    /// Names too long to stand side by side read better down the left, while the rows have height for them.
    private var liesDown: Bool {
        let length = spec.labels.reduce(0) { $0 + $1.count + 3 } * 7
        let row = max(size(isLarge ? 16 : 14), CGFloat(spec.series.count) * 6)
        // A mark needs time to run along the bottom. Short labels, such as dates, may skip a few.
        if spec.marks.contains(where: { spec.place(of: $0.at) != nil }), spec.labels.allSatisfy({ $0.count <= 10 }) {
            return false
        }
        return spec.shape == .bar && CGFloat(length) > bottomRoom
            && CGFloat(spec.labels.count) * row <= rowsHeight
    }

    /// The most the names down the left may take; a longer one is cut in the middle.
    private var nameWidth: CGFloat { min(room.width * 0.4, isLarge ? 360 : 220) }

    /// The most names there is room for along the bottom.
    private var labelsThatFit: Int {
        let longest = spec.labels.map(\.count).max() ?? 0
        let width: CGFloat = size(isLarge ? 7 : 6) * CGFloat(longest) + 10
        return min(isLarge ? 24 : 12, max(2, Int(bottomRoom / width)))
    }

    /// Numbers along the bottom keep their distances.
    private var positions: [Double]? {
        guard spec.shape == .line else { return nil }
        let numbers = spec.labels.compactMap(ChartSpec.number)
        return numbers.count == spec.labels.count && numbers.count > 1 ? numbers : nil
    }

    private var writesValues: Bool {
        guard spec.shape == .bar else { return false }
        let bars = CGFloat(spec.labels.count * spec.series.count)
        return liesDown
            ? bars * size(isLarge ? 13 : 11) <= rowsHeight : bars * size(isLarge ? 42 : 36) <= bottomRoom
    }

    @ViewBuilder private func chart(_ flags: [Flag]) -> some View {
        if liesDown {
            Chart(points) { point in
                BarMark(x: .value(spec.unit, point.value), y: .value(spec.axis, point.label))
                    .position(by: .value("Series", point.series))
                    .foregroundStyle(by: .value("Series", point.series))
                    .cornerRadius(3)
                    .opacity(hovered == nil || hovered == point.label ? 1 : 0.4)
                    .annotation(position: .trailing, spacing: 4) { if writesValues { value(point) } }
            }
            .chartYScale(domain: spec.labels)
            .chartXAxis { valueAxis }
            .chartYAxis { nameAxis }
            .chartOverlay { proxy in
                names(proxy)
                pointer { proxy.value(atY: $0.y, as: String.self) }
            }
        } else if spec.shape == .bar {
            Chart(points) { point in
                BarMark(x: .value(spec.axis, point.label), y: .value(spec.unit, point.value))
                    .position(by: .value("Series", point.series))
                    .foregroundStyle(by: .value("Series", point.series))
                    .cornerRadius(3)
                    .opacity(hovered == nil || hovered == point.label ? 1 : 0.4)
                    .annotation(position: .top, spacing: 3) { if writesValues { value(point) } }
            }
            .chartXScale(domain: spec.labels)
            .chartXAxis { labelAxis }
            .chartYAxis { valueAxis }
            .chartOverlay { proxy in
                marks(flags, proxy)
                pointer { proxy.value(atX: $0.x, as: String.self) }
            }
        } else if let positions {
            let place = Dictionary(zip(spec.labels, positions)) { first, _ in first }
            Chart {
                ForEach(points) { line($0, x: .value(spec.axis, place[$0.label] ?? 0)) }
                if let x = hovered.flatMap({ place[$0] }) { rule(.value(spec.axis, x)) }
            }
            .chartXScale(domain: (positions.min() ?? 0)...(positions.max() ?? 1))
            .chartXAxis { AxisMarks { AxisValueLabel().font(small).foregroundStyle(secondary) } }
            .chartYAxis { valueAxis }
            .chartOverlay { proxy in
                marks(flags, proxy)
                pointer { point in
                    proxy.value(atX: point.x, as: Double.self).flatMap { x in
                        spec.labels.min { abs((place[$0] ?? 0) - x) < abs((place[$1] ?? 0) - x) }
                    }
                }
            }
        } else {
            Chart {
                ForEach(points) { line($0, x: .value(spec.axis, $0.label)) }
                if let hovered { rule(.value(spec.axis, hovered)) }
            }
            .chartXScale(domain: spec.labels)
            .chartXAxis { labelAxis }
            .chartYAxis { valueAxis }
            .chartOverlay { proxy in
                marks(flags, proxy)
                pointer { proxy.value(atX: $0.x, as: String.self) }
            }
        }
    }

    @ChartContentBuilder private func line<X: Plottable>(_ point: Point, x: PlottableValue<X>) -> some ChartContent {
        // A line per run: joined across a missing value, it would claim one.
        LineMark(x: x, y: .value(spec.unit, point.value), series: .value("Run", point.run))
            .foregroundStyle(by: .value("Series", point.series))
            .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        if hovered == point.label || point.isAlone || spec.labels.count <= 12 {
            PointMark(x: x, y: .value(spec.unit, point.value))
                .foregroundStyle(by: .value("Series", point.series))
                .symbolSize(hovered == point.label ? 50 : 20)
        }
    }

    private func rule<X: Plottable>(_ x: PlottableValue<X>) -> some ChartContent {
        RuleMark(x: x).foregroundStyle(foreground.opacity(0.18)).lineStyle(StrokeStyle(lineWidth: 1))
    }

    private func value(_ point: Point) -> some View {
        Text(point.value.formatted(.number.precision(.significantDigits(1...4))))
            .font(.system(size: size(isLarge ? 12 : 10), weight: .medium).monospacedDigit())
            .foregroundStyle(secondary)
    }

    // MARK: What happened when

    /// A mark's name above the plot, over its line.
    private struct Flag: Identifiable {
        let id: Int
        let mark: ChartSpec.Mark
        let width: CGFloat
        /// 0 is nearest the plot. Names that would overlap go higher.
        let row: Int
    }

    private static let mostFlagRows = 3
    private var flagHeight: CGFloat { size(isLarge ? 17 : 14) }

    /// How far along the bottom a mark goes, 0 to 1; nil when it is at none of the labels.
    private func share(of mark: ChartSpec.Mark, among positions: [Double]?) -> Double? {
        // Down the left, the labels are names of things, and nothing happens between them.
        guard !liesDown else { return nil }
        if let positions {
            guard let at = ChartSpec.number(mark.at), let first = positions.min(), let last = positions.max(),
                  first < last, first...last ~= at else { return nil }
            return (at - first) / (last - first)
        }
        return spec.place(of: mark.at).map { ($0 + (spec.shape == .bar ? 0 : 0.5)) / Double(spec.labels.count) }
    }

    private var flags: [Flag] {
        var rowEnds: [CGFloat] = []
        guard !spec.marks.isEmpty else { return [] }
        let positions = positions
        let placed = spec.marks.enumerated().compactMap { index, mark in
            share(of: mark, among: positions).map { (index, mark, $0) }
        }
        return placed.sorted { $0.2 < $1.2 }.compactMap { index, mark, share in
            let width = min(flagWidth(mark.text), bottomRoom / 2)
            let start = flagStart(at: share * bottomRoom, width: width, in: bottomRoom)
            // The plot's real width differs a little from this one.
            let row = rowEnds.firstIndex { $0 + 6 <= start } ?? rowEnds.count
            guard row < Self.mostFlagRows else { return nil }
            if row == rowEnds.count { rowEnds.append(0) }
            rowEnds[row] = start + width
            return Flag(id: index, mark: mark, width: width, row: row)
        }
    }

    /// As wide as `marks` draws it.
    private func flagWidth(_ text: String) -> CGFloat {
        #if os(macOS)
        let font = NSFont.systemFont(ofSize: size(isLarge ? 13 : 11), weight: .medium)
        #else
        let font = UIFont.systemFont(ofSize: size(isLarge ? 13 : 11), weight: .medium)
        #endif
        return (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + 4
    }

    /// Over its line, but inside the plot.
    private func flagStart(at x: CGFloat, width: CGFloat, in whole: CGFloat) -> CGFloat {
        min(max(0, x - width / 2), max(0, whole - width))
    }

    /// Kept above the plot for the marks' names, whose number is known before anything is drawn.
    private func marksHeight(_ flags: [Flag]) -> CGFloat {
        flags.map(\.row).max().map { CGFloat($0 + 1) * flagHeight + 2 } ?? 0
    }

    /// Marks there is no place for are named beside the heading instead of lost.
    private func unplaced(_ flags: [Flag]) -> [ChartSpec.Mark] {
        let placed = Set(flags.map(\.id))
        return spec.marks.enumerated().filter { !placed.contains($0.offset) }.map(\.element)
    }

    private func marks(_ flags: [Flag], _ proxy: ChartProxy) -> some View {
        GeometryReader { place in
            if let plot = proxy.plotFrame.map({ place[$0] }) {
                let placed = flags.compactMap { flag in
                    x(of: flag.mark, in: proxy).map { x in
                        (flag: flag, x: plot.minX + x, box: CGRect(
                            x: plot.minX + flagStart(at: x, width: flag.width, in: plot.width),
                            y: plot.minY - 2 - CGFloat(flag.row + 1) * flagHeight, width: flag.width, height: flagHeight))
                    }
                }
                Path { path in
                    for (flag, x, box) in placed {
                        // It passes behind the names below its own, not through them.
                        var top = box.maxY
                        let crossed = placed.filter { $0.flag.row < flag.row && $0.box.minX - 1 <= x && x <= $0.box.maxX + 1 }
                        for other in crossed.sorted(by: { $0.flag.row > $1.flag.row }) {
                            if other.box.minY > top {
                                path.move(to: CGPoint(x: x, y: top))
                                path.addLine(to: CGPoint(x: x, y: other.box.minY))
                            }
                            top = other.box.maxY
                        }
                        path.move(to: CGPoint(x: x, y: top))
                        path.addLine(to: CGPoint(x: x, y: plot.maxY))
                    }
                }
                .stroke(foreground.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                ForEach(placed, id: \.flag.id) { flag, _, box in
                    Text(flag.mark.text).font(small.weight(.medium)).foregroundStyle(foreground).lineLimit(1)
                        .frame(width: box.width, height: box.height)
                        .position(x: box.midX, y: box.midY)
                }
            }
        }
        // The chart's own label says them.
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    /// Where a mark's line goes: through a line's point, just before a bar, or between two.
    private func x(of mark: ChartSpec.Mark, in proxy: ChartProxy) -> CGFloat? {
        if positions != nil { return ChartSpec.number(mark.at).flatMap { proxy.position(forX: $0) } }
        func edge(_ index: Int) -> CGFloat? {
            let label = spec.labels[index]
            return spec.shape == .bar ? proxy.positionRange(forX: label)?.lowerBound : proxy.position(forX: label)
        }
        guard let place = spec.place(of: mark.at), let start = edge(Int(place)) else { return nil }
        let share = place - place.rounded(.down)
        guard share > 0, let end = edge(Int(place) + 1) else { return start }
        return start + (end - start) * share
    }

    // MARK: Axes

    private var valueAxis: some AxisContent {
        AxisMarks(values: .automatic(desiredCount: isLarge ? 6 : 4)) { _ in
            AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(foreground.opacity(0.14))
            AxisValueLabel().font(small.monospacedDigit()).foregroundStyle(secondary)
        }
    }

    /// Keeps a column for the names of sideways bars. Charts can only put a name at the top of
    /// its row, so these are not seen and `names` draws them level with the bars.
    private var nameAxis: some AxisContent {
        AxisMarks(preset: .aligned, position: .leading) { mark in
            AxisValueLabel(horizontalSpacing: 8) { barName(mark.as(String.self) ?? "").opacity(0) }
        }
    }

    private func names(_ proxy: ChartProxy) -> some View {
        GeometryReader { place in
            if let plot = proxy.plotFrame.map({ place[$0] }) {
                ForEach(spec.labels, id: \.self) { label in
                    if let row = proxy.positionRange(forY: label) {
                        barName(label)
                            .frame(width: max(0, plot.minX - 8), alignment: .trailing)
                            .position(x: max(0, plot.minX - 8) / 2, y: plot.minY + (row.lowerBound + row.upperBound) / 2)
                    }
                }
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func barName(_ name: String) -> some View {
        Text(name).font(small).foregroundStyle(secondary).lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: nameWidth, alignment: .trailing)
    }

    /// Every label that fits; a long run shows every so many.
    private var labelAxis: some AxisContent {
        let step = max(1, Int((Double(spec.labels.count) / Double(labelsThatFit)).rounded(.up)))
        let shown = Set(spec.labels.enumerated().filter { $0.offset % step == 0 }.map(\.element))
        // Charts marks every name whatever `values` it is given, so the rest are left blank.
        return AxisMarks { mark in
            if let name = mark.as(String.self), shown.contains(name) {
                AxisValueLabel().font(small).foregroundStyle(secondary)
            }
        }
    }

    /// Reads values off the chart: by pointing at it, or with a tap, which leaves scrolling alone.
    private func pointer(_ label: @escaping (CGPoint) -> String?) -> some View {
        let area = Rectangle().fill(.clear).contentShape(Rectangle())
        #if os(macOS)
        return area.onContinuousHover { phase in
            switch phase {
            case .active(let point): hovered = label(point)
            case .ended: hovered = nil
            }
        }
        #else
        return area.onTapGesture { point in
            let tapped = label(point)
            hovered = tapped == hovered ? nil : tapped
        }
        #endif
    }
}
