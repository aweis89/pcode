import AppKit
import SwiftUI

enum ForkTree {
    /// Not the git branch's glyph, which is in the title bar already.
    static let symbol = "arrow.branch"
    static let name = "Fork Family"
}

/// Shows a fork family's tree, the same one from every button that opens it.
///
/// It stays open and in place while the user goes from session to session with it, so it can't
/// belong to the button it was opened from: that one goes with its session, and the title bar's
/// moves with the length of the session's name.
@MainActor
final class ForkTreePresenter {
    private unowned let workspace: Workspace
    private let controller = FloatingCardController()
    /// Holds the place of the button it was opened from.
    private var anchor: FloatingAnchorView?
    private var buttons: [String: WeakView] = [:]
    /// The click that closed the tree, and whose tree: if it is on a button for the same
    /// family, the button must not open it again.
    private var closing: (event: Int, family: ForkFamily)?
    private(set) var family: ForkFamily?

    private static let titleBottom: CGFloat = 36

    private struct WeakView { weak var view: NSView? }

    init(workspace: Workspace) {
        self.workspace = workspace
        controller.onDismiss = { [weak self] in self?.dismissed() }
    }

    var isOpen: Bool { controller.isOpen }

    /// A title's button, for the keyboard shortcut to open the tree from.
    func register(_ view: NSView, for sessionID: String) {
        buttons = buttons.filter { $0.value.view != nil }
        buttons[sessionID] = WeakView(view: view)
    }

    func toggleForSelection() {
        guard let id = workspace.selectedPane?.sessionID else { return }
        let button = buttons[id]?.view
        toggle(for: id, from: button?.window == nil ? nil : button)
    }

    /// `view` is the button. Without one the tree opens at the pointer, or at the top of the window.
    func toggle(
        for sessionID: String, from view: NSView?, atPointer: Bool = false,
        alignment: FloatingPlacement.Alignment = .center
    ) {
        let wasOpenHere = isOpen && family?.contains(sessionID) == true
        if let closing, let event = NSApp.currentEvent, event.type == .leftMouseUp,
           event.eventNumber == closing.event, closing.family.contains(sessionID) {
            self.closing = nil
            return
        }
        closing = nil
        close()
        guard !wasOpenHere, let family = ForkFamilies(workspace.rowFacts).family(of: sessionID),
              // A button in another card can't hold the tree: that card closes for it.
              let window = view?.window.flatMap({ $0 is FloatingPanel ? nil : $0 }) ?? workspace.window, let content = window.contentView else { return }
        workspace.peek.clearHoverAndUnpinned()
        self.family = family
        workspace.peek.setCard(.forks, isOpen: true)
        let anchor = FloatingAnchorView(frame: {
            if let view, let source = view.window {
                let onScreen = source.convertToScreen(view.convert(view.bounds, to: nil))
                return content.convert(window.convertFromScreen(onScreen), from: nil)
            }
            let point = atPointer ? content.convert(window.mouseLocationOutsideOfEventStream, from: nil)
                : CGPoint(x: content.bounds.midX, y: content.isFlipped ? Self.titleBottom : content.bounds.maxY - Self.titleBottom)
            return CGRect(origin: point, size: CGSize(width: 1, height: 1))
        }())
        anchor.autoresizingMask = content.isFlipped ? .maxYMargin : .minYMargin
        content.addSubview(anchor)
        self.anchor = anchor
        controller.anchor = anchor
        controller.options = FloatingCardOptions(edge: .below, alignment: alignment, staysWhileWorking: true)
        controller.update(content: AnyView(ForkTreeCard(
            workspace: workspace, resources: workspace.resources, paneTitles: workspace.paneTitles, sessionID: sessionID,
            changed: { [weak self] in self?.family = $0 }, close: { [weak self] in self?.close() })))
    }

    func close() {
        controller.update(content: nil)
        cleanUp()
    }

    /// Peek at a session the pointer rests on, as a sidebar row does.
    func rowHovered(_ id: String, _ hovering: Bool) {
        let pane = workspace.panes.first { $0.sessionID == id }
        // On screen already.
        if let pane, workspace.hasSessionPlace(pane.id) { return holdPeek(hovering) }
        guard let target = pane.map(workspace.peekTarget(for:))
            ?? workspace.resources.sessionHistory.historyByID[id].map(workspace.peekTarget(for:)) else { return holdPeek(hovering) }
        let place = controller.cardFrame.map(workspace.peekPlace(besideCard:)) ?? .besidePeek
        workspace.peek.rowHoverChanged(target, hovering: hovering, in: place)
    }

