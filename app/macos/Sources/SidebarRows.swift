import AppKit
import Combine
import GhosttyKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// A turn running: a soft accent center dot with a thin orbiting arc, distinct
/// in both color and motion from the settled idle and failure marks. Fills its frame; the center dot is 40% of it (~4.8pt in
/// a 12pt slot) so the orbiting arc reads cleanly.
///
/// The arc says the turn is open; a solid center says updates are arriving. `quiet` hollows
/// the center, without a warning colour: silence isn't a fault.
struct RunningDot: View {
    var quiet = false
    @Environment(\.pcodeWindowOnScreen) private var onScreen

    var body: some View {
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height)
            ZStack {
                // A Core Animation spin over a cached CGImage: the render server turns it
                // with zero offscreen masking, 30fps active, 10fps inactive, paused when hidden.
                RunningArc(onScreen: onScreen)
                if quiet {
                    Circle()
                        .strokeBorder(Color.pcodeRunning.opacity(0.85), lineWidth: 1.2)
                        .frame(width: side * 0.42, height: side * 0.42)
                } else {
                    Circle()
                        .fill(Color.pcodeRunning.opacity(0.85))
                        .frame(width: side * 0.4, height: side * 0.4)
                }
            }
            .frame(width: side, height: side)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .help(SidebarStatus.runningLabel(quiet: quiet))
    }
}

/// The running dot's orbiting arc: a cached tapered-arc `CGImage` spun by a window-aware
/// `CABasicAnimation` so neither the main thread nor WindowServer mask passes run per frame.
private struct RunningArc: NSViewRepresentable {
    let onScreen: Bool

    func makeNSView(context: Context) -> ArcView {
        let view = ArcView()
        view.setEnvironmentOnScreen(onScreen)
        return view
    }

    func updateNSView(_ nsView: ArcView, context: Context) {
        nsView.setEnvironmentOnScreen(onScreen)
    }

    static func dismantleNSView(_ nsView: ArcView, coordinator: ()) {
        nsView.teardown()
    }

    final class ArcView: NSView {
        static let period: CFTimeInterval = 1.5
        static let lineWidth: CGFloat = 1.2
        static let sweep: CGFloat = 0.32
        private static let spinKey = "pcode.running.spin"
        private let spinner = CALayer()
        private var animationController: RepeatingAnimationController?

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            // Clockwise from 3 o'clock with y pointing down, like SwiftUI's Circle().trim.
            spinner.isGeometryFlipped = true
            spinner.contentsGravity = .resizeAspect
            layer?.addSublayer(spinner)

            animationController = RepeatingAnimationController(
                layer: spinner,
                key: Self.spinKey,
                activeFrameRate: CAFrameRateRange(minimum: 10, maximum: 30, preferred: 30),
                inactiveFrameRate: CAFrameRateRange(minimum: 5, maximum: 10, preferred: 10),
                makeAnimation: { _ in
                    let spin = CABasicAnimation(keyPath: "transform.rotation.z")
                    spin.fromValue = 0
                    spin.toValue = 2 * Double.pi
                    spin.duration = Self.period
                    spin.repeatCount = .infinity
                    spin.isRemovedOnCompletion = false
                    // Every dot shares one phase, as the clock-driven version did.
                    spin.beginTime = 0
                    spin.timeOffset = CACurrentMediaTime().truncatingRemainder(dividingBy: Self.period)
                    return spin
                }
            )
            animationController?.setRequested(true)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        deinit {
            NotificationCenter.default.removeObserver(self)
            let controller = animationController
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    controller?.detach()
                }
            }
        }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func setEnvironmentOnScreen(_ onScreen: Bool) {
            animationController?.setEnvironmentVisible(onScreen)
        }

        func teardown() {
            NotificationCenter.default.removeObserver(self)
            animationController?.detach()
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let side = min(bounds.width, bounds.height)
            let square = CGRect(x: (bounds.width - side) / 2, y: (bounds.height - side) / 2, width: side, height: side)
            spinner.bounds = CGRect(origin: .zero, size: square.size)
            spinner.position = CGPoint(x: square.midX, y: square.midY)
            CATransaction.commit()
            refreshArcImage()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            refreshArcImage()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(
                self, name: NSColor.systemColorsDidChangeNotification, object: nil)
            if window != nil {
                // The system accent can change under us; keep the arc matching the center dot.
                NotificationCenter.default.addObserver(
                    self, selector: #selector(systemColorsChanged),
                    name: NSColor.systemColorsDidChangeNotification, object: nil)
            }
            animationController?.attach(to: window)
            refreshArcImage()
        }

        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            refreshArcImage()
        }

        @objc private func systemColorsChanged() { refreshArcImage() }

        private func refreshArcImage() {
            let side = min(bounds.width, bounds.height)
            guard side > 1 else { return }
            let scale = DisplayScale.of(self)
            var accentNS = NSColor.pcodeRunning
            effectiveAppearance.performAsCurrentDrawingAppearance {
                accentNS = NSColor.pcodeRunning.usingColorSpace(.sRGB) ?? NSColor.pcodeRunning
            }
            let head = TaperedArcImageCache.RGBA(accentNS)
            let tail = TaperedArcImageCache.RGBA(accentNS.withAlphaComponent(0))
            let mid = TaperedArcImageCache.RGBA(accentNS.withAlphaComponent(0.5))
            let img = TaperedArcImageCache.image(
                side: side,
                scale: scale,
                inset: 0,
                lineWidth: Self.lineWidth,
                startFrac: 0,
                endFrac: Self.sweep,
                startColor: tail,
                midColor: mid,
                endColor: head
            )
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            spinner.contentsScale = scale
            spinner.contents = img
            CATransaction.commit()
        }
    }
}

/// Sits outside the hover overlay so it won't move or turn into Archive
/// when the pointer reaches it. The leading activity mark stays independent.
/// Icon only, so the title keeps the width; the status, PR number and reason
/// are in the tooltip and accessibility label.
struct SidebarReviewButton: View {
    let badge: SidebarRowProps.ReviewBadge
    var compact = false
    /// Dismisses a warning, else opens the review.
    let action: () -> Void
    @State private var hovered = false

