import CoreText
import Foundation
import MermaidLayout

/// A `mermaid` block, laid out by MermaidKit and painted here in the app's own colours and type.
///
/// Layout is quick (a few milliseconds) and needs no colours, so its size is known at once.
/// Whatever can't be drawn whole and legible stays code.
struct MermaidDrawing: Equatable, Sendable {
    static let maxBytes = 20_000
    /// More than this is no longer read, and takes long enough to lay out to be felt.
    static let maxBoxes = 80, maxLinks = 100
    /// Larger than this, its words are too small to read in an answer, and a list says it better.
    static let maxSize = CGSize(width: 1500, height: 2000)
    /// Flowcharts wider than this are turned if that makes them narrower.
    static let roomyWidth: CGFloat = 760

    /// The block's text, as written.
    let source: String
    let size: CGSize
    let title: String?
    /// The diagram read out, for VoiceOver.
    let words: String
    private let diagram: MermaidDiagram

    static func == (a: Self, b: Self) -> Bool { a.source == b.source }

    init?(_ source: String) {
        guard source.utf8.count <= Self.maxBytes, let grammar = MermaidGrammar(source),
              let parsed = MermaidParser.parse(source), Self.isSmall(parsed), Self.isWhole(parsed, grammar),
              // A note means part of it was left out or misread.
              MermaidParser.diagnose(source).isEmpty else { return nil }
        let plain = Self.simplified(parsed)
        guard var size = Self.scene(plain, Self.anyTheme)?.size else { return nil }
        var best = plain, overlaps = Self.overlaps(plain)
        if case .flowchart(var chart) = plain, overlaps || size.width > Self.roomyWidth {
            chart.direction = [.leftRight, .rightLeft].contains(chart.direction) ? .topDown : .leftRight
            let turned = MermaidDiagram.flowchart(chart), turnedSize = Self.scene(turned, Self.anyTheme)?.size ?? size
            // The writer chose a direction for a reason: turning it has to earn its keep.
            if overlaps || turnedSize.width < size.width * 0.8, !Self.overlaps(turned) {
                (best, size, overlaps) = (turned, turnedSize, false)
            }
        }
        if case .sequence(let sequence) = plain, size.width > Self.roomyWidth {
            best = .sequence(Self.wrapped(sequence))
            size = Self.scene(best, Self.anyTheme)?.size ?? size
        }
        guard !overlaps, size.width >= 20, size.height >= 20, size.width <= Self.maxSize.width, size.height <= Self.maxSize.height else { return nil }
        let metadata = MermaidParser.metadata(in: source)
        self.source = source
        self.size = size
        diagram = best
        title = metadata.title ?? metadata.accessibilityTitle
        words = MermaidAltText.narrate(parsed, metadata: metadata)
    }

    // MARK: Reading

    private static func isSmall(_ diagram: MermaidDiagram) -> Bool {
        switch diagram {
        case .flowchart(let chart): return !chart.nodes.isEmpty && chart.nodes.count <= maxBoxes && chart.edges.count <= maxLinks
            && chart.subgraphs.count <= 20
        case .sequence(let sequence): return !sequence.participants.isEmpty && sequence.participants.count <= 20 && sequence.events.count <= maxLinks
        case .state(let states): 
            let count = count(states)
            return !states.nodes.isEmpty && count.states <= maxBoxes && count.links <= maxLinks
        case .classDiagram(let classes): return !classes.classes.isEmpty && classes.classes.count <= maxBoxes && classes.relations.count <= maxLinks
        case .er(let entities): return !entities.entities.isEmpty && entities.entities.count <= maxBoxes && entities.relations.count <= maxLinks
        case .pie(let pie): return !pie.slices.isEmpty && pie.slices.count <= 20
        case .gitGraph(let git): return git.commits.count <= maxBoxes
        default: return false
        }
    }

