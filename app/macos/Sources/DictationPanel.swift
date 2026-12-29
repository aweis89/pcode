import AppKit
import Combine
import SwiftUI

/// What the dictation panel lists and where each row sends. Pure, so ordering, the
/// remembered target and expansion are testable without a workspace.
enum DictationPanelModel {
    /// Where text goes.
    enum Target: Hashable {
        /// Conductor, scoped to a project (`nil`: all projects).
        case conductor(projectPath: String?)
        /// An open session pane.
        case session(UUID)
    }

    struct Session: Equatable {
        let id: UUID
        let title: String
    }

    struct Project: Equatable {
        let path: String
        let name: String
        let lastActive: Date
        let sessions: [Session]
    }

    struct Row: Equatable, Identifiable {
        let target: Target
        let title: String
        let detail: String
        /// The project a new session (⌘Return) starts in, when this row has one.
        let projectPath: String?
        /// A session listed under its expanded project.
        let indented: Bool
        /// A project row whose sessions can be listed (Tab).
        let expandable: Bool

        var id: Target { target }
    }

    /// How many projects to list.
    static let projectLimit = 6
    /// How long the last target stays picked before the panel falls back to Conductor.
    static let rememberFor: TimeInterval = 5 * 60

    /// Most recently active first, at most `limit`.
    static func recent(_ projects: [Project], limit: Int = projectLimit) -> [Project] {
        Array(projects.sorted { $0.lastActive > $1.lastActive }.prefix(limit))
    }

    /// Conductor across everything, the session last in front, then each recent project
    /// (through Conductor), with the expanded one's open sessions under it.
    static func rows(
        projects: [Project],
        lastSession: (session: Session, projectName: String, projectPath: String)?,
        expanded: String?
    ) -> [Row] {
        var rows = [
            Row(
                target: .conductor(projectPath: nil), title: "Conductor", detail: "All projects",
                projectPath: nil, indented: false, expandable: false),
        ]
        if let last = lastSession {
            rows.append(
                Row(
                    target: .session(last.session.id), title: last.session.title, detail: "Last session · \(last.projectName)",
                    projectPath: last.projectPath, indented: false, expandable: false))
        }
        for project in recent(projects) {
            rows.append(
                Row(
                    target: .conductor(projectPath: project.path), title: "Conductor", detail: project.name,
                    projectPath: project.path, indented: false, expandable: !project.sessions.isEmpty))
            guard project.path == expanded else { continue }
            for session in project.sessions where session.id != lastSession?.session.id {
                rows.append(
                    Row(
                        target: .session(session.id), title: session.title, detail: project.name,
                        projectPath: project.path, indented: true, expandable: false))
            }
        }
        return rows
    }

    /// The row to start on: the last target if it was used recently and is still listed.
    static func initialTarget(remembered: Target?, sentAt: Date?, now: Date, rows: [Row]) -> Target {
        if let remembered, let sentAt, now.timeIntervalSince(sentAt) < rememberFor,
           rows.contains(where: { $0.target == remembered })
        {
            return remembered
        }
        return .conductor(projectPath: nil)
    }

    /// Up/Down: the neighbouring row, clamped.
    static func move(_ selected: Target, by step: Int, in rows: [Row]) -> Target {
        guard !rows.isEmpty else { return selected }
        let index = rows.firstIndex { $0.target == selected } ?? 0
        return rows[min(max(index + step, 0), rows.count - 1)].target
    }
}

/// Pure sizing and positioning math for `DictationPanel`, keeping header, toasts, and footer
/// visible while capping and scrolling the target list inside the active screen's bounds.
enum DictationPanelLayout {
    static let panelWidth: CGFloat = 560
    static let rowHeight: CGFloat = 24
    static let rowSpacing: CGFloat = 2
    /// Comfortable cap on the target list before scrolling (~10 rows).
    static let maxListHeight: CGFloat = 260
    /// Minimum list height kept usable even on very short displays.
    static let minListHeight: CGFloat = 76
    /// Reserved height for header, editor, divider, footer, toast, and padding.
    static let chromeAllowance: CGFloat = 230
    static let screenMargin: CGFloat = 24
    static let maxScreenHeightFraction: CGFloat = 0.72

    static func naturalListHeight(rowCount: Int) -> CGFloat {
        guard rowCount > 0 else { return 0 }
        return CGFloat(rowCount) * rowHeight + CGFloat(rowCount - 1) * rowSpacing
    }

