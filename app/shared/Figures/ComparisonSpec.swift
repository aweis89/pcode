import Foundation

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
/// clips, which play side by side as one, or two or more HTML pages.
struct ComparisonSpec: Equatable {
    struct Side: Equatable {
        let label: String
        let path: String
        /// What this picture shows, for a header over it.
        var description: String?

        /// Its name and description, for VoiceOver.
        var spoken: String { [label, description].compactMap { $0 }.joined(separator: ": ") }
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
        // A clip, a page and a picture are each looked at in their own way.
        let kinds = parsed.map(Self.kind)
        for kind in [MediaKind.video, .page] where kinds.contains(kind) {
            guard kinds.allSatisfy({ $0 == kind }) else { return nil }
        }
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
    var hasClips: Bool { Self.kind(sides[0]) == .video }

    /// Whether the sides are HTML pages, each to be tried on its own.
    var hasPages: Bool { Self.kind(sides[0]) == .page }

    private static func kind(_ side: Side) -> MediaKind { MediaKind(URL(fileURLWithPath: side.path)) }

    static func side(_ line: String) -> Side? {
        // A name may hold a colon too: `Option A: Cards: /tmp/a.html`.
        for colon in line.indices where line[colon] == ":" {
            let label = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard label.count <= 40 else { return nil }
            if !label.isEmpty, let side = side(named: label, line[line.index(after: colon)...]) { return side }
        }
        return nil
    }

    private static func side(named label: String, _ rest: Substring) -> Side? {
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
              [.image, .vector, .video, .page].contains(MediaKind(URL(fileURLWithPath: path))) else { return nil }
        return path
    }
}
