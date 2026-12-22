import AppKit
import simd

typealias Vec2 = SIMD2<Float>

/// Critically damped spring step: arrives without overshooting, whatever the frame rate.
func springStep(_ value: inout Float, _ velocity: inout Float, to target: Float, omega: Float, dt: Float) {
    let offset = value - target
    let a = velocity + omega * offset
    let decay = exp(-omega * dt)
    value = target + (offset + a * dt) * decay
    velocity = (velocity - omega * a * dt) * decay
}

private extension NSAttributedString.Key {
    static let labPill = NSAttributedString.Key("TextLabPill")
}

/// One glyph where layout wants it, in page points.
struct LaidGlyph {
    let font: CTFont
    let glyph: CGGlyph
    let char: Int
    /// Pen position on the baseline.
    let pos: Vec2
    /// Pen position of the character's first glyph. Motion is per character, and some
    /// scripts draw one character with several glyphs.
    let home: Vec2
    let color: RGBA
}

struct LaidFill {
    let rect: CGRect
    let first: Int
    let last: Int
    let isBlock: Bool
    /// Resting position of the first letter.
    let anchor: Vec2?
}

/// Text, its layout and everything that moves, for one pane. Knows nothing about Metal.
///
/// Layout is TextKit 2, as in the app. Time is the engine's own clock, so a snapshot at
/// t = 2 s is the same picture every time and slow motion slows everything together.
final class TextEngine {
    struct Ghost { let glyph: LaidGlyph; let pos: Vec2; let died: Double; let seed: Float }
    struct Ripple { let at: Vec2; let start: Double; let strength: Float }
    struct Particle {
        var pos: Vec2
        var vel: Vec2
        var life: Float
        let span: Float
        let size: Float
        let color: RGBA
        let kind: ParticleKind
        let phase: Float
    }
    /// A glyph's animated state, kept per character id so it survives relayout.
    private struct Motion { var pos: Vec2; var vel: Vec2 }

    // MARK: Inputs

    var style = LabStyle() {
        didSet {
            guard style != oldValue else { return }
            if style.font != oldValue.font || style.fontSize != oldValue.fontSize || style.theme != oldValue.theme {
                needsLayout = true
            }
            if style.unit != oldValue.unit { needsThresholds = true }
        }
    }
    var viewSize = CGSize.zero {
        didSet { if viewSize != oldValue { needsLayout = true } }
    }
    /// Loop back to the start a moment after the text finishes.
    var loops = true
    private(set) var typing = false
    /// Pointer in view points, or nil when it is outside the pane.
    var mouse: Vec2?

    // MARK: State

    private(set) var now: Double = 0
    private(set) var text: [UInt16] = []
    private var roles: [Role] = []
    private var ids: [Int] = []
    private var nextID = 0
    private var born: [Int: Double] = [:]
    private var motion: [Int: Motion] = [:]

    private(set) var glyphs: [LaidGlyph] = []
    private(set) var fills: [LaidFill] = []
    /// Caret box before each character, plus one at the end.
    private var carets: [CGRect] = []
    private var lineStart: [Int] = []
    private var wordStart: [Int] = []
    private var thresholds: [Double] = []
    private var contentHeight: Float = 0
    private var needsLayout = true
    private var needsThresholds = true

    private var frontier: Double = 0
    /// Characters before this index are on screen.
    private(set) var visible = 0
    private(set) var caret = 0
    private var finishedAt: Double?

    private(set) var ghosts: [Ghost] = []
    private(set) var ripples: [Ripple] = []
    private(set) var particles: [Particle] = []
    private var rng = SystemRandomNumberGenerator()
    private var particleDebt: Float = 0

    private var scroll: Float = 0
    private var scrollVelocity: Float = 0
    private var scrollTarget: Float = 0
    private var follows = true

    private(set) var cursorCorners: [Vec2] = Array(repeating: .zero, count: 4)
    private var cursorVelocity: [Vec2] = Array(repeating: .zero, count: 4)
    private var cursorPlaced = false
    private var lastCursorTarget = CGRect.zero
    private var fillHeights: [Int: Motion] = [:]
    private var sample = Sample.all[0]

