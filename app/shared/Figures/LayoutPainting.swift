import Foundation

extension LayoutTags {
    /// Places and routes everything, with more room if a label would otherwise cover something.
    func laidOut() -> (LayoutPlacement, [LayoutRoutes.Route])? {
        var effort = LayoutRoutes.effort
        func attempt(_ room: CGFloat) -> (LayoutPlacement, LayoutRoutes)? {
            guard let placement = LayoutPlacement(self, room: room), let routes = LayoutRoutes(self, effort: &effort) else { return nil }
            return (placement, routes)
        }
        guard var best = attempt(0) else { return nil }
        var bestRoom: CGFloat = 0, last = bestRoom
        // Lines led around a label in a tight spot may end up across another's arrowhead. Among
        // many lines some always do, and trying again takes long.
        func isPoor(_ routes: LayoutRoutes) -> Bool {
            routes.misplaced > 0 || (routes.isRepaired && routes.crossedTips > 0 && arrows.count <= 12)
        }
        for room in [18, 36, 60] as [CGFloat] where isPoor(best.1) {
            last = room
            guard let wider = attempt(room) else { break }
            if (wider.1.misplaced, wider.1.crossedTips) < (best.1.misplaced, best.1.crossedTips) { (best, bestRoom) = (wider, room) }
        }
        // The boxes hold the places of the last attempt.
        if last != bestRoom { _ = LayoutPlacement(self, room: bestRoom) }
        return (best.0, best.1.routes)
    }

    /// The finished picture as an SVG that names its colours. Nil if it can't be laid out
    /// readably.
    func svg() -> String? {
        guard let (placement, routes) = laidOut() else { return nil }
        var bounds = root.frame
        for route in routes {
            for point in route.points { bounds = bounds.union(CGRect(origin: point, size: .zero).insetBy(dx: -5, dy: -5)) }
            if !route.label.isNull { bounds = bounds.union(route.label) }
        }
        bounds = bounds.insetBy(dx: -8, dy: -8).integral
        var parts = root.all.map { node in
            switch node.kind {
            case .group: Self.group(node, isOption: placement.options.contains { $0 === node })
            case .box: Self.box(node)
            case .text: Self.words(
                node.nameLines, at: node.frame, size: LayoutPlacement.smallSize, line: LayoutPlacement.smallLine, color: node.color ?? "muted")
            case .row, .column: ""
            }
        }
        // The labels last: a later line must not run over an earlier one's words.
        parts += routes.map(Self.line)
        parts += routes.filter { !$0.label.isNull }.map { route in
            // Paper under them, or the line would show between the words.
            Self.rect(route.label.insetBy(dx: 1, dy: 1), radius: 3, #"fill="{{card}}""#) + "\n" + Self.words(
                route.labelLines, at: route.label, size: LayoutPlacement.smallSize, line: 15, color: route.arrow.color ?? "muted")
        }
        let view = [bounds.minX, bounds.minY, bounds.width, bounds.height].map(Self.number).joined(separator: " ")
        return #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="\#(view)" font-family="system-ui">"#
            + "\n" + parts.filter { !$0.isEmpty }.joined(separator: "\n") + "\n</svg>"
    }

    private static func number(_ value: CGFloat) -> String {
        let rounded = (value * 10).rounded() / 10
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(Double(rounded))
    }

