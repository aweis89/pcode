import CoreGraphics
import Foundation

/// A block the apps draw in their own colours: an `svg` that names its colours, or `mermaid`.
enum Drawing: Equatable, Sendable {
    case svg(ThemedDrawing)
    case mermaid(MermaidDrawing)

    /// Whether a fence in this language may be one. It takes the model a while to write.
    static func isNamed(by language: String) -> Bool { ["svg", "mermaid"].contains(language.lowercased()) }

    /// The language of a `mermaid` fence that never closed. Cut short it still parses, and would
    /// look finished without the rest.
    static let unfinishedMermaid = "mermaid (unfinished)"

    /// Only a finished, unclosed top-level fence. Never split an example with a real closer
    /// or guess at the end of a nested svg. Validate the whole candidate once (`svg_fence.py`).
    static func missingFence<S: StringProtocol>(in lines: [S], opening: Int) -> Int? {
        guard lines.indices.contains(opening), lines[opening] == "```svg" else { return nil }
        let body = lines[(opening + 1)...]
        var end: Int?
        for i in body.indices {
            let line = body[i].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") { return nil }
            if line.hasSuffix("</svg>") { end = i + 1 }
        }
        guard let end, let prose = lines[end...].first(where: { !$0.allSatisfy(\.isWhitespace) }),
              let first = prose.first, !first.isWhitespace, first != "<" else { return nil }
        let drawing = lines[(opening + 1)..<end].joined(separator: "\n")
        return of(language: "svg", code: drawing) == nil ? nil : end
    }

    /// Nil for one to show as code. Remembered, since every layout pass asks.
    static func of(language: String, code: String) -> Drawing? {
        guard isNamed(by: language) else { return nil }
        let key = "\(language.lowercased())\n\(code)" as NSString
        if let known = cache.object(forKey: key) { return known.drawing }
        let drawing: Drawing? = language.lowercased() == "svg"
            ? ThemedDrawing(code).map(Drawing.svg) : MermaidDrawing(code).map(Drawing.mermaid)
        cache.setObject(Known(drawing), forKey: key)
        return drawing
    }

    private final class Known {
        let drawing: Drawing?
        init(_ drawing: Drawing?) { self.drawing = drawing }
    }

    // NSCache is safe to use from any thread.
    nonisolated(unsafe) private static let cache: NSCache<NSString, Known> = {
        let cache = NSCache<NSString, Known>()
        cache.countLimit = 100
        return cache
    }()

    /// As tall as one gets in an answer; the rest is for the large view.
    static let maxHeight: CGFloat = 1200

    var size: CGSize {
        switch self {
        case .svg(let drawing): drawing.size
        case .mermaid(let drawing): drawing.size
        }
    }

    /// The block's text, as written.
    var source: String {
        switch self {
        case .svg(let drawing): drawing.source
        case .mermaid(let drawing): drawing.source
        }
    }

    var title: String? {
        switch self {
        case .svg(let drawing): drawing.title
        case .mermaid(let drawing): drawing.title
        }
    }

    /// What VoiceOver reads.
    var words: String {
        switch self {
        case .svg(let drawing): drawing.words
        case .mermaid(let drawing): drawing.words
        }
    }

    /// The boxes whose place is known.
    var boxes: [DrawingBox] {
        switch self {
        case .svg(let drawing): drawing.boxes
        case .mermaid(let drawing): drawing.boxes
        }
    }

    /// What to call its text in a menu.
    var format: String {
        switch self {
        case .svg: "SVG"
        case .mermaid: "Mermaid"
        }
    }

    /// Its text, to use somewhere else: an SVG with its colours filled in, Mermaid as written.
    func text(_ colors: [String: String]) -> String {
        switch self {
        case .svg(let drawing): drawing.filled(colors)
        case .mermaid(let drawing): drawing.source
        }
    }

    /// Its size at `width`, known before anything is drawn. Never larger than its own.
    func fitted(_ width: CGFloat) -> CGSize {
        let scale = min(1, width / size.width, Self.maxHeight / size.height)
        return CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
    }

    /// `scale` pixels to the point, or as many as keep it a reasonable picture. `isBacked` puts
    /// its card's colour behind it, for when it is shown or pasted somewhere else.
    @MainActor func picture(_ colors: [String: String], scale: CGFloat, isBacked: Bool = false) async -> CGImage? {
        let scale = min(scale, 4096 / max(size.width, size.height))
        switch self {
        case .svg(let drawing):
            let pixels = CGSize(width: size.width * scale, height: size.height * scale)
            return await SVGRenderer.shared.draw(Data(drawing.filled(colors, isBacked: isBacked).utf8), pixels: pixels)
        case .mermaid(let drawing):
            return await Task.detached { drawing.picture(colors: colors, scale: scale, isBacked: isBacked) }.value
        }
    }
}