    // MARK: Geometry

    var columnWidth: CGFloat { max(160, min(viewSize.width - 72, style.fontSize * 38)) }
    var originX: Float { Float((viewSize.width - columnWidth) / 2).rounded() }
    private let topInset: Float = 44
    private let bottomInset: Float = 90
    var pageOffset: Vec2 { Vec2(originX, topInset - scroll) }
    var isScrolling: Bool { abs(scrollVelocity) > 1 || abs(scroll - scrollTarget) > 0.2 }

    // MARK: Control

    func load(_ sample: Sample) {
        self.sample = sample
        (text, roles) = sample.parse()
        ids = text.indices.map { nextID + $0 }
        nextID += text.count
        needsLayout = true
        typing = false
        rewind()
    }

    func replay() { load(sample) }

    private func rewind() {
        born = [:]; motion = [:]; ghosts = []; particles = []; ripples = []; fillHeights = [:]
        frontier = 0; visible = 0; caret = 0; finishedAt = nil
        scroll = 0; scrollVelocity = 0; scrollTarget = 0; follows = true
        cursorPlaced = false
    }

    func beginTyping() {
        load(Sample(name: "", markdown: ""))
        typing = true
    }

    func insert(_ string: String) {
        guard typing else { return }
        let units = Array(string.replacingOccurrences(of: "\t", with: "    ").utf16)
        guard !units.isEmpty else { return }
        text.insert(contentsOf: units, at: caret)
        roles.insert(contentsOf: units.map { _ in Role.body }, at: caret)
        let fresh = units.indices.map { nextID + $0 }
        nextID += units.count
        ids.insert(contentsOf: fresh, at: caret)
        for (i, id) in fresh.enumerated() { born[id] = now + Double(i) * min(0.012, 0.5 / Double(units.count)) }
        caret += units.count
        edited()
    }

    func deleteBackward() {
        guard typing, caret > 0 else { return }
        layoutIfNeeded()
        let range = characterRange(at: caret - 1)
        for g in glyphs where NSLocationInRange(g.char, range) {
            let id = ids[g.char]
            ghosts.append(Ghost(glyph: g, pos: position(of: g).0, died: now, seed: seed(id)))
        }
        for i in range.location ..< NSMaxRange(range) { born[ids[i]] = nil; motion[ids[i]] = nil }
        let span = range.location ..< NSMaxRange(range)
        text.removeSubrange(span); roles.removeSubrange(span); ids.removeSubrange(span)
        caret = range.location
        edited()
    }

    private func edited() {
        visible = text.count
        frontier = Double(text.count)
        follows = true
        needsLayout = true
    }

    /// The whole visible character (an emoji, a letter and its accent) around an index.
    private func characterRange(at index: Int) -> NSRange {
        (String(decoding: text, as: UTF16.self) as NSString).rangeOfComposedCharacterSequence(at: index)
    }

    func setCaret(_ index: Int) {
        guard typing else { return }
        caret = min(max(0, index), text.count)
        follows = true
    }

    func moveCaretLeft() {
        if caret > 0 { setCaret(characterRange(at: caret - 1).location) }
    }

    func moveCaretRight() {
        if caret < text.count { setCaret(NSMaxRange(characterRange(at: caret))) }
    }

    func moveCaretLine(_ direction: Int) {
        guard typing else { return }
        layoutIfNeeded()
        let box = carets[caret]
        moveCaret(to: CGPoint(x: box.minX, y: box.midY + CGFloat(direction) * box.height * 1.15))
        follows = true
    }

    private func moveCaret(to page: CGPoint) {
        layoutIfNeeded()
        guard let nearest = carets.indices.min(by: { cost(carets[$0], page) < cost(carets[$1], page) }) else { return }
        caret = nearest < text.count ? characterRange(at: nearest).location : nearest
    }