    static func maxPanelHeight(forScreenHeight screenHeight: CGFloat) -> CGFloat {
        guard screenHeight > 0 else { return maxListHeight + chromeAllowance }
        let usable = max(200, screenHeight - 2 * screenMargin)
        return min(usable, max(200, floor(screenHeight * maxScreenHeightFraction)))
    }

    static func maxListHeight(forScreenHeight screenHeight: CGFloat) -> CGFloat {
        let panelCap = maxPanelHeight(forScreenHeight: screenHeight)
        let available = max(minListHeight, panelCap - chromeAllowance)
        return min(maxListHeight, available)
    }

    static func listHeight(rowCount: Int, maxListHeight: CGFloat = maxListHeight) -> CGFloat {
        min(naturalListHeight(rowCount: rowCount), max(0, maxListHeight))
    }

    static func needsScroll(rowCount: Int, maxListHeight: CGFloat = maxListHeight) -> Bool {
        naturalListHeight(rowCount: rowCount) > max(0, maxListHeight) + 0.5
    }

    /// Initial Spotlight-style frame (upper third of `visibleFrame`), clamped inside screen bounds.
    static func initialFrame(size: CGSize, in visibleFrame: NSRect) -> NSRect {
        let height = min(ceil(size.height), maxPanelHeight(forScreenHeight: visibleFrame.height))
        let width = min(ceil(size.width), max(200, visibleFrame.width - 2 * screenMargin))
        let x = round(visibleFrame.midX - width / 2)
        let rawY = round(visibleFrame.minY + visibleFrame.height * 0.68 - height / 2)
        let minY = visibleFrame.minY + screenMargin
        let maxY = max(minY, visibleFrame.maxY - screenMargin - height)
        let y = min(max(rawY, minY), maxY)
        return NSRect(x: x, y: y, width: width, height: height)
    }

    /// Resized frame that keeps the panel's top edge pinned while clamping inside `visibleFrame`.
    static func resizedFrame(from current: NSRect, newHeight: CGFloat, in visibleFrame: NSRect) -> NSRect {
        let height = min(ceil(newHeight), maxPanelHeight(forScreenHeight: visibleFrame.height))
        let rawY = round(current.maxY - height)
        let minY = visibleFrame.minY + screenMargin
        let maxY = max(minY, visibleFrame.maxY - screenMargin - height)
        let y = min(max(rawY, minY), maxY)
        return NSRect(x: current.origin.x, y: y, width: current.width, height: height)
    }
}

/// The text view inside the dictation panel; the panel handles keys first.
final class DictationPanelTextView: NSTextView {
    var onKey: ((_ event: NSEvent, _ keyEquivalent: Bool) -> Bool)?

