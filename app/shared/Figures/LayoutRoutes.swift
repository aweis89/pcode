import Foundation

/// Leads each arrow from one box to another along straight lines, around whatever is between.
///
/// It looks for the cheapest way over a grid of lines beside and through the boxes. Good for
/// arrows between neighbours and a few longer ones; the prompt sends tangles to ordinary SVG.
struct LayoutRoutes {
    typealias Arrow = LayoutTags.Arrow

    struct Route {
        let arrow: Arrow
        var points: [CGPoint]
        var labelLines: [String] = []
        var label = CGRect.null

        /// Whether its line runs through `area`.
        func passes(_ area: CGRect) -> Bool {
            zip(points, points.dropFirst()).contains { start, end in
                max(start.x, end.x) >= area.minX && min(start.x, end.x) <= area.maxX
                    && max(start.y, end.y) >= area.minY && min(start.y, end.y) <= area.maxY
            }
        }

        /// Its first and last bit, where another line across it hides which box it belongs to.
        var tips: [CGRect] {
            [(points[0], points[1]), (points[points.count - 1], points[points.count - 2])].map { tip, next in
                let length = min(18, abs(next.x - tip.x) + abs(next.y - tip.y))
                let back = CGPoint(
                    x: tip.x + min(length, max(-length, next.x - tip.x)), y: tip.y + min(length, max(-length, next.y - tip.y)))
                return CGRect(x: min(tip.x, back.x), y: min(tip.y, back.y), width: abs(tip.x - back.x), height: abs(tip.y - back.y))
            }
        }

        /// Where its arrowheads are: the last of the line, as long as one is drawn.
        var heads: [CGRect] {
            let ends = [(points[points.count - 1], points[points.count - 2])] + (arrow.pointsBack ? [(points[0], points[1])] : [])
            return ends.map { tip, next in
                let back = CGPoint(x: tip.x + min(9, max(-9, next.x - tip.x)), y: tip.y + min(9, max(-9, next.y - tip.y)))
                return CGRect(x: min(tip.x, back.x), y: min(tip.y, back.y), width: abs(tip.x - back.x), height: abs(tip.y - back.y))
                    .insetBy(dx: -0.5, dy: -0.5)
            }
        }

        /// What an arrow back to its own box takes up, words included.
        var loopArea: CGRect {
            points.reduce(label) { $0.union(CGRect(origin: $1, size: .zero)) }.insetBy(dx: -2, dy: -4)
        }
    }

    private(set) var routes: [Route] = []
    /// The routes whose labels found no place clear of the boxes and the other lines.
    private var unclear: [Int] = []
    var misplaced: Int { unclear.count }
    /// Whether lines were led again to make way for labels.
    private(set) var isRepaired = false
    /// Lines that run across the first or last bit of another.
    private(set) var crossedTips = 0
    /// Where labels are to go, which a line being led again keeps out of.
    private var reserved: [CGRect] = []
    /// How far a line keeps from others beside it.
    private var berth: CGFloat = 16

    private let boxes: [LayoutTags.Node], groups: [LayoutTags.Node]
    /// Titles and captions, which a line must not run through.
    private let words: [CGRect]
    private let area: CGRect

    /// What making way for labels may take, over all attempts at a diagram. Each repair costs the
    /// square of how many arrows there are, about as its time grows: dozens for ten arrows, a
    /// few for forty.
    static let effort = 5000

