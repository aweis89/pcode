import AppKit

/// A fenced block the app draws instead of printing: a `chart` or a `compare`. The row stays a
/// code block underneath, so copying, searching, streaming and the terminal still have its text.
enum TranscriptFigure: Equatable {
    case chart(ChartSpec)
    case comparison(ComparisonSpec)

    /// The figure `code` describes, or nil to show it as code: another language, or not in the
    /// format. Never reads a file, so a row can't change kind because one came or went.
    init?(language: String?, code: String) {
        let lines = code.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        switch language?.lowercased() {
        case "chart":
            guard let chart = ChartSpec(lines: lines) else { return nil }
            self = .chart(chart)
        case "compare":
            guard let comparison = ComparisonSpec(lines: lines) else { return nil }
            self = .comparison(comparison)
        default: return nil
        }
    }

    /// Whether a fence in this language is meant as a figure, whatever its body holds.
    static func isNamed(by language: String) -> Bool {
        (language.count == 5 || language.count == 7) && ["chart", "compare"].contains(language.lowercased())
    }

    /// `init`, remembered: every layout pass asks each row what kind it is.
    static func of(language: String?, code: String) -> TranscriptFigure? {
        guard let language, isNamed(by: language) else { return nil }
        let key = "\(language)\n\(code)" as NSString
        if let known = cache.object(forKey: key) { return known.figure }
        let figure = TranscriptFigure(language: language, code: code)
        cache.setObject(Box(figure), forKey: key)
        return figure
    }

    private final class Box {
        let figure: TranscriptFigure?
        init(_ figure: TranscriptFigure?) { self.figure = figure }
    }

    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 200
        return cache
    }()
}

/// Numbers to draw: `bar | p95 latency | ms`, then CSV whose first row names the series.
struct ChartSpec: Equatable {
    enum Shape: String { case bar, line }

    struct Series: Equatable {
        let name: String
        /// One per label; nil where there is no number.
        let values: [Double?]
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

    init(shape: Shape, title: String, unit: String, axis: String, labels: [String], series: [Series]) {
        self.shape = shape
        self.title = title
        self.unit = unit
        self.axis = axis
        self.labels = labels
        self.series = series
    }

    init?(lines: [String]) {
        guard lines.count >= 3, let heading = lines.first.flatMap(Self.heading) else { return nil }
        let rows = lines.dropFirst().map(Self.cells)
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
            series: zip(names.dropFirst(), columns).map { Series(name: $0, values: $1) })
    }

    static func heading(_ line: String) -> (shape: Shape, title: String, unit: String)? {
        let parts = line.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard (1...3).contains(parts.count), let shape = Shape(rawValue: parts[0].lowercased()) else { return nil }
        return (shape, parts.count > 1 ? parts[1] : "", parts.count > 2 ? parts[2] : "")
    }

    /// One CSV row; a cell in double quotes may hold commas.
    static func cells(_ line: String) -> [String] {
        var cells: [String] = [], cell = "", isQuoted = false
        for character in line {
            switch character {
            case "\"": isQuoted.toggle()
            case "," where !isQuoted:
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
            default: cell.append(character)
            }
        }
        return cells + [cell.trimmingCharacters(in: .whitespaces)]
    }

    static func number(_ text: String) -> Double? {
        Double(text.replacingOccurrences(of: "_", with: "")).flatMap { $0.isFinite ? $0 : nil }
    }

    /// A table whose first column names things and whose others hold numbers, if that is what it is.
    init?(table: MarkdownTable) {
        guard table.headers.count >= 2, (2...Self.maxLabels).contains(table.rows.count) else { return nil }
        let labels = table.rows.map { $0.first?.plainText ?? "" }
        guard Set(labels).count == labels.count else { return nil }
        var unit: String?
        var series: [Series] = []
        for column in 1..<table.headers.count {
            let read = table.rows.map { row in
                column < row.count ? Self.measure(row[column].plainText) : nil
            }
            let cells = read.compactMap { $0 }
            // Columns in other units, or of words, have no place on the same axis.
            guard !cells.isEmpty, cells.count * 4 >= read.count * 3, Set(cells.map(\.unit)).count == 1,
                  unit == nil || unit == cells[0].unit else { continue }
            unit = cells[0].unit
            series.append(Series(name: table.headers[column].plainText, values: read.map { $0?.value }))
        }
        guard (1...Self.maxSeries).contains(series.count), Set(series.map(\.name)).count == series.count else { return nil }
        // Numbers in the first column run along the axis, so a line reads better.
        let runs = labels.count > 3 && labels.allSatisfy { Self.number($0) != nil }
        self.init(
            shape: runs ? .line : .bar, title: "", unit: unit ?? "", axis: table.headers[0].plainText, labels: labels,
            series: series)
    }