    override func keyDown(with event: NSEvent) {
        if onKey?(event, false) == true { return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, onKey?(event, true) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

/// Floating panel that can become key without bringing Pcode forward.
private final class DictationNSPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Dictate from anywhere: a Spotlight-style panel the hold key opens from any app. Text
/// lands here first; Return sends it to the picked target, ⌘Return starts a new session in
/// the picked project, ⇧ also brings Pcode forward, and Esc puts the panel away (the text
/// stays for next time).
@MainActor
final class DictationPanel: NSObject, ObservableObject, NSWindowDelegate, NSTextViewDelegate, DictationTarget {
    typealias Model = DictationPanelModel

    static let shared = DictationPanel()

    @Published private(set) var rows: [Model.Row] = []
    @Published var selected: Model.Target = .conductor(projectPath: nil)
    @Published private(set) var expanded: String?
    @Published private(set) var toast: String?
    @Published private(set) var isEmpty = true
    @Published private(set) var maxListHeight: CGFloat = DictationPanelLayout.maxListHeight

    var settingText = false
    let textView: DictationPanelTextView
    let scrollView: NSScrollView
    private var panel: DictationNSPanel?
    private var hostingView: NSView?
    private var measuredHeight: CGFloat = 0
    private var remembered: Model.Target?
    private var sentAt: Date?
    private var toastWork: DispatchWorkItem?
    /// Return pressed while dictating: how to send once the text lands.
    private var pendingSend: (newSession: Bool, reveal: Bool)?
    private var phaseWatch: AnyCancellable?
    private var projects: [Model.Project] = []
    private var lastSession: (session: Model.Session, projectName: String, projectPath: String)?

    override init() {
        scrollView = NSTextView.scrollableTextView()
        let textView = DictationPanelTextView()
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = .systemFont(ofSize: 15)
        textView.textContainerInset = NSSize(width: 4, height: 6)
        textView.drawsBackground = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel("Dictation text")
        self.textView = textView
        super.init()
        scrollView.documentView = textView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        textView.delegate = self
        textView.onKey = { [weak self] event, keyEquivalent in
            guard let self, Thread.isMainThread else { return false }
            return MainActor.assumeIsolated { self.handleKey(event, keyEquivalent: keyEquivalent) }
        }
        // Clicking into another app while talking keeps the panel up; once the dictation
        // ends, put it away (the text stays for next time).
        phaseWatch = Dictation.shared.$phase
            .filter { $0 == .idle }
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self, let panel = self.panel, panel.isVisible, !panel.isKeyWindow else { return }
                    panel.orderOut(nil)
                }
            }
    }

    // MARK: Showing

    /// Bring the panel up over the current app, optionally dictating at once.
    func present(dictate: Bool = false) {
        let wasVisible = isVisible
        let current = selected
        reloadTargets()
        if wasVisible, rows.contains(where: { $0.target == current }) {
            selected = current
        } else {
            selected = Model.initialTarget(remembered: remembered, sentAt: sentAt, now: Date(), rows: rows)
        }
        pendingSend = nil
        let screen = targetScreen()
        updateMaxListHeight(for: screen)
        let panel = panel ?? makePanel()
        self.panel = panel
        let fittingHeight = measuredContentHeight()
        measuredHeight = fittingHeight
        if wasVisible {
            resizePanelToFit(height: fittingHeight, screen: screen)
        } else {
            position(panel, height: fittingHeight, on: screen)
        }
        panel.orderFrontRegardless()
        panel.makeKey()
        focus()
        if dictate, Dictation.shared.phase == .idle {
            textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
            Dictation.shared.start(self)
        }
    }

    func dismiss() {
        Dictation.shared.cancel(for: self)
        panel?.orderOut(nil)
    }

    var isVisible: Bool { panel?.isVisible == true }

    private func makePanel() -> DictationNSPanel {
        let panel = DictationNSPanel(
            contentRect: NSRect(x: 0, y: 0, width: DictationPanelLayout.panelWidth, height: 360),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
            backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.delegate = self
        let hosting = NSHostingView(rootView: DictationPanelView(panel: self, dictation: .shared).pcodePalette())
        hosting.sizingOptions = [.intrinsicContentSize]
        panel.contentView = hosting
        hostingView = hosting
        let initialHeight = max(160, ceil(hosting.fittingSize.height))
        panel.setContentSize(NSSize(width: DictationPanelLayout.panelWidth, height: initialHeight))
        return panel
    }

    private func targetScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? panel?.screen ?? NSScreen.main
    }

    private func updateMaxListHeight(for screen: NSScreen?) {
        let next = screen.map { DictationPanelLayout.maxListHeight(forScreenHeight: $0.visibleFrame.height) }
            ?? DictationPanelLayout.maxListHeight
        if abs(maxListHeight - next) > 0.5 { maxListHeight = next }
    }

    private func measuredContentHeight() -> CGFloat {
        guard let hosting = hostingView else { return panel?.frame.height ?? 360 }
        hosting.layoutSubtreeIfNeeded()
        let intrinsic = hosting.intrinsicContentSize
        let raw = intrinsic.height > 0 && intrinsic.height.isFinite ? intrinsic.height : hosting.fittingSize.height
        return max(160, ceil(raw))
    }

    /// Called when SwiftUI's measured height changes (e.g. expanding sessions or showing a toast).
    func contentHeightChanged(_ height: CGFloat) {
        let rounded = ceil(height)
        guard rounded > 0, abs(measuredHeight - rounded) > 0.5 else { return }
        measuredHeight = rounded
        DispatchQueue.main.async { [weak self] in
            self?.resizePanelToFit(height: rounded)
        }
    }

    private func resizePanelToFit(height: CGFloat, screen: NSScreen? = nil) {
        guard let panel else { return }
        let targetScreen = screen ?? panel.screen ?? targetScreen()
        updateMaxListHeight(for: targetScreen)
        let visible = targetScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = DictationPanelLayout.resizedFrame(from: panel.frame, newHeight: height, in: visible)
        if abs(panel.frame.height - frame.height) > 0.5 || abs(panel.frame.origin.y - frame.origin.y) > 0.5 {
            panel.setFrame(frame, display: true)
        }
    }

    /// Upper third of the screen with the mouse, like Spotlight.
    private func position(_ panel: NSPanel, height: CGFloat, on screen: NSScreen?) {
        guard let screen else { return }
        let size = CGSize(width: DictationPanelLayout.panelWidth, height: height)
        panel.setFrame(DictationPanelLayout.initialFrame(size: size, in: screen.visibleFrame), display: true)
    }

    func windowDidResignKey(_ notification: Notification) {
        // Clicking elsewhere puts it away, unless it is still listening.
        guard !Dictation.shared.isActive(for: self) else { return }
        panel?.orderOut(nil)
    }

    // MARK: DictationTarget

    var dictationTextView: NSTextView? { textView }

    func focus() {
        panel?.makeKey()
        panel?.makeFirstResponder(textView)
    }

    func dictationToast(_ text: String, seconds: TimeInterval) {
        toastWork?.cancel()
        toast = text
        let work = DispatchWorkItem { [weak self] in self?.toast = nil }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    func submitCurrentDraft() {
        let how = pendingSend ?? (newSession: false, reveal: false)
        pendingSend = nil
        send(newSession: how.newSession, reveal: how.reveal)
    }

    func textDidChange(_ notification: Notification) {
        isEmpty = textView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if textView.string.isEmpty { DictationLog.shared.draftEmptied(self) }
        if !settingText { Dictation.shared.draftEdited(in: self) }
    }

    // MARK: Keys

    private func handleKey(_ event: NSEvent, keyEquivalent: Bool) -> Bool {
        let mods = event.modifierFlags.intersection([.shift, .control, .option, .command])
        // Each key arrives once: ⌘ chords as key equivalents, the rest as keyDown.
        let ownPass = keyEquivalent == mods.contains(.command)
        // Picking a target works while talking too.
        if ownPass, handleNavigation(event, mods: mods) { return true }
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if ownPass, isReturn, mods.subtracting([.command, .shift]).isEmpty, Dictation.shared.isActive(for: self) {
            pendingSend = (mods.contains(.command), mods.contains(.shift))
            Dictation.shared.finish(send: true)
            return true
        }
        if Dictation.shared.handleKey(event, in: self, keyEquivalent: keyEquivalent) { return true }
        guard ownPass else { return false }
        switch event.keyCode {
        case 53:  // Esc
            dismiss()
            return true
        case 36, 76:  // Return
            guard mods.subtracting([.command, .shift]).isEmpty else { return false }
            send(newSession: mods.contains(.command), reveal: mods.contains(.shift))
            return true
        default:
            return false
        }
    }

    /// Up/Down, Tab and ⌃1–9.
    private func handleNavigation(_ event: NSEvent, mods: NSEvent.ModifierFlags) -> Bool {
        switch event.keyCode {
        case 125, 126:  // Down, Up
            guard mods.isEmpty else { return false }
            selected = Model.move(selected, by: event.keyCode == 125 ? 1 : -1, in: rows)
            return true
        case 48:  // Tab: list or hide the selected project's sessions
            guard mods.isEmpty else { return false }
            toggleExpanded()
            return true
        default:
            break
        }
        // ⌃1–9 picks a row.
        if mods == .control, let digit = event.charactersIgnoringModifiers.flatMap(Int.init), (1...9).contains(digit),
           digit <= rows.count
        {
            selected = rows[digit - 1].target
            return true
        }
        return false
    }

    func toggleExpanded() {
        guard let row = rows.first(where: { $0.target == selected }) else { return }
        let path = row.projectPath
        expanded = (expanded == path || !row.expandable) ? nil : path
        rows = Model.rows(projects: projects, lastSession: lastSession, expanded: expanded)
        if !rows.contains(where: { $0.target == selected }) { selected = .conductor(projectPath: path) }
    }

    // MARK: Targets

    private func reloadTargets() {
        guard let workspace = WorkspaceController.existing?.workspace else {
            projects = []
            lastSession = nil
            rows = Model.rows(projects: [], lastSession: nil, expanded: nil)
            return
        }
        projects = workspace.sidebarList.allProjectGroups.filter { !$0.isHidden }.map { group in
            let paneDates = group.openPanes.map { $0.lastResponseDate ?? $0.createdAt }
            let sessionDates = group.recentSessions.compactMap(\.updatedDate)
                + group.hostedSessions.compactMap(\.updatedDate)
            return Model.Project(
                path: group.path, name: group.name,
                lastActive: (paneDates + sessionDates).max() ?? .distantPast,
                sessions: group.openPanes.map { Model.Session(id: $0.id, title: Self.title($0)) })
        }
        if let pane = workspace.selectedPane {
            let path = workspace.projectPath(for: pane)
            let name = projects.first { $0.path == path }?.name ?? ProjectGroup.displayName(forPath: path)
            lastSession = (Model.Session(id: pane.id, title: Self.title(pane)), name, path)
        } else {
            lastSession = nil
        }
        if let expanded, !projects.contains(where: { $0.path == expanded }) { self.expanded = nil }
        rows = Model.rows(projects: projects, lastSession: lastSession, expanded: expanded)
    }

    private static func title(_ pane: SessionPane) -> String {
        let title = pane.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "Untitled session" : title
    }

    // MARK: Sending

    func send(newSession: Bool, reveal: Bool) {
        let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            dictationToast("Say or type something first.", seconds: 2)
            return
        }
        guard let workspace = WorkspaceController.existing?.workspace else {
            dictationToast("Open a Pcode window first.", seconds: 3)
            return
        }
        guard let row = rows.first(where: { $0.target == selected }) else { return }
        if newSession {
            guard let path = row.projectPath else {
                dictationToast("Pick a project to start a new session in.", seconds: 3)
                return
            }
            guard let pane = workspace.newSession(directory: path, reuseDraft: false) else {
                dictationToast("Couldn't start a session there.", seconds: 3)
                return
            }
            guard pane.composer.submit(text) else { return couldNotSend() }
            if reveal { workspace.select(pane) }
        } else {
            switch row.target {
            case .conductor(let path):
                Self.routeConductor(to: path, in: workspace, reveal: reveal)
                // The text stays in the panel until Conductor takes it.
                Self.submitToConductor(text, in: workspace) { [weak self] sent in
                    guard let self else { return }
                    if sent { self.sent(text, row, reveal: reveal, workspace: workspace) } else { self.couldNotSend() }
                }
                return
            case .session(let id):
                guard let pane = workspace.panes.first(where: { $0.id == id }) else {
                    dictationToast("That session closed.", seconds: 3)
                    reloadTargets()
                    return
                }
                guard pane.composer.submit(text) else { return couldNotSend() }
                if reveal { workspace.select(pane) }
            }
        }
        sent(text, row, reveal: reveal, workspace: workspace)
    }

    private func sent(_ text: String, _ row: Model.Row, reveal: Bool, workspace: Workspace) {
        remembered = row.target
        sentAt = Date()
        DictationLog.shared.sent(text, from: self)
        clearText()
        panel?.orderOut(nil)
        if reveal {
            NSApp.activate()
            workspace.window?.makeKeyAndOrderFront(nil)
        }
    }

    private func couldNotSend() {
        if !isVisible { present() }
        dictationToast("Couldn't send yet: it may be busy or starting. Your text is still here.", seconds: 4)
    }

    /// Scope Conductor like `openConductor(forProject:)`, but only show it when revealing, so a
    /// send from another app doesn't rearrange the main window behind the user.
    private static func routeConductor(to path: String?, in workspace: Workspace, reveal: Bool) {
        let hadPane = workspace.conductorPane != nil
        var switchedProfile = false
        if let path {
            let normalized = Paths.normalize(path)
            ProfileStore.shared.reload()
            let profileID = ProfileStore.shared.profile(forProject: normalized).id
            if profileID != workspace.conductorProfileID {
                workspace.setConductorProfile(profileID)
                switchedProfile = true
            }
            workspace.selectConductorProject(normalized, recordHistory: reveal)
        } else {
            workspace.selectConductorProject(nil, recordHistory: reveal)
        }
        if reveal {
            workspace.showConductor()
        } else if !(switchedProfile && hadPane) {
            // A profile switch with a pane open brings up the fresh pane itself.
            workspace.ensureConductorPane()
        }
    }

    /// Conductor's pane may be starting (or switching profile): submit once it exists.
    private static func submitToConductor(
        _ text: String, in workspace: Workspace, attempt: Int = 0, done: @escaping (Bool) -> Void
    ) {
        if let composer = workspace.conductorPane?.composer {
            done(composer.submit(text))
            return
        }
        guard attempt < 50 else { return done(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak workspace] in
            guard let workspace else { return done(false) }
            submitToConductor(text, in: workspace, attempt: attempt + 1, done: done)
        }
    }

    private func clearText() {
        settingText = true
        textView.string = ""
        settingText = false
        isEmpty = true
        textView.undoManager?.removeAllActions()
    }
}

/// The panel's content: dictation bar or hint, the text, the targets, and the keys.
struct DictationPanelView: View {
    @ObservedObject var panel: DictationPanel
    @ObservedObject var dictation: Dictation
    @ObservedObject private var holdPrefs = DictationHoldKeyPreferences.shared

