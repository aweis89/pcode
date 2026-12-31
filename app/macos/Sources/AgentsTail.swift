import AppKit
import Combine
import SwiftUI

/// The running sub-agents, as the last thing in the transcript (`dev/session-display.md`,
/// "Sub-agents are participants"). Text streams in above them, so they are always where the
/// work is; scrolled away from, their header stays at the bottom edge.
struct AgentsTail: Equatable {
    /// The rows shown, in the order the agents were delegated.
    var rows: [ActiveAgents.Entry] = []
    /// Running agents with no row of their own.
    var hiddenCount = 0
    var questionCount = 0
    /// The lead is done, or does nothing but wait for these: they are all that is still going.
    var isLeadIdle = false

    /// Past this, the last row counts the rest.
    static let rowLimit = 4

    static let headerHeight: CGFloat = 28
    static let rowHeight: CGFloat = 24

    var count: Int { rows.count + hiddenCount }
    /// The first agent waiting for an answer. A waiting one always has a row, if there is room.
    var question: ActiveAgents.Entry? { rows.first { $0.question != nil } }

    var height: CGFloat {
        count == 0 ? 0 : Self.headerHeight + CGFloat(rows.count + (hiddenCount > 0 ? 1 : 0)) * Self.rowHeight
    }

    @MainActor
    static func build(agents: [InspectorAgentItem], isLeadBusy: Bool) -> AgentsTail {
        let running = agents.filter(\.isActive)
            .sorted { $0.createdSequence < $1.createdSequence }
            .map(ActiveAgents.entry)
        var tail = AgentsTail(isLeadIdle: !isLeadBusy)
        tail.questionCount = running.reduce(0) { $0 + ($1.question == nil ? 0 : 1) }
        guard running.count > rowLimit else {
            tail.rows = running
            return tail
        }
        // A question never hides behind the count: it takes the place of the last healthy row.
        let places = rowLimit - 1
        var shown = Array(running.indices.prefix(places))
        for index in running.indices.dropFirst(places) where running[index].question != nil {
            guard let healthy = shown.lastIndex(where: { running[$0].question == nil }) else { break }
            shown.remove(at: healthy)
            shown.append(index)
        }
        tail.rows = shown.sorted().map { running[$0] }
        tail.hiddenCount = running.count - tail.rows.count
        return tail
    }
}

/// What the section and its stuck header draw, and what their controls do.
@MainActor
final class AgentsTailModel: ObservableObject {
    @Published fileprivate(set) var tail = AgentsTail()
    @Published fileprivate(set) var theme: TranscriptTheme
    @Published fileprivate(set) var typography: TypographySnapshot
    /// The prose column in the transcript's viewport, for the stuck header.
    @Published fileprivate(set) var column = CGRect.zero
    /// Whether this view of the session can switch to an agent. Peek can't.
    @Published fileprivate(set) var canOpen = true
    fileprivate(set) weak var pane: SessionPane?
    fileprivate var jumpToLatest: () -> Void = {}

    init(theme: TranscriptTheme, typography: TypographySnapshot) {
        self.theme = theme
        self.typography = typography
    }

    func show(_ id: String) {
        if canOpen { pane?.showActiveAgent(id) }
    }

    func showAll() {
        if canOpen { pane?.showAgentOverview(in: pane?.commandWorkspace) }
    }
}

/// Keeps the section of one transcript up to date and its header at the edge.
@MainActor
final class AgentsTailController {
    let model: AgentsTailModel
    private unowned let scrollView: TranscriptScrollView
    private var subscription: AnyCancellable?
    private var section: NSView?
    private var stuckHeader: StuckHeaderView?
    /// The header stands at the bottom edge, with Latest on it.
    private(set) var isStuck = false
    var onStuckChange: (() -> Void)?

    private var document: TranscriptDocumentView { scrollView.transcriptDocumentView }

    init(scrollView: TranscriptScrollView) {
        self.scrollView = scrollView
        let document = scrollView.transcriptDocumentView
        model = AgentsTailModel(theme: document.theme, typography: document.typography)
        model.jumpToLatest = { [weak scrollView] in scrollView?.jumpToBottomPressed() }
    }

