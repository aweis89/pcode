import AppKit
import SwiftUI

/// What the agent is doing on a live page, in words and in how it is drawn.
struct LiveAgentAction: Equatable {
    /// The agent's tool, and one safe detail of the call: a site or a named key, never what it typed.
    let name: String
    let detail: String

    init?(_ value: Any?) {
        guard let value = value as? [String: Any], let name = value["name"] as? String, !name.isEmpty else { return nil }
        self.name = name
        detail = value["detail"] as? String ?? ""
    }

    var caption: String {
        switch name {
        case "click": "Clicking"
        case "type_text": "Typing"
        case "press_key": detail.isEmpty ? "Pressing a key" : "Pressing \(detail)"
        case "select_option": "Choosing"
        case "hover": "Pointing"
        case "scroll": "Scrolling"
        case "navigate": detail.isEmpty ? "Opening a page" : "Opening \(detail)"
        case "go_back": "Going back"
        case "go_forward": "Going forward"
        case "snapshot", "get_text": "Reading the page"
        case "screenshot": "Looking at the page"
        case "execute_js": "Running a script on the page"
        case "wait_for": "Waiting for the page"
        case "upload_file": "Adding a file"
        case "save_file": "Saving a file"
        default: "Working"
        }
    }

    /// The cursor's tag carries the caption, rather than the foot of the page.
    var isAtCursor: Bool { ["click", "type_text", "select_option", "hover"].contains(name) }
    /// Goes to the field that has the keyboard: these arrive without a mouse.
    var isTyping: Bool { ["type_text", "press_key"].contains(name) }
    /// The page goes away, and what was pointed at with it.
    var isLeaving: Bool { ["navigate", "go_back", "go_forward"].contains(name) }
    var isReading: Bool { ["snapshot", "get_text", "screenshot"].contains(name) }
}

/// The agent's hand on the page: a tagged cursor that glides to what it uses, a highlight
/// around it, and a light that passes down the page as it reads.
///
/// Pcode draws it over Chrome's picture, from the mouse events the host passes on. Nothing is
/// put into the page, so sites can't see it and it is never in the agent's own screenshots.
final class LiveAgentOverlay: CALayer {
    /// How long it all stays after the last action. The agent thinks between them.
    static let linger: TimeInterval = 4

    private let cursor = CALayer()
    private let arrow = CAShapeLayer()
    private let tag = CALayer()
    private let tagText = CATextLayer()
    private let highlight = CAShapeLayer()
    private let sweep = CAGradientLayer()
    private var hiding: DispatchWorkItem?
    private var caption = ""
    private var ripples: [CALayer] = []
    /// When the cursor gets to where it is going, by `CACurrentMediaTime`.
    private var arrives: TimeInterval = 0

    private static let font = NSFont.systemFont(ofSize: 11, weight: .semibold)
    private static let glide = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
    private var still: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    override init() {
        super.init()
        zPosition = 1
        let path = CGMutablePath()  // Tip at the origin, y down as in the page.
        path.move(to: .zero)
        path.addLine(to: CGPoint(x: 5.2, y: 17.5))
        path.addLine(to: CGPoint(x: 8.6, y: 10.2))
        path.addLine(to: CGPoint(x: 16.2, y: 7.4))
        path.closeSubpath()
        arrow.path = path
        arrow.lineWidth = 1.75
        arrow.lineJoin = .round
        arrow.strokeColor = NSColor.white.cgColor
        for layer in [arrow, tag] as [CALayer] {
            layer.shadowOpacity = 0.28
            layer.shadowRadius = 5
            layer.shadowOffset = CGSize(width: 0, height: 2)
        }
        tag.cornerRadius = 9
        tag.cornerCurve = .continuous
        tagText.font = Self.font
        tagText.fontSize = Self.font.pointSize
        tagText.foregroundColor = NSColor.white.cgColor
        tagText.contentsScale = 2
        tag.addSublayer(tagText)
        cursor.addSublayer(tag)
        cursor.addSublayer(arrow)
        cursor.opacity = 0
        highlight.lineWidth = 2
        highlight.opacity = 0
        sweep.opacity = 0
        for layer in [sweep, highlight, cursor] { addSublayer(layer) }
        setCaption("")
        tint()
    }

