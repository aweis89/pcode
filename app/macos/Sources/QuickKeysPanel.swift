import AppKit
import SwiftUI

/// A key as it looks on the keyboard: `S`, `⇧H`, `esc`.
struct QuickKeycap: View {
    enum Size { case small, regular }

    let key: String
    var size: Size = .regular
    var highlighted = false

    private var label: String {
        key.count == 1 ? QuickKeysStore.keyLabel(key.first!) : key
    }

    var body: some View {
        let regular = size == .regular
        let shape = RoundedRectangle(cornerRadius: regular ? 5.5 : 4, style: .continuous)
        Text(label)
            .font(.system(size: regular ? 12 : 10, weight: .semibold, design: .rounded))
            .foregroundStyle(highlighted ? AnyShapeStyle(Color.pcodeOnAccent) : AnyShapeStyle(.primary))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, regular ? 6 : 4)
            .frame(minWidth: regular ? 24 : 17, minHeight: regular ? 24 : 17)
            .background {
                shape.fill(highlighted ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.primary.opacity(0.09)))
            }
            .overlay {
                shape.strokeBorder(Color.primary.opacity(highlighted ? 0 : 0.13), lineWidth: 1)
            }
            // The key's front edge.
            .shadow(color: .black.opacity(highlighted ? 0 : 0.22), radius: 0, x: 0, y: 1)
    }
}

/// Quick Keys over the window: nothing until the panel is due, then the panel, or a small
/// pill while a repeatable command waits for its next press.
@MainActor
struct QuickKeysOverlay: View {
    let workspace: Workspace
    @ObservedObject private var keys = QuickKeys.shared
    @ObservedObject private var store = QuickKeysStore.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var state: QuickState? { keys.workspace === workspace ? keys.state : nil }

    var body: some View {
        let state = state
        let showing = state?.visible == true
        GeometryReader { proxy in
            // Hung from a fixed line, so the title stays put while groups differ in height.
            let top = max(56, min(proxy.size.height * 0.2, proxy.size.height - 420))
            ZStack(alignment: .top) {
                if let state, state.visible, state.path.isEmpty {
                    QuickEditorTags(tags: keys.editors.tags).transition(.opacity)
                }
                if let state, state.visible {
                    QuickKeysPanel(
                        state: state, menu: menu(state), store: store, workspace: workspace,
                        choose: { keys.choose($0) })
                        .frame(width: min(640, proxy.size.width - 40))
                        .padding(.top, top)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                } else if let state, state.repeating {
                    QuickHintPill(hints: menu(state).all.filter(\.repeats).map { ($0.key, $0.title) })
                        .padding(.top, top)
                        .transition(.opacity)
                } else if let state, state.jumping {
                    QuickHintPill(hints: [
                        ("A–Z", "Open"), ("⇧", "Alongside"), ("↑↓", "Scroll"), ("/", "Search"), ("esc", "Cancel"),
                    ])
                        .modifier(QuickShake(phase: reduceMotion ? 0 : CGFloat(state.misses)))
                        .animation(reduceMotion ? nil : .linear(duration: 0.28), value: state.misses)
                        .padding(.top, top)
                        .transition(.opacity)
                } else if let state, state.clicking {
                    // Just above the composer, where it covers the fewest letters, and a fork's line.
                    let clearance: CGFloat = workspace.selectedPane?.composer.backgroundFork == nil ? 150 : 190
                    QuickHintPill(hints: [("A–Z", "Click"), ("↑↓", "Scroll"), ("esc", "Cancel")])
                        .modifier(QuickShake(phase: reduceMotion ? 0 : CGFloat(state.misses)))
                        .animation(reduceMotion ? nil : .linear(duration: 0.28), value: state.misses)
                        .padding(.top, max(56, proxy.size.height - clearance))
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        // At once when letters come next: fading out, its own rows would get them.
        .animation(
            state?.clicking == true ? nil : Motion.overlay(isOpen: showing, reduceMotion: reduceMotion), value: showing)
        .animation(Motion.micro(reduceMotion: reduceMotion), value: state?.repeating)
        .animation(Motion.micro(reduceMotion: reduceMotion), value: state?.jumping)
        .allowsHitTesting(showing)
        .onChange(of: showing) { _, showing in if showing { announce() } }
        .onChange(of: state?.path) { _, path in if showing, path != nil { announce() } }
    }

    private func menu(_ state: QuickState) -> QuickMenu {
        workspace.quickMenu(after: state.path, surface: state.surface, map: store.map)
    }

    /// Focus never moves here, so VoiceOver has to be told what appeared.
    private func announce() {
        guard NSWorkspace.shared.isVoiceOverEnabled, let state, let window = workspace.window else { return }
        let menu = menu(state)
        let rows = menu.all.filter(\.enabled).map { "\($0.key), \($0.title)" }.joined(separator: "; ")
        NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
            .announcement: "Quick Keys. \(rows)",
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }
}

private extension QuickItem {
    var repeats: Bool { if case .command(let command) = target { command.repeats && enabled } else { false } }
}

struct QuickKeysPanel: View {
    let state: QuickState
    let menu: QuickMenu
    let store: QuickKeysStore
    let workspace: Workspace
    let choose: (QuickItem) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var alongside: Bool { state.path == "w" }
    private var group: QuickGroup? {
        QuickKeyMap.groups.first {
            $0.keys == state.path && ($0.scope == .workspace || $0.scope == .surface(state.surface))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 12)
            if !menu.local.isEmpty {
                grid(menu.local, offset: 0).padding(.horizontal, 10).padding(.bottom, 10)
            }
            if !menu.surfaces.isEmpty {
                if !menu.local.isEmpty { separator }
                HStack(spacing: 12) {
                    if alongside {
                        QuickLayoutMap(workspace: workspace).frame(width: 104, height: 62)
                    }
                    surfaces
                }
                .padding(.horizontal, 14).padding(.top, menu.local.isEmpty ? 0 : 12).padding(.bottom, 10)
            }
            if !menu.shared.isEmpty {
                grid(menu.shared, offset: menu.local.count + menu.surfaces.count)
                    .padding(.horizontal, 10).padding(.bottom, 10)
            }
            separator
            footer.padding(.horizontal, 16).padding(.vertical, 9)
        }
        .background(QuickPanelAnchor())
        .pcodeCardSurface(.appOrDefault, elevation: .modal)
        .modifier(QuickShake(phase: reduceMotion ? 0 : CGFloat(state.misses)))
        .animation(reduceMotion ? nil : .linear(duration: 0.28), value: state.misses)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Quick Keys")
    }

    private var separator: some View {
        Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: group == nil ? state.surface.symbol : groupSymbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 28, height: 28)
                .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(group?.title ?? surfaceTitle)
                    .font(.system(size: 14, weight: .semibold))
                if let subtitle {
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 12)
            // The keys so far: the sequence being learned.
            HStack(spacing: 4) {
                if let start = store.triggerLabel { QuickKeycap(key: start) }
                ForEach(Array(state.path.enumerated()), id: \.offset) { _, key in
                    QuickKeycap(key: String(key))
                }
            }
            .accessibilityHidden(true)
        }
    }