    /// Nil if an arrow finds no way. What it takes to make way for labels comes off `effort`.
    init?(_ tags: LayoutTags, effort: inout Int) {
        let nodes = tags.root.all
        boxes = nodes.filter { $0.kind == .box }
        groups = nodes.filter { $0.kind == .group }
        words = nodes.compactMap(Self.words)
        // Lanes around the outside, for the long way round.
        area = tags.root.frame.insetBy(dx: -40, dy: -28)

        // Short ones first, but one box's arrows together, so they can share a line.
        let lengths = tags.arrows.map { Self.distance($0.from.frame, $0.to.frame) }
        var nearest: [ObjectIdentifier: CGFloat] = [:]
        for (arrow, length) in zip(tags.arrows, lengths) {
            nearest[ObjectIdentifier(arrow.from)] = min(length, nearest[ObjectIdentifier(arrow.from)] ?? .infinity)
        }
        let order = tags.arrows.indices.sorted {
            let first = nearest[ObjectIdentifier(tags.arrows[$0].from)] ?? 0, second = nearest[ObjectIdentifier(tags.arrows[$1].from)] ?? 0
            // Arrows back to their own box have one place to be.
            return (lengths[$0] > 0 ? 1 : 0, first, lengths[$0], $0) < (lengths[$1] > 0 ? 1 : 0, second, lengths[$1], $1)
        }
        for index in order {
            let arrow = tags.arrows[index]
            if arrow.from === arrow.to {
                routes.append(Self.loop(arrow))
            } else {
                guard let points = way(for: arrow) else { return nil }
                routes.append(Route(arrow: arrow, points: points))
            }
        }
        placeLabels(first: nil)
        clearLabels(effort: &effort)
        crossedTips = countCrossedTips()
    }

    private static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat { abs(a.midX - b.midX) + abs(a.midY - b.midY) }

    private static func words(_ node: LayoutTags.Node) -> CGRect? {
        guard !node.name.isEmpty, node.kind == .group || node.kind == .text else { return nil }
        guard node.kind == .group else { return node.frame }
        let width = node.nameLines.map { LayoutPlacement.width($0, size: LayoutPlacement.nameSize, isBold: true) }.max() ?? 0
        return CGRect(
            x: node.frame.minX + LayoutPlacement.padding, y: node.frame.minY + 8,
            width: width, height: CGFloat(node.nameLines.count) * LayoutPlacement.titleHeight)
    }

    /// Back to where it started, off the top of the right side. The rest of that side is free.
    private static func loop(_ arrow: Arrow) -> Route {
        let box = arrow.from.frame, out = box.maxX + LayoutPlacement.loopReach, up = box.minY + 9, down = box.minY + 25
        var route = Route(arrow: arrow, points: [
            CGPoint(x: box.maxX, y: up), CGPoint(x: out, y: up), CGPoint(x: out, y: down), CGPoint(x: box.maxX, y: down),
        ])
        route.labelLines = LayoutPlacement.labelLines(arrow.label)
        guard let widest = route.labelLines.map({ LayoutPlacement.width($0, size: LayoutPlacement.smallSize) }).max() else { return route }
        let height = CGFloat(route.labelLines.count) * 15 + 1
        // Upwards from the loop, clear of what leaves the box below it, but not past the box.
        route.label = CGRect(x: out + 3, y: max(box.minY - 4, down + 2 - height), width: widest + 4, height: height)
        return route
    }

    /// Whether two arrows may share a line: they lead from or to the same box and look the
    /// same. A label on a shared line would speak for both.
    private static func areKin(_ a: Arrow, _ b: Arrow) -> Bool {
        a.color == b.color && a.isDashed == b.isDashed && !a.pointsBack && !b.pointsBack
            && (a.from === b.from || a.to === b.to) && (a.tag == b.tag || (a.label.isEmpty && b.label.isEmpty))
    }

    // MARK: Finding a way

    /// Up, right, down and left.
    private static let steps = [(0, -1), (1, 0), (0, 1), (-1, 0)]

    /// Where a line may leave or enter a box, and the first crossing of the grid beyond it.
    private struct Door { let point: CGPoint, direction: Int, cell: Int, cost: CGFloat }