    // Only what is inside it moves.
    override func action(forKey event: String) -> CAAction? { nil }
    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// The accent colour can change while the page is open.
    private func tint() {
        let accent = NSColor.controlAccentColor
        let clear = accent.withAlphaComponent(0).cgColor
        arrow.fillColor = accent.cgColor
        tag.backgroundColor = accent.cgColor
        highlight.strokeColor = accent.cgColor
        highlight.fillColor = accent.withAlphaComponent(0.12).cgColor
        highlight.shadowColor = accent.cgColor
        highlight.shadowOpacity = 0.55
        highlight.shadowRadius = 8
        highlight.shadowOffset = .zero
        sweep.colors = [clear, accent.withAlphaComponent(0.16).cgColor, accent.withAlphaComponent(0.05).cgColor, clear]
        sweep.locations = [0, 0.55, 0.9, 1]
    }

    // MARK: What it shows

    func begin(_ action: LiveAgentAction) {
        tint()
        setCaption(action.isAtCursor ? action.caption : "")
        if action.isLeaving { return hide() }
        if action.isReading { read() }
        stay()
    }

    /// The agent's mouse is here, and pressed the page if `pressed`.
    func move(to point: CGPoint, pressed: Bool) {
        let hidden = cursor.opacity == 0
        let distance = hypot(cursor.position.x - point.x, cursor.position.y - point.y)
        // It appears in place, then glides, a little longer the further it goes.
        let glide = hidden || still ? 0 : min(0.2 + distance / 2200, 0.5)
        if distance > 1 || hidden { arrives = CACurrentMediaTime() + glide }
        CATransaction.begin()
        CATransaction.setDisableActions(glide == 0)
        CATransaction.setAnimationDuration(glide)
        CATransaction.setAnimationTimingFunction(Self.glide)
        cursor.position = point
        CATransaction.commit()
        placeTag()
        cursor.opacity = 1
        if pressed, !still { press(at: max(arrives, CACurrentMediaTime())) }
        stay()
    }

    /// Rings what the agent is about to use. `rect` is in the page's points.
    func mark(_ rect: CGRect) {
        let box = rect.insetBy(dx: -4, dy: -4)
        let radius = min(10, box.height / 2, box.width / 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        highlight.path = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
        CATransaction.commit()
        let show = CAKeyframeAnimation(keyPath: "opacity")
        show.values = [0, 1, 1, 0]
        show.keyTimes = [0, 0.12, 0.6, 1]
        show.duration = 1.5
        highlight.add(show, forKey: "show")
    }

    /// The agent let go of the page, or this is another page.
    func hide() {
        hiding?.cancel()
        highlight.removeAllAnimations()
        sweep.removeAllAnimations()
        arrow.removeAnimation(forKey: "press")
        ripples.forEach { $0.removeFromSuperlayer() }
        ripples = []
        cursor.opacity = 0
    }

    private func stay() {
        hiding?.cancel()
        let hide = DispatchWorkItem { [weak self] in self?.hide() }
        hiding = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.linger, execute: hide)
    }

    // MARK: How it moves