    /// What the grammar can't tell from one line.
    private static func isWhole(_ diagram: MermaidDiagram, _ grammar: MermaidGrammar) -> Bool {
        switch diagram {
        case .sequence(let sequence):
            // An arrow inside a message's text can be taken for the message's own.
            return sequence.messages.map { [$0.from, $0.to, $0.text] } == grammar.messages
        case .state(let states):
            // A state named inside a composite and outside it would be drawn as two.
            let names = names(states)
            return Set(names).count == names.count
        default: return true
        }
    }

    private static func names(_ states: StateDiagram) -> [String] {
        states.nodes.flatMap { state -> [String] in
            guard case .composite(let inner) = state.kind else { return [state.id] }
            return [state.id] + names(inner)
        }
    }

    /// States and transitions, those inside composites included.
    private static func count(_ states: StateDiagram) -> (states: Int, links: Int) {
        states.nodes.reduce((states.nodes.count, states.edges.count)) { total, state in
            guard case .composite(let inner) = state.kind else { return total }
            let more = count(inner)
            return (total.0 + more.states, total.1 + more.links)
        }
    }

    /// The same diagram, easier to lay out well: long labels on several lines, a long question
    /// in a shape with room for it, and numbers in front of messages instead of on top of them.
    private static func simplified(_ diagram: MermaidDiagram) -> MermaidDiagram {
        switch diagram {
        case .flowchart(var chart):
            for index in chart.nodes.indices {
                chart.nodes[index].label = wrapped(plain(chart.nodes[index].label), at: 30)
                if chart.nodes[index].shape == .diamond, chart.nodes[index].label.count > 14 { chart.nodes[index].shape = .hexagon }
            }
            for index in chart.edges.indices { chart.edges[index].label = chart.edges[index].label.map { wrapped(plain($0), at: 24) } }
            return .flowchart(chart)
        case .sequence(var sequence):
            for index in sequence.messages.indices {
                guard let number = sequence.messages[index].number else { continue }
                sequence.messages[index].text = "\(number). \(sequence.messages[index].text)"
                sequence.messages[index].number = nil
            }
            return .sequence(sequence)
        case .er(var entities):
            for entity in entities.entities.indices {
                entities.entities[entity].attributes = entities.entities[entity].attributes.map {
                    guard let comment = $0.comment, !comment.isEmpty else { return $0 }
                    return .init(type: $0.type, name: "\($0.name) (\(comment))", keys: $0.keys)
                }
            }
            return .er(entities)
        case .state(let states):
            // Its own layout runs long labels into each other.
            return states.flowchart.map { simplified(.flowchart($0)) } ?? diagram
        default: return diagram
        }
    }

    /// "`**Bold** text`", Mermaid's way to write Markdown in a label, without its marks.
    private static func plain(_ text: String) -> String {
        guard text.count > 2, text.hasPrefix("`"), text.hasSuffix("`") else { return text }
        return String(text.dropFirst().dropLast().replacing(/\*+/, with: ""))
    }

    /// Long messages push the columns apart until none of it can be read.
    private static func wrapped(_ sequence: SequenceDiagram) -> SequenceDiagram {
        var sequence = sequence
        for index in sequence.messages.indices { sequence.messages[index].text = wrapped(sequence.messages[index].text, at: 32) }
        sequence.notes = sequence.notes.map {
            .init(position: $0.position, ids: $0.ids, text: wrapped($0.text, at: 40), afterMessage: $0.afterMessage)
        }
        return sequence
    }

    /// Lines the writer broke stay as they are unless they are too long themselves.
    private static func wrapped(_ text: String, at limit: Int) -> String {
        DiagramLayoutEngine.brLines(text).flatMap { line -> [String] in
            guard line.count > limit else { return [line] }
            var lines = [""]
            for word in line.split(separator: " ") {
                if !lines[lines.count - 1].isEmpty, lines[lines.count - 1].count + word.count >= limit { lines.append("") }
                lines[lines.count - 1] += (lines[lines.count - 1].isEmpty ? "" : " ") + word
            }
            return lines
        }.joined(separator: "<br/>")
    }