    private func way(for arrow: Arrow) -> [CGPoint]? {
        let from = arrow.from.frame, to = arrow.to.frame
        let xs = lines(from, to, near: \.minX, far: \.maxX, middle: \.midX, within: area.minX...area.maxX)
        let ys = lines(from, to, near: \.minY, far: \.maxY, middle: \.midY, within: area.minY...area.maxY)
        let columns = xs.count, count = columns * ys.count

        let solid = boxes.filter { box in ![arrow.from, arrow.to].contains { $0.contains(box) } }.map { $0.frame.insetBy(dx: -5, dy: -5) } + [from, to]
            + routes.filter { $0.arrow.from === $0.arrow.to }.map(\.loopArea) + reserved.map { $0.insetBy(dx: -3, dy: -3) }
        let foreign = groups.filter { group in ![arrow.from, arrow.to].contains { $0.contains(group) || group.contains($0) } }.map(\.frame)
        var isBlocked = [Bool](repeating: false, count: count), weight = [CGFloat](repeating: 1, count: count)
        for (row, y) in ys.enumerated() {
            for (column, x) in xs.enumerated() {
                let point = CGPoint(x: x, y: y), cell = row * columns + column
                isBlocked[cell] = solid.contains { $0.contains(point) }
                if foreign.contains(where: { $0.contains(point) }) { weight[cell] = 4 }
            }
        }

        let starts = doors(of: from, xs, ys, isBlocked, arrow, isStart: true)
        var goals = [Door?](repeating: nil, count: count * 4)
        for door in doors(of: to, xs, ys, isBlocked, arrow, isStart: false) {
            // It is entered against the way it faces.
            let state = door.cell * 4 + (door.direction + 2) % 4
            if door.cost < goals[state]?.cost ?? .infinity { goals[state] = door }
        }

        let laid = routes.flatMap { route in
            let isKin = Self.areKin(route.arrow, arrow)
            return zip(route.points, route.points.dropFirst()).map { Stretch($0, $1, isKin: isKin) }
        }
        let tips = routes.filter { !Self.areKin($0.arrow, arrow) }.flatMap(\.tips)
        let frames = groups.filter { $0 !== arrow.from && $0 !== arrow.to }.map(\.frame)
        var known = [CGFloat](repeating: -1, count: count * 2)
        /// From a crossing to the next one right or down.
        func price(_ cell: Int, isAcross: Bool) -> CGFloat {
            let slot = cell * 2 + (isAcross ? 0 : 1)
            if known[slot] >= 0 { return known[slot] }
            let next = cell + (isAcross ? 1 : columns)
            let price = cost(
                CGPoint(x: xs[cell % columns], y: ys[cell / columns]), CGPoint(x: xs[next % columns], y: ys[next / columns]), laid, tips, frames)
                * (weight[cell] + weight[next]) / 2
            known[slot] = price
            return price
        }

        var best = [CGFloat](repeating: .infinity, count: count * 4), before = [Int](repeating: -1, count: count * 4)
        var entered: [Int: Door] = [:], queue = Queue()
        for door in starts {
            let state = door.cell * 4 + door.direction
            guard door.cost < best[state] else { continue }
            best[state] = door.cost
            entered[state] = door
            queue.push(door.cost, state)
        }
        var end: (cost: CGFloat, state: Int, door: Door)?
        while let (cost, state) = queue.pop() {
            if cost > best[state] { continue }
            if let end, cost >= end.cost { break }
            let cell = state / 4, direction = state % 4
            for turned in 0..<4 where turned != (direction + 2) % 4 {
                let here = cost + (turned == direction ? 0 : 45)
                if let goal = goals[cell * 4 + turned], here + goal.cost < end?.cost ?? .infinity {
                    end = (here + goal.cost, state, goal)
                }
                let column = cell % columns + Self.steps[turned].0, row = cell / columns + Self.steps[turned].1
                guard xs.indices.contains(column), ys.indices.contains(row) else { continue }
                let next = row * columns + column
                guard !isBlocked[next] else { continue }
                let total = here + price(min(cell, next), isAcross: turned % 2 == 1)
                guard total < best[next * 4 + turned] else { continue }
                best[next * 4 + turned] = total
                before[next * 4 + turned] = state
                queue.push(total, next * 4 + turned)
            }
        }

        guard let end else { return nil }
        var points = [end.door.point], state = end.state
        while true {
            points.append(CGPoint(x: xs[state / 4 % columns], y: ys[state / 4 / columns]))
            guard before[state] >= 0 else { break }
            state = before[state]
        }
        guard let start = entered[state] else { return nil }
        points.append(start.point)
        return Self.withoutStraights(points.reversed())
    }