    func follow(_ pane: SessionPane?) {
        guard model.pane !== pane || subscription == nil else { return sync() }
        model.pane = pane
        guard let pane, !pane.composer.isConductor else {
            subscription = nil
            return sync()
        }
        subscription = pane.agentsStore.$agents.map { _ in () }
            .merge(with: pane.composer.objectWillChange.map { _ in () })
            // Both publish before they change.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.sync() }
        sync()
    }

    func setCanOpen(_ canOpen: Bool) {
        guard model.canOpen != canOpen else { return }
        // This runs inside a SwiftUI update.
        DispatchQueue.main.async { [model] in
            if model.canOpen != canOpen { model.canOpen = canOpen }
        }
    }

    func sync() {
        guard let pane = model.pane, !pane.composer.isConductor else { return show(AgentsTail()) }
        let session = pane.composer
        show(.build(
            agents: pane.agentsStore.agents,
            isLeadBusy: session.isTurnRunning && !session.state.isOnlyMCPWork
                && !session.state.isWaitingOnAgents))
    }

    func show(_ tail: AgentsTail) {
        if model.theme != document.theme { model.theme = document.theme }
        if model.typography != document.typography { model.typography = document.typography }
        guard model.tail != tail else { return }
        if tail.count > 0, section == nil {
            let host = NSHostingView(rootView: AgentsTailView(model: model))
            host.sizingOptions = []
            section = host
            document.installAgentsTail(host)
        }
        model.tail = tail
        document.setAgentsTailHeight(tail.height)
        document.setAgentsCarryTurn(tail.count > 0 && tail.isLeadIdle)
        place()
    }

    /// The section moved, or the transcript scrolled or was laid out around it.
    func place() {
        let clip = scrollView.contentView.bounds, insets = scrollView.contentInsets
        let visibleBottom = clip.maxY - insets.bottom
        // Following, the end is on its way into view, and nothing needs to stand in for it.
        let stuck: Bool = {
            guard scrollView.isContentVisible, let top = document.agentsTailTop,
                  document.following.mode != .pinnedToBottom, clip.height > insets.top + insets.bottom
            else { return false }
            return top + AgentsTail.headerHeight > visibleBottom + 0.5
        }()
        if stuck {
            let view = stuckHeader ?? {
                let view = StuckHeaderView(rootView: StuckAgentsHeader(model: model))
                view.sizingOptions = []
                scrollView.addSubview(view)
                stuckHeader = view
                return view
            }()
            let viewport = scrollView.contentView.frame
            let height = AgentsTail.headerHeight + StuckAgentsHeader.fade
            let bottom = insets.bottom
            let frame = CGRect(
                x: viewport.minX,
                y: scrollView.isFlipped ? viewport.maxY - bottom - height : viewport.minY + bottom,
                width: viewport.width, height: height)
            if view.frame != frame { view.frame = frame }
            let column = document.agentsTailColumn
            if model.column != column { model.column = column }
            view.column = column
        }
        stuckHeader?.isHidden = !stuck
        guard stuck != isStuck else { return }
        isStuck = stuck
        onStuckChange?()
    }
}

/// Only the header itself takes clicks; the text dissolving above it stays selectable.
private final class StuckHeaderView: NSHostingView<StuckAgentsHeader> {
    var column = CGRect.zero

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        let y = isFlipped ? local.y : bounds.height - local.y
        guard y >= StuckAgentsHeader.fade, local.x >= column.minX, local.x <= column.maxX else { return nil }
        return super.hitTest(point)
    }
}

// MARK: - In the document

/// The section's view and where it stands in the document.
struct AgentsTailSlot {
    fileprivate(set) var view: NSView?
    fileprivate(set) var height: CGFloat = 0
    /// Where the section starts, while it shows.
    fileprivate(set) var top: CGFloat?

    fileprivate static let gap: CGFloat = 8
    /// The most room rows above may give up without the section moving up after them: the live
    /// heading and a call or two, whose place the next text takes a moment later.
    fileprivate static let holdLimit: CGFloat = 80
}

/// The section stands below everything else. Like the result it is laid out in the bottom
/// padding, so what changes in it can never move answer text.
extension TranscriptDocumentView {
    var agentsTailView: NSView? { agentsTailSlot.view }
    var agentsTailTop: CGFloat? { agentsTailSlot.top }

    var agentsTailRoom: CGFloat {
        agentsTailSlot.height > 0 && !hidesRowsBelowEdit ? agentsTailSlot.height + AgentsTailSlot.gap : 0
    }

