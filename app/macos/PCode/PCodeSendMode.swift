import AppKit
import SwiftUI

/// What Return does with a message typed while a turn runs (`SEND_MODES` in `app.py`).
/// A `/btw` answer can be steered or queued behind (`sideModes`); composers without a
/// running conversation of their own have no modes.
enum PCodeSendMode: String, CaseIterable {
    case steering, queue, interrupt

    /// Interrupting a side answer would lose what it had, so `/btw` has Stop instead.
    static let sideModes: [Self] = [.steering, .queue]

    /// An unknown name from the host or preferences means the default.
    init(named name: String) { self = Self(rawValue: name) ?? .steering }

    var title: String {
        switch self {
        case .steering: "Steer"
        case .queue: "Queue"
        case .interrupt: "Interrupt"
        }
    }

    var explanation: String {
        switch self {
        case .steering: "Add this to the current reply"
        case .queue: "Send after this reply"
        case .interrupt: "Stop and send this now"
        }
    }

    /// The Send button's symbol while a turn runs.
    var symbol: String {
        switch self {
        case .steering: "arrow.up"
        case .queue: "clock"
        case .interrupt: "bolt.fill"
        }
    }

    /// What Return does with the message, in a few words.
    private var action: String {
        switch self {
        case .steering: "Steer the reply"
        case .queue: "Queue for after this reply"
        case .interrupt: "Interrupt and send now"
        }
    }

    /// The other modes on offer, in the order ⌃S reaches them,
    /// after `lead`; empty when there are none.
    private func others(_ modes: [Self], after lead: String) -> String {
        guard modes.count > 1, let index = modes.firstIndex(of: self) else { return "" }
        return lead + (modes[(index + 1)...] + modes[..<index]).map { $0.title.lowercased() }.joined(separator: " or ")
    }

    /// The mode ⌃S goes to.
    func next(in modes: [Self]) -> Self {
        guard let index = modes.firstIndex(of: self) else { return .steering }
        return modes[(index + 1) % modes.count]
    }

    /// What the empty editor says while a turn runs. In a narrow one only the part up to
    /// the ellipsis shows (`PCodeComposerTextView.fittedPlaceholder`).
    func placeholder(offering modes: [Self] = allCases) -> String { "\(action)…" + others(modes, after: " ⌃S to ") }

    /// The Send button's tooltip while a turn runs.
    func sendHelp(offering modes: [Self] = allCases) -> String { "\(action) (Enter)" + others(modes, after: " · Hold to ") }
}

/// A Send button that shows what Enter will do. While a turn runs, holding it or
/// right-clicking it picks the mode of the next message; a click still sends.
struct PCodeModeSendButton: View {
    let canSend: Bool
    /// Nil while there is nothing to choose: no turn running, or a snapshot.
    let mode: PCodeSendMode?
    /// The draft goes out the same way whatever the mode (a `/command`, `!shell`).
    var ignoresMode = false
    var modes = PCodeSendMode.allCases
    let accent: NSColor
    let scale: CGFloat
    let onSelect: (PCodeSendMode) -> Void
    let onSend: () -> Void
    @State private var pressed = false

    var body: some View {
        let shown = ignoresMode ? nil : mode
        let help = shown?.sendHelp(offering: modes) ?? (canSend ? "Send (Enter)" : "Type a message to send")
        Button(action: onSend) {
            PCodeComposerSendGlyph(
                symbol: (shown ?? .steering).symbol, filled: canSend, accent: accent, scale: scale)
                .opacity(pressed && canSend ? 0.75 : 1)
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .help(help)
        .accessibilityLabel("Send")
        .accessibilityValue(canSend ? (shown?.title ?? "") : "Nothing to send")
        .accessibilityActions {
            if mode != nil {
                ForEach(modes, id: \.self) { option in
                    Button("\(option.title): \(option.explanation)") { onSelect(option) }
                }
            }
        }
        .overlay {
            // A press outlives the turn it began in, so its click still sends.
            if let mode = mode ?? (pressed ? .steering : nil) {
                PCodeSendModeMenuArea(
                    mode: mode, modes: modes, help: help, pressed: $pressed, onSelect: onSelect,
                    onClick: { if canSend { onSend() } })
                    .accessibilityHidden(true)
            }
        }
    }
}

/// Takes the mouse over a Send button: a click, or a hold or right click that opens the
/// mode menu. AppKit, since a SwiftUI `Menu` can't draw the button's own face, and it works
/// with an empty draft, when the button itself is disabled.
private struct PCodeSendModeMenuArea: NSViewRepresentable {
    let mode: PCodeSendMode
    let modes: [PCodeSendMode]
    let help: String
    @Binding var pressed: Bool
    let onSelect: (PCodeSendMode) -> Void
    let onClick: () -> Void

    func makeNSView(context: Context) -> PCodeSendModeMenuView {
        let view = PCodeSendModeMenuView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: PCodeSendModeMenuView, context: Context) {
        view.mode = mode
        view.modes = modes
        view.toolTip = help
        view.onPress = { pressed = $0 }
        view.onSelect = onSelect
        view.onClick = onClick
    }
}

final class PCodeSendModeMenuView: NSView {
    static let holdDelay: TimeInterval = 0.35

    var mode = PCodeSendMode.steering
    var modes = PCodeSendMode.allCases
    var onPress: (Bool) -> Void = { _ in }
    var onSelect: (PCodeSendMode) -> Void = { _ in }
    var onClick: () -> Void = {}
    /// Replaced by tests: a real menu blocks until it closes.
    var present: (NSMenu, NSView) -> Void = { menu, view in
        // Above the button, right edges aligned; AppKit keeps it on screen.
        let top = view.isFlipped ? -menu.size.height - 4 : view.bounds.maxY + menu.size.height + 4
        menu.popUp(
            positioning: nil, at: NSPoint(x: view.bounds.maxX - menu.size.width, y: top), in: view)
    }
    private var hold: Timer?

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { return showMenu() }
        onPress(true)
        let timer = Timer(timeInterval: Self.holdDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.showMenu() }
        }
        hold = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    override func mouseDragged(with event: NSEvent) {
        if !contains(event) { cancelPress() }
    }

    override func mouseUp(with event: NSEvent) {
        // No timer: the menu took this press, or it was dragged off the button.
        guard hold != nil else { return }
        cancelPress()
        if contains(event) { onClick() }
    }

    override func rightMouseDown(with event: NSEvent) { showMenu() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // The turn ended mid-press.
        if window == nil { hold?.invalidate(); hold = nil }
    }

    private func contains(_ event: NSEvent) -> Bool {
        bounds.contains(convert(event.locationInWindow, from: nil))
    }

    private func cancelPress() {
        hold?.invalidate()
        hold = nil
        onPress(false)
    }

    private func showMenu() {
        cancelPress()
        present(makeMenu(), self)
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(.sectionHeader(title: "Next message (⌃S to switch)"))
        for option in modes {
            let item = NSMenuItem(title: option.title, action: #selector(pick(_:)), keyEquivalent: "")
            item.subtitle = option.explanation
            item.image = NSImage(systemSymbolName: option.symbol, accessibilityDescription: nil)
            item.state = option == mode ? .on : .off
            item.representedObject = option.rawValue
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    @objc private func pick(_ item: NSMenuItem) {
        guard let name = item.representedObject as? String else { return }
        onSelect(PCodeSendMode(named: name))
    }
}
