import AppKit
import SwiftUI

/// A fenced block the app draws instead of printing: a `chart`, a `compare` or an `svg`. The row stays a
/// code block underneath, so copying, searching, streaming and the terminal still have its text.
enum TranscriptFigure: Equatable {
    case chart(ChartSpec)
    case comparison(ComparisonSpec)
    case drawing(ThemedDrawing)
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
        case "svg":
            guard let drawing = ThemedDrawing(code) else { return nil }
            self = .drawing(drawing)
        case Self.pendingLanguage: self = .pending
        default: return nil
        }
    }

    /// What the row of a drawing still being written has for a language: no fence can say this.
    static let pendingLanguage = "\n"

    /// Whether a fence in this language takes a while to write and shows nothing meanwhile.
    static func isDrawn(by language: String) -> Bool { language.lowercased() == "svg" }

    /// Whether a fence in this language is meant as a figure, whatever its body holds.
    static func isNamed(by language: String) -> Bool {
        language.utf8.count <= 7 && [pendingLanguage, "chart", "compare", "svg"].contains(language.lowercased())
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

/// How a comparison shows its two pictures.
enum ComparisonLayout: String, CaseIterable {
    /// In one frame, with a line to drag between them.
    case slider
    case sideBySide = "side-by-side"
    /// One above the other, each at full width.
    case stacked

    /// As written in the block; nil for a name that isn't one.
    init?(written text: String) {
        self.init(rawValue: text.lowercased().split { " -_".contains($0) }.joined(separator: "-"))
    }
}

/// Two pictures of the same thing: `Before: /path/a.png` and `After: /path/b.png`, each with
/// `| what to notice` after its path when the writer says what the reader is looking at, and
/// `view: side-by-side`, `view: stacked`, or `view: slider` above them when the writer knows which
/// shows it best. Or two clips, which are always side by side: a line moving over moving pictures
/// is hard to read.
struct ComparisonSpec: Equatable {
    struct Side: Equatable {
        let label: String
        let path: String
        /// What this picture shows, for a header over it.
        var description: String?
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
              let before = Self.side(sides[0]), let after = Self.side(sides[1]),
              Self.isClip(before) == Self.isClip(after) else { return nil }
        self.before = before
        self.after = after
        // A view this version doesn't know must not cost the reader the pictures.
        layout = views.first.flatMap { ComparisonLayout(written: String($0.dropFirst("view:".count))) }
    }

    /// Whether either side says what it shows. Then both get a header, so the pictures line up.
    var isDescribed: Bool { before.description != nil || after.description != nil }

    /// Whether the two are clips, not pictures.
    var hasClips: Bool { Self.isClip(before) }

    private static func isClip(_ side: Side) -> Bool { MarkdownImage.Kind(side.file) == .video }

    static func side(_ line: String) -> Side? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let label = line[..<colon].trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty, label.count <= 40 else { return nil }
        let rest = line[line.index(after: colon)...]
        // A bar may also be in the file's own name.
        for bar in rest.indices where rest[bar] == "|" {
            guard let path = path(rest[..<bar]) else { continue }
            let description = rest[rest.index(after: bar)...].trimmingCharacters(in: .whitespaces)
            return Side(label: label, path: path, description: description.isEmpty ? nil : description)
        }
        return path(rest).map { Side(label: label, path: $0) }
    }

    /// The file `text` names, if it is one a comparison can show.
    private static func path(_ text: Substring) -> String? {
        let path = text.trimmingCharacters(in: .whitespaces.union(.init(charactersIn: "<>\"")))
        guard path.hasPrefix("/") || path.hasPrefix("~/"), !path.contains("\0"),
              [.image, .vector, .video].contains(MarkdownImage.Kind(URL(fileURLWithPath: path))) else { return nil }
        return path
    }

    var files: [URL] { [before.file, after.file] }
}