    private func cost(_ box: CGRect, _ p: CGPoint) -> CGFloat {
        let dy = max(0, abs(box.midY - p.y) - box.height / 2)
        return dy * 1000 + abs(box.minX - p.x)
    }

    func click(at view: Vec2) {
        if style.clickRipple { ripples.append(Ripple(at: view, start: now, strength: 1)) }
        ripples = ripples.suffix(4)
        let page = view - pageOffset
        if typing { moveCaret(to: CGPoint(x: CGFloat(page.x), y: CGFloat(page.y))) }
    }

    func scrollBy(_ delta: Float) {
        follows = false
        scrollTarget = min(max(0, scrollTarget + delta), maxScroll)
        if !style.smoothScroll { scroll = scrollTarget }
    }

    private var maxScroll: Float { max(0, contentHeight + topInset + bottomInset - Float(viewSize.height)) }

    // MARK: Frame

    func step(_ dt: Double) {
        guard viewSize.width > 1 else { return }
        now += dt
        layoutIfNeeded()
        if needsThresholds { computeThresholds() }
        if !typing { stream(dt) }
        let t = Float(dt)
        stepMotion(t)
        stepScroll(t)
        stepCursor(t)
        stepParticles(t)
        ghosts.removeAll { now - $0.died > max(0.12, style.duration * 0.7) }
        ripples.removeAll { now - $0.start > 2.5 }
    }

    func seed(_ id: Int) -> Float {
        var x = UInt32(truncatingIfNeeded: id) &* 2_654_435_761
        x ^= x >> 15; x = x &* 2_246_822_519; x ^= x >> 13
        return Float(x & 0xFFFF) / 65535
    }

    func id(of char: Int) -> Int { ids[char] }

    /// Seconds since a character appeared, or nil if it hasn't.
    func age(of char: Int) -> Double? {
        guard char < ids.count, let birth = born[ids[char]], birth <= now else { return nil }
        return now - birth
    }

    /// Where a glyph is drawn right now (page points), and whether it has come to rest.
    func position(of g: LaidGlyph) -> (Vec2, resting: Bool) {
        guard let m = motion[ids[g.char]] else { return (g.pos, true) }
        return (m.pos + g.pos - g.home, simd_distance(m.pos, g.home) < 0.05)
    }

    private func stream(_ dt: Double) {
        if visible >= text.count {
            if finishedAt == nil { finishedAt = now }
            if loops, now - finishedAt! > style.duration + 2.8 { replay(); layout(); computeThresholds() }
            return
        }
        frontier += style.speed * dt
        while visible < text.count, thresholds[visible] <= frontier {
            born[ids[visible]] = now - (frontier - thresholds[visible]) / style.speed
            if text[visible] != 0x20, text[visible] != 0x0A { emitForGlyph(visible) }
            visible += 1
        }
        caret = visible
    }

    /// When (in characters of stream progress) each character may appear. Words and lines
    /// appear as a unit, with a slight stagger along a line so it still reads left to right.
    private func computeThresholds() {
        needsThresholds = false
        thresholds = text.indices.map { i in
            switch style.unit {
            case .letter: Double(i)
            case .word: Double(wordStart[i])
            case .line: Double(lineStart[i]) + Double(i - lineStart[i]) * 0.25
            }
        }
    }

    private func stepMotion(_ dt: Float) {
        for g in glyphs where g.pos == g.home {
            let id = ids[g.char]
            guard born[id] != nil else { continue }
            guard style.smoothReflow, var m = motion[id] else {
                motion[id] = Motion(pos: g.home, vel: .zero)
                continue
            }
            if m.pos == g.home { continue }
            // Each word has its own stiffness: a reflow ripples, but words stay readable.
            let omega: Float = 17 + seed(ids[wordStart[g.char]]) * 7
            springStep(&m.pos.x, &m.vel.x, to: g.pos.x, omega: omega, dt: dt)
            springStep(&m.pos.y, &m.vel.y, to: g.pos.y, omega: omega, dt: dt)
            if simd_distance(m.pos, g.pos) < 0.03, simd_length(m.vel) < 1 { m = Motion(pos: g.pos, vel: .zero) }
            motion[id] = m
        }
    }