    init(badge: SidebarRowProps.ReviewBadge, compact: Bool = false, action: @escaping () -> Void) {
        self.badge = badge
        self.compact = compact
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: hovered && badge.isWarning ? "xmark.circle.fill" : Self.symbol(for: badge.status))
                .font(.system(size: compact ? 9.5 : 11, weight: .medium))
                .foregroundStyle(badge.status.tint)
                .frame(width: compact ? 13 : SidebarRowLayout.reviewButtonWidth, height: compact ? 14 : 16)
                // A wider hit area than the glyph, without widening the row layout.
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
                .padding(.horizontal, -4)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovered = $0 }
        .help("\(badge.help)\n\(badge.isWarning ? "Click to dismiss" : "Click to inspect change")")
        .accessibilityLabel(badge.help)
    }

    /// Without its label the badge is just a glyph, so it avoids the ones the
    /// leading attention mark (triangle, raised hand) and the schedule clock use.
    static func symbol(for status: WorkSnapshot.Status) -> String {
        switch status {
        case .blocked: return "exclamationmark.octagon.fill"
        case .waiting: return "hourglass"
        case .manual: return "person.crop.circle.badge.questionmark"
        case .done, .review, .unverified: return status.symbol
        }
    }
}

/// A row's `notify_user` mark, which a click dismisses.
private struct SidebarAttentionButton: View {
    let attention: SessionAttention
    let compact: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Group {
                if hovered {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: compact ? 9 : 10.5, weight: .semibold))
                        .foregroundStyle(attention.tintColor)
                } else {
                    ActivityIndicator(activity: .waiting, attention: attention, compact: compact)
                }
            }
            // A wider hit area than the glyph, without widening the row layout.
            .padding(4)
            .contentShape(Rectangle())
            .padding(-4)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovered = $0 }
        .help("\(attention.statusHelp)\nClick to dismiss")
        .accessibilityLabel("Dismiss \(attention.statusHelp)")
    }
}

struct PaneRow<Actions: View>: View {
    @ObservedObject var pane: SessionPane
    var info: SessionInfo?
    var activity: SessionPane.Activity
    var runningCommands = 0
    var quiet = false
    var failureHelp: String? = nil
    var attention: SessionAttention? = nil
    var onDismissAttention: (() -> Void)? = nil
    var traffic: SessionTraffic.Cue? = nil
    var reviewButton: SidebarReviewButton? = nil
    var now: Date = Date()
    var activitySince: Date? = nil
    var folderName: String? = nil
    var folderPath: String? = nil
    var isSelected = false
    var isPeeked = false
    var isPinned = false
    var scheduleTitle: String? = nil
    var forkEntry: SidebarForkTree.Entry? = nil
    var flatSection: SidebarFlatSectionKind? = nil
    var titleDetail: String? = nil
    var forkLink: SidebarForkLink? = nil
    var onOpenFork: ((String) -> Void)? = nil
    var forkSpotlight: ForkSpotlight? = nil
    var onSelect: () -> Void
    var onOpenSandbox: (() -> Void)? = nil
    var onTogglePin: (() -> Void)? = nil
    var onToggleForkCollapse: (() -> Void)? = nil
    var onMarkRead: (() -> Void)? = nil
    var onArchive: (() -> Void)? = nil
    var doneAction: DoneAction? = nil
    var onDone: (() -> Void)? = nil
    var onHoverChange: ((Bool) -> Void)? = nil
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        if pane.isBlank {
            DraftPaneRow(
                draft: pane.composer.draftTitle,
                folderName: folderName,
                folderPath: folderPath,
                flatSection: flatSection,
                isSelected: isSelected,
                isPeeked: isPeeked,
                onSelect: onSelect,
                onHoverChange: onHoverChange,
                actions: actions)
        } else {
            let title = SidebarRowFacts.displayTitle(paneTitle: pane.title, savedLabel: pane.savedLabel(saved: info))
            let responseDate = pane.lastResponseDate(saved: info)
            let effectiveNow = SidebarRowProps.effectiveNow(
                clockNow: now, responseDate: responseDate, activitySince: activitySince)
            let age = flatSection != nil || folderName != nil
                ? SidebarRowProps.timing(
                    activity: activity, since: activitySince, updated: responseDate, now: effectiveNow)
                : TimeFormat.relative(responseDate, now: effectiveNow)
            SessionRow(
                title: title,
                subtitle: SidebarRowProps.subtitle(project: folderName, age: age),
                folderName: folderName,
                folderPath: folderPath,
                ageText: age,
                activity: activity,
                runningCommands: runningCommands,
                quiet: quiet,
                failureHelp: failureHelp,
                attention: attention,
                onDismissAttention: onDismissAttention,
                traffic: traffic,
                reviewButton: reviewButton,
                unread: pane.unseen,
                isSelected: isSelected,
                isPeeked: isPeeked,
                isPinned: isPinned,
                scheduleTitle: scheduleTitle,
                sandboxUse: pane.guiSandboxUse,
                onOpenSandbox: onOpenSandbox ?? {
                    onSelect()
                    pane.inspectorState.selectTab(.gui)
                },
                forkEntry: forkEntry,
                flatSection: flatSection,
                titleDetail: titleDetail,
                forkLink: forkLink,
                onOpenFork: onOpenFork,
                forkSpotlight: forkSpotlight,
                onSelect: onSelect,
                onTogglePin: onTogglePin,
                onToggleForkCollapse: onToggleForkCollapse,
                onMarkRead: onMarkRead,
                onArchive: onArchive,
                doneAction: doneAction,
                onDone: onDone,
                onHoverChange: onHoverChange,
                actions: actions)
        }
    }
}

/// A blank pane's row (`BlankPane`): a draft, not a session. It is titled with the
/// draft's first line and has no pin or age.
private struct DraftPaneRow<Actions: View>: View {
    @ObservedObject var draft: ComposerDraftTitle
    var folderName: String? = nil
    var folderPath: String? = nil
    var flatSection: SidebarFlatSectionKind? = nil
    var isSelected: Bool
    var isPeeked = false
    var onSelect: () -> Void
    var onHoverChange: ((Bool) -> Void)?
    var actions: () -> Actions