    /// Only the ends and the corners.
    private static func withoutStraights(_ points: [CGPoint]) -> [CGPoint] {
        points.enumerated().filter { index, point in
            guard index > 0, index < points.count - 1 else { return true }
            let last = points[index - 1], next = points[index + 1]
            return !((last.x == point.x && point.x == next.x) || (last.y == point.y && point.y == next.y))
        }.map(\.element)
    }

    /// The grid's lines in one direction, best first: of two almost the same, the first is kept.
    private func lines(
        _ from: CGRect, _ to: CGRect, near: KeyPath<CGRect, CGFloat>, far: KeyPath<CGRect, CGFloat>,
        middle: KeyPath<CGRect, CGFloat>, within range: ClosedRange<CGFloat>
    ) -> [CGFloat] {
        var wanted: [CGFloat] = []
        let low = max(from[keyPath: near], to[keyPath: near]), high = min(from[keyPath: far], to[keyPath: far])
        // Where both ends can be reached in one straight line, or the middle of what is between.
        if from[keyPath: middle] != to[keyPath: middle] || high - low <= 20 { wanted.append((low + high) / 2) }
        wanted += [from[keyPath: middle], to[keyPath: middle]]
        for area in routes.filter({ $0.arrow.from === $0.arrow.to }).map(\.loopArea) + reserved {
            wanted += [area[keyPath: near] - 6, area[keyPath: far] + 6, area[keyPath: middle]]
        }
        for offset in [11, -11, 22, -22] as [CGFloat] { wanted += [from[keyPath: middle] + offset, to[keyPath: middle] + offset] }
        for frame in (boxes + groups).map(\.frame) {
            // One through each box, so that no step can jump over it.
            wanted += [frame[keyPath: near] - 11, frame[keyPath: far] + 11, frame[keyPath: middle]]
        }
        for frame in (boxes + groups).map(\.frame) { wanted += [frame[keyPath: near] - 20, frame[keyPath: far] + 20] }
        wanted += [8, 17, 26].flatMap { [range.lowerBound + $0, range.upperBound - $0] }
        var kept: [CGFloat] = []
        for line in wanted where range.contains(line) && !kept.contains(where: { abs($0 - line) < 4 }) { kept.append(line) }
        return kept.sorted()
    }

    private func doors(
        of box: CGRect, _ xs: [CGFloat], _ ys: [CGFloat], _ isBlocked: [Bool], _ arrow: Arrow, isStart: Bool
    ) -> [Door] {
        var doors: [Door] = []
        func add(_ point: CGPoint, _ direction: Int, _ column: Int?, _ row: Int?, offCentre: CGFloat) {
            guard let column, let row, !isBlocked[row * xs.count + column] else { return }
            let length = abs(point.x - xs[column]) + abs(point.y - ys[row])
            doors.append(Door(
                point: point, direction: direction, cell: row * xs.count + column,
                cost: length + offCentre * 0.35 + crowding(at: point, arrow, isStart: isStart)))
        }
        for (column, x) in xs.enumerated() where abs(x - box.midX) < box.width / 2 - min(10, box.width / 3) {
            add(CGPoint(x: x, y: box.minY), 0, column, ys.lastIndex { $0 <= box.minY - 7 }, offCentre: abs(x - box.midX))
            add(CGPoint(x: x, y: box.maxY), 2, column, ys.firstIndex { $0 >= box.maxY + 7 }, offCentre: abs(x - box.midX))
        }
        for (row, y) in ys.enumerated() where abs(y - box.midY) < box.height / 2 - min(8, box.height / 3) {
            add(CGPoint(x: box.minX, y: y), 3, xs.lastIndex { $0 <= box.minX - 7 }, row, offCentre: abs(y - box.midY))
            add(CGPoint(x: box.maxX, y: y), 1, xs.firstIndex { $0 >= box.maxX + 7 }, row, offCentre: abs(y - box.midY))
        }
        return doors
    }