    /// Braces too: a word in them would be taken for a colour.
    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "{", with: "&#123;")
    }

    private static func rect(_ frame: CGRect, radius: Int, _ look: String) -> String {
        #"<rect x="\#(number(frame.minX))" y="\#(number(frame.minY))" width="\#(number(frame.width))" height="\#(number(frame.height))" rx="\#(radius)" \#(look)/>"#
    }

    /// Lines centred in `frame`.
    private static func words(
        _ lines: [String], at frame: CGRect, size: CGFloat, line: CGFloat, color: String, isBold: Bool = false
    ) -> String {
        let top = frame.midY - CGFloat(lines.count) * line / 2
        return lines.enumerated().map { index, text in
            let y = top + (CGFloat(index) + 0.5) * line + size * 0.35
            return #"<text x="\#(number(frame.midX))" y="\#(number(y))" text-anchor="middle" font-size="\#(number(size))""#
                + (isBold ? #" font-weight="600""# : "") + #" fill="{{\#(color)}}">\#(escaped(text))</text>"#
        }.joined(separator: "\n")
    }

    private static func group(_ node: Node, isOption: Bool) -> String {
        let color = node.color ?? "line"
        let look = isOption ? #"fill="none" stroke="{{\#(color)}}""#
            : #"fill="{{\#(node.color ?? "text")}}" fill-opacity="0.04" stroke="{{\#(color)}}" stroke-dasharray="4 3""#
        return ([rect(node.frame, radius: 10, look)] + node.nameLines.enumerated().map { index, text in
            let y = node.frame.minY + 23 + CGFloat(index) * LayoutPlacement.titleHeight
            return #"<text x="\#(number(node.frame.minX + LayoutPlacement.padding))" y="\#(number(y))" font-size="13" font-weight="600" fill="{{\#(node.color ?? (isOption ? "text" : "muted"))}}">\#(escaped(text))</text>"#
        }).joined(separator: "\n")
    }

    private static func box(_ node: Node) -> String {
        let names = CGFloat(node.nameLines.count) * LayoutPlacement.nameLine, details = CGFloat(node.detailLines.count) * LayoutPlacement.smallLine
        let (upper, lower) = CGRect(
            x: node.frame.minX, y: node.frame.midY - (names + details) / 2, width: node.frame.width, height: names + details
        ).divided(atDistance: names, from: .minYEdge)
        return [
            rect(node.frame, radius: 7, #"fill="{{card}}""#),
            rect(node.frame, radius: 7, #"fill="{{\#(node.color ?? "text")}}" fill-opacity="\#(node.color == nil ? "0.04" : "0.13")" stroke="{{\#(node.color ?? "line")}}""#),
            words(node.nameLines, at: upper, size: LayoutPlacement.nameSize, line: LayoutPlacement.nameLine, color: "text", isBold: true),
            words(node.detailLines, at: lower, size: LayoutPlacement.smallSize, line: LayoutPlacement.smallLine, color: "muted"),
        ].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// With round corners, stopping inside its arrowhead.
    private static func line(_ route: LayoutRoutes.Route) -> String {
        func toward(_ start: CGPoint, _ end: CGPoint, _ distance: CGFloat) -> CGPoint {
            let length = max(1, hypot(end.x - start.x, end.y - start.y))
            return CGPoint(x: start.x + (end.x - start.x) * distance / length, y: start.y + (end.y - start.y) * distance / length)
        }
        func at(_ point: CGPoint) -> String { "\(number(point.x)) \(number(point.y))" }
        func head(_ tip: CGPoint, from start: CGPoint) -> String {
            let back = toward(tip, start, 8), side = CGPoint(x: (back.y - tip.y) / 2, y: (tip.x - back.x) / 2)
            return "M\(at(tip))L\(at(CGPoint(x: back.x + side.x, y: back.y + side.y)))L\(at(CGPoint(x: back.x - side.x, y: back.y - side.y)))Z"
        }
        let points = route.points, last = points.count - 1
        var body = points, heads = head(points[last], from: points[last - 1])
        body[last] = toward(points[last], points[last - 1], 6)
        if route.arrow.pointsBack {
            body[0] = toward(points[0], points[1], 6)
            heads += head(points[0], from: points[1])
        }
        var path = "M\(at(body[0]))"
        for index in 1..<max(1, last) {
            let corner = body[index], before = body[index - 1], after = body[index + 1]
            let round = min(7, hypot(corner.x - before.x, corner.y - before.y) / 2, hypot(corner.x - after.x, corner.y - after.y) / 2)
            path += "L\(at(toward(corner, before, round)))Q\(at(corner)) \(at(toward(corner, after, round)))"
        }
        path += "L\(at(body[last]))"
        let color = route.arrow.color ?? "muted"
        return #"<path d="\#(path)" fill="none" stroke="{{\#(color)}}" stroke-width="1.5"\#(route.arrow.isDashed ? #" stroke-dasharray="4 3""# : "")/>"#
            + #"<path d="\#(heads)" fill="{{\#(color)}}"/>"#
    }
}
