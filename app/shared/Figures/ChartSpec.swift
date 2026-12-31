import Foundation

/// Numbers to draw: `bar | p95 latency | ms`, then CSV whose first row names the series. Lines
/// such as `mark: 14:00 | Deploy` name moments along the bottom.
struct ChartSpec: Equatable, Sendable {
    enum Shape: String, Sendable { case bar, line }

    struct Series: Equatable, Sendable {
        let name: String
        /// One per label; nil where there is no number.
        let values: [Double?]
    }

    /// Something that happened at one of the labels, or at a number, time or date between them.
    struct Mark: Equatable, Sendable {
        let at: String
        let text: String

        init(at: String, text: String) {
            self.at = at
            self.text = text
        }

        /// Nil for a line that is anything else, such as a row of data.
        init?(line: String) {
            // Asked of every line of every chart, so not with a regex.
            guard line.prefix(5).lowercased() == "mark:" else { return nil }
            let parts = line.dropFirst(5).split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
            self.init(at: parts[0], text: parts[1])
        }
    }

    static let maxSeries = 6
    static let maxLabels = 200

    let shape: Shape
    let title: String
    let unit: String
    /// What the labels are, from the first column's heading.
    let axis: String
    let labels: [String]
    let series: [Series]
    let marks: [Mark]

    init(
        shape: Shape, title: String, unit: String, axis: String, labels: [String], series: [Series], marks: [Mark] = []
    ) {
        self.shape = shape
        self.title = title
        self.unit = unit
        self.axis = axis
        self.labels = labels
        self.series = series
        self.marks = marks
    }

    /// The chart a `chart` block holds, or nil to show it as code.
    init?(code: String) {
        self.init(lines: Self.lines(of: code))
    }

    /// The lines that count: blank ones are allowed anywhere.
    static func lines(of code: String) -> [String] {
        code.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    init?(lines: [String]) {
        guard let heading = lines.first.flatMap(Self.heading) else { return nil }
        var marks: [Mark] = [], rows: [[String]] = []
        for line in lines.dropFirst() {
            if let mark = Mark(line: line) { marks.append(mark) } else { rows.append(Self.cells(line)) }
        }
        guard rows.count >= 2 else { return nil }
        guard let names = rows.first, (2...Self.maxSeries + 1).contains(names.count),
              Set(names.dropFirst()).count == names.count - 1, names.dropFirst().allSatisfy({ !$0.isEmpty }),
              rows.count - 1 <= Self.maxLabels, rows.allSatisfy({ $0.count == names.count }) else { return nil }
        let body = rows.dropFirst()
        var columns: [[Double?]] = []
        for column in 1..<names.count {
            var values: [Double?] = []
            for row in body {
                guard !row[column].isEmpty else { values.append(nil); continue }
                guard let value = Self.number(row[column]) else { return nil }
                values.append(value)
            }
            columns.append(values)
        }
        let labels = body.map { $0[0] }
        // Two rows with one label would be drawn on top of each other.
        guard Set(labels).count == labels.count, columns.contains(where: { $0.contains { $0 != nil } }) else { return nil }
        self.init(
            shape: heading.shape, title: heading.title, unit: heading.unit, axis: names[0], labels: labels,
            series: zip(names.dropFirst(), columns).map { Series(name: $0, values: $1) }, marks: marks)
    }

    static func heading(_ line: String) -> (shape: Shape, title: String, unit: String)? {
        let parts = line.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard (1...3).contains(parts.count), let shape = Shape(rawValue: parts[0].lowercased()) else { return nil }
        return (shape, parts.count > 1 ? parts[1] : "", parts.count > 2 ? parts[2] : "")
    }

    /// One CSV row; a cell in double quotes may hold commas, and quotes written twice.
    static func cells(_ line: String) -> [String] {
        var cells: [String] = [], cell = "", isQuoted = false, hasJustClosed = false
        for character in line {
            defer { hasJustClosed = character == "\"" && !isQuoted }
            switch character {
            case "\"":
                if hasJustClosed { cell.append(character) }
                isQuoted.toggle()
            case "," where !isQuoted:
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
            default: cell.append(character)
            }
        }
        return cells + [cell.trimmingCharacters(in: .whitespaces)]
    }

    /// Where `text` falls among the labels: 2 is the third, 2.5 halfway to the next. Nil when it is
    /// none of them, unless they are times, dates or numbers in order and it lies between two.
    func place(of text: String) -> Double? {
        if let index = labels.firstIndex(of: text) { return Double(index) }
        // Past midnight a clock starts again; nothing else does.
        for (read, lap) in [(Self.minutes, 24.0 * 60), (Self.days, 0), (Self.number, 0)] {
            guard let at = read(text) else { continue }
            var values: [Double] = []
            for label in labels {
                guard var value = read(label) else { return nil }
                if let last = values.last, value <= last { value += lap }
                guard values.last.map({ $0 < value }) ?? true else { return nil }
                values.append(value)
            }
            // The first label, written another way: `9:00` for `09:00`.
            if at == values.first { return 0 }
            for at in [at, at + lap] where values.count > 1 && at > values[0] {
                guard let next = values.firstIndex(where: { $0 >= at }) else { return nil }
                return Double(next - 1) + (at - values[next - 1]) / (values[next] - values[next - 1])
            }
            return nil
        }
        return nil
    }

    /// `9:05` or `09:05:30`, since midnight.
    private static func minutes(_ text: String) -> Double? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { $0.allSatisfy(\.isNumber) ? Double($0) : nil }
        guard 2...3 ~= parts.count, let hours = parts[0], hours < 24, let minutes = parts[1], minutes < 60,
              let seconds = parts.count == 3 ? parts[2] : 0, seconds < 60 else { return nil }
        return hours * 60 + minutes + seconds / 60
    }