    var body: some View {
        SessionRow(
            title: BlankPane.rowTitle(draftTitle: draft.title),
            subtitle: nil,
            folderName: folderName,
            folderPath: folderPath,
            activity: .idle,
            isSelected: isSelected,
            isPeeked: isPeeked,
            isDraft: true,
            flatSection: flatSection,
            onSelect: onSelect,
            onHoverChange: onHoverChange,
            actions: actions)
    }
}

struct HoverOverlayWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Status and Recent stack project and timing below the title. Folder rows stay single-line.
///
/// The leading slot is the row's one status mark: the running spinner, the waiting or
/// failure mark, a `notify_user` kind's glyph, the pin of a pinned session (in the accent
/// colour while unread), or the accent unread dot (`SidebarRowLayout.showsUnreadDot`). An
/// unread row's title is full contrast; a read row is slightly dimmed. At rest the title
/// reaches as far right as possible next to compact trailing metadata (age, and the pin
/// while activity has the leading slot). On hover, action buttons overlay the trailing edge while the title smoothly fades
/// underneath them without reflowing. In two-line rows they stay on the second line, beside
/// To Do's Done button, and leave the title alone.
struct SessionRow<Actions: View>: View {
    var title: String
    var subtitle: String?
    /// Project under the title in Status and Recent (nil inside folder sections).
    var folderName: String? = nil
    /// Abbreviated project path shown on a second line in the row's hover tooltip.
    var folderPath: String? = nil
    /// Short relative age shown at the trailing edge at rest (e.g. "4m", "1d").
    var ageText: String? = nil
    /// Resolved conversation status (idle draws nothing).
    var activity: SessionPane.Activity?
    /// Commands an idle session is still waiting on.
    var runningCommands = 0
    /// A running turn that has shown nothing new for a while.
    var quiet = false
    /// Optional tooltip override when `activity == .failed`.
    var failureHelp: String? = nil
    /// The `notify_user` flag a waiting row is waiting on: its kind picks the mark.
    var attention: SessionAttention? = nil
    var onDismissAttention: (() -> Void)? = nil
    var traffic: SessionTraffic.Cue? = nil
    var reviewButton: SidebarReviewButton? = nil
    /// A finished response not yet read here.
    var unread = false
    var isSelected = false
    /// Peek is previewing this row: an accent outline (`PeekStyle.outline`),
    /// distinct from the selected row's accent fill.
    var isPeeked = false
    var isPinned = false
    /// The schedule this session is a run of: a small clock at rest.
    var scheduleTitle: String? = nil
    /// Its agent has apps open in the GUI Sandbox.
    var sandboxUse: GUISandboxUse? = nil
    var onOpenSandbox: (() -> Void)? = nil
    /// A blank pane's draft row: a compose glyph for the dot, and secondary text.
    var isDraft = false
    var forkEntry: SidebarForkTree.Entry? = nil
    /// A Status section, including Needs You. Recent has no section.
    var flatSection: SidebarFlatSectionKind? = nil
    /// Short id telling apart an untitled row or one whose title another row shares
    /// (`SidebarTitleDetail`): after the project in Status/Recent, else after the title.
    var titleDetail: String? = nil
    /// The row's fork family, marked when part of it is elsewhere in the list.
    var forkLink: SidebarForkLink? = nil
    var onOpenFork: ((String) -> Void)? = nil
    var forkSpotlight: ForkSpotlight? = nil
    var onSelect: () -> Void
    var onTogglePin: (() -> Void)? = nil
    var onToggleForkCollapse: (() -> Void)? = nil
    /// Shown on hover beside Pin/Archive while unread: one click marks the session read.
    var onMarkRead: (() -> Void)? = nil
    /// Shown on hover beside the … button: one click archives the session.
    var onArchive: (() -> Void)? = nil
    var doneAction: DoneAction? = nil
    var onDone: (() -> Void)? = nil
    var onHoverChange: ((Bool) -> Void)? = nil
    @ViewBuilder var actions: () -> Actions
    @State private var hovering = false
    @State private var markReadHovered = false
    @State private var pinHovered = false
    @State private var archiveHovered = false
    @State private var doneHovered = false
    @State private var hoverControlsWidth: CGFloat = 0
    /// The hover controls are mounted only from hover until the pointer leaves (and any
    /// menu they opened closes). Kept mounted at rest, every row's hidden … `Menu`
    /// (an AppKit popup button) and buttons made each SwiftUI layout pass of the
    /// window, and its accessibility focus walk, scale with the sidebar's length.
    @State private var hoverControlsMounted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private func hoverChanged(_ inside: Bool) {
        HangWatchdog.shared.record(inside ? .rowEnter : .rowExit)
        hovering = inside
        if inside {
            // Ensure menu tracking is observing before the user can click this row's … Menu.
            _ = MenuTracking.shared
            hoverControlsMounted = true
            return
        }
        markReadHovered = false
        pinHovered = false
        archiveHovered = false
        doneHovered = false
        // An open … menu takes the hover from the row; tear down only once it closes.
        MenuTracking.shared.whenNoMenuOpen { [$hovering, $hoverControlsMounted, $hoverControlsWidth] in
            if !$hovering.wrappedValue {
                $hoverControlsMounted.wrappedValue = false
                $hoverControlsWidth.wrappedValue = 0
            }
        }
    }

    /// The measured width once the controls have been laid out, else an estimate, so the
    /// title's fade under them is right on the first hovered frame.
    private func effectiveHoverControlsWidth(compact: Bool) -> CGFloat {
        if hoverControlsWidth > 0 { return hoverControlsWidth }
        return (isFlat ? metadataButtonsWidth : 0) + SidebarRowLayout.estimatedHoverControlsWidth(
            compact: compact,
            showsMarkRead: SidebarRowLayout.showsMarkReadButton(unread: unread, hasAction: onMarkRead != nil),
            showsPin: onTogglePin != nil,
            showsArchive: onArchive != nil
        )
    }

    /// A two-line row, with the project under the title and every control on that second line.
    /// A fork under its parent takes one line in every view: the parent names the project.
    private var isFlat: Bool {
        forkEntry?.isNested != true && (flatSection != nil || folderName != nil)
    }