    // MARK: Layout

    private static let spacing = DiagramSpacing(edgesReachMembers: true)

    private static let measure: @Sendable (String, Double) -> CGSize = { text, size in
        sizes.value(for: "\(size) \(text)") {
            let lines = DiagramLayoutEngine.brLines(text)
            let widths = lines.map { CTLineGetTypographicBounds(Painter.line($0, size: size, weight: .medium, color: nil), nil, nil, nil) }
            return CGSize(width: (widths.max() ?? 0).rounded(.up), height: CGFloat(max(1, lines.count)) * (size * 1.25).rounded(.up))
        }
    }

    /// Laying a diagram out asks for each label's size many times.
    private static let sizes = Memory<CGSize>()

    private static func scene(_ diagram: MermaidDiagram, _ theme: RenderTheme) -> RenderScene? {
        RenderScene.from(diagram, theme: theme, measure: measure, spacing: spacing)
    }

    /// Whether boxes ended up on top of each other, or a line behind one it has nothing to do with.
    private static func overlaps(_ diagram: MermaidDiagram) -> Bool {
        DiagramLayoutLinter.lint(DiagramScene.lower(diagram, measure: measure, spacing: spacing))
            .contains { $0.severity == .error && ["nodes-overlap", "edge-occludes-node"].contains($0.kind) }
    }

    // MARK: Colour

    /// `colors` are `ThemedDrawing.colorNames`, as `#rrggbb`.
    private static func theme(_ colors: [String: String]) -> RenderTheme {
        func color(_ name: String, _ alpha: Double = 1) -> DiagramColor {
            let value = UInt32((colors[name] ?? "").dropFirst(), radix: 16) ?? 0x808080
            return DiagramColor(
                red: Double(value >> 16 & 255) / 255, green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255,
                alpha: alpha)
        }
        return RenderTheme(
            ink: color("text"), accent: color("accent"), canvas: color("card"), hairline: color("text", 0.14),
            secondaryText: color("muted"), tertiaryText: color("line"),
            palette: ["accent", "info", "success", "warning", "danger"].map { color($0) },
            prefersDark: (color("card").red + color("card").green + color("card").blue) < 1.5)
    }
    private static let anyTheme = theme([:])

    /// `scale` pixels to the point, on its card or on nothing. Any thread.
    func picture(colors: [String: String], scale: CGFloat, isBacked: Bool) -> CGImage? {
        let theme = Self.theme(colors)
        guard let scene = Self.scene(diagram, theme), let context = CGContext(
            data: nil, width: max(1, Int(size.width * scale)), height: max(1, Int(size.height * scale)), bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        if isBacked {
            context.setFillColor(Painter.color(theme.canvas))
            context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        }
        context.translateBy(x: 0, y: CGFloat(context.height))
        context.scaleBy(x: scale, y: -scale)
        Painter.draw(scene, in: context)
        return context.makeImage()
    }
}

/// Paints MermaidKit's list of shapes, lines and words from the top left.
private enum Painter {
    static func color(_ color: DiagramColor) -> CGColor {
        CGColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: color.alpha)
    }

    static func draw(_ scene: RenderScene, in context: CGContext) {
        for element in scene.elements {
            switch element {
            case .shape(let shape):
                let path = path(shape.path)
                if let fill = shape.fill {
                    context.setFillColor(color(fill))
                    context.addPath(path)
                    context.fillPath()
                }
                if let stroke = shape.stroke {
                    use(stroke, in: context)
                    context.addPath(path)
                    context.strokePath()
                }
            case .polyline(let line):
                guard line.points.count > 1 else { continue }
                use(line.stroke, in: context)
                context.setLineJoin(.round)
                context.addLines(between: line.points)
                context.strokePath()
                let ends = line.points
                if line.endArrow { head(at: ends[ends.count - 1], from: ends[ends.count - 2], line.stroke, in: context) }
                if line.startArrow { head(at: ends[0], from: ends[1], line.stroke, in: context) }
            case .text(let text): words(text, in: context)
            }
        }
    }