    /// `1,240 ms` as a number and what it counts.
    private static func measure(_ text: String) -> (value: Double, unit: String)? {
        let text = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "−", with: "-")
        let isMoney = text.hasPrefix("$")
        let rest = isMoney ? text.dropFirst() : text[...]
        let digits = rest.prefix { $0.isASCII && ($0.isNumber || ".,-+".contains($0)) }
        guard let value = number(digits.replacingOccurrences(of: ",", with: "")) else { return nil }
        let unit = rest.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
        // "3 of 5" or "2 days ago" is a phrase.
        guard unit.count <= 6, !unit.contains(" ") else { return nil }
        return (value, isMoney ? "$" : unit)
    }

    var csv: String {
        func field(_ text: String) -> String {
            text.contains { ",\"\n".contains($0) } ? "\"\(text.replacingOccurrences(of: "\"", with: "\"\""))\"" : text
        }
        let head = ([axis] + series.map(\.name)).map(field).joined(separator: ",")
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
        let number = value.formatted(.number.precision(.significantDigits(1...5)))
        if unit == "$" { return "$" + number }
        return unit.isEmpty ? number : unit == "%" ? number + "%" : "\(number) \(unit)"
    }

    /// The data in words, for VoiceOver.
    var summary: String {
        let kind = shape == .bar ? "Bar chart" : "Line chart"
        return "\(kind)\(title.isEmpty ? "" : ", \(title)"): "
            + series.map(\.name).joined(separator: ", ") + " by \(axis), \(labels.count) values"
    }
}

/// How a comparison shows its two pictures.
enum ComparisonLayout: String, CaseIterable {
    /// In one frame, with a line to drag between them.
    case slider
    case sideBySide = "side-by-side"

    /// As written in the block; nil for a name that isn't one.
    init?(written text: String) {
        self.init(rawValue: text.lowercased().split { " -_".contains($0) }.joined(separator: "-"))
    }
}

/// Two pictures of the same thing: `Before: /path/a.png` and `After: /path/b.png`, with
/// `view: side-by-side` or `view: slider` above them when the writer knows which shows it best.
struct ComparisonSpec: Equatable {
    struct Side: Equatable {
        let label: String
        let path: String
        var file: URL {
            URL(fileURLWithPath: path.hasPrefix("~/") ? NSHomeDirectory() + path.dropFirst() : path, isDirectory: false)
        }
    }

    let before: Side
    let after: Side

    /// The layout the writer asked for.
    let layout: ComparisonLayout?

    init?(lines: [String]) {
        // Also one still arriving: "vi" must not turn pictures already drawn back into code.
        let isView = { (line: String) in
            let line = line.lowercased()
            return Self.side(line) == nil && (line.hasPrefix("view:") || "view:".hasPrefix(line))
        }
        let sides = lines.filter { !isView($0) }, views = lines.filter(isView)
        guard sides.count == 2, views.count <= 1,
              let before = Self.side(sides[0]), let after = Self.side(sides[1]) else { return nil }
        self.before = before
        self.after = after
        // A view this version doesn't know must not cost the reader the pictures.
        layout = views.first.flatMap { ComparisonLayout(written: String($0.dropFirst("view:".count))) }
    }

    static func side(_ line: String) -> Side? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let label = line[..<colon].trimmingCharacters(in: .whitespaces)
        let path = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces.union(.init(charactersIn: "<>\"")))
        guard !label.isEmpty, label.count <= 40, path.hasPrefix("/") || path.hasPrefix("~/"), !path.contains("\0"),
              [.image, .vector].contains(MarkdownImage.Kind(URL(fileURLWithPath: path))) else { return nil }
        return Side(label: label, path: path)
    }

    var files: [URL] { [before.file, after.file] }
}