    /// What the Done and review buttons take from the end of a two-line row's second line.
    private var metadataButtonsWidth: CGFloat {
        SidebarRowLayout.metadataButtonsWidth(
            showsDone: doneAction != nil && onDone != nil, showsReview: reviewButton != nil)
    }

    private var pinLeads: Bool {
        onTogglePin != nil && SidebarRowLayout.pinLeads(
            isPinned: isPinned, activity: activity, runningCommands: runningCommands)
    }

    /// Said of nested rows too: a fork can sit under a grandparent while its parent is elsewhere.
    private var forkOrigin: String? {
        forkLink?.parent.map { "Forked from \($0.title)" }
    }

    private var forkHelpText: String {
        if let parent = forkEntry?.parentTitle, !parent.isEmpty {
            return "Forked from \(parent)"
        }
        return "Forked session"
    }

    /// The hover controls as VoiceOver actions: the buttons themselves are only mounted
    /// under the pointer.
    @ViewBuilder private var accessibilityRowActions: some View {
        if let reviewButton {
            Button(reviewButton.badge.isWarning ? "Dismiss Warning" : "Open Review", action: reviewButton.action)
        }
        if sandboxUse != nil, let onOpenSandbox {
            Button("Open Apps", action: onOpenSandbox)
        }
        if let attention, activity == .waiting, let onDismissAttention {
            Button("Dismiss \(attention.label)", action: onDismissAttention)
        }
        if let entry = forkEntry, let onToggleForkCollapse {
            switch entry.collapseControl {
            case .none:
                EmptyView()
            case .manual(let count, let isCollapsed):
                Button(
                    isCollapsed
                        ? "Show \(count) forked session\(count == 1 ? "" : "s")"
                        : "Collapse forked sessions",
                    action: onToggleForkCollapse
                )
            case .activeQuiet(let count, let isExpanded):
                Button(
                    isExpanded
                        ? "Hide idle forks"
                        : "Show \(count) idle fork\(count == 1 ? "" : "s")",
                    action: onToggleForkCollapse
                )
            }
        }
        if let forkLink, let onOpenFork {
            if let parent = forkLink.parent {
                Button("Open Parent \(parent.title)", action: { onOpenFork(parent.id) })
            }
            ForEach(forkLink.forks) { fork in
                Button("Open Fork \(fork.title)", action: { onOpenFork(fork.id) })
            }
        }
        if SidebarRowLayout.showsMarkReadButton(unread: unread, hasAction: onMarkRead != nil),
           let onMarkRead
        {
            Button("Mark as Read", action: onMarkRead)
        }
        if let onTogglePin {
            Button(isPinned ? "Unpin" : "Pin", action: onTogglePin)
        }
        if let doneAction, let onDone {
            Button(doneAction.title, action: onDone)
        }
        if let onArchive {
            Button("Archive", action: onArchive)
        }
    }

    /// Tooltip for a sidebar row's title/metadata area: full untruncated title,
    /// plus the abbreviated project path (or Conductor display name / folder name fallback) when present.
    static func rowTooltip(title: String, folderPath: String? = nil, folderName: String? = nil) -> String {
        let trimmedPath = folderPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = folderName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let location: String?
        if let trimmedPath, !trimmedPath.isEmpty {
            if Conductor.isConductorWorkspace(trimmedPath) {
                if let trimmedName, !trimmedName.isEmpty {
                    location = trimmedName
                } else {
                    location = Conductor.displayName(forWorkspace: trimmedPath) ?? "Conductor"
                }
            } else {
                location = trimmedPath
            }
        } else if let trimmedName, !trimmedName.isEmpty {
            location = trimmedName
        } else {
            location = nil
        }
        guard let location, location != title else { return title }
        return "\(title)\n\(location)"
    }

