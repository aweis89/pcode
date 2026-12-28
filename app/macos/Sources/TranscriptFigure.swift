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

/// How a comparison shows its pictures.
enum ComparisonLayout: String, CaseIterable {
    /// In one frame, with a line to drag between them (pairs only).
    case slider
    /// One picture at a time with navigation and filmstrip.
    case slideshow
    case sideBySide = "side-by-side"
    /// One above the other, each at full width.
    case stacked

    /// As written in the block; nil for a name that isn't one.
    init?(written text: String) {
        let normalized = text.lowercased().split { " -_".contains($0) }.joined(separator: "-")
        if normalized == "slide-show" || normalized == "carousel" {
            self = .slideshow
            return
        }
        self.init(rawValue: normalized)
    }

    /// The layouts offered for a comparison with `count` pictures.
    /// The drag slider only applies to pairs; 3+ pictures use slideshow instead.
    static func available(for count: Int) -> [ComparisonLayout] {
        count == 2 ? [.slider, .sideBySide, .stacked] : [.slideshow, .sideBySide, .stacked]
    }
}

/// Two or more pictures of the same thing: `Before: /path/a.png`, `After: /path/b.png`, and any
/// additional options/states, each with `| what to notice` after its path when the writer says
/// what the reader is looking at, and `view: side-by-side`, `view: stacked`, `view: slider` (pairs),
/// or `view: slideshow` (3+) above them when the writer knows which shows it best. Or two or more
/// clips, which play side by side as one.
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

    let sides: [Side]
    var before: Side { sides[0] }
    var after: Side { sides[1] }
    var isPair: Bool { sides.count == 2 }

    /// Readable title naming the comparison's sides.
    var title: String {
        isPair ? "\(before.label) and \(after.label)" : sides.map(\.label).joined(separator: " · ")
    }

    /// The layout the writer asked for.
    let layout: ComparisonLayout?

    init?(lines: [String]) {
        // Also one still arriving: "vi" must not turn pictures already drawn back into code.
        let isView = { (line: String) in
            let line = line.lowercased()
            return Self.side(line) == nil && (line.hasPrefix("view:") || "view:".hasPrefix(line))
        }
        let sideLines = lines.filter { !isView($0) }, views = lines.filter(isView)
        guard sideLines.count >= 2, views.count <= 1 else { return nil }
        let parsed = sideLines.compactMap(Self.side)
        guard parsed.count == sideLines.count else { return nil }
        let firstIsClip = Self.isClip(parsed[0])
        guard parsed.allSatisfy({ Self.isClip($0) == firstIsClip }) else { return nil }
        self.sides = parsed
        // A view this version doesn't know must not cost the reader the pictures.
        layout = views.first.flatMap { ComparisonLayout(written: String($0.dropFirst("view:".count))) }
    }

    /// Whether any side says what it shows. Then all get a header, so the pictures line up.
    var isDescribed: Bool { sides.contains { $0.description != nil } }

    /// Every side's name and description, for VoiceOver.
    var spoken: String { isDescribed ? sides.map(\.spoken).joined(separator: "; ") : title }

    /// `layout`, or the single-frame one when this many pictures can't be shown that way.
    func resolved(_ layout: ComparisonLayout) -> ComparisonLayout {
        ComparisonLayout.available(for: sides.count).contains(layout) ? layout : isPair ? .slider : .slideshow
    }

    /// Whether the sides are clips, not pictures.
    var hasClips: Bool { Self.isClip(sides[0]) }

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

    var files: [URL] { sides.map(\.file) }
}
