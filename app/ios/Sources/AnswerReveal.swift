import Observation
import SwiftUI

extension EnvironmentValues {
    /// Writes out what comes in, in an answer still being written.
    @Entry var answerReveal: AnswerReveal?
}

/// Shows a growing answer in the order it is read: text is uncovered line by line, and whatever
/// else there is (a list's marker, a table) shows once the text above it is there.
///
/// It uncovers ink, not letters: UIKit lays out each update once, and each frame only moves a mask.
@MainActor
final class AnswerReveal {
    /// A text, or the marker of something that shows as a whole.
    @MainActor private final class Piece {
        let id: String
        weak var view: UIView?
        /// Shows it, if it isn't a text.
        let show: (() -> Void)?
        let mask = InkMask()
        /// How many of its characters showed when its text last changed. Nil once measured.
        var shown: Int?
        var lines: [CGRect] = []
        var width: CGFloat = 0
        /// For how long it has waited to be laid out, or for more text.
        var waited: TimeInterval = 0

        init(id: String, view: UIView, show: (() -> Void)? = nil) {
            (self.id, self.view, self.show) = (id, view, show)
        }

        var text: UITextView? { view as? UITextView }
        var needsMeasuring: Bool { text.map { shown != nil || width != $0.bounds.width } ?? false }

        /// A marker has no lines, and takes no time.
        var extent: CGFloat { max(1, lines.reduce(0) { $0 + $1.width }) }

        /// The line `progress` is in, and how far along it. Past the end it runs on from the last one.
        func edge(at progress: CGFloat) -> (line: CGRect, x: CGFloat)? {
            var left = progress
            for line in lines.dropLast() {
                if left < line.width { return (line, line.minX + left) }
                left -= line.width
            }
            return lines.last.map { ($0, $0.minX + left) }
        }
    }

    /// How far below what shows something may be and still wait to be seen coming in. What is
    /// further down is simply there when the reader gets to it.
    private static let reach: CGFloat = 200
    /// Text that stops coming for this long loses the soft edge on its last word.
    private static let pause: TimeInterval = 0.3
    /// What isn't laid out by then may never be, and holds up what comes after it.
    private static let layoutLimit: TimeInterval = 0.5

    /// What is left after nothing could be shown for this long is below what the reader looks at.
    private static let idleLimit: TimeInterval = 10
    /// Nothing is held back from VoiceOver, which can read what is out of sight.
    static var isOff: Bool { UIAccessibility.isReduceMotionEnabled || UIAccessibility.isVoiceOverRunning }

    /// Off for what was there before the reader came: history isn't written out again.
    var isLive = false
    private var queue = RevealQueue()
    private var pieces: [String: Piece] = [:]
    /// Not in `queue` yet: until they are laid out, nothing says which comes first.
    private var arrived: [Piece] = []
    private var link: CADisplayLink?
    private var previousTime: CFTimeInterval = 0
    private var idle: TimeInterval = 0
    private var count = 0
    private var isFinished = false

    var isActive: Bool { !queue.isEmpty || !arrived.isEmpty }

    /// Call before `view` gets `text`, to cover what is new in it.
    func willChange(_ view: UITextView, to text: String) {
        guard isLive, !Self.isOff, view.selectedRange.length == 0,
              !text.unicodeScalars.contains(where: \.isRightToLeft) else { return finish(view) }
        let length = text.utf16.count
        let piece = piece(of: view)
        // By number, as `**bold` loses its stars once the word is complete.
        let shown = min(length, piece.map { $0.shown ?? shownLength(of: $0, in: view) } ?? view.attributedText.length)
        if let piece {
            piece.shown = shown
            piece.waited = 0
            queue.setPaused(false, itemID: piece.id)
        } else if shown < length {
            let piece = Piece(id: nextID(), view: view)
            piece.shown = shown
            // Or a frame of all the new text shows before the first tick.
            let caret = view.caretRect(for: view.endOfDocument)
            piece.mask.cover(view, line: caret, x: shown == 0 ? nil : caret.minX)
            add(piece)
        }
    }

    /// Call `show` when the text above `marker` is there.
    func wait(for marker: UIView, show: @escaping () -> Void) { add(Piece(id: nextID(), view: marker, show: show)) }

    /// No more is coming: run on to the end.
    func finishText() {
        isFinished = true
        for entry in queue.entries { queue.close(itemID: entry.itemID) }
    }

    /// The view is gone, or is to show all it has.
    func finish(_ view: UIView) {
        if let piece = piece(of: view) { finish(piece) }
    }

    /// Show everything now.
    func stop() {
        for piece in Array(pieces.values) { finish(piece) }
        link?.invalidate()
        link = nil
        idle = 0
    }

    private func nextID() -> String {
        count += 1
        return String(count)
    }

    private func piece(of view: UIView) -> Piece? { pieces.values.first { $0.view === view } }

