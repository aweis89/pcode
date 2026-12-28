import AppKit
import SwiftUI

/// A fenced block the app draws instead of printing: a `chart`, a `compare` or a
/// drawing (`svg`, `mermaid`). The row stays a
/// code block underneath, so copying, searching, streaming and the terminal still have its text.
enum TranscriptFigure: Equatable {
    case chart(ChartSpec)
    case comparison(ComparisonSpec)
    case drawing(Drawing)
    /// A drawing still being written.
    case pending

    /// The figure `code` describes, or nil to show it as code: another language, or not in the
    /// format. Never reads a file, so a row can't change kind because one came or went.
    init?(language: String?, code: String) {
        let lines = ChartSpec.lines(of: code)
        switch language?.lowercased() {
        case "chart":
            guard let chart = ChartSpec(lines: lines) else { return nil }
            self = .chart(chart)
        case "compare":
            guard let comparison = ComparisonSpec(lines: lines) else { return nil }
            self = .comparison(comparison)
        case "svg", "mermaid":
            guard let drawing = Drawing.of(language: language ?? "", code: code) else { return nil }
            self = .drawing(drawing)
        case Self.pendingLanguage: self = .pending
        default: return nil
        }
    }

    /// What the row of a drawing still being written has for a language: no fence can say this.
    static let pendingLanguage = "\n"

    /// Whether a fence in this language is meant as a figure, whatever its body holds.
    static func isNamed(by language: String) -> Bool {
        language.utf8.count <= 7 && [pendingLanguage, "chart", "compare", "svg", "mermaid"].contains(language.lowercased())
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

extension ChartSpec {
    /// A table whose first column names things and whose others hold numbers, if that is what it is.
    init?(table: MarkdownTable) {
        self.init(headers: table.headers.map(\.plainText), rows: table.rows.map { $0.map(\.plainText) })
    }
}

extension ChartFigure {
    init(spec: ChartSpec, theme: TranscriptTheme, isLarge: Bool = false, trailingHeaderReserve: CGFloat = 0) {
        self.init(
            spec: spec,
            style: ChartStyle(
                foreground: Color(nsColor: theme.foreground), secondary: Color(nsColor: theme.secondaryForeground),
                accent: Color(nsColor: theme.accent), isDark: theme.isDark),
            isLarge: isLarge,
            trailingHeaderReserve: trailingHeaderReserve)
    }
}

extension ComparisonSpec {
    var files: [URL] { sides.map(\.file) }
}

extension ComparisonSpec.Side {
    var file: URL {
        URL(fileURLWithPath: path.hasPrefix("~/") ? NSHomeDirectory() + path.dropFirst() : path, isDirectory: false)
    }
}