    private func stepScroll(_ dt: Float) {
        if follows, carets.indices.contains(caret) {
            let bottom = Float(carets[caret].maxY) + topInset + bottomInset
            scrollTarget = max(0, bottom - Float(viewSize.height))
            if typing {
                let top = Float(carets[caret].minY)
                scrollTarget = min(scrollTarget, max(0, top))
            }
        }
        if style.smoothScroll {
            springStep(&scroll, &scrollVelocity, to: scrollTarget, omega: follows ? 9 : 22, dt: dt)
            if abs(scroll - scrollTarget) < 0.1, abs(scrollVelocity) < 1 { scroll = scrollTarget; scrollVelocity = 0 }
        } else {
            scroll = scrollTarget
            scrollVelocity = 0
        }
    }

    // MARK: Fills

    /// How far a fill is from its place, so it travels with its first letter during a reflow.
    func drift(of fill: LaidFill) -> Vec2 {
        guard let at = motion[ids[fill.first]]?.pos, let home = fill.anchor else { return .zero }
        return fill.isBlock ? Vec2(0, at.y - home.y) : at - home
    }

    /// Height to draw a code block at (it grows with the text), or nil while it is hidden.
    func height(of fill: LaidFill, dt: Float) -> Float? {
        guard let firstAge = age(of: fill.first) else { return nil }
        guard fill.isBlock else { return Float(fill.rect.height) * (firstAge >= 0 ? 1 : 0) }
        let pad = Float(fill.rect.maxY) - Float(carets[fill.last].maxY)
        let reached = carets[min(max(visible - 1, fill.first), fill.last)]
        let target = Float(reached.maxY) + pad - Float(fill.rect.minY)
        let key = ids[fill.first]
        var m = fillHeights[key] ?? Motion(pos: Vec2(target, 0), vel: .zero)
        springStep(&m.pos.x, &m.vel.x, to: target, omega: 24, dt: dt)
        fillHeights[key] = m
        return m.pos.x
    }

    // MARK: Cursor

    /// Tracked even when no cursor is drawn, because particles fly off its path.
    private var cursorTarget: CGRect? {
        guard carets.indices.contains(caret) else { return nil }
        let box = carets[caret]
        let em = style.fontSize
        switch style.cursor {
        case .none, .beam: return CGRect(x: box.minX - 1, y: box.minY + 1, width: 2.5, height: box.height - 2)
        case .block: return CGRect(x: box.minX, y: box.minY + 1, width: em * 0.6, height: box.height - 2)
        case .underline: return CGRect(x: box.minX, y: box.maxY - 3, width: em * 0.6, height: 3)
        }
    }

    var showsCursor: Bool {
        guard style.cursor != .none, cursorTarget != nil else { return false }
        guard typing || visible >= text.count else { return true }
        return typing || fmod(now, 1.0) < 0.6 || !cursorAtRest
    }

    private var cursorAtRest: Bool { cursorVelocity.allSatisfy { simd_length($0) < 4 } }

    /// The caret's character in typing mode, drawn in reverse under a block cursor.
    var invertedChar: Int? {
        typing && style.cursor == .block && cursorAtRest && caret < text.count ? caret : nil
    }