    /// The drawer has Terminal's keys, but it belongs to the session above it.
    private var surfaceTitle: String {
        state.surface == .terminal && workspace.spaceLayout.focused == .sessions
            ? "Shell drawer" : state.surface.rawValue.capitalized
    }

    private var groupSymbol: String {
        switch state.path.first {
        case "w": "rectangle.split.2x1"
        case "g": "arrow.turn.down.right"
        case "x": "sparkles"
        case "i": "sidebar.right"
        default: "brain"
        }
    }

    private var subtitle: String? {
        if alongside, !menu.surfaces.isEmpty {
            return "Open beside \(workspace.spaceLayout.focused.rawValue.capitalized)"
                + (workspace.spaceLayout.isSplit ? ", or arrange what's here" : "")
        }
        // The one group that acts on a session you may not be looking at.
        if state.path == QuickKeyMap.customPrefix {
            return workspace.selectedPane.map { "Runs in \(workspace.displayTitle(for: $0))" } ?? "Open a session to run these"
        }
        return menu.subject ?? workspace.quickProjectName
    }

    // MARK: Rows

    private var surfaces: some View {
        HStack(spacing: 6) {
            ForEach(Array(menu.surfaces.enumerated()), id: \.element.id) { index, item in
                let position = menu.local.count + index
                let surface = surface(of: item)
                QuickTile(
                    item: item, symbol: surface.symbol,
                    current: !alongside && workspace.spaceLayout.focused == surface,
                    selected: state.selection == position
                ) { choose(item) }
            }
        }
    }

    private func surface(of item: QuickItem) -> WorkspaceSurface {
        guard case .command(.app(let action)) = item.target else { return .sessions }
        return WorkspaceSurface.allCases.first { $0.showAction == action || $0.splitAction == action } ?? .sessions
    }

