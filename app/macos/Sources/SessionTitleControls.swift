import SwiftUI

/// A row of the session card (`SessionInfoCard`) that can also be a button of its own in
/// the title bar, in the order the buttons stand there.
enum SessionTitlePin: String, CaseIterable {
    case access, thinking, mcp

    var name: String {
        switch self {
        case .access: "access"
        case .thinking: "thinking"
        case .mcp: "MCP"
        }
    }

    /// The card its button opens; thinking just switches.
    var card: SessionTitleCard? {
        switch self {
        case .access: .sandbox
        case .thinking: nil
        case .mcp: .mcp
        }
    }
}

/// The rows pinned to the title bar, for every session. Saved as their names, so an empty
/// string is someone who unpinned them all and not the default.
struct SessionTitlePins: RawRepresentable, Equatable {
    static let key = "pcode.sessionTitlePins"
    static let standard = SessionTitlePins([.thinking])

    private(set) var pins: Set<SessionTitlePin>

    init(_ pins: Set<SessionTitlePin>) { self.pins = pins }

    init(rawValue: String) {
        pins = Set(rawValue.split(separator: ",").compactMap { SessionTitlePin(rawValue: String($0)) })
    }

    var rawValue: String {
        SessionTitlePin.allCases.filter(pins.contains).map(\.rawValue).joined(separator: ",")
    }

    func contains(_ pin: SessionTitlePin) -> Bool { pins.contains(pin) }

    mutating func toggle(_ pin: SessionTitlePin) {
        if pins.remove(pin) == nil { pins.insert(pin) }
    }

    /// The buttons to draw. MCP has none in a session without servers, as in the card.
    func shown(hasMCP: Bool) -> [SessionTitlePin] {
        SessionTitlePin.allCases.filter { contains($0) && ($0 != .mcp || hasMCP) }
    }
}

/// The focused session's own buttons in the title bar: Side, the pinned rows of its card,
/// and the info button that opens the card.
///
/// Apart from the title bar to keep frequent session and side-thread updates local.
struct SessionTitleControls: View {
    @ObservedObject var pane: SessionPane
    @ObservedObject var session: ComposerSession
    @ObservedObject var drawer: Drawer
    @ObservedObject private var transcriptPrefs: TranscriptPreferences = .shared
    /// Side is above the editor, except where the model is up here and that row comes and goes.
    let showsSide: Bool
    @AppStorage(SessionTitlePins.key) private var pins = SessionTitlePins.standard
    /// The one card open: the session's, or one it leads to.
    @State private var card: SessionTitleCard?
    /// Whether the title bar has room for the pinned buttons.
    @State private var pinsFit = false

    private var mcp: MCPState { session.mcpState }

    /// The pinned buttons on screen now. The info button stands in for the others.
    private var visiblePins: [SessionTitlePin] {
        pinsFit ? pins.shown(hasMCP: mcp.shouldShowIndicator) : []
    }

    private var mcpAlert: Color? {
        guard mcp.shouldShowIndicator else { return nil }
        return switch mcp.tone {
        case .error: .red
        case .warning: .orange
        default: nil
        }
    }

    /// What needs attention wins over what is only good to know. A pinned button has its own
    /// color, which this one doesn't repeat.
    private var infoTint: Color? {
        if !visiblePins.contains(.mcp), let mcpAlert { return mcpAlert }
        return !visiblePins.contains(.access) && session.sandboxState.enabled ? .green : nil
    }

    private var summary: String {
        var parts = [session.sandboxState.label, pane.showsThinking ? "thinking shown" : "thinking hidden"]
        if mcp.shouldShowIndicator { parts.append(mcp.pillLabel) }
        return parts.joined(separator: " · ")
    }

    // MARK: Cards

    /// A card hangs from its pinned button, or from the info button without one.
    private func isPinned(_ which: SessionTitleCard) -> Bool {
        visiblePins.contains { $0.card == which }
    }

    private var infoHoldsCard: Bool { card.map { !isPinned($0) } ?? false }

    /// `which` card, for the button it hangs from. A card closing because another took its
    /// place, or because it moved to another button, must not close that one.
    private func shows(_ which: SessionTitleCard, fromPin: Bool = false) -> Binding<Bool> {
        var held: Bool { card == which && isPinned(which) == fromPin }
        return Binding(
            get: { held },
            set: { shown in
                if shown { card = which } else if held { card = nil }
            })
    }

    private func toggle(_ which: SessionTitleCard) { card = card == which ? nil : which }

    // MARK: Buttons