    private func stepCursor(_ dt: Float) {
        guard let target = cursorTarget else { cursorPlaced = false; return }
        let x0 = Float(target.minX), x1 = Float(target.maxX), y0 = Float(target.minY), y1 = Float(target.maxY)
        let goals = [Vec2(x0, y0), Vec2(x1, y0), Vec2(x0, y1), Vec2(x1, y1)]
        if !cursorPlaced || style.trail <= 0 {
            let jumped = cursorPlaced && target != lastCursorTarget
            let from = (cursorCorners[0] + cursorCorners[3]) / 2
            cursorCorners = goals
            cursorVelocity = Array(repeating: .zero, count: 4)
            if jumped { emitForCursor(from: from, to: (goals[0] + goals[3]) / 2) }
            cursorPlaced = true
            lastCursorTarget = target
            return
        }
        let middle = (goals[0] + goals[3]) / 2
        let was = cursorCorners.reduce(.zero, +) / 4
        let travel = middle - was
        let distance = simd_length(travel)
        // Neovide's trick: corners facing the direction of travel lead, the rest drag behind.
        // Short hops barely smear, or the cursor would trail behind steady typing.
        let reach = min(1, distance / Float(style.fontSize * 9))
        for i in 0 ..< 4 {
            let outward = simd_normalize(goals[i] - middle)
            let lead = distance > 0.5 ? (simd_dot(outward, travel / distance) + 1) / 2 : 1
            let settle = 0.035 + Float(style.trail) * 0.5 * (1 - lead) * reach
            let omega = 4 / settle
            springStep(&cursorCorners[i].x, &cursorVelocity[i].x, to: goals[i].x, omega: omega, dt: dt)
            springStep(&cursorCorners[i].y, &cursorVelocity[i].y, to: goals[i].y, omega: omega, dt: dt)
        }
        if target != lastCursorTarget {
            let from = Vec2(Float(lastCursorTarget.midX), Float(lastCursorTarget.midY))
            emitForCursor(from: from, to: middle)
            lastCursorTarget = target
        }
    }

    // MARK: Particles

    private func random(_ range: ClosedRange<Float>) -> Float { .random(in: range, using: &rng) }

    private func emit(_ kind: ParticleKind, at pos: Vec2, vel: Vec2, span: Float, size: Float, color: RGBA) {
        guard particles.count < 1500 else { return }
        particles.append(Particle(pos: pos, vel: vel, life: span, span: span, size: size, color: color,
                                  kind: kind, phase: random(0 ... 6.28)))
    }

    /// Cursor-driven kinds, laid along the path the cursor just took.
    private func emitForCursor(from: Vec2, to: Vec2) {
        let theme = style.theme.theme
        let amount = Float(style.particleAmount)
        let path = to - from
        let length = simd_length(path)
        switch style.particles {
        case .railgun:
            particleDebt += length * 0.30 * amount
            let count = min(160, Int(particleDebt))
            particleDebt -= Float(Int(particleDebt))
            guard count > 0, length > 0 else { return }
            let along = path / length, side = Vec2(-along.y, along.x)
            for i in 0 ..< count {
                let f = (Float(i) + random(0 ... 1)) / Float(count)
                // The spiral: sideways speed follows distance travelled, so arms line up.
                let turn = sin((from.x + path.x * f + from.y) * 0.11)
                emit(.railgun, at: from + path * f, vel: side * turn * 38 + along * random(-8 ... 8),
                     span: random(0.45 ... 0.95), size: random(1.6 ... 3),
                     color: mix(theme.accent, theme.accent2, turn * 0.5 + 0.5))
            }
        case .sonic:
            // One ring per real jump (a new line or a click), not per character.
            guard length > Float(style.fontSize) * 5 else { return }
            emit(.sonic, at: to, vel: .zero, span: 0.55, size: 60 + 110 * amount, color: theme.accent)
        case .bubbles:
            particleDebt += amount * 1.1
            while particleDebt >= 1 {
                particleDebt -= 1
                emit(.bubbles, at: to + Vec2(random(-6 ... 6), 0), vel: Vec2(random(-12 ... 12), random(-46 ... -18)),
                     span: random(0.9 ... 1.8), size: random(3 ... 9), color: mix(theme.accent, theme.accent2, random(0 ... 1)))
            }
        case .none, .pixie, .sparks: break
        }
    }