    private var dictatingHere: Bool { dictation.isActive(for: panel) }

    var body: some View {
        let listHeight = DictationPanelLayout.listHeight(
            rowCount: panel.rows.count, maxListHeight: panel.maxListHeight)
        let scrolls = DictationPanelLayout.needsScroll(
            rowCount: panel.rows.count, maxListHeight: panel.maxListHeight)

        VStack(alignment: .leading, spacing: 10) {
            header
                .frame(height: DictationPanelLayout.rowHeight)
            DictationPanelEditor(scrollView: panel.scrollView)
                .frame(height: 72)
                .overlay(alignment: .topLeading) {
                    if panel.isEmpty && !dictatingHere {
                        Text(placeholder)
                            .font(.system(size: 15))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .allowsHitTesting(false)
                    }
                }
            Divider()
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: scrolls) {
                    VStack(spacing: DictationPanelLayout.rowSpacing) {
                        ForEach(Array(panel.rows.enumerated()), id: \.element.id) { index, row in
                            rowView(row, index: index)
                                .id(row.id)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .frame(height: listHeight)
                .onChange(of: panel.selected) { _, target in
                    proxy.scrollTo(target)
                }
            }
            if let toast = panel.toast {
                Text(toast)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("↩ send · ⇧↩ send and show · ⌘↩ new session in project · ⇥ sessions · esc close")
                .font(.system(size: 10.5))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: DictationPanelLayout.panelWidth)
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1))
        .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height in
            panel.contentHeightChanged(height)
        }
    }