    /// The pointer is on a part of the tree beside Peek that has nothing else to show.
    func holdPeek(_ hovering: Bool) {
        guard !isOpen, let target = workspace.peek.target else { return }
        workspace.peek.rowHoverChanged(target, hovering: hovering, in: .besidePeek)
    }

    private func dismissed() {
        if let family, let event = NSApp.currentEvent, event.type == .leftMouseDown {
            closing = (event.eventNumber, family)
        }
        cleanUp()
    }

    private func cleanUp() {
        anchor?.removeFromSuperview()
        anchor = nil
        guard family != nil else { return }
        family = nil
        workspace.peek.setCard(.forks, isOpen: false)
        workspace.peek.rowsClosed()
        // Closed because the user went to another window or app.
        if workspace.window?.isKeyWindow != true { workspace.windowStoppedViewing() }
    }
}

/// Opens a session's fork family from beside its title. Nothing for a session without one.
struct ForkTreeButton: View {
    @ObservedObject var workspace: Workspace
    /// The relatives' activity comes from these.
    @ObservedObject var resources: Workspace.Resources
    @ObservedObject var pane: SessionPane
    @State private var hovered = false
    @State private var anchor = ForkTreeAnchor.Holder()

    var body: some View {
        if let id = pane.sessionID, let family = ForkFamilies(workspace.rowFacts).family(of: id) {
            Button {
                if pane.id != workspace.selected { workspace.focusSessionColumn(pane) }
                workspace.forkTree.toggle(for: id, from: anchor.view)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: ForkTree.symbol).font(.system(size: 10.5, weight: .medium))
                    Text("\(family.count)")
                        .font(.system(size: 11, weight: .medium, design: .rounded)).monospacedDigit()
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .frame(height: 20)
                .background {
                    RoundedRectangle(cornerRadius: ChromeStyle.titleBarCornerRadius, style: .continuous)
                        .fill(Color.primary.opacity(hovered ? 0.1 : 0.05))
                }
                .overlay(alignment: .topTrailing) { dot(family.activity(besides: id)) }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(false)
            .fixedSize()
            .onHover { hovered = $0 }
            .background(ForkTreeAnchor(holder: anchor) { workspace.forkTree.register($0, for: id) })
            .help(ShortcutStore.shared.help(help(family, id), .showForks))
            .accessibilityLabel(ForkTree.name)
            .accessibilityValue(help(family, id))
        }
    }

    private func help(_ family: ForkFamily, _ id: String) -> String {
        let status = switch family.activity(besides: id) {
        case .waiting: ", one needs you"
        case .running: ", one is running"
        default: ""
        }
        return "Fork family: \(family.count) sessions\(status)"
    }

    /// Over the button's corner, so it takes no width as relatives start and finish.
    @ViewBuilder private func dot(_ activity: SessionPane.Activity) -> some View {
        if activity == .waiting || activity == .running {
            Circle()
                .fill(activity == .waiting ? Color.pcodeAttention : Color.accentColor)
                .frame(width: 5, height: 5)
                .offset(x: 1, y: -1)
                .accessibilityHidden(true)
        }
    }
}

/// The AppKit view behind a button, for the tree to hang from.
struct ForkTreeAnchor: NSViewRepresentable {
    final class Holder { weak var view: NSView? }

    let holder: Holder
    var register: (NSView) -> Void = { _ in }

    private final class Marker: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> NSView { Marker() }

    func updateNSView(_ view: NSView, context: Context) {
        holder.view = view
        register(view)
    }
}

/// The tree: every session of the family, whatever the sidebar shows. Opening one leaves it up.
struct ForkTreeCard: View {
    @ObservedObject var workspace: Workspace
    /// Activity comes from these.
    @ObservedObject var resources: Workspace.Resources
    @ObservedObject var paneTitles: PaneTitleSignal
    /// The one it was opened for.
    let sessionID: String
    /// The session Peek shows, for the tree beside it. That one leaves the keyboard alone.
    var peeked: String?
    var changed: (ForkFamily) -> Void = { _ in }
    var close: () -> Void = {}

    /// By session, since a new fork moves the rows.
    @State private var focused: String?
    @State private var pointer = CardPointer()
    @State private var hovered: String?
    @State private var pointerInside = false