    /// The prose column, in the section's and the viewport's coordinates.
    var agentsTailColumn: CGRect {
        let column = columnMetrics(forAvailableWidth: max(bounds.width, enclosingScrollView?.contentView.bounds.width ?? 0))
        let inset = ProseRowView.textInsetX
        return CGRect(x: column.originX + inset, y: 0, width: max(0, column.proseWidth - inset * 2), height: 0)
    }

    func installAgentsTail(_ view: NSView) {
        agentsTailSlot.view?.removeFromSuperview()
        agentsTailSlot.view = view
        view.isHidden = agentsTailRoom == 0
        addSubview(view)
    }

    func setAgentsTailHeight(_ height: CGFloat) {
        guard abs(height - agentsTailSlot.height) > 0.5 else { return }
        agentsTailSlot.height = height
        updateFooterLayout(mayGlide: true)
    }

    func positionAgentsTail() {
        guard let view = agentsTailSlot.view else { return }
        defer { onAgentsTailPlaced?() }
        guard agentsTailRoom > 0 else {
            agentsTailSlot.top = nil
            view.isHidden = true
            return
        }
        let height = agentsTailSlot.height
        let natural = layoutEngine.totalHeight - Self.baseBottomPadding - height
        var top = natural
        // The document keeps the height a shrink left for as long as it is in view, so there is
        // room to stay put, also once the reader scrolls.
        if isTurnLive, let last = agentsTailSlot.top,
           last > natural, last - natural <= AgentsTailSlot.holdLimit {
            top = max(natural, min(last, frame.height - Self.baseBottomPadding - height))
        }
        agentsTailSlot.top = top
        let column = agentsTailColumn
        let frame = CGRect(x: column.minX, y: top, width: column.width, height: height)
        if view.frame != frame { view.frame = frame }
        view.isHidden = false
    }
}

// MARK: - Views

struct AgentsTailView: View {
    @ObservedObject var model: AgentsTailModel
    @State private var width: CGFloat = 0

    /// Where the guide's branches end and the rows start.
    static let indent: CGFloat = 20