    /// Avoids reserving empty columns in 1- or 2-item submenus so long action labels don't truncate.
    static func gridColumnCount(for itemCount: Int) -> Int {
        min(QuickMenu.columns, max(1, itemCount))
    }

    private func grid(_ items: [QuickItem], offset: Int) -> some View {
        LazyVGrid(
            columns: Array(
                repeating: GridItem(.flexible(), spacing: 4),
                count: Self.gridColumnCount(for: items.count)
            ),
            spacing: 1
        ) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                QuickRow(item: item, selected: state.selection == offset + index) { choose(item) }
            }
        }
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 14) {
            if state.path.isEmpty {
                if let start = store.triggerLabel { hint(start, "again: last session") }
            } else {
                hint("⌫", "Back")
            }
            hint("↩", "Run selected")
            Spacer(minLength: 8)
            hint("?", "Customize")
            hint("esc", "Close")
        }
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 5) {
            QuickKeycap(key: key, size: .small)
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .fixedSize()
    }
}

/// One command: its key, then what it does.
private struct QuickRow: View {
    let item: QuickItem
    let selected: Bool
    let run: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: run) {
            HStack(spacing: 9) {
                QuickKeycap(key: item.key, highlighted: selected)
                Text(item.title)
                    .font(.system(size: 12.5))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 2)
                if item.isGroup {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 32)
            .background {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(hovered ? 0.06 : 0))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(item.enabled ? 1 : 0.42)
        .allowsHitTesting(item.enabled)
        .onHover { hovered = $0 && item.enabled }
        .help(item.title)
        .accessibilityLabel("\(item.title), key \(item.key)")
    }
}