    static let width: CGFloat = 340
    private static let rowHeight: CGFloat = 26
    private static let maxRows = 12

    var body: some View {
        let family = ForkFamilies(workspace.rowFacts).family(of: sessionID)
        let members = family?.members ?? []
        let choices = members.filter { $0.presence != .deleted }
        let current = workspace.selectedPane?.sessionID
        let list = VStack(alignment: .leading, spacing: 6) {
            CardHeader(icon: ForkTree.symbol, title: ForkTree.name) { EmptyView() }
            CardDivider()
            ScrollViewReader { scroll in
                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        ForEach(members) { member in
                            Row(
                                workspace: workspace, member: member, isCurrent: member.id == current,
                                highlighted: (focused ?? peeked) == member.id, open: { open(member) })
                                .frame(height: Self.rowHeight)
                                .id(member.id)
                                .onContinuousHover { phase in
                                    switch phase {
                                    case .active:
                                        guard pointer.moved(to: NSEvent.mouseLocation) else { return }
                                        focused = member.id
                                        hover(member.id)
                                    case .ended:
                                        guard hovered == member.id else { return }
                                        if peeked != nil { focused = nil }
                                        hover(nil)
                                    }
                                }
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: CGFloat(min(max(members.count, 1), Self.maxRows)) * Self.rowHeight)
                .onChange(of: focused) { _, id in
                    if let id { scroll.scrollTo(id) }
                }
            }
        }
        .padding(FloatingCard.padding)
        .frame(width: Self.width)
        Group {
            if peeked != nil {
                list.onHover { inside in
                    pointerInside = inside
                    workspace.peek.hoveringTree = inside
                    if hovered == nil { workspace.forkTree.holdPeek(inside) }
                }
                .onDisappear {
                    // Taken away under the pointer: nothing will say that it left.
                    guard pointerInside else { return }
                    pointerInside = false
                    workspace.peek.hoveringTree = false
                    if hovered == nil { workspace.forkTree.holdPeek(false) } else { hover(nil) }
                }
            } else {
                list.cardMenuKeyboard(
                    count: choices.count,
                    focused: Binding(
                        get: { choices.firstIndex { $0.id == focused } },
                        set: { focused = $0.map { choices[$0].id } }),
                    start: choices.firstIndex { $0.id == current },
                    onAccept: { index in
                        if let info = workspace.rowFacts.savedForks.archived[choices[index].id] {
                            workspace.restore(info: info)
                        } else {
                            open(choices[index])
                        }
                    })
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(ForkTree.name)
        .onAppear { pointer.reset(to: NSEvent.mouseLocation) }
        .onChange(of: family) { _, family in
            if let family { changed(family) } else { close() }
        }
        // Gone to some other session, so the tree is about nothing on screen. A session
        // that is just starting has no id yet.
        .onChange(of: current) { _, current in
            if let current, family?.contains(current) == false { close() }
        }
    }

    private func hover(_ id: String?) {
        guard hovered != id else { return }
        if let hovered { workspace.forkTree.rowHovered(hovered, false) }
        hovered = id
        if let id {
            workspace.forkTree.rowHovered(id, true)
        } else if pointerInside {
            workspace.forkTree.holdPeek(true)
        }
    }

    private func open(_ member: ForkFamily.Member) {
        guard member.canOpen else { return }
        // Beside the drawer a click grows Peek into the conversation, as on a sidebar row.
        if peeked == nil { workspace.peek.dismiss(restoreFocus: false) }
        let row = workspace.panes.first { $0.sessionID == member.id }.map(SidebarRow.pane)
            ?? resources.sessionHistory.historyByID[member.id].map(SidebarRow.recent)
        if NSEvent.modifierFlags.contains(.command), let row {
            workspace.openAlongside(row)
        } else {
            workspace.openForkRelative(member.id)
        }
    }

    private struct Row: View {
        let workspace: Workspace
        let member: ForkFamily.Member
        let isCurrent: Bool
        let highlighted: Bool
        let open: () -> Void
        @Environment(\.pcodeCardStyle) private var style

        var body: some View {
            HStack(spacing: 10) {
                Button(action: open) { label }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .accessibilityLabel([member.title, isCurrent ? "viewing" : nil, member.status]
                        .compactMap { $0 }.joined(separator: ", "))
                    .accessibilityAddTraits(isCurrent ? .isSelected : [])
                if member.presence == .archived, let info = workspace.rowFacts.savedForks.archived[member.id] {
                    Button("Restore") { workspace.restore(info: info) }
                        .buttonStyle(.plain)
                        .cardFont(.detail)
                        .foregroundStyle(.secondary)
                        .help("Put this session back in the sidebar")
                }
            }
            .padding(.trailing, 8)
            .background {
                if highlighted, member.presence != .deleted {
                    RoundedRectangle(cornerRadius: FloatingCard.rowRadius, style: .continuous)
                        .fill(style?.palette.selection.color ?? Color.accentColor.opacity(0.2))
                }
            }
        }

        private var label: some View {
            HStack(spacing: 6) {
                if member.layout.isNested {
                    SidebarForkRail(
                        depth: member.layout.depth, isFirstSibling: member.layout.isFirstSibling,
                        isLastSibling: member.layout.isLastSibling,
                        ancestorHasMoreSiblings: member.layout.ancestorHasMoreSiblings, topInset: 0)
                }
                mark.frame(width: 12, height: 12)
                Text(member.title)
                    .cardFont(.body, weight: isCurrent ? .semibold : .regular)
                    .foregroundStyle(member.canOpen ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(member.title)
                Spacer(minLength: 8)
                Group {
                    if let status = member.status {
                        Text(status)
                    } else if let date = member.lastActive {
                        TimelineView(.periodic(from: .now, by: 60)) { context in
                            Text(TimeFormat.relative(date, now: context.date) ?? "")
                        }
                    }
                }
                .cardFont(.detail)
                .foregroundStyle(member.needsUser ? AnyShapeStyle(Color.pcodeAttention) : AnyShapeStyle(.secondary))
                .fixedSize()
                // Its place is Restore's in an archived row.
                if member.presence != .archived { CardCheckmark().opacity(isCurrent ? 1 : 0) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }

        @ViewBuilder private var mark: some View {
            if member.activity != .idle {
                ActivityIndicator(activity: member.activity, compact: true)
            } else if member.isUnread {
                UnreadDot()
            } else {
                Circle().strokeBorder(.tertiary, lineWidth: 1).frame(width: 6, height: 6)
            }
        }
    }
}

/// On a sidebar row outside Projects, whose folders draw the tree themselves.
struct ForkMarkButton: View {
    let mark: ForkMark
    let compact: Bool
    let open: (NSView?) -> Void
    @State private var hovered = false
    @State private var anchor = ForkTreeAnchor.Holder()

    var body: some View {
        Button { open(anchor.view) } label: {
            Image(systemName: ForkTree.symbol)
                .font(.system(size: compact ? 8 : 9, weight: .medium))
                .foregroundStyle(Color.primary.opacity(hovered ? 0.95 : 0.7))
                .frame(width: compact ? 15 : 16, height: compact ? 13 : 15)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(hovered ? 0.12 : 0)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovered = $0 }
        .background(ForkTreeAnchor(holder: anchor))
        .help([mark.parentTitle.map { "Forked from \($0)" }, "Show fork family"]
            .compactMap { $0 }.joined(separator: "\n"))
        .accessibilityLabel("Show Fork Family")
    }
}

/// The tree to the right of the sidebar's Peek drawer, for a session with relatives. After Peek
/// rather than before it, so Peek stays put from row to row and nothing lies on the way to it.
struct ForkTreeBesidePeek: View {
    let workspace: Workspace
    let sessionID: String?
    let placement: PeekPlacement
    @Environment(\.pcodePalette) private var palette

    var body: some View {
        if let drawer = placement.drawerWidth,
           placement.roomAfterDrawer >= PeekClearing.gap + ForkTreeCard.width + PeekPlacement.drawerInset,
           let sessionID, let family = ForkFamilies(workspace.rowFacts).family(of: sessionID) {
            ForkTreeCard(
                workspace: workspace, resources: workspace.resources, paneTitles: workspace.paneTitles,
                sessionID: sessionID, peeked: sessionID)
                // One tree while Peek goes from session to session of the family.
                .id(family.members.first?.id)
                .pcodeCardSurface(.appOrDefault(in: palette))
                .fixedSize()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .offset(x: PeekPlacement.drawerInset + drawer + PeekClearing.gap, y: PeekPlacement.drawerInset)
        }
    }
}