    /// Text-driven kinds, thrown off each new letter.
    private func emitForGlyph(_ char: Int) {
        guard style.particles == .pixie || style.particles == .sparks, carets.indices.contains(char) else { return }
        let theme = style.theme.theme
        let box = carets[char]
        let base = Vec2(Float(box.minX) + Float(style.fontSize) * 0.3, Float(box.midY))
        particleDebt += Float(style.particleAmount) * (style.particles == .sparks ? 2.2 : 3)
        while particleDebt >= 1 {
            particleDebt -= 1
            let tint = mix(theme.accent, theme.accent2, random(0 ... 1))
            if style.particles == .sparks {
                let angle = random(-2.9 ... -0.25), speed = random(40 ... 210)
                emit(.sparks, at: base + Vec2(0, 3), vel: Vec2(cos(angle), sin(angle)) * speed,
                     span: random(0.35 ... 0.9), size: random(1 ... 2.2), color: tint)
            } else {
                emit(.pixie, at: base + Vec2(random(-14 ... 14), random(-12 ... 12)),
                     vel: Vec2(random(-14 ... 14), random(-18 ... 10)),
                     span: random(0.6 ... 1.7), size: random(1 ... 2.6), color: tint)
            }
        }
    }

    private func stepParticles(_ dt: Float) {
        for i in particles.indices {
            particles[i].life -= dt
            switch particles[i].kind {
            case .sparks: particles[i].vel.y += 420 * dt; particles[i].vel *= exp(-1.2 * dt)
            case .railgun: particles[i].vel *= exp(-1.8 * dt)
            case .pixie: particles[i].vel += Vec2(sin(Float(now) * 3 + particles[i].phase), 0) * 22 * dt
            case .bubbles: particles[i].vel.x += sin(Float(now) * 4 + particles[i].phase) * 40 * dt
            case .sonic, .none: break
            }
            particles[i].pos += particles[i].vel * dt
        }
        particles.removeAll { $0.life <= 0 }
    }

    // MARK: Layout

    /// Edits can arrive several per frame, and in a hidden pane without any frames, so
    /// anything that reads the layout outside `step` calls this first.
    private func layoutIfNeeded() {
        if needsLayout { layout() }
    }

    private func layout() {
        needsLayout = false
        needsThresholds = true
        glyphs = []; fills = []
        carets = Array(repeating: .zero, count: text.count + 1)
        lineStart = Array(repeating: 0, count: text.count)
        wordStart = []
        for i in text.indices {
            let begins = i == 0 || text[i - 1] == 0x20 || text[i - 1] == 0x0A
            wordStart.append(begins ? i : wordStart[i - 1])
        }
        let body = lineHeight(1)
        carets[0] = CGRect(x: 0, y: 0, width: 0, height: body)

        let storage = NSTextContentStorage()
        let manager = NSTextLayoutManager()
        let container = NSTextContainer(size: CGSize(width: columnWidth, height: 0))
        container.lineFragmentPadding = 0
        manager.textContainer = container
        storage.addTextLayoutManager(manager)
        storage.textStorage?.setAttributedString(attributed())
        manager.ensureLayout(for: manager.documentRange)

        var bottom: CGFloat = body
        manager.enumerateTextLayoutFragments(from: nil, options: [.ensuresLayout]) { fragment in
            let base = storage.offset(from: storage.documentRange.location, to: fragment.rangeInElement.location)
            let frame = fragment.layoutFragmentFrame
            for line in fragment.textLineFragments where line.characterRange.length > 0 {
                self.place(line, base: base, frame: frame)
                bottom = max(bottom, frame.minY + line.typographicBounds.maxY)
            }
            return true
        }
        // The caret after the last character, on a fresh line if the text ends with one.
        if let last = text.last, last == 0x0A {
            carets[text.count] = CGRect(x: 0, y: bottom + paragraphGap, width: 0, height: body)
            bottom += paragraphGap + body
        }
        contentHeight = Float(bottom)
        addCodeBlocks()
    }