    /// VoiceOver label: the title, then the short id that tells it apart read as
    /// "session a1b2c3d4" (a bare hex id sounds like noise), then the subtitle.
    static func accessibilityTitle(title: String, titleDetail: String?, subtitle: String) -> String {
        let detail = titleDetail.flatMap { $0.isEmpty ? nil : "session \($0)" } ?? ""
        return [title, detail, subtitle].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// The fixed-width tail of the Status/Recent metadata line after the project: the
    /// title detail, separated from a project name by a dot.
    static func metadataDetail(folderName: String?, titleDetail: String?) -> String? {
        guard let titleDetail, !titleDetail.isEmpty else { return nil }
        return (folderName ?? "").isEmpty ? titleDetail : "· \(titleDetail)"
    }

    /// What VoiceOver says of the row's state, e.g. "Unread, running".
    static func stateDescription(
        unread: Bool, activity: SessionPane.Activity?, attention: SessionAttention? = nil,
        trafficHelp: String? = nil, reviewHelp: String? = nil, runningCommands: Int = 0,
        quiet: Bool = false, sandboxHelp: String? = nil
    ) -> String {
        var parts: [String] = []
        if unread { parts.append("Unread") }
        switch activity {
        case .running?: parts.append(SidebarStatus.runningLabel(quiet: quiet))
        case .waiting?: parts.append(attention?.label ?? "Waiting for input")
        case .failed?: parts.append("Failed")
        case .idle?, nil:
            if let commands = SidebarStatus.commandsLabel(runningCommands) { parts.append(commands) }
        }
        if let trafficHelp, !trafficHelp.isEmpty { parts.append(trafficHelp) }
        if let reviewHelp { parts.append(reviewHelp) }
        if let sandboxHelp { parts.append(sandboxHelp) }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        let subtitleText = subtitle ?? ""
        let isNested = forkEntry?.isNested == true
        let pillLeadingX = isFlat ? 0 : SidebarForkTree.pillLeadingX(forDepth: forkEntry?.depth ?? 0)
        let showsUnreadDot = SidebarRowLayout.showsUnreadDot(
            activity: activity, unread: unread, runningCommands: runningCommands)
        let isActive = (activity != nil && activity != .idle) || runningCommands > 0
        let hasNestedStatus = isNested && (isDraft || showsUnreadDot || isActive || pinLeads)
        let hasOrphanForkBadge = !isFlat && !isNested && forkEntry?.isFork == true
        let showsPeekOutline = isPeeked && !isSelected
        let titleColor: Color = {
            if isDraft { return Color.secondary }
            if unread || isSelected || showsPeekOutline { return Color.primary.opacity(0.94) }
            // Idle titles stay a step below active ones but readable at a glance.
            if isFlat { return Color.primary.opacity(isActive ? 0.92 : 0.8) }
            if isNested {
                // In a worklist a fork is as much a thing to do as its parent.
                return Color.primary.opacity(isActive ? 0.84 : flatSection == nil ? 0.72 : 0.8)
            }
            return Color.primary.opacity(0.82)
        }()
        let titleFont: Font = isNested
            ? .system(size: flatSection == nil ? 11.5 : 12, weight: unread && flatSection != nil ? .medium : .regular)
            : .system(size: 12.5, weight: (unread || isSelected) ? .medium : .regular)
        let rowContent = HStack(spacing: isNested ? (hasNestedStatus ? 3.5 : 0) : SidebarLayout.rowStatusGap) {
            // Sticky rows can outlive their section's status. Always use the live resolution.
            if !isNested || hasNestedStatus {
                statusMark(showsUnreadDot: showsUnreadDot, compact: isNested)
            }
            ZStack(alignment: isFlat ? .bottomTrailing : .trailing) {
                HStack(spacing: isNested ? 3.5 : 6) {
                    // Keep the status slot and trailing attention controls independent.
                    if let traffic {
                        Image(systemName: traffic.outgoing ? "arrow.up.right.circle.fill" : "arrow.down.left.circle.fill")
                            .font(.system(size: isNested ? 11 : 13, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .help(traffic.help)
                    }
                    // Before the title, not in the trailing controls: those give way to the
                    // hover buttons, and this one is for pointing at and clicking.
                    if let sandboxUse {
                        Button { onOpenSandbox?() } label: {
                            Image(systemName: "display")
                                .font(.system(size: isNested ? 9.5 : 10.5, weight: .medium))
                                .foregroundStyle(sandboxUse.isUsers ? Color.pcodeAttention : Color.accentColor)
                                // A wider hit area than the glyph, without widening the row layout.
                                .padding(4)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .focusable(false)
                        .help(sandboxUse.help)
                        .accessibilityLabel(sandboxUse.help)
                        .padding(-4)
                    }
                    if hasOrphanForkBadge {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(.secondary.opacity(0.75))
                            .help(forkHelpText)
                    }
                    Group {
                        if isFlat {
                            VStack(alignment: .leading, spacing: 1.5) {
                                Text(title)
                                    .font(titleFont)
                                    .foregroundStyle(titleColor)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    // Fits a few more letters before giving up the end.
                                    .allowsTightening(true)
                                HStack(spacing: 5) {
                                    // Fits the row's metadata line, so no taller row.
                                    HStack(spacing: 4) {
                                        Text(folderName ?? "")
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        // Its own fixed Text, so the project truncates first.
                                        if let detail = Self.metadataDetail(folderName: folderName, titleDetail: titleDetail) {
                                            Text(detail)
                                                .monospacedDigit()
                                                .lineLimit(1)
                                                .fixedSize()
                                        }
                                    }
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    if !hovering {
                                        restingTrailingControls(compact: false)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .padding(.trailing, metadataButtonsWidth)
                                .frame(minHeight: SidebarRowLayout.metadataLineHeight)
                            }
                        } else {
                            HStack(spacing: 4) {
                                Text(title)
                                    .font(titleFont)
                                    .foregroundStyle(titleColor)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .allowsTightening(true)
                                // The title truncates first so the detail always shows.
                                if let titleDetail {
                                    Text(titleDetail)
                                        .font(.system(size: isNested ? 10 : 11).monospacedDigit())
                                        .foregroundStyle(Color.secondary)
                                        .lineLimit(1)
                                        .fixedSize()
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Peek already names the session, and a tooltip would cover its card.
                    .help(isPeeked ? "" : [
                        Self.rowTooltip(title: title, folderPath: folderPath, folderName: folderName), forkOrigin,
                    ].compactMap { $0 }.joined(separator: "\n"))
                    if !isFlat, !hovering {
                        restingTrailingControls(compact: isNested)
                            .accessibilityHidden(true)
                    }
                }
                // Keep the title subtree mounted. Only the hovered row needs a fade;
                // isolate its eraser from the row background and sibling controls.
                .overlay(alignment: .bottom) {
                    if hovering {
                        GeometryReader { proxy in
                            hoverFadeEraser(contentWidth: proxy.size.width, compact: isNested)
                        }
                        .frame(height: isFlat ? SidebarRowLayout.metadataLineHeight : nil)
                        .blendMode(.destinationOut)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                .compositingGroup()

                if hoverControlsMounted {
                    hoverTrailingControls(compact: isNested)
                        .frame(height: isFlat ? SidebarRowLayout.metadataLineHeight : nil)
                        .padding(.trailing, isFlat ? metadataButtonsWidth : 0)
                        .background(
                            GeometryReader { proxy in
                                Color.clear.preference(key: HoverOverlayWidthKey.self, value: proxy.size.width)
                            }
                        )
                        .onPreferenceChange(HoverOverlayWidthKey.self) { width in
                            if abs(width - hoverControlsWidth) > 0.5 {
                                hoverControlsWidth = width
                            }
                        }
                        .opacity(hovering ? 1 : 0)
                        .allowsHitTesting(hovering)
                }
                if isFlat {
                    HStack(spacing: SidebarRowLayout.metadataButtonSpacing) {
                        if let reviewButton { reviewButton }
                        if let doneAction, let onDone {
                            doneButton(doneAction, compact: false, action: onDone)
                        }
                    }
                    .frame(height: SidebarRowLayout.metadataLineHeight)
                }
            }
            // Same height for every single-line row, whichever controls it shows.
            .frame(minHeight: isNested ? 15 : 18)
            if !isFlat, let reviewButton {
                reviewButton.padding(.leading, isNested && !hasNestedStatus ? 3.5 : 0)
            }
            if !isFlat, let doneAction, let onDone {
                doneButton(doneAction, compact: true, action: onDone)
                    // Make up for the nested row's tighter spacing, so ages line up with the parent's.
                    .padding(.leading, isNested ? (hasNestedStatus ? 1.5 : SidebarLayout.rowStatusGap) : 0)
            }
        }
        .padding(.leading, isFlat ? 5 : (isNested ? SidebarForkTree.nestedPillLeadingPadding : SidebarLayout.rowPadding))
        .padding(.trailing, isFlat || flatSection != nil ? 8 : SidebarLayout.rowPadding)
        .padding(.vertical, isNested ? 2.5 : (isFlat ? 5.5 : 5))
        .background {
            let pill = RoundedRectangle(cornerRadius: isNested ? 5 : 7, style: .continuous)
            ZStack {
                pill
                    .fill(
                        isSelected
                            ? SidebarStyle.selectionFill(colorScheme: colorScheme)
                            : (hovering || showsPeekOutline ? SidebarStyle.hoverFill(colorScheme: colorScheme) : Color.clear)
                    )
                    .animation(nil, value: isSelected)
                    .animation(nil, value: hovering)
                    .animation(nil, value: showsPeekOutline)
                if let forkLink, let forkSpotlight {
                    ForkSpotlightWash(
                        spotlight: forkSpotlight, sessionID: forkLink.id, cornerRadius: isNested ? 5 : 7)
                }
                // A leading accent tick makes the selection findable at a glance
                // without the saturated fill the calm palette avoids.
                if isSelected {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: isNested ? 2 : 3, height: isNested ? 10 : 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 1.5)
                        .accessibilityHidden(true)
                }
                pill
                    .strokeBorder(PeekStyle.outline, lineWidth: PeekStyle.outlineWidth)
                    .opacity(showsPeekOutline ? 1 : 0)
                    .animation(
                        isSelected ? nil : Motion.micro(reduceMotion: reduceMotion),
                        value: showsPeekOutline
                    )
            }
        }
        .contentShape(Rectangle())
        // The trailing controls inside still take their own clicks.
        OpenOnPressButton(action: onSelect) { rowContent }
        // A click opens the session; it must not pull the keyboard off the composer or add
        // every sidebar row to the Tab focus graph.
        .focusable(false)
        .accessibilityLabel(Self.accessibilityTitle(
            title: title, titleDetail: titleDetail,
            subtitle: [subtitleText, forkOrigin ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")))
        .accessibilityValue(
            Self.stateDescription(
                unread: unread, activity: activity, attention: attention,
                trafficHelp: traffic?.help, reviewHelp: reviewButton?.badge.help,
                runningCommands: runningCommands, quiet: quiet, sandboxHelp: sandboxUse?.help))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .accessibilityActions { accessibilityRowActions }
        .onHover { inside in
            hoverChanged(inside)
            onHoverChange?(inside)
        }
        .onChange(of: unread) { isUnread in
            if !isUnread { markReadHovered = false }
        }
        .padding(.leading, pillLeadingX)
        .padding(.top, isNested ? SidebarForkTree.nestedRowTopGap : 0)
        .overlay(alignment: .leading) {
            if let entry = forkEntry, entry.isNested {
                SidebarForkRail(
                    depth: entry.depth,
                    isFirstSibling: entry.isFirstSibling,
                    isLastSibling: entry.isLastSibling,
                    ancestorHasMoreSiblings: entry.ancestorHasMoreSiblings,
                    topInset: SidebarForkTree.nestedRowTopGap,
                    isSelected: isSelected,
                    isHovered: hovering || showsPeekOutline
                )
            }
        }
        .animation(Motion.micro(reduceMotion: reduceMotion), value: unread)
    }

    @ViewBuilder private func hoverFadeEraser(contentWidth: CGFloat, compact: Bool) -> some View {
        let fadeWidth = compact
            ? SidebarRowLayout.nestedHoverFadeWidth
            : SidebarRowLayout.rootHoverFadeWidth
        if let stops = SidebarRowLayout.hoverFadeStops(
            contentWidth: contentWidth,
            overlayWidth: effectiveHoverControlsWidth(compact: compact),
            fadeWidth: fadeWidth
        ) {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .clear, location: stops.fadeStart),
                    .init(color: .black, location: stops.fadeEnd),
                    .init(color: .black, location: 1),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
    }

    /// The main control of To Do and Status: always shown, small enough for the metadata line, with a
    /// hit area that reaches past it.
    private func doneButton(_ doneAction: DoneAction, compact: Bool, action: @escaping () -> Void) -> some View {
        let isGreenCheck = (doneAction == .reopen && !doneHovered) || (doneAction == .markDone && doneHovered)
        let glyphColor: Color = {
            if doneAction == .reopen {
                if doneHovered { return Color.primary.opacity(0.9) }
                let restOpacity = colorScheme == .dark ? 0.78 : 0.85
                return Color.pcodeSuccess.opacity(hovering ? 0.95 : restOpacity)
            }
            // Reading isn't finishing: green stays with Done.
            if doneHovered { return doneAction == .markRead ? Color.accentColor : Color.pcodeSuccess }
            return Color.secondary.opacity(hovering ? 1 : 0.7)
        }()
        return Button(action: action) {
            Image(systemName: doneAction.symbol(hovered: doneHovered))
                // An envelope is wider than a check of the same size.
                .font(.system(size: doneAction == .markRead ? 12.5 : 14, weight: .regular))
                .symbolRenderingMode(isGreenCheck ? .hierarchical : .monochrome)
                .foregroundStyle(glyphColor)
                .frame(width: SidebarRowLayout.doneButtonWidth, height: SidebarRowLayout.metadataLineHeight)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(doneHovered ? 0.1 : 0))
                )
                // A larger hit area than the glyph, without taking room from the row.
                // Nested rows are close together: reaching further would overlap the next one's.
                .padding(.horizontal, 4)
                .padding(.vertical, compact ? 2 : 4)
                .contentShape(Rectangle())
                .padding(.vertical, compact ? -2 : -4)
                .padding(.horizontal, -4)
        }
        .buttonStyle(.plain)
        .focusable(false)
        // The glyph, not its frame, lines up with the row's trailing edge.
        .padding(.trailing, -SidebarRowLayout.doneButtonOutset)
        .onHover { doneHovered = $0 }
        .help(doneAction.title)
        .accessibilityLabel(doneAction.title)
    }

    /// The row's one status mark (see the type comment), in the fixed leading slot.
    @ViewBuilder private func statusMark(showsUnreadDot: Bool, compact: Bool) -> some View {
        let slot: CGFloat = compact ? 10 : SidebarLayout.rowStatusSlot
        Group {
            if isDraft {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: compact ? 9 : 10, weight: .medium))
                    .foregroundStyle(.secondary)
            } else if pinLeads {
                Image(systemName: "pin.fill")
                    .font(.system(size: compact ? 9 : 11.5, weight: .medium))
                    .foregroundStyle(unread ? Color.accentColor : Color.primary.opacity(0.6))
                    .help(unread ? "Pinned, unread response" : "Pinned")
                    .accessibilityHidden(true)
            } else if showsUnreadDot {
                UnreadDot(size: compact ? 6 : 8)
                    .help("Unread response")
            } else if let attention, activity == .waiting, let onDismissAttention {
                SidebarAttentionButton(attention: attention, compact: compact, action: onDismissAttention)
            } else {
                ActivityIndicator(
                    activity: activity, failureHelp: failureHelp, attention: attention,
                    runningCommands: runningCommands, quiet: quiet, compact: compact)
            }
        }
        .frame(width: slot, height: slot)
    }

    /// At rest these sit beside a folder row's title, or below it for Status and Recent.
    @ViewBuilder private func restingTrailingControls(compact: Bool) -> some View {
        forkMark(compact: compact, mountsMenu: false)
        if let entry = forkEntry, let onToggleForkCollapse {
            switch entry.collapseControl {
            case .manual(let count, true):
                forkCollapsePill(
                    count: count,
                    isCollapsed: true,
                    compact: compact,
                    helpText: "Show \(count) forked session\(count == 1 ? "" : "s")",
                    action: onToggleForkCollapse
                )
            case .activeQuiet(let count, false):
                forkCollapsePill(
                    count: count,
                    isCollapsed: true,
                    compact: compact,
                    helpText: "Show \(count) idle fork\(count == 1 ? "" : "s")",
                    action: onToggleForkCollapse
                )
            case .none, .manual(_, false), .activeQuiet(_, true):
                EmptyView()
            }
        }
        if let scheduleTitle {
            Image(systemName: "clock")
                .font(.system(size: compact ? 7.5 : 8.5, weight: .medium))
                .foregroundStyle(isSelected ? Color.primary.opacity(0.85) : Color.secondary.opacity(0.85))
                .frame(width: compact ? 13 : 14, height: compact ? 13 : 15)
                .help("Scheduled: \(scheduleTitle)")
                .accessibilityHidden(true)
        }
        if isPinned, !pinLeads, onTogglePin != nil {
            Image(systemName: "pin.fill")
                .font(.system(size: compact ? 7.5 : 8.5, weight: .medium))
                .foregroundStyle(isSelected ? Color.primary.opacity(0.85) : Color.secondary.opacity(0.85))
                .frame(width: compact ? 13 : 14, height: compact ? 13 : 15)
                .accessibilityHidden(true)
        }
        if let ageText, !ageText.isEmpty {
            Text(ageText)
                .font(.system(size: compact ? 10 : Typography.secondarySize))
                .monospacedDigit()
                .foregroundStyle(Color.secondary.opacity(compact ? 0.8 : 0.9))
                .lineLimit(1)
                .fixedSize()
                .accessibilityHidden(true)
        }
    }

    /// Trailing hover overlay: fork toggle (collapsed or expanded),
    /// compact pin toggle, and the … session menu.
    @ViewBuilder private func hoverTrailingControls(compact: Bool) -> some View {
        HStack(spacing: compact ? 2 : 3) {
            forkMark(compact: compact, mountsMenu: true)
            if let entry = forkEntry, let onToggleForkCollapse {
                switch entry.collapseControl {
                case .none:
                    EmptyView()
                case .manual(let count, let isCollapsed):
                    forkCollapsePill(
                        count: count,
                        isCollapsed: isCollapsed,
                        compact: compact,
                        helpText: isCollapsed
                            ? "Show \(count) forked session\(count == 1 ? "" : "s")"
                            : "Collapse forked sessions",
                        action: onToggleForkCollapse
                    )
                case .activeQuiet(let count, let isExpanded):
                    forkCollapsePill(
                        count: count,
                        isCollapsed: !isExpanded,
                        compact: compact,
                        helpText: isExpanded
                            ? "Hide idle forks"
                            : "Show \(count) idle fork\(count == 1 ? "" : "s")",
                        action: onToggleForkCollapse
                    )
                }
            }
            if SidebarRowLayout.showsMarkReadButton(unread: unread, hasAction: onMarkRead != nil),
               let onMarkRead {
                Button(action: onMarkRead) {
                    Image(systemName: SidebarRowLayout.markReadSymbol)
                        .font(.system(size: compact ? 8 : 9, weight: .medium))
                        .foregroundStyle(
                            markReadHovered
                                ? Color.primary.opacity(0.95)
                                : Color.secondary
                        )
                        .frame(width: compact ? 15 : 16, height: compact ? 14 : 16)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.primary.opacity(markReadHovered ? 0.12 : 0))
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { markReadHovered = $0 }
                .help("Mark as read")
                .accessibilityLabel("Mark as read")
            }
            if let onTogglePin {
                Button(action: onTogglePin) {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .font(.system(size: compact ? 8 : 9, weight: .medium))
                        .foregroundStyle(
                            isPinned || pinHovered
                                ? Color.primary.opacity(isSelected || pinHovered ? 0.95 : 0.85)
                                : Color.secondary
                        )
                        .frame(width: compact ? 15 : 16, height: compact ? 14 : 16)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.primary.opacity(pinHovered ? 0.12 : 0))
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { pinHovered = $0 }
                .help(isPinned ? "Unpin session" : "Pin session")
                .accessibilityLabel(isPinned ? "Unpin session" : "Pin session")
            }
            if let onArchive {
                Button(action: onArchive) {
                    Image(systemName: "archivebox")
                        .font(.system(size: compact ? 8.5 : 9.5, weight: .medium))
                        .foregroundStyle(
                            archiveHovered
                                ? Color.primary.opacity(0.95)
                                : Color.secondary
                        )
                        .frame(width: compact ? 15 : 16, height: compact ? 14 : 16)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.primary.opacity(archiveHovered ? 0.12 : 0))
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { archiveHovered = $0 }
                .help("Archive session")
                .accessibilityLabel("Archive session")
            }
            Menu {
                actions()
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: compact ? 9.5 : 10.5, weight: .medium))
                    .foregroundStyle(Color.secondary)
                    .frame(width: compact ? 14 : 15, height: compact ? 13 : 15)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Session actions")
        }
    }

    @ViewBuilder private func forkMark(compact: Bool, mountsMenu: Bool) -> some View {
        if let forkLink, forkLink.isApart, let onOpenFork {
            SidebarForkMark(
                link: forkLink, compact: compact, mountsMenu: mountsMenu, open: onOpenFork)
        }
    }

    private func forkCollapsePill(
        count: Int,
        isCollapsed: Bool,
        compact: Bool,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 2) {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: compact ? 7 : 7.5, weight: .semibold))
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: compact ? 7.5 : 8, weight: .medium))
                Text("\(count)")
                    .font(.system(size: compact ? 9 : 9.5, weight: .medium, design: .rounded))
                    .monospacedDigit()
            }
            .foregroundStyle(isCollapsed ? Color.primary.opacity(0.85) : Color.secondary)
            .padding(.horizontal, compact ? 3.5 : 4)
            .frame(height: compact ? 13 : 15)
            .background(
                Capsule().fill(
                    Color.primary.opacity(isCollapsed ? 0.1 : 0.08)
                )
            )
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(helpText)
    }
}

/// Compact tree-connected disclosure button shown beneath a parent's active forks in
/// `Inbox` / `Running` to reveal folded idle siblings inline.
struct SidebarQuietForksRow: View {
    let toggle: SidebarForkTree.QuietToggle
    let onExpand: () -> Void
    @State private var hovering = false

    private var label: String {
        let count = toggle.hiddenTotalCount
        return count == 1 ? "1 idle fork" : "\(count) idle forks"
    }

    var body: some View {
        let pillLeadingX = SidebarForkTree.pillLeadingX(forDepth: toggle.depth)
        Button(action: onExpand) {
            HStack(spacing: 3.5) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 7.5, weight: .semibold))
                Text(label)
                    .font(.system(size: Typography.secondarySize, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .frame(minHeight: 14)
            .foregroundStyle(Color.secondary.opacity(hovering ? 1.0 : 0.72))
            .padding(.leading, SidebarForkTree.nestedPillLeadingPadding)
            .padding(.trailing, SidebarLayout.rowPadding)
            .padding(.vertical, 1.5)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(hovering ? Color.primary.opacity(0.06) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .padding(.leading, pillLeadingX)
        .padding(.top, SidebarForkTree.nestedRowTopGap)
        .overlay(alignment: .leading) {
            SidebarForkRail(
                depth: toggle.depth,
                isFirstSibling: toggle.isFirstSibling,
                isLastSibling: toggle.isLastSibling,
                ancestorHasMoreSiblings: toggle.ancestorHasMoreSiblings,
                topInset: SidebarForkTree.nestedRowTopGap,
                isHovered: hovering
            )
        }
        .help("Show \(label)")
        .accessibilityLabel("Show \(label)")
    }
}

/// A session's conversation status: a turn running is an accent dot with an orbiting arc,
/// a finished turn still waiting on a command is an hourglass,
/// waiting on user input uses the attention colour, failed/incomplete is a red cross, and idle draws nothing.
/// Waiting on a `notify_user` flag draws that kind's glyph in its colour instead of the
/// attention dot (question, blocked, incomplete), since a dot this small can't carry three
/// colours apart and red already means a failed turn.
/// It shares the row's leading slot with the unread dot and takes precedence: a busy or
/// failed row with an unread response shows its activity, and only its full-contrast
/// title says it is unread.
struct ActivityIndicator: View {
    var activity: SessionPane.Activity?
    var failureHelp: String? = nil
    var attention: SessionAttention? = nil
    var runningCommands = 0
    var quiet = false
    var compact: Bool = false

    var body: some View {
        let dotSize: CGFloat = compact ? 5.5 : 6
        switch (activity, attention) {
        case (.running?, _):
            RunningDot(quiet: quiet)
                .accessibilityLabel(SidebarStatus.runningLabel(quiet: quiet))
        case (.waiting?, let attention?):
            Image(systemName: attention.symbolName)
                .font(.system(size: compact ? 9 : 10.5, weight: .semibold))
                .foregroundStyle(attention.tintColor)
                .help(attention.statusHelp)
                .accessibilityLabel(attention.statusHelp)
        case (.waiting?, nil):
            Circle().fill(Color.pcodeAttention).frame(width: dotSize, height: dotSize)
                .help("Waiting for your input")
                .accessibilityLabel("Waiting for input")
        case (.failed?, _):
            SidebarFailureMark(compact: compact)
                .help(failureHelp ?? "Failed or incomplete turn")
                .accessibilityLabel(failureHelp ?? "Failed or incomplete turn")
        case (.idle?, _), (nil, _):
            if let label = SidebarStatus.commandsLabel(runningCommands) {
                Image(systemName: "hourglass")
                    .font(.system(size: compact ? 8.5 : 10, weight: .semibold))
                    .foregroundStyle(Color.pcodeRunning)
                    .help(label)
                    .accessibilityLabel(label)
            } else {
                Color.clear
                    .accessibilityHidden(true)
            }
        }
    }
}

/// Distinguish failures from waiting dots even when their colours look alike.
struct SidebarFailureMark: View {
    var compact = false

    var body: some View {
        Image(systemName: "xmark.circle.fill")
            .font(.system(size: compact ? 9 : 10.5, weight: .semibold))
            .foregroundStyle(Color.pcodeError)
    }
}