    /// Chrome has the click at once; it shows as the cursor gets there.
    private func press(at time: TimeInterval) {
        let accent = NSColor.controlAccentColor
        for (delay, size) in [(0.0, 34.0), (0.09, 58.0)] {
            let ring = CAShapeLayer()
            ring.path = CGPath(ellipseIn: CGRect(x: -size / 2, y: -size / 2, width: size, height: size), transform: nil)
            ring.position = cursor.position
            ring.fillColor = accent.withAlphaComponent(delay == 0 ? 0.22 : 0).cgColor
            ring.strokeColor = accent.cgColor
            ring.lineWidth = 1.5
            ring.opacity = 0
            insertSublayer(ring, below: cursor)
            ripples.append(ring)
            let grow = CABasicAnimation(keyPath: "transform.scale")
            (grow.fromValue, grow.toValue) = (0.15, 1)
            let fade = CABasicAnimation(keyPath: "opacity")
            (fade.fromValue, fade.toValue) = (0.9, 0)
            let both = CAAnimationGroup()
            both.animations = [grow, fade]
            both.duration = 0.6
            both.beginTime = time + delay
            both.timingFunction = Self.glide
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                ring.removeFromSuperlayer()
                self?.ripples.removeAll { $0 === ring }
            }
            ring.add(both, forKey: "ripple")
            CATransaction.commit()
        }
        let dip = CAKeyframeAnimation(keyPath: "transform.scale")
        dip.values = [1, 0.8, 1]
        dip.duration = 0.24
        dip.beginTime = time
        arrow.add(dip, forKey: "press")
    }

    /// A light passing down the page, once.
    private func read() {
        guard !still, bounds.height > 0, sweep.animation(forKey: "read") == nil else { return }
        let height = max(140, bounds.height * 0.3)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sweep.frame = CGRect(x: 0, y: -height, width: bounds.width, height: height)
        CATransaction.commit()
        let pass = CABasicAnimation(keyPath: "position.y")
        (pass.fromValue, pass.toValue) = (-height / 2, bounds.height + height / 2)
        let show = CAKeyframeAnimation(keyPath: "opacity")
        show.values = [0, 1, 1, 0]
        show.keyTimes = [0, 0.15, 0.85, 1]
        let both = CAAnimationGroup()
        both.animations = [pass, show]
        both.duration = 1.1
        both.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        sweep.add(both, forKey: "read")
    }

    private func setCaption(_ text: String) {
        caption = text
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tagText.string = text
        let size = (text as NSString).size(withAttributes: [.font: Self.font])
        let width = ceil(size.width), height = ceil(size.height)
        tag.bounds = CGRect(x: 0, y: 0, width: width + 16, height: height + 6)
        tagText.frame = CGRect(x: 8, y: 3, width: width, height: height)
        tag.isHidden = text.isEmpty
        CATransaction.commit()
        placeTag()
    }

    /// Below and right of the arrow, or on the other side where the page ends.
    private func placeTag() {
        let size = tag.bounds.size
        let left = cursor.position.x + 16 + size.width > bounds.width - 6
        let above = cursor.position.y + 17 + size.height > bounds.height - 6
        tag.position = CGPoint(
            x: left ? -6 - size.width / 2 : 14 + size.width / 2, y: above ? -4 - size.height / 2 : 17 + size.height / 2)
    }

    /// For the debug socket.
    var debugState: [String: Any] {
        ["caption": caption, "x": cursor.position.x, "y": cursor.position.y, "shown": cursor.opacity > 0]
    }
}

/// What the agent is doing where its cursor doesn't say so, at the foot of the page.
struct LiveAgentCaption: View {
    let action: LiveAgentAction
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .opacity(0.75)
                .contentTransition(.symbolEffect(.replace))
            Text(action.caption).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                .contentTransition(.opacity)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        // The same over any page, light or dark, like the cursor's tag.
        .foregroundStyle(.white)
        .background(Color(white: 0.11).opacity(0.92), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.16)))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 3)
        .frame(maxWidth: 340)
        .padding(14)
        .animation(still ? nil : .easeOut(duration: 0.2), value: action)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("The agent is working: \(action.caption)")
    }

    private var symbol: String {
        switch action.name {
        case "navigate", "go_back", "go_forward": "globe"
        case "scroll": "arrow.up.and.down"
        case "press_key": "keyboard"
        case "execute_js": "curlybraces"
        case "wait_for": "hourglass"
        case "upload_file", "save_file": "doc"
        default: action.isReading ? "eye" : "sparkles"
        }
    }
}

/// Over a conversation whose agent waits in a browser that isn't on screen.
struct LiveHandoverBanner: View {
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var inspector: InspectorState
    let reason: String
    let show: () -> Void

    var body: some View {
        if !(inspector.isOpen && inspector.activeTab == .live) {
            HStack(spacing: 10) {
                Circle()
                    .fill(Color.pcodeAttention)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                let label = Text("Your turn in the browser")
                    .fontWeight(.semibold)
                    .foregroundStyle(Color.pcodeAttention)
                let dot = Text(" · ")
                    .foregroundStyle(Color.secondary.opacity(0.6))
                let detail = Text(verbatim: reason)
                    .fontWeight(.medium)
                    .foregroundStyle(.primary)
                Text("\(label)\(dot)\(detail)")
                    .font(.system(size: 13))
                    .lineLimit(3)
                Spacer(minLength: 8)
                Button(action: show) {
                    Text("Show Browser")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.pcodeOnAccent)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(Color.pcodeAttention, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .fixedSize()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                surfaceColors.background
                    .overlay(Color.pcodeAttention.opacity(colorScheme == .dark ? 0.085 : 0.05))
            )
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color.pcodeAttention.opacity(colorScheme == .dark ? 0.24 : 0.18))
                    .frame(height: 1)
            }
        }
    }
}