    private static func use(_ stroke: RenderScene.Stroke, in context: CGContext) {
        context.setStrokeColor(color(stroke.color))
        context.setLineWidth(stroke.width)
        context.setLineDash(phase: 0, lengths: stroke.dashed ? [4, 3] : [])
    }

    private static func path(_ path: RenderScene.ShapePath) -> CGPath {
        let result = CGMutablePath()
        switch path {
        case .roundedRect(let rect, let radius):
            let most = min(rect.width, rect.height) / 2
            return CGPath(roundedRect: rect, cornerWidth: min(radius, most), cornerHeight: min(radius, most), transform: nil)
        case .ellipse(let rect): return CGPath(ellipseIn: rect, transform: nil)
        case .polygon(let points):
            result.addLines(between: points)
            result.closeSubpath()
        case .path(let verbs):
            for verb in verbs {
                switch verb {
                case .move(let point): result.move(to: point)
                case .line(let point): result.addLine(to: point)
                case .quad(let point, let control): result.addQuadCurve(to: point, control: control)
                case .close: result.closeSubpath()
                }
            }
        }
        return result
    }

    private static func head(at tip: CGPoint, from start: CGPoint, _ stroke: RenderScene.Stroke, in context: CGContext) {
        let angle = atan2(tip.y - start.y, tip.x - start.x), length: CGFloat = 8
        context.setFillColor(color(stroke.color))
        context.move(to: tip)
        for side in [0.42, -0.42] {
            context.addLine(to: CGPoint(x: tip.x - length * cos(angle + side), y: tip.y - length * sin(angle + side)))
        }
        context.closePath()
        context.fillPath()
    }

    private static let fonts = Memory<CTFont>()

    static func line(_ text: String, size: Double, weight: RenderScene.FontWeight, color: CGColor?) -> CTLine {
        let font = fonts.value(for: "\(size) \(weight.rawValue)") {
            let system = CTFontCreateUIFontForLanguage(weight == .semibold ? .emphasizedSystem : .system, size, nil)
                ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
            guard weight == .medium else { return system }
            let traits = [kCTFontTraitsAttribute: [kCTFontWeightTrait: 0.23]] as CFDictionary
            return CTFontCreateCopyWithAttributes(system, size, nil, CTFontDescriptorCreateWithAttributes(traits))
        }
        var attributes: [CFString: Any] = [kCTFontAttributeName: font]
        if let color { attributes[kCTForegroundColorAttributeName] = color }
        return CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary))
    }

    private static func words(_ text: RenderScene.Text, in context: CGContext) {
        let line = line(text.string, size: text.fontSize, weight: text.weight, color: color(text.color))
        var up: CGFloat = 0, down: CGFloat = 0
        let width = CTLineGetTypographicBounds(line, &up, &down, nil)
        context.saveGState()
        context.translateBy(x: text.center.x, y: text.center.y)
        context.rotate(by: text.rotation)
        if let backing = text.backing {
            context.setFillColor(color(backing))
            context.fill(CGRect(x: -width / 2 - 2, y: -(up + down) / 2 - 1, width: width + 4, height: up + down + 2))
        }
        context.scaleBy(x: 1, y: -1)
        context.textPosition = CGPoint(x: -width / 2, y: -(up - down) / 2)
        CTLineDraw(line, context)
        context.restoreGState()
    }
}

/// Values worked out once, on any thread.
private final class Memory<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Value] = [:]

    func value(for key: String, _ make: () -> Value) -> Value {
        if let known = lock.withLock({ values[key] }) { return known }
        let made = make()
        lock.withLock {
            if values.count > 4000 { values.removeAll() }
            values[key] = made
        }
        return made
    }
}