    private func add(_ piece: Piece) {
        pieces[piece.id] = piece
        arrived.append(piece)
        guard link == nil else { return }
        previousTime = CACurrentMediaTime()
        // A display link keeps its target, and this one must not outlive the answer.
        let link = CADisplayLink(target: DisplayTarget(self) { $0.tick($1) }, selector: #selector(DisplayTarget.tick))
        link.preferredFrameRateRange = .smooth
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func finish(_ piece: Piece) {
        pieces[piece.id] = nil
        queue.remove(itemID: piece.id)
        arrived.removeAll { $0 === piece }
        piece.view.map(piece.mask.uncover)
        piece.show?()
    }

    private func tick(_ link: CADisplayLink) {
        let dt = link.targetTimestamp - previousTime
        previousTime = link.targetTimestamp
        let progressed = step(by: dt)
        idle = progressed ? 0 : idle + dt
        if !isActive || idle > Self.idleLimit {
            stop()
        } else {
            link.preferredFrameRateRange = progressed ? .smooth : CAFrameRateRange(minimum: 8, maximum: 30, preferred: 15)
        }
    }

    /// Whether there was anything to do.
    private func step(by dt: TimeInterval) -> Bool {
        var spans: [String: (top: CGFloat, bottom: CGFloat)] = [:]
        for piece in Array(pieces.values) {
            guard let view = piece.view else { finish(piece); continue }
            guard let window = view.window, piece.text == nil || view.bounds.width > 0 else {
                piece.waited += dt
                if piece.waited > Self.layoutLimit || !isArriving(piece) { finish(piece) }
                continue
            }
            let frame = view.convert(view.bounds, to: window)
            let fold = Self.fold(of: view, in: window)
            guard frame.maxY >= 0, frame.minY < fold + Self.reach else { finish(piece); continue }
            guard !Self.isOff, piece.text?.selectedRange.length ?? 0 == 0 else { finish(piece); continue }
            spans[piece.id] = (frame.minY, fold)
        }

        // SwiftUI gives a text its new width after its new content, maybe a frame later.
        for piece in Array(pieces.values) where !isArriving(piece) && piece.needsMeasuring {
            guard measure(piece) else { finish(piece); continue }
            queue.updateExtent(for: piece.id, targetExtent: piece.extent)
            queue.advance(itemID: piece.id, to: shownExtent(of: piece))
            // Its lines moved, also if it can't go on for now.
            draw(piece, at: progress(of: piece))
        }
        // In reading order, whatever order SwiftUI made them in.
        let isLaidOut = arrived.allSatisfy { spans[$0.id] != nil }
        for piece in isLaidOut ? arrived.sorted(by: { Self.isBefore($0.view, $1.view) }) : [] {
            guard piece.text == nil || measure(piece) else { finish(piece); continue }
            piece.waited = 0
            // What is above it is complete.
            for entry in queue.entries { queue.close(itemID: entry.itemID) }
            queue.enqueue(
                itemID: piece.id, style: .inkSweep, targetExtent: piece.extent,
                featherMargin: piece.text == nil ? 0 : InkMask.feather, isOpen: piece.text != nil && !isFinished,
                progress: shownExtent(of: piece))
        }
        if isLaidOut { arrived = [] }
        // Text above what is being written out has changed (folded code was opened, say). Don't
        // let it wait for what is below it.
        if let head = queue.entries.first.flatMap({ spans[$0.itemID] }) {
            for piece in Array(pieces.values) where !isArriving(piece) {
                if let top = spans[piece.id]?.top, top < head.top - 8 { finish(piece) }
            }
        }

        let updates = queue.step(
            dt: dt,
            isVisible: { id in spans[id].map { $0.top < $0.bottom } ?? true },
            maxProgress: { [pieces] entry in
                guard let piece = pieces[entry.itemID], let (top, fold) = spans[entry.itemID],
                      let last = piece.lines.last, top + last.minY >= fold else { return nil }
                return piece.lines.prefix { top + $0.minY < fold }.reduce(0) { $0 + $1.width }
            })
        for update in updates {
            guard let piece = pieces[update.itemID] else { continue }
            if let frontier = update.frontier {
                piece.waited = 0
                draw(piece, at: frontier)
            } else {
                finish(piece)
            }
        }
        if let head = queue.entries.first, head.isWaitingForText, let piece = pieces[head.itemID] {
            piece.waited += dt
            if head.isPaused {
                finish(piece)
            } else if piece.waited > Self.pause {
                queue.setPaused(true, itemID: head.itemID)
            }
            return true
        }
        return !updates.isEmpty
    }

    private func isArriving(_ piece: Piece) -> Bool { arrived.contains { $0 === piece } }

    /// Finds the lines of `piece`. False if it has none.
    private func measure(_ piece: Piece) -> Bool {
        guard let view = piece.text,
              let whole = view.textRange(from: view.beginningOfDocument, to: view.endOfDocument) else { return false }
        piece.width = view.bounds.width
        // UIKit can report the two selection handles before the lines between them.
        piece.lines = view.selectionRects(for: whole).map(\.rect).filter { !$0.isEmpty }.sorted {
            $0.minY == $1.minY ? $0.minX < $1.minX : $0.minY < $1.minY
        }
        return !piece.lines.isEmpty
    }

    /// How much of the lines of `piece` showed when its text changed, if it did.
    private func shownExtent(of piece: Piece) -> CGFloat {
        guard let view = piece.text, let shown = piece.shown else { return 0 }
        piece.shown = nil
        guard let place = view.position(from: view.beginningOfDocument, offset: shown) else { return 0 }
        let caret = view.caretRect(for: place)
        var extent: CGFloat = 0
        for line in piece.lines {
            if line.maxY > caret.midY {
                if line.minY < caret.midY { extent += min(line.width, max(0, caret.minX - line.minX)) }
                break
            }
            extent += line.width
        }
        return extent
    }

    private func draw(_ piece: Piece, at progress: CGFloat) {
        guard let view = piece.text, let (line, x) = piece.edge(at: progress) else { return }
        piece.mask.cover(view, line: line, x: progress > 0 ? x : nil)
    }

    private func progress(of piece: Piece) -> CGFloat {
        queue.entries.first { $0.itemID == piece.id }?.progress ?? 0
    }

    private func shownLength(of piece: Piece, in view: UITextView) -> Int {
        let progress = progress(of: piece)
        guard progress > 0, let (line, x) = piece.edge(at: progress),
              let place = view.closestPosition(to: CGPoint(x: x, y: line.midY)) else { return 0 }
        return view.offset(from: view.beginningOfDocument, to: place)
    }

    /// Where the part of the window that the page shows `view` in ends.
    private static func fold(of view: UIView, in window: UIWindow) -> CGFloat {
        guard let page = view.page else { return window.bounds.maxY }
        return page.convert(page.bounds, to: window).maxY - page.adjustedContentInset.bottom
    }

    private static func isBefore(_ a: UIView?, _ b: UIView?) -> Bool {
        guard let a = a.map({ $0.convert($0.bounds.origin, to: nil) }),
              let b = b.map({ $0.convert($0.bounds.origin, to: nil) }) else { return false }
        // A list's marker sits a little lower than the line it belongs to.
        return abs(a.y - b.y) < 8 ? a.x < b.x : a.y < b.y
    }
}

private extension Unicode.Scalar {
    /// Hebrew, Arabic and their relatives, which a mask that moves to the right can't write out.
    var isRightToLeft: Bool {
        switch value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFE, 0x10800...0x10FFF, 0x1E800...0x1EFFF: true
        default: false
        }
    }
}

/// Covers a text from a point in one of its lines on, with a soft edge.
@MainActor
private final class InkMask {
    static let feather: CGFloat = 16