    /// Two arrows at one spot look like one.
    private func crowding(at point: CGPoint, _ arrow: Arrow, isStart: Bool) -> CGFloat {
        func isNear(_ other: CGPoint) -> Bool { abs(other.x - point.x) < 9 && abs(other.y - point.y) < 9 }
        return routes.reduce(0) { total, route in
            guard let first = route.points.first, let last = route.points.last, isNear(first) || isNear(last) else { return total }
            let isShared = Self.areKin(route.arrow, arrow)
                && (isStart ? route.arrow.from === arrow.from && isNear(first) : route.arrow.to === arrow.to && isNear(last))
            // One leaving where another arrives looks like a single arrow pointing both ways.
            let isOpposite = isStart ? isNear(last) : isNear(first)
            return isShared ? total : total + (isOpposite ? 240 : 90)
        }
    }

    /// One straight part of a line already laid.
    private struct Stretch {
        let isAcross: Bool, at: CGFloat, low: CGFloat, high: CGFloat, isKin: Bool

        init(_ start: CGPoint, _ end: CGPoint, isKin: Bool) {
            isAcross = start.y == end.y
            at = isAcross ? start.y : start.x
            low = isAcross ? min(start.x, end.x) : min(start.y, end.y)
            high = isAcross ? max(start.x, end.x) : max(start.y, end.y)
            self.isKin = isKin
        }
    }

    /// Its length, less where it joins its kin, and more for running into anything else.
    private func cost(_ start: CGPoint, _ end: CGPoint, _ laid: [Stretch], _ tips: [CGRect], _ frames: [CGRect]) -> CGFloat {
        let step = Stretch(start, end, isKin: false), isAcross = step.isAcross, at = step.at, low = step.low, high = step.high
        func along(_ rect: CGRect) -> (CGFloat, CGFloat) { isAcross ? (rect.minX, rect.maxX) : (rect.minY, rect.maxY) }
        func beside(_ rect: CGRect) -> (CGFloat, CGFloat) { isAcross ? (rect.minY, rect.maxY) : (rect.minX, rect.maxX) }
        var total = high - low, shared: CGFloat = 0
        for rect in words where at > beside(rect).0 - 3 && at < beside(rect).1 + 3 && min(high, along(rect).1) > max(low, along(rect).0) {
            total += 400
        }
        for tip in tips where at >= beside(tip).0 && at <= beside(tip).1 && low < along(tip).1 + 1 && high > along(tip).0 - 1
            && beside(tip).0 < beside(tip).1 {
            total += Self.throughTip
        }
        for frame in frames where min(abs(at - beside(frame).0), abs(at - beside(frame).1)) < 5 {
            total += max(0, min(high, along(frame).1) - max(low, along(frame).0)) * 2
        }
        for line in laid {
            if line.isAcross == isAcross {
                let apart = abs(line.at - at), overlap = min(high, line.high) - max(low, line.low)
                guard apart < berth, overlap > 0 else { continue }
                if line.isKin, apart < 1 { shared = max(shared, overlap) } else { total += overlap * (apart < 9 ? 7 : 1.5) }
            } else if !line.isKin, line.at > low, line.at <= high, at > line.low, at < line.high {
                total += 45
            }
        }
        return max((high - low) * 0.2, total - shared * 0.55)
    }

    private static let throughTip: CGFloat = 120

    /// The cheapest first.
    private struct Queue {
        private var items: [(CGFloat, Int)] = []

        mutating func push(_ cost: CGFloat, _ state: Int) {
            items.append((cost, state))
            var index = items.count - 1
            while index > 0, items[index].0 < items[(index - 1) / 2].0 {
                items.swapAt(index, (index - 1) / 2)
                index = (index - 1) / 2
            }
        }