/// A surface, bigger than the rows: these are pressed the most.
private struct QuickTile: View {
    let item: QuickItem
    let symbol: String
    let current: Bool
    let selected: Bool
    let run: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: run) {
            HStack(spacing: 8) {
                QuickKeycap(key: item.key, highlighted: selected || current)
                VStack(alignment: .leading, spacing: 3) {
                    Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                        .foregroundStyle(current ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                        .frame(height: 15)
                    Text(item.title).font(.system(size: 12, weight: .medium)).lineLimit(1).minimumScaleFactor(0.8)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .background {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(current || selected ? Color.accentColor.opacity(0.15) : Color.primary.opacity(hovered ? 0.09 : 0.045))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(item.enabled ? 1 : 0.42)
        .allowsHitTesting(item.enabled)
        .onHover { hovered = $0 && item.enabled }
        .accessibilityLabel("\(item.title), key \(item.key)")
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

/// The window's panes in miniature, the focused one filled: what `w` is about to change.
private struct QuickLayoutMap: View {
    let workspace: Workspace

    var body: some View {
        let layout = workspace.spaceLayout
        GeometryReader { proxy in
            HStack(spacing: 3) {
                ForEach(layout.visible, id: \.self) { surface in
                    pane(surface, focused: surface == layout.focused)
                        .frame(width: layout.isSplit
                            ? (proxy.size.width - 3) * (surface == layout.left ? workspace.spaceFraction : 1 - workspace.spaceFraction)
                            : proxy.size.width)
                }
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private func pane(_ surface: WorkspaceSurface, focused: Bool) -> some View {
        let sessions = workspace.sessionSplit
        if surface == .sessions, sessions.isSplit, !sessions.zoomed {
            HStack(spacing: 2) {
                ForEach(sessions.columns, id: \.id) { column in
                    box(surface, focused: focused && column.id == sessions.focusedID)
                }
            }
        } else {
            box(surface, focused: focused)
        }
    }

    private func box(_ surface: WorkspaceSurface, focused: Bool) -> some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(focused ? Color.accentColor.opacity(0.28) : Color.primary.opacity(0.06))
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(focused ? Color.accentColor : Color.primary.opacity(0.18), lineWidth: 1)
            }
            .overlay {
                Image(systemName: surface.symbol).font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(focused ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
            }
    }
}

/// While a repeatable command waits: which keys still belong to it.
/// What the next key can be, when that is too little for the panel.
private struct QuickHintPill: View {
    let hints: [(key: String, title: String)]

    var body: some View {
        HStack(spacing: 12) {
            ForEach(hints, id: \.key) { hint in
                HStack(spacing: 5) {
                    QuickKeycap(key: hint.key, size: .small)
                    Text(hint.title).font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
        }
        .fixedSize()
        .padding(.horizontal, 12).padding(.vertical, 8)
        .pcodeCardSurface(.appOrDefault)
        .accessibilityHidden(true)
    }
}

/// Side to side twice, for a key that does nothing here.
private struct QuickShake: GeometryEffect {
    var phase: CGFloat
    var animatableData: CGFloat {
        get { phase }
        set { phase = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: sin(phase * .pi * 4) * 5, y: 0))
    }
}

/// Tells `QuickKeys` where the panel is, so a click on it isn't a click elsewhere.
private struct QuickPanelAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        QuickKeys.shared.panelView = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { QuickKeys.shared.panelView = view }
}

// MARK: - Around the window

/// On a control while the panel is up, so its key is learned where it lives.
@MainActor
struct QuickBadge: View {
    let workspaceID: ObjectIdentifier
    let command: QuickCommand
    /// What the control's letter does after `w`, if anything.
    var alongside: QuickCommand?
    /// The session the control belongs to, where several are side by side: the keys act on the
    /// selected one.
    var pane: SessionPane?
    @ObservedObject private var keys = QuickKeys.shared
    @ObservedObject private var store = QuickKeysStore.shared

    private var key: String? {
        guard let state = keys.state, state.visible, keys.workspace.map(ObjectIdentifier.init) == workspaceID,
              pane == nil || keys.workspace?.selectedPane === pane,
              let wanted = state.path == "w" ? alongside : command else { return nil }
        return [QuickScope.workspace, .surface(state.surface)].lazy
            .flatMap { store.map.bindings(after: state.path, in: $0) }
            .first { $0.command == wanted }
            .map { String(store.map.keys(for: $0).suffix(1)) }
    }

    var body: some View {
        if let key {
            QuickKeycap(key: key, size: .small, highlighted: true)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .transition(.opacity)
        }
    }
}

extension QuickBadge {
    init(workspace: Workspace, command: QuickCommand, alongside: QuickCommand? = nil, pane: SessionPane? = nil) {
        self.init(workspaceID: ObjectIdentifier(workspace), command: command, alongside: alongside, pane: pane)
    }
}

extension View {
    /// Put `command`'s key just after this label. It lies over what follows, so nothing moves.
    func quickBadge(_ command: QuickCommand, in workspace: Workspace) -> some View {
        quickBadge(command, in: ObjectIdentifier(workspace))
    }

    func quickBadge(_ command: QuickCommand, in workspaceID: ObjectIdentifier) -> some View {
        overlay(alignment: .trailing) {
            QuickBadge(workspaceID: workspaceID, command: command)
                .fixedSize()
                .alignmentGuide(.trailing) { $0[.leading] - 7 }
        }
    }

    /// Put `command`'s key on the corner of a control with others close beside it. No workspace
    /// for a control the key never presses.
    /// `rise` is how far it stands above the control: less where the window ends just over it.
    func quickCornerBadge(
        _ command: QuickCommand, in workspace: Workspace?, pane: SessionPane? = nil, rise: CGFloat = 5, lead: CGFloat = 3
    ) -> some View {
        overlay(alignment: .topTrailing) {
            if let workspace {
                QuickBadge(workspace: workspace, command: command, pane: pane).fixedSize().offset(x: lead, y: -rise)
            }
        }
    }
}

/// The title bar's way in: the trigger itself, so seeing the button teaches the key.
@MainActor
struct QuickKeysButton: View {
    let workspace: Workspace
    @ObservedObject private var store = QuickKeysStore.shared
    @ObservedObject private var shortcuts = ShortcutStore.shared
    @ObservedObject private var keys = QuickKeys.shared

    /// Lit from the tap itself, before the panel: the next letter is already taken.
    private var listening: Bool { keys.state != nil && keys.workspace === workspace }

    private var help: String {
        let ways = [
            store.trigger == .off ? nil : "tap \(store.trigger.symbol)",
            ShortcutAction.quickKeys.hint,
        ].compactMap { $0 }
        return ways.isEmpty ? "Quick Keys" : "Quick Keys (\(ways.joined(separator: " or ")))"
    }

    var body: some View {
        Button { QuickKeys.shared.toggleFromButton(in: workspace) } label: {
            Group {
                if store.trigger == .off {
                    Image(systemName: "keyboard").font(ChromeStyle.titleBarIconFont)
                } else {
                    QuickKeycap(key: store.trigger.symbol, size: .small, highlighted: listening)
                }
            }
            .frame(width: WindowTitleBarMetrics.toggleWidth, height: ChromeStyle.titleBarControlHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(TitleBarButtonStyle(active: listening))
        .help(help)
        .accessibilityLabel("Quick Keys")
    }
}