    /// `2026-03`, `2026-03-14` or `2026-03-14 10:50`.
    private static func days(_ text: String) -> Double? {
        let halves = text.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "T" })
        guard let date = halves.first?.split(separator: "-", omittingEmptySubsequences: false).map({ Int($0) }),
              2...3 ~= date.count, let year = date[0], year >= 1000, let month = date[1], 1...12 ~= month,
              let day = date.count == 3 ? date[2] : 1, 1...31 ~= day,
              let clock = halves.count == 2 ? minutes(String(halves[1])) : 0 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar.date(from: DateComponents(year: year, month: month, day: day))
            .map { $0.timeIntervalSince1970 / 86400 + clock / 1440 }
    }

    static func number(_ text: String) -> Double? {
        Double(text.replacingOccurrences(of: "_", with: "")).flatMap { $0.isFinite ? $0 : nil }
    }

    /// A table's plain text as a chart, when its first column names things and others hold numbers.
    init?(headers: [String], rows: [[String]]) {
        guard headers.count >= 2, (2...Self.maxLabels).contains(rows.count) else { return nil }
        let labels = rows.map { $0.first ?? "" }
        guard Set(labels).count == labels.count else { return nil }
        var columns: [(unit: String, series: Series)] = []
        for column in 1..<headers.count {
            let read = rows.map { row in column < row.count ? Self.measure(row[column]) : nil }
            let cells = read.compactMap { $0 }
            var units = Set(cells.map(\.unit))
            // `$0` is on every scale of money.
            if units.contains(where: { $0.hasPrefix("$") && $0 != "$" }),
               cells.allSatisfy({ $0.unit != "$" || $0.value == 0 }) { units.remove("$") }
            let (name, headed) = Self.splitUnit(headers[column])
            // Bare numbers are in their heading's unit, and `$5` under "Revenue ($M)" is millions.
            if units == [""] || units == ["$"] && headed.hasPrefix("$") { units = [headed] }
            guard cells.count * 4 >= read.count * 3, units.count == 1, let unit = units.first else { continue }
            columns.append((unit, Series(name: headed == unit ? name : headers[column], values: read.map { $0?.value })))
        }
        // One axis has one unit: the one most columns share, or the first of those.
        func count(_ unit: String) -> Int { columns.filter { $0.unit == unit }.count }
        guard let most = columns.map({ count($0.unit) }).max(),
              let unit = columns.first(where: { count($0.unit) == most })?.unit else { return nil }
        let series = columns.filter { $0.unit == unit }.map(\.series)
        guard (1...Self.maxSeries).contains(series.count), Set(series.map(\.name)).count == series.count else { return nil }
        // Numbers in the first column run along the axis, so a line reads better.
        let runs = labels.count > 3 && labels.allSatisfy { Self.number($0) != nil }
        self.init(
            shape: runs ? .line : .bar, title: "", unit: unit, axis: headers[0], labels: labels,
            series: series)
    }

    /// `Latency (ms)` as a name and its unit, which is empty when what is in brackets isn't one.
    private static func splitUnit(_ header: String) -> (name: String, unit: String) {
        let header = header.trimmingCharacters(in: .whitespaces)
        guard let match = header.wholeMatch(of: #/(.*\S)(\s*)[(\[]([^()\[\]]+)[)\]]/#) else { return (header, "") }
        let unit = match.3.trimmingCharacters(in: .whitespaces)
        // "Error(s)" is a plural.
        if unit == "s", match.2.isEmpty { return (header, "") }
        return ColumnAlignment.isUnit(unit) ? (String(match.1), unit) : (header, "")
    }

    /// `1,240 ms` as a number and what it counts.
    private static func measure(_ text: String) -> (value: Double, unit: String)? {
        let text = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "−", with: "-")
        let isMoney = text.hasPrefix("$")
        let rest = isMoney ? text.dropFirst() : text[...]
        let digits = rest.prefix { $0.isASCII && ($0.isNumber || ".,-+".contains($0)) }
        guard let value = number(digits.replacingOccurrences(of: ",", with: "")) else { return nil }
        let unit = rest.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
        // "3 of 5" or "2 days ago" is a phrase, and "$5–20" a range.
        guard unit.count <= 6, !unit.contains(" "), unit.first != "–", unit.first != "—" else { return nil }
        // `$1.2M` and `$900K` are not on one scale, so the suffix is part of the unit.
        return (value, isMoney ? "$" + unit : unit)
    }

    /// The data as a `chart` block holds it, whose first line has the unit.
    var csv: String { csv(names: series.map(\.name)) }

    /// The data on its own, so its headings say the unit.
    var csvWithUnits: String {
        csv(names: series.map { unit.isEmpty || $0.name.hasSuffix("(\(unit))") ? $0.name : "\($0.name) (\(unit))" })
    }

    /// The marks as a `chart` block holds them, a line each.
    var markLines: String { marks.map { "\nmark: \($0.at) | \($0.text)" }.joined() }

    private func csv(names: [String]) -> String {
        func field(_ text: String) -> String {
            text.contains { ",\"\n".contains($0) } ? "\"\(text.replacingOccurrences(of: "\"", with: "\"\""))\"" : text
        }
        let head = ([axis] + names).map(field).joined(separator: ",")
        let rows = labels.indices.map { index in
            ([field(labels[index])] + series.map { $0.values[index].map(Self.written) ?? "" }).joined(separator: ",")
        }
        return ([head] + rows).joined(separator: "\n")
    }

    static func written(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e15 ? String(Int64(value)) : String(value)
    }

    /// A value as read off the chart, with its unit.
    func spoken(_ value: Double) -> String {
        // Every digit it was written with; the chart's own labels are the short ones.
        let number = value.formatted(.number.precision(.significantDigits(1...15)))
        if unit.hasPrefix("$") { return "$" + number + unit.dropFirst() }
        return unit.isEmpty ? number : unit == "%" ? number + "%" : "\(number) \(unit)"
    }

    /// What it shows: its title, or else the one thing it measures.
    var heading: String { title.isEmpty && series.count == 1 ? series[0].name : title }

    /// The data in words, for VoiceOver.
    var summary: String {
        let kind = shape == .bar ? "Bar chart" : "Line chart"
        return "\(kind)\(title.isEmpty ? "" : ", \(title)"): "
            + series.map(\.name).joined(separator: ", ") + " by \(axis), \(labels.count) values"
            + marks.map { ". \($0.at): \($0.text)" }.joined()
    }
}