        mutating func pop() -> (CGFloat, Int)? {
            guard let first = items.first, let last = items.popLast() else { return nil }
            guard !items.isEmpty else { return first }
            items[0] = last
            var index = 0
            while true {
                var least = index * 2 + 1
                if least + 1 < items.count, items[least + 1].0 < items[least].0 { least += 1 }
                guard least < items.count, items[least].0 < items[index].0 else { return first }
                items.swapAt(index, least)
                index = least
            }
        }
    }

    // MARK: Labels

    /// Each on or beside its own line, where it covers least. `first` has the first choice.
    private mutating func placeLabels(first: Int?) {
        for index in routes.indices where !isLoop(index) { routes[index].label = .null }
        unclear = []
        var taken = fixed + routes.map(\.label).filter { !$0.isNull }
        for index in [first].compactMap({ $0 }) + routes.indices.filter({ $0 != first }) where !isLoop(index) {
            guard let best = spots(for: index, taken: taken, others: routes).min(by: { $0.cost < $1.cost }) else { continue }
            if best.cost >= Self.misleading { unclear.append(index) }
            routes[index].labelLines = LayoutPlacement.labelLines(routes[index].arrow.label)
            routes[index].label = best.frame
            taken.append(best.frame)
        }
    }

    private func isLoop(_ index: Int) -> Bool { routes[index].arrow.from === routes[index].arrow.to }

    /// What no label may cover, wherever the lines go.
    private var fixed: [CGRect] { boxes.map(\.frame) + words }