    var body: some View {
        let tail = model.tail
        VStack(alignment: .leading, spacing: 0) {
            if tail.count > 0 {
                AgentsTailHeader(model: model, isStuck: false)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(tail.rows) { entry in
                        AgentsTailRow(model: model, entry: entry, width: width)
                    }
                    if tail.hiddenCount > 0 { more(tail.hiddenCount) }
                }
                .padding(.leading, Self.indent)
                .background(alignment: .topLeading) { guide(tail) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
        .agentsTailStyle(model)
    }

    private func more(_ count: Int) -> some View {
        Button { model.showAll() } label: {
            Text(verbatim: "\(count) more")
                .foregroundStyle(Color(nsColor: ToolRowHeader.primaryColor(model.theme)))
                .frame(maxWidth: .infinity, minHeight: AgentsTail.rowHeight, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(AgentsTailButtonStyle(theme: model.theme))
        .disabled(!model.canOpen)
        .accessibilityLabel("\(count) more sub-agents")
        .help("Show all sub-agents")
    }

    /// The rows branch off one line, like the calls under the live heading. The branch to a
    /// question is drawn over it in orange.
    private func guide(_ tail: AgentsTail) -> some View {
        let last = tail.rows.count - (tail.hiddenCount > 0 ? 0 : 1)
        return ZStack(alignment: .topLeading) {
            AgentsTailBranch(row: last)
                .stroke(Color(nsColor: ToolRowHeader.separatorColor(model.theme)), lineWidth: 1)
            ForEach(0..<max(0, last), id: \.self) { row in
                AgentsTailBranch(row: row, isWhole: false)
                    .stroke(Color(nsColor: ToolRowHeader.separatorColor(model.theme)), lineWidth: 1)
            }
            if let asking = tail.rows.lastIndex(where: { $0.question != nil }) {
                AgentsTailBranch(row: asking).stroke(Color.pcodeAttention, lineWidth: 1.5)
            }
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// From under the header down to `row`, or only the turn into it.
private struct AgentsTailBranch: Shape {
    let row: Int
    var isWhole = true
    private static let x: CGFloat = 3.5, end: CGFloat = 14, radius: CGFloat = 6

    func path(in rect: CGRect) -> Path {
        let y = (CGFloat(row) + 0.5) * AgentsTail.rowHeight + 0.5
        var path = Path()
        path.move(to: CGPoint(x: Self.x, y: isWhole ? -2 : y - Self.radius))
        path.addLine(to: CGPoint(x: Self.x, y: y - Self.radius))
        path.addQuadCurve(to: CGPoint(x: Self.x + Self.radius, y: y), control: CGPoint(x: Self.x, y: y))
        path.addLine(to: CGPoint(x: Self.end, y: y))
        return path
    }
}

private struct AgentsTailRow: View {
    @ObservedObject var model: AgentsTailModel
    let entry: ActiveAgents.Entry
    let width: CGFloat

    var body: some View {
        let theme = model.theme
        let asks = entry.question != nil
        let identity = AgentModelPresentation.parse(entry.model)
        Button { model.show(entry.id) } label: {
            HStack(spacing: 7) {
                AgentsTailMark(identity: identity, asks: asks, isDark: theme.isDark)
                Text(verbatim: entry.title)
                    .foregroundStyle(Color(nsColor: ToolRowHeader.primaryColor(theme, running: true)))
                    .truncationMode(.tail)
                    // What it asks matters more than the rest of a long task.
                    .pcodeIdealWidth(atMost: max(80, width * (asks ? 0.34 : 0.5)))
                    .layoutPriority(1)
                Text(verbatim: entry.question ?? entry.operation)
                    .foregroundStyle(asks ? Color.pcodeAttention : Color(nsColor: ToolRowHeader.primaryColor(theme)))
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if asks, model.canOpen {
                    Text("Answer ›").fontWeight(.medium).foregroundStyle(Color.pcodeAttention).fixedSize()
                } else {
                    if width >= 520, let model = entry.model {
                        Text(verbatim: WorkerIdentity.shortName(model))
                            .foregroundStyle(Color(nsColor: ToolRowHeader.secondaryColor(theme))).fixedSize()
                    }
                    if let startedAt = entry.startedAt {
                        LiveClockLabel(startedAt: startedAt, color: ToolRowHeader.primaryColor(theme)) {
                            ComposerStatus.liveClock($0)
                        }
                        // As wide as most get, so the names beside them end on one edge.
                        .frame(minWidth: 50, alignment: .trailing)
                    }
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: AgentsTail.rowHeight, maxHeight: AgentsTail.rowHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(AgentsTailButtonStyle(theme: theme))
        .disabled(!model.canOpen)
        .help(entry.tooltip(now: .now))
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(asks
            ? "\(entry.title), asks: \(entry.question ?? "")"
            : [entry.title, entry.operation, identity?.modelName].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(asks ? "Opens the sub-agent to answer it" : "Opens the sub-agent")
        .accessibilityAction { model.show(entry.id) }
    }
}

private struct AgentsTailMark: View {
    let identity: AgentModelPresentation?
    let asks: Bool
    let isDark: Bool

    var body: some View {
        if let icon = DelegateModelBadgeView.providerIcon(identity) {
            Image(nsImage: icon).renderingMode(.template)
                .foregroundStyle(asks ? Color.pcodeAttention : identity?.palette.tint(isDark: isDark) ?? .secondary)
                .frame(width: 12)
                .accessibilityHidden(true)
        }
    }
}

/// "Meanwhile · 3 agents · 1 needs you". Stuck to the edge it names the question itself, since
/// the row that asks it is out of sight, and leads back down.
private struct AgentsTailHeader: View {
    @ObservedObject var model: AgentsTailModel
    let isStuck: Bool

    var body: some View {
        let tail = model.tail, theme = model.theme
        let quiet = Color(nsColor: ToolRowHeader.primaryColor(theme))
        HStack(spacing: 8) {
            if isStuck, let entry = tail.question {
                Button { model.show(entry.id) } label: {
                    HStack(spacing: 7) {
                        AgentsTailMark(identity: .parse(entry.model), asks: true, isDark: theme.isDark)
                        Text(verbatim: "\(entry.title): \(entry.question ?? "")")
                            .foregroundStyle(Color.pcodeAttention).truncationMode(.tail)
                        if tail.count > 1 {
                            Text(verbatim: "· \(tail.count - 1) more").foregroundStyle(quiet).fixedSize()
                        }
                    }
                    .frame(minHeight: 22).contentShape(Rectangle())
                }
                .buttonStyle(AgentsTailButtonStyle(theme: theme))
                .disabled(!model.canOpen)
                .help("Answer \(entry.title)")
            } else {
                Button { model.showAll() } label: {
                    HStack(spacing: 0) {
                        if tail.isLeadIdle {
                            MinimalArcSpinner(primary: .pcodeRunning, secondary: .pcodeRunningTrail)
                                .frame(width: 12, height: 12).padding(.trailing, 7)
                        }
                        Text(tail.isLeadIdle ? "Still running" : "Meanwhile")
                            .foregroundStyle(Color(nsColor: ToolRowHeader.primaryColor(theme, running: true)))
                        Text(verbatim: tail.count == 1 ? " · 1 agent" : " · \(tail.count) agents").foregroundStyle(quiet)
                        if tail.questionCount > 0 {
                            Text(verbatim: " · \(tail.questionCount) need\(tail.questionCount == 1 ? "s" : "") you")
                                .foregroundStyle(Color.pcodeAttention)
                        }
                    }
                    .fixedSize().frame(minHeight: 22).contentShape(Rectangle())
                }
                .buttonStyle(AgentsTailButtonStyle(theme: theme))
                .disabled(!model.canOpen)
                .help("Show all sub-agents")
                .quickCornerBadge(.app(.nextAgent), in: model.canOpen ? model.pane?.commandWorkspace : nil, pane: model.pane)
            }
            Spacer(minLength: 8)
            if isStuck {
                Button { model.jumpToLatest() } label: {
                    HStack(spacing: 4) {
                        Text("Latest")
                        Image(systemName: "arrow.down").font(.system(size: 9, weight: .semibold)).accessibilityHidden(true)
                    }
                    .foregroundStyle(Color(nsColor: ToolRowHeader.primaryColor(theme, running: true)))
                    .fixedSize().frame(minHeight: 22).contentShape(Rectangle())
                }
                .buttonStyle(AgentsTailButtonStyle(theme: theme))
                .help("Jump to the latest")
            } else if model.canOpen {
                Button { model.showAll() } label: {
                    Text("All agents ›").foregroundStyle(quiet).fixedSize()
                        .frame(minHeight: 22).contentShape(Rectangle())
                }
                .buttonStyle(AgentsTailButtonStyle(theme: theme))
                .disabled(!model.canOpen)
                .accessibilityLabel("Show all sub-agents")
            }
        }
        .lineLimit(1)
        .frame(height: AgentsTail.headerHeight)
    }
}

private struct StuckAgentsHeader: View {
    @ObservedObject var model: AgentsTailModel
    /// How far above the header the text dissolves.
    static let fade: CGFloat = 24

    var body: some View {
        let background = Color(nsColor: model.theme.background)
        VStack(spacing: 0) {
            LinearGradient(colors: [background.opacity(0), background], startPoint: .top, endPoint: .bottom)
                .frame(height: Self.fade)
            AgentsTailHeader(model: model, isStuck: true)
                .frame(width: max(0, model.column.width))
                .padding(.leading, model.column.minX)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(background)
        }
        .agentsTailStyle(model)
    }
}

/// Text that lights up under the pointer, with room for the light around it.
private struct AgentsTailButtonStyle: ButtonStyle {
    let theme: TranscriptTheme

    func makeBody(configuration: Configuration) -> some View { Label(configuration: configuration, theme: theme) }

    private struct Label: View {
        let configuration: Configuration
        let theme: TranscriptTheme
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .background {
                    RoundedRectangle(cornerRadius: ToolRowHeader.hugCornerRadius)
                        .fill(Color(nsColor: theme.foreground).opacity(!isEnabled ? 0 : configuration.isPressed ? 0.1 : isHovered ? 0.05 : 0))
                        .padding(.horizontal, -4)
                }
                .onHover { isHovered = $0 }
        }
    }
}

private extension View {
    @MainActor func agentsTailStyle(_ model: AgentsTailModel) -> some View {
        font(Font(ToolRowHeader.labelFont(model.typography)))
            .environment(\.colorScheme, model.theme.isDark ? .dark : .light)
            .pcodePalette(model.theme.palette)
    }
}