    private func place(_ line: NSTextLineFragment, base: Int, frame: CGRect) {
        // `NSTextLineFragment` doesn't hand out glyphs, so shape its range again with Core
        // Text. Same fonts and attributes, same glyphs.
        let source = line.attributedString.attributedSubstring(from: line.characterRange)
        let ct = CTLineCreateWithAttributedString(source)
        let box = line.typographicBounds
        let start = base + line.characterRange.location
        let left = frame.minX + box.minX + line.glyphOrigin.x
        let top = frame.minY + box.minY
        let baseline = top + line.glyphOrigin.y

        for i in 0 ..< line.characterRange.length where start + i < text.count {
            let x = CTLineGetOffsetForStringIndex(ct, i, nil)
            carets[start + i] = CGRect(x: left + x, y: top, width: 0, height: box.height)
            lineStart[start + i] = start
        }
        let end = start + line.characterRange.length
        if end == text.count {
            let width = CTLineGetTypographicBounds(ct, nil, nil, nil)
            carets[end] = CGRect(x: left + width, y: top, width: 0, height: box.height)
        }

        for run in CTLineGetGlyphRuns(ct) as! [CTRun] {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            let attributes = CTRunGetAttributes(run) as! [NSAttributedString.Key: Any]
            let font = attributes[.font] as! CTFont
            var ids = [CGGlyph](repeating: 0, count: count)
            var points = [CGPoint](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetGlyphs(run, CFRange(), &ids)
            CTRunGetPositions(run, CFRange(), &points)
            CTRunGetStringIndices(run, CFRange(), &indices)
            for i in 0 ..< count {
                let char = start + indices[i]
                guard char < text.count, text[char] != 0x20, text[char] != 0x0A else { continue }
                let pos = Vec2(Float(left + points[i].x), Float(baseline + points[i].y))
                let home = glyphs.last.flatMap { $0.char == char ? $0.home : nil } ?? pos
                glyphs.append(LaidGlyph(font: font, glyph: ids[i], char: char, pos: pos, home: home, color: color(roles[char])))
            }
            // Code that wraps ends its line with a space the pill shouldn't cover.
            let inked = count - indices.reversed().prefix { text[start + $0] == 0x20 }.count
            if attributes[.labPill] != nil, inked > 0 {
                let last = start + indices[inked - 1], first = start + indices[0]
                let kern = attributes[.kern] as? CGFloat ?? 0
                let width = CTRunGetTypographicBounds(run, CFRange(location: 0, length: inked), nil, nil, nil) - kern
                let ink = CTFontGetCapHeight(font), drop = CTFontGetDescent(font)
                fills.append(LaidFill(
                    rect: CGRect(x: left + points[0].x - 3.5, y: baseline - ink - 4.5, width: width + 7, height: ink + drop + 6.5),
                    first: first, last: last, isBlock: false, anchor: glyphs.last { $0.char == first }?.pos))
            }
        }
    }

    private func addCodeBlocks() {
        var i = 0
        while i < text.count {
            guard roles[i].isCodeBlock else { i += 1; continue }
            var end = i
            while end + 1 < text.count, roles[end + 1].isCodeBlock { end += 1 }
            let top = carets[i].minY - 12, bottom = carets[end].maxY + 12
            fills.append(LaidFill(rect: CGRect(x: 0, y: top, width: columnWidth, height: bottom - top),
                                  first: i, last: end, isBlock: true, anchor: glyphs.first { $0.char == i }?.pos))
            i = end + 1
        }
    }

    // MARK: Attributes

    private var paragraphGap: CGFloat { (style.fontSize * 0.75).rounded() }
    private func lineHeight(_ scale: CGFloat) -> CGFloat { ceil(style.fontSize * scale * 1.55) }

    private func color(_ role: Role) -> RGBA {
        let t = style.theme.theme
        return switch role {
        case .body, .italic, .code: t.text
        case .bold, .h1, .h2: t.strong
        case .bullet, .codeComment: t.muted
        case .inlineCode, .codeFunction: t.function
        case .codeKeyword: t.keyword
        case .codeString: t.string
        case .codeNumber: t.number
        }
    }

    private func font(_ role: Role) -> NSFont {
        let size = style.fontSize
        switch role {
        case .h1: return prose(size * 1.6, .bold)
        case .h2: return prose(size * 1.2, .semibold)
        case .bold: return prose(size, .semibold)
        case .italic: return NSFontManager.shared.convert(prose(size, .regular), toHaveTrait: .italicFontMask)
        case .inlineCode: return mono(size * 0.88, .regular)
        case .codeKeyword: return mono(size * 0.86, .medium)
        case .code, .codeString, .codeNumber, .codeFunction, .codeComment: return mono(size * 0.86, .regular)
        case .body, .bullet: return prose(size, .regular)
        }
    }

    private func prose(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        let system = NSFont.systemFont(ofSize: size, weight: weight)
        func designed(_ design: NSFontDescriptor.SystemDesign) -> NSFont {
            system.fontDescriptor.withDesign(design).flatMap { NSFont(descriptor: $0, size: size) } ?? system
        }
        switch style.font {
        case .system: return system
        case .rounded: return designed(.rounded)
        case .serif: return designed(.serif)
        case .mono: return mono(size, weight == .regular ? .regular : .bold)
        case .avenir:
            let name = weight == .regular ? "Avenir-Book" : weight == .bold ? "Avenir-Black" : "Avenir-Heavy"
            return NSFont(name: name, size: size) ?? system
        }
    }

    private func mono(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        let name = weight == .regular ? "JetBrainsMono-Regular" : weight == .medium ? "JetBrainsMono-Medium" : "JetBrainsMono-Bold"
        return NSFont(name: name, size: size) ?? .monospacedSystemFont(ofSize: size, weight: weight)
    }

    private func attributed() -> NSAttributedString {
        let string = String(decoding: text, as: UTF16.self) as NSString
        let out = NSMutableAttributedString(string: string as String)
        var i = 0
        while i < roles.count {
            var end = i + 1
            while end < roles.count, roles[end] == roles[i] { end += 1 }
            var attributes: [NSAttributedString.Key: Any] = [.font: font(roles[i])]
            if roles[i] == .inlineCode { attributes[.labPill] = true }
            out.addAttributes(attributes, range: NSRange(location: i, length: end - i))
            // Room for the pill's rounded ends beside its neighbours.
            if roles[i] == .inlineCode {
                for edge in [i - 1, end - 1] where edge >= 0 {
                    out.addAttribute(.kern, value: 3.0 as CGFloat, range: NSRange(location: edge, length: 1))
                }
            }
            i = end
        }
        var at = 0
        while at < string.length {
            let range = string.paragraphRange(for: NSRange(location: at, length: 0))
            let role = roles[range.location]
            let p = NSMutableParagraphStyle()
            let scale: CGFloat = role == .h1 ? 1.35 : role == .h2 ? 1.1 : role.isCodeBlock ? 0.92 : 1
            p.minimumLineHeight = lineHeight(scale)
            p.maximumLineHeight = p.minimumLineHeight
            p.paragraphSpacing = role == .h1 || role == .h2 ? paragraphGap * 0.6 : paragraphGap
            if role == .h2 { p.paragraphSpacingBefore = paragraphGap * 0.9 }
            if role == .bullet {
                p.headIndent = (string.substring(with: NSRange(location: range.location, length: 3)) as NSString)
                    .size(withAttributes: [.font: font(.bullet)]).width
                p.paragraphSpacing = paragraphGap * 0.45
            }
            if role.isCodeBlock {
                p.firstLineHeadIndent = 16
                p.headIndent = 16
                p.tailIndent = -12
                let opens = range.location == 0 || !roles[range.location - 1].isCodeBlock
                let closes = NSMaxRange(range) >= roles.count || !roles[NSMaxRange(range)].isCodeBlock
                p.paragraphSpacingBefore = opens ? 12 : 0
                p.paragraphSpacing = closes ? 12 + paragraphGap : 0
            }
            out.addAttribute(.paragraphStyle, value: p, range: range)
            at = NSMaxRange(range)
        }
        return out
    }
}

func mix(_ a: RGBA, _ b: RGBA, _ t: Float) -> RGBA { a + (b - a) * min(max(t, 0), 1) }