    /// Every place along its line where a label could go. Empty without one.
    private func spots(for index: Int, taken: [CGRect], others: [Route]) -> [(cost: CGFloat, frame: CGRect)] {
        let points = routes[index].points, heads = routes[index].heads, lines = LayoutPlacement.labelLines(routes[index].arrow.label)
        guard !lines.isEmpty else { return [] }
        let size = CGSize(
            width: (lines.map { LayoutPlacement.width($0, size: LayoutPlacement.smallSize) }.max() ?? 0) + 8,
            height: CGFloat(lines.count) * 15 + 1)
        var spots: [(cost: CGFloat, frame: CGRect)] = []
        for (start, end) in zip(points, points.dropFirst()) {
            let isDown = start.x == end.x, length = abs(start.x - end.x) + abs(start.y - end.y)
            let places = max(4, min(24, (length / 10).rounded()))
            for part in stride(from: 0, through: 1, by: 1 / places) {
                for side in [0, 1, -1] as [CGFloat] {
                    var center = CGPoint(x: start.x + (end.x - start.x) * part, y: start.y + (end.y - start.y) * part)
                    if isDown { center.x += side * (size.width / 2 + 3) } else { center.y += side * (size.height / 2 + 2) }
                    let frame = CGRect(
                        x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
                    // On its own line, enough of the line must still show, and which way it points.
                    let hidden = side == 0 && length < (isDown ? size.height + 18 : size.width + 26)
                        || heads.contains { $0.intersects(frame) }
                    let cost = abs(part - 0.5) * 20 - min(length, 80) * 0.1 + (hidden ? 200 : side == 0 ? 0 : 4)
                        + covered(by: frame, taken, others, except: side == 0 ? index : nil, own: index)
                    spots.append((cost, frame))
                }
            }
        }
        return spots
    }

    /// Lines are led before there are labels, and may leave one no room. Such a label takes a
    /// place all the same, and the lines there are led around it, if that leaves fewer unclear.
    private mutating func clearLabels(effort: inout Int) {
        while !unclear.isEmpty, effort > 0 {
            var best = self
            for index in unclear {
                for repaired in repairs(of: index, effort: &effort) {
                    if (repaired.misplaced, repaired.untidiness) < (best.misplaced, best.untidiness) { best = repaired }
                }
            }
            guard best.misplaced < misplaced else { return }
            self = best
            isRepaired = true
        }
    }

    private func repairs(of index: Int, effort: inout Int) -> [LayoutRoutes] {
        var repairs: [LayoutRoutes] = []
        func add(leading indices: [Int], around labels: [CGRect], berth: CGFloat) {
            guard effort > 0 else { return }
            effort -= (indices.count + 1) * routes.count * routes.count
            guard var repair = led(indices, around: labels, berth: berth) else { return }
            repair.placeLabels(first: index)
            repairs.append(repair)
        }
        add(leading: [], around: [], berth: berth)
        // Its own line further from the rest, with room for the label.
        let labels = routes.indices.filter { $0 != index }.map { routes[$0].label }.filter { !$0.isNull }
        for berth in [48, 80] as [CGFloat] { add(leading: [index], around: labels, berth: berth) }

        let loops = routes.indices.filter(isLoop).map { routes[$0].loopArea }
        var chosen: [CGRect] = []
        for spot in spots(for: index, taken: fixed + loops, others: []).sorted(by: { $0.cost < $1.cost }) {
            guard chosen.count < 6, spot.cost < 200, effort > 0 else { break }
            // Another a little further along would lead to the same.
            guard chosen.allSatisfy({ abs($0.midX - spot.frame.midX) + abs($0.midY - spot.frame.midY) > 24 }) else { continue }
            chosen.append(spot.frame)
            let inTheWay = routes.indices.filter { $0 != index && !isLoop($0) && routes[$0].passes(spot.frame.insetBy(dx: -3, dy: -3)) }
            if !inTheWay.isEmpty { add(leading: inTheWay, around: [spot.frame], berth: berth) }
        }
        return repairs
    }

    /// The same with these lines led again, one by one. Nil if one finds no way.
    private func led(_ indices: [Int], around labels: [CGRect], berth: CGFloat) -> LayoutRoutes? {
        var result = self
        for index in indices {
            var others = result
            others.routes.remove(at: index)
            (others.reserved, others.berth) = (labels, berth)
            guard let points = others.way(for: routes[index].arrow) else { return nil }
            result.routes[index].points = points
        }
        return result
    }

    /// How long and crooked the lines are, and how often they cross.
    private var untidiness: CGFloat {
        var total: CGFloat = 0
        for (index, route) in routes.enumerated() {
            total += CGFloat(route.points.count) * 45
            for (start, end) in zip(route.points, route.points.dropFirst()) {
                total += abs(start.x - end.x) + abs(start.y - end.y)
                let line = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(start.x - end.x), height: abs(start.y - end.y))
                total += CGFloat(routes[..<index].count { $0.passes(line) }) * 60
            }
        }
        return total + CGFloat(countCrossedTips()) * Self.throughTip
    }

    private func countCrossedTips() -> Int {
        var total = 0
        for (index, route) in routes.enumerated() {
            let tips = route.tips
            for (other, line) in routes.enumerated() where other != index && !Self.areKin(line.arrow, route.arrow) {
                total += tips.count(where: line.passes)
            }
        }
        return total
    }

    /// What it costs a label to cover something, more than all else together.
    private static let misleading: CGFloat = 300

    /// `except` is a line it may lie on: its `own`, unless it stands beside it.
    private func covered(by frame: CGRect, _ taken: [CGRect], _ others: [Route], except: Int?, own: Int) -> CGFloat {
        var cost: CGFloat = 0
        for other in taken {
            let both = other.intersection(frame)
            if !both.isEmpty { cost += Self.misleading + both.width * both.height }
        }
        for group in groups.map(\.frame) where group.intersects(frame) && !group.contains(frame) { cost += 35 }
        // Two in a pile read as one.
        for (index, route) in others.enumerated() where index != own && route.label.insetBy(dx: -8, dy: -12).intersects(frame) {
            cost += 60
        }
        for (index, route) in others.enumerated() where index != except {
            // On another's line it reads as that one's, and right beside one it may.
            if route.passes(frame) {
                cost += Self.misleading * 1.5
            } else if index != own, route.passes(frame.insetBy(dx: -5, dy: -5)) {
                cost += 30
            }
        }
        return cost
    }
}