    @ViewBuilder private var header: some View {
        if dictatingHere {
            DictationBar(dictation: dictation, accent: .pcodeAccent)
        } else {
            HStack(spacing: 8) {
                Button {
                    Dictation.shared.toggle(panel)
                } label: {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help("Dictate")
                .accessibilityLabel("Dictate")
                Text("Dictate to Pcode")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
            }
        }
    }

    private var placeholder: String {
        // The Quick Keys key only talks into composers.
        let key = holdPrefs.holdKey
        return key.worksEverywhere
            ? "Hold \(key.shortLabel(trigger: .off)) to talk, or type" : "Type, or click the microphone"
    }

    private func rowView(_ row: DictationPanelModel.Row, index: Int) -> some View {
        let isSelected = row.target == panel.selected
        return HStack(spacing: 8) {
            Image(systemName: icon(row))
                .font(.system(size: 11, weight: .medium))
                .frame(width: 16)
            Text(row.title)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
            Text(row.detail)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if row.expandable {
                Image(systemName: panel.expanded == row.projectPath ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 8)
            if index < 9 {
                Text("⌃\(index + 1)")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.leading, row.indented ? 26 : 6)
        .padding(.trailing, 6)
        .frame(height: DictationPanelLayout.rowHeight)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.22) : Color.clear))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            panel.selected = row.target
            panel.send(newSession: false, reveal: false)
        }
        .onTapGesture { panel.selected = row.target }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }

    private func icon(_ row: DictationPanelModel.Row) -> String {
        switch row.target {
        case .conductor: Conductor.systemImage
        case .session: "text.bubble"
        }
    }
}

/// Hosts the panel's long-lived scroll view (and its text view) in SwiftUI.
private struct DictationPanelEditor: NSViewRepresentable {
    let scrollView: NSScrollView

    func makeNSView(context: Context) -> NSScrollView { scrollView }
    func updateNSView(_ nsView: NSScrollView, context: Context) {}
}