    private var infoButton: some View {
        Button { card = infoHoldsCard ? nil : .info } label: {
            TitleBarGlyph(symbol: "info.circle")
        }
        .buttonStyle(TitleBarButtonStyle(
            active: infoHoldsCard, accented: infoTint != nil, tint: infoTint ?? .accentColor))
        .help(ShortcutAction.sessionInfo.help("Session info") + "\n" + summary)
        .accessibilityLabel("Session info")
        .accessibilityValue(summary)
        .floatingCard(isPresented: shows(.info), edge: .below, alignment: .trailing) {
            SessionInfoCard(
                pane: pane, session: session,
                onAccess: { card = .sandbox }, onMCP: { card = .mcp }, onClose: { card = nil })
        }
        .floatingCard(isPresented: shows(.sandbox), edge: .below, alignment: .trailing) {
            SandboxPopover(session: session)
        }
        .floatingCard(isPresented: shows(.mcp), edge: .below, alignment: .trailing) {
            MCPPopover(session: session)
        }
    }

    private var accessButton: some View {
        let sandbox = session.sandboxState
        let symbol = sandbox.locked ? "lock.shield.fill" : sandbox.enabled ? "checkmark.shield" : "shield.slash"
        return Button { toggle(.sandbox) } label: { TitleBarGlyph(symbol: symbol) }
            .buttonStyle(TitleBarButtonStyle(
                active: card == .sandbox, accented: sandbox.enabled, tint: sandbox.enabled ? .green : .accentColor))
            .help("\(sandbox.label): change session access (/sandbox)")
            .accessibilityLabel("Access")
            .accessibilityValue(sandbox.label)
            .floatingCard(isPresented: shows(.sandbox, fromPin: true), edge: .below, alignment: .trailing) {
                SandboxPopover(session: session)
            }
    }

    private var thinkingButton: some View {
        let display = ThinkingDisplay(shown: pane.showsThinking, folds: transcriptPrefs.foldThoughts)
        let label = display.toggleLabel(before: transcriptPrefs.thinkingBeforeShown)
        return Button { session.toggleThinking() } label: {
            TitleBarGlyph(symbol: pane.showsThinking ? "eye" : "eye.slash")
        }
        .buttonStyle(TitleBarButtonStyle(active: display == .shown))
        .help(ShortcutAction.toggleThinking.help(label))
        .accessibilityLabel(label)
    }

    private var mcpButton: some View {
        Button { toggle(.mcp) } label: { TitleBarGlyph(symbol: "server.rack") }
            .buttonStyle(TitleBarButtonStyle(
                active: card == .mcp, accented: mcpAlert != nil, tint: mcpAlert ?? .accentColor))
            .help(mcp.tooltipText)
            .accessibilityLabel(mcp.accessibilityLabel)
            .floatingCard(isPresented: shows(.mcp, fromPin: true), edge: .below, alignment: .trailing) {
                MCPPopover(session: session)
            }
    }

    private var pinnedButtons: some View {
        HStack(spacing: 0) {
            ForEach(pins.shown(hasMCP: mcp.shouldShowIndicator), id: \.self) { pin in
                Group {
                    switch pin {
                    case .access: accessButton
                    case .thinking: thinkingButton
                    case .mcp: mcpButton
                    }
                }
                .contextMenu {
                    Button("Unpin from Title Bar", systemImage: "pin.slash") { pins.toggle(pin) }
                }
            }
        }
    }

    private var sideButton: some View {
        let status = session.composerStatus
        let needsNotice = status.btwRunning > 0 || status.btwReady > 0
        let sideStatus = BtwStripPill.label(
            running: status.btwRunning, ready: status.btwReady, threadCount: session.btwThreadCount)
        let side = drawer.isOpen ? "Hide side thread" : "Open side thread"
        return Button { session.toggleBtw() } label: {
            TitleBarGlyph(symbol: "arrow.turn.down.right")
        }
            .buttonStyle(TitleBarButtonStyle(active: drawer.isOpen, accented: needsNotice, tint: .pcodeSideThread))
            .help("\(side) (⌃Q) · \(sideStatus)")
            .accessibilityLabel(side)
            .accessibilityValue(sideStatus)
            .quickCornerBadge(.quick(.sideChat), in: pane.commandWorkspace, pane: pane, rise: -2)
    }

    var body: some View {
        HStack(spacing: 0) {
            if showsSide { sideButton }
            // All of them or none: the card still has every one.
            ViewThatFits(in: .horizontal) {
                pinnedButtons
                Color.clear.frame(width: 0, height: 0)
            }
            .onGeometryChange(for: Bool.self) { $0.size.width > 0.5 } action: { pinsFit = $0 }
            infoButton
        }
        .onChange(of: mcp.shouldShowIndicator) { _, visible in
            if !visible, card == .mcp { card = nil }
        }
        .onChange(of: session.pendingPopover, initial: true) { _, pending in
            guard let wanted = pending?.titleCard else { return }
            session.pendingPopover = nil
            // The shortcut also puts its own card away.
            card = wanted == .info && card == .info ? nil : wanted
        }
    }
}

enum SessionTitleCard { case info, sandbox, mcp }

extension ComposerSession.PendingPopover {
    /// The title bar's card for this, where the session's controls are up there.
    var titleCard: SessionTitleCard? {
        switch self {
        case .info: .info
        case .sandbox: .sandbox
        case .mcp: .mcp
        case .model, .file: nil
        }
    }
}