    private let mask = CALayer()
    private let above = CALayer()
    private let edge = CAGradientLayer()

    init() {
        above.backgroundColor = UIColor.black.cgColor
        edge.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        edge.startPoint = CGPoint(x: 0, y: 0.5)
        edge.endPoint = CGPoint(x: 1, y: 0.5)
        mask.addSublayer(above)
        mask.addSublayer(edge)
    }

    /// With no `x`, nothing shows.
    func cover(_ view: UIView, line: CGRect, x: CGFloat?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.frame = view.bounds
        above.isHidden = x == nil
        edge.isHidden = x == nil
        if let x {
            above.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: line.minY)
            edge.frame = CGRect(x: 0, y: line.minY, width: x + Self.feather, height: line.height)
            edge.locations = [0, NSNumber(value: Double(x / (x + Self.feather))), 1]
        }
        if view.layer.mask !== mask { view.layer.mask = mask }
        CATransaction.commit()
    }

    func uncover(_ view: UIView) {
        if view.layer.mask === mask { view.layer.mask = nil }
    }
}

extension View {
    /// Shows only once the text above it does, in an answer being written out.
    func revealsInTurn() -> some View { modifier(RevealsInTurn()) }
}

private struct RevealsInTurn: ViewModifier {
    @Observable @MainActor final class Turn {
        var hasCome = false
        /// Decided as it first shows.
        @ObservationIgnored private var waits: Bool?

        func waits(for reveal: AnswerReveal?) -> Bool {
            let waits = waits ?? (reveal?.isLive == true && !AnswerReveal.isOff)
            self.waits = waits
            return waits
        }
    }

    @Environment(\.answerReveal) private var reveal
    @State private var turn = Turn()

    func body(content: Content) -> some View {
        let waits = turn.waits(for: reveal)
        content
            .opacity(waits && !turn.hasCome ? 0 : 1)
            .background {
                if waits, !turn.hasCome, let reveal {
                    Marker(reveal: reveal) { withAnimation(.easeOut(duration: 0.2)) { turn.hasCome = true } }
                }
            }
    }

    private struct Marker: UIViewRepresentable {
        let reveal: AnswerReveal
        let show: () -> Void

        func makeUIView(context: Context) -> UIView {
            let view = UIView()
            view.isUserInteractionEnabled = false
            reveal.wait(for: view, show: show)
            return view
        }

        func updateUIView(_ view: UIView, context: Context) {}
    }
}
