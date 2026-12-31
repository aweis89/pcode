import SwiftUI

/// The Inspector's Browser tab: the session's live browser and who is driving it.
struct LiveBrowserInspectorView: View {
    @ObservedObject var pane: SessionPane

    var body: some View {
        if let browser = pane.liveBrowser {
            LiveBrowserView(browser: browser, pane: pane)
                .id(ObjectIdentifier(browser))
        } else {
            LiveBrowserAbsent(pane: pane)
        }
    }
}

/// Before there is a browser: starting, or why it didn't.
private struct LiveBrowserAbsent: View {
    @ObservedObject var pane: SessionPane

    var body: some View {
        VStack(spacing: 10) {
            if pane.liveBrowserStarting {
                ProgressView().controlSize(.small)
                Text("Opening the browser…").foregroundStyle(.secondary)
            } else {
                Image(systemName: LiveBrowser.icon).font(.system(size: 28)).foregroundStyle(.secondary)
                Text(pane.liveBrowserFailure ?? "A browser you and the agent share.")
                    .multilineTextAlignment(.center).textSelection(.enabled)
                Button(pane.liveBrowserFailure == nil ? "Open Browser" : "Try Again") { pane.startLiveBrowser() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .font(.callout)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct LiveBrowserView: View {
    @ObservedObject var browser: LiveBrowser
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    let pane: SessionPane

    var body: some View {
        VStack(spacing: 0) {
            let hasTabs = browser.listedPages.count > 1
            if hasTabs { LiveBrowserTabs(browser: browser).panelControlsInset() }
            // The top row makes room for the panel's own controls.
            LiveBrowserToolbar(browser: browser, pane: pane)
                .padding(.trailing, hasTabs ? 0 : PanelControls.width)
            if browser.finding, browser.status == .live { LiveBrowserFindBar(browser: browser) }
            if browser.isAsking { request.transition(.opacity) }
            if browser.status == .live, let managed = browser.managed { managedNotice(managed) }
            if browser.status == .live, browser.offersToSave, !browser.isAsking { saveOffer }
            ZStack {
                LiveSurfaceHost(surface: browser.surface)
                if browser.showsStartPage { LiveBrowserStartPage(browser: browser, project: pane.directory) }
                if let dialog = browser.dialog { LiveBrowserDialog(browser: browser, dialog: dialog) }
                if let question = browser.signIn {
                    LiveBrowserSignInView(question: question) {
                        browser.answerSignIn($0)
                        browser.focusPage()
                    }
                }
                if browser.crashed { crashed }
                if browser.status == .connecting { ProgressView().controlSize(.small) }
                if browser.status == .closed { closed }
            }
            .overlay { LiveStageBorder(held: browser.held, agentActive: browser.agentActive && !browser.userDriving) }
            .overlay(alignment: .bottom) {
                if browser.changingLogins || browser.notice != nil {
                    loginsNotice
                } else if let action = browser.action, !action.isAtCursor, browser.shownID == browser.agentPageID {
                    LiveAgentCaption(action: action).transition(.opacity.combined(with: .offset(y: 6)))
                }
            }
            .animation(.easeOut(duration: 0.2), value: browser.action == nil)
            .overlay(alignment: .bottomTrailing) { statsBadge }
        }
    }

    private var crashed: some View {
        VStack(spacing: 10) {
            Text("This page crashed.").foregroundStyle(.secondary)
            Button("Reload") { browser.reopenCrashed() }.buttonStyle(.borderedProminent)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(surfaceColors.background)
    }

    private var closed: some View {
        VStack(spacing: 10) {
            Text("The browser closed.").foregroundStyle(.secondary)
            Button("Open It Again") { pane.startLiveBrowser() }
                .buttonStyle(.borderedProminent)
                .disabled(pane.liveBrowserStarting)
            if let failure = pane.liveBrowserFailure { Text(failure).font(.caption).foregroundStyle(.secondary) }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(surfaceColors.background)
    }

    private var request: some View {
        HStack(spacing: 10) {
            Image(systemName: SessionAttention.symbolName(forKind: SessionAttention.handover))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.pcodeAttention)
            VStack(alignment: .leading, spacing: 1) {
                Text("Your turn").font(.caption.weight(.semibold)).foregroundStyle(Color.pcodeAttention)
                Text(browser.reason).font(.callout.weight(.medium)).lineLimit(3).textSelection(.enabled)
            }
            Spacer(minLength: 4)
            Button("Done, Hand Back") { browser.handBack() }
                .buttonStyle(.borderedProminent).tint(.pcodeAttention)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Color.pcodeAttention.opacity(0.13))
        .overlay(alignment: .bottom) { Rectangle().fill(Color.pcodeAttention.opacity(0.35)).frame(height: 1) }
        .accessibilityElement(children: .contain)
    }

    private func managedNotice(_ managed: LiveBrowser.Managed) -> some View {
        LiveBrowserStrip(
            image: "building.2",
            text: "Your organization manages \(managed.browser). Extensions it adds run here too, and some can read every page."
        ) {
            if !managed.instead.isEmpty {
                Button("Use \(managed.insteadName)") { browser.useInstead() }
                    .help("New browsers will be \(managed.insteadName). Logins saved in \(managed.browser) don't move to it.")
            }
            Button("OK") { browser.dismissManaged() }
        }
    }

    private var saveOffer: some View {
        let project = browser.logins?.project ?? "this project"
        let saved = browser.logins?.saved == true
        let site = browser.siteOffered
        return LiveBrowserStrip(
            image: "key.fill",
            text: !site.isEmpty ? "Signed in to \(site)? Stay signed in to it in \(project), saved each time you sign in." : saved ? "Signed in? Add it to the logins saved for \(project)." : "Signed in? Stay signed in the next time you open a browser in \(project)."
        ) {
            Button("Not Now") { browser.declineToSave() }
            Button(!site.isEmpty ? "Always Save This Site" : saved ? "Update Logins…" : "Save Logins…") { browser.askToSaveLogins(always: site) }
                .buttonStyle(.borderedProminent)
        }
    }

    private var loginsNotice: some View {
        HStack(spacing: 8) {
            if let notice = browser.notice {
                Image(systemName: notice.failed ? "exclamationmark.triangle" : "checkmark.circle")
                    .foregroundStyle(notice.failed ? .orange : .secondary)
                Text(notice.text).lineLimit(3).textSelection(.enabled)
                Spacer(minLength: 4)
                if let file = notice.file {
                    Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                        .controlSize(.small).help("Show in Finder")
                }
                Button(action: browser.dismissNotice) { Image(systemName: "xmark").font(.caption2.weight(.bold)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel("Dismiss")
            } else {
                ProgressView().controlSize(.small)
                Text("Updating saved logins…").foregroundStyle(.secondary)
                Spacer(minLength: 4)
            }
        }
        .font(.callout)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(surfaceColors.background, in: RoundedRectangle(cornerRadius: 8))
        .shadow(radius: 6)
        .frame(maxWidth: 420)
        .padding(12)
    }

    @ViewBuilder private var statsBadge: some View {
        if browser.showsStats {
            Text(browser.stats)
                .font(.caption2.monospacedDigit())
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(.black.opacity(0.7), in: Capsule())
                .foregroundStyle(.white)
                .padding(8)
                .allowsHitTesting(false)
        }
    }
}

/// What the page asks, over the page it has frozen.
struct LiveBrowserDialog: View {
    @ObservedObject var browser: LiveBrowser
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    let dialog: LiveBrowser.Dialog
    /// Optional hook for tests; production routes through `browser.answerDialog`.
    var onAnswer: (@MainActor (Bool, String?) -> Void)? = nil
    @State private var text: String
    @FocusState private var typing: Bool

    init(
        browser: LiveBrowser,
        dialog: LiveBrowser.Dialog,
        onAnswer: (@MainActor (Bool, String?) -> Void)? = nil
    ) {
        self.browser = browser
        self.dialog = dialog
        self.onAnswer = onAnswer
        _text = State(initialValue: dialog.suggestion)
    }

    private var leaving: Bool { dialog.kind == "beforeunload" }

    var body: some View {
        ZStack {
            Color.black.opacity(0.25).contentShape(Rectangle()).onTapGesture {}
            VStack(alignment: .leading, spacing: 12) {
                Text(leaving ? "Leave this page?" : "\(dialog.site) says").font(.headline)
                ScrollView {
                    Text(verbatim: leaving ? "Changes you made may not be saved." : dialog.message)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 200).fixedSize(horizontal: false, vertical: true)
                if dialog.kind == "prompt" {
                    TextField("", text: $text)
                        .textFieldStyle(.roundedBorder)
                        .focused($typing)
                        .onSubmit { answer(true) }
                        .onExitCommand { answer(false) }
                        .accessibilityLabel("Answer")
                }
                HStack {
                    Spacer()
                    if dialog.kind != "alert" {
                        Button(leaving ? "Stay" : "Cancel") { answer(false) }
                    }
                    Button(leaving ? "Leave" : "OK") { answer(true) }
                        .buttonStyle(.borderedProminent)
                }
            }
            .font(.callout)
            .padding(16)
            .frame(maxWidth: 340)
            .background(surfaceColors.background, in: RoundedRectangle(cornerRadius: 10))
            .shadow(radius: 12)
            .padding(16)
            .background {
                LiveBrowserDialogKeyMonitor(dialog: dialog, answer: answer)
            }
        }
        .onAppear {
            text = dialog.suggestion
            // Only from the page: a draft elsewhere keeps the keyboard.
            typing = dialog.kind == "prompt" && browser.surface.window?.firstResponder === browser.surface
        }
        .onChange(of: dialog) { _, next in
            text = next.suggestion
        }
    }

    private func answer(_ accept: Bool) {
        let promptText = dialog.kind == "prompt" ? text : nil
        if let onAnswer {
            onAnswer(accept, promptText)
        } else {
            browser.answerDialog(accept, text: promptText)
            browser.focusPage()
        }
    }
}

/// Scoped Return/Escape monitor for `LiveBrowserDialog`: answers the dialog when focus is
/// not on an editable text field or another live/terminal surface, so inline dialogs never
/// steal Return/Escape from the session composer, address bar, source editor, or terminal.
struct LiveBrowserDialogKeyMonitor: NSViewRepresentable {
    let dialog: LiveBrowser.Dialog
    let answer: @MainActor (Bool) -> Void

    static func acceptChoice(
        for event: NSEvent,
        in window: NSWindow,
        firstResponder: NSResponder?,
        dialogKind: String
    ) -> Bool? {
        guard event.window === window,
              window.attachedSheet == nil,
              !event.isARepeat,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        else { return nil }
        if let text = firstResponder as? NSTextInputClient, text.hasMarkedText() { return nil }
        if firstResponder is NSTextView { return nil }
        if firstResponder is LiveSurface { return nil }
        if firstResponder is Ghostty.SurfaceView { return nil }
        if event.keyCode == 53 { return dialogKind == "alert" }
        if [36, 76].contains(event.keyCode) { return true }
        return nil
    }

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.dialog = dialog
        view.answer = answer
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.dialog = dialog
        view.answer = answer
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.tearDown()
    }

    final class MonitorView: NSView {
        var dialog: LiveBrowser.Dialog?
        var answer: (@MainActor (Bool) -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { install() } else { tearDown() }
        }

        private func install() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, let dialog = self.dialog else { return event }
                if let accept = LiveBrowserDialogKeyMonitor.acceptChoice(
                    for: event,
                    in: window,
                    firstResponder: window.firstResponder,
                    dialogKind: dialog.kind
                ) {
                    self.answer?(accept)
                    return nil
                }
                return event
            }
        }

        func tearDown() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}

struct LiveBrowserTabs: View {
    @ObservedObject var browser: LiveBrowser

    static let minTabWidth: CGFloat = 110
    static let maxTabWidth: CGFloat = 200

    var body: some View {
        HStack(spacing: 4) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(browser.listedPages) { page in
                            LiveBrowserTabItem(
                                page: page, selected: page.id == browser.shownID, agents: page.id == browser.agentPageID,
                                show: { browser.show(page.id) }, close: { browser.closeTab(page.id) })
                                .id(page.id)
                        }
                    }
                    .frame(maxHeight: .infinity)
                }
                .onChange(of: browser.shownID, initial: true) { _, id in
                    guard let id else { return }
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(id)
                    }
                }
            }
            LiveStageButton(image: "plus", help: "New tab (⌘T)") { browser.newTab() }
                .fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
    }
}

struct LiveBrowserTabItem: View {
    let page: LiveBrowser.Page
    let selected: Bool
    let agents: Bool
    let show: () -> Void
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 5) {
            SiteIcon(url: page.url)
            Text(page.name).font(.caption).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            if hovering || selected {
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 16, height: 16) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .fixedSize()
                    .accessibilityLabel("Close \(page.name)")
            } else if agents {
                Circle().fill(Color.accentColor).frame(width: 6, height: 6)
            }
        }
        .padding(.horizontal, 7)
        .frame(minWidth: LiveBrowserTabs.minTabWidth, maxWidth: LiveBrowserTabs.maxTabWidth)
        .frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 6).fill(.primary.opacity(selected ? 0.1 : hovering ? 0.05 : 0)))
        .contentShape(Rectangle())
        .onTapGesture(perform: show)
        .onHover { hovering = $0 }
        .help(agents ? "\(page.name)\nThe agent is on this tab" : page.name)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { show() }
        .accessibilityAction(named: "Close Tab") { close() }
    }
}

/// One thing to know about the browser, above its page.
struct LiveBrowserStrip<Actions: View>: View {
    let image: String
    let text: String
    @ViewBuilder let actions: Actions

    /// Keeps enough room for readable multi-line prose beside the buttons before stacking
    /// the actions below so warnings never truncate away in a 320pt Inspector.
    static var minLeadingWidth: CGFloat { 180 }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: image)
                .foregroundStyle(.secondary)
                .padding(.top, 2)
                .accessibilityHidden(true)
            AdaptiveActionRowLayout(
                horizontalSpacing: 10,
                verticalSpacing: 7,
                minLeadingWidth: Self.minLeadingWidth
            ) {
                Text(text)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ChipFlowLayout(spacing: 6) {
                    actions
                }
                .controlSize(.small)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.primary.opacity(0.05))
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
    }
}

private struct LiveBrowserToolbar: View {
    @ObservedObject var browser: LiveBrowser
    let pane: SessionPane
    /// Too narrow for every button and an address worth reading: the rest go in the menu.
    @State private var compact = false

    var body: some View {
        HStack(spacing: 4) {
            Group {
                LiveStageButton(image: "chevron.left", help: "Back (⌘[)") { browser.go(-1) }
                if !compact {
                    LiveStageButton(image: "chevron.right", help: "Forward (⌘])") { browser.go(1) }
                    LiveStageButton(image: "arrow.clockwise", help: "Reload (⌘R)") { browser.reload() }
                }
            }
            .disabled(browser.showsStartPage || !usable)
            // Never disabled: a field that is can't be given the keyboard as the browser opens.
            LiveBrowserAddressField(browser: browser)
                .padding(.horizontal, 4)
            Group {
                // Stays while pointing, as the way to cancel.
                if !compact || browser.picking {
                    LiveStageButton(
                        image: "scope", help: browser.picking ? "Cancel pointing" : "Point at an element to describe it in the composer",
                        active: browser.picking
                    ) { browser.togglePicking() }
                    .disabled(browser.showsStartPage)
                }
                LiveDriverControl(
                    held: browser.held, userDriving: browser.userDriving, agentActive: browser.agentActive,
                    compact: compact, takeOver: browser.takeOver, handBack: browser.handBack)
            }
            .disabled(!usable)
            menu
        }
        .padding(.horizontal, 8)
        .frame(height: PanelControls.rowHeight)
        .onGeometryChange(for: Bool.self) { $0.size.width < 420 } action: { compact = $0 }
    }

    private var usable: Bool { browser.status == .live }

    private var menu: some View {
        Menu {
            if compact {
                Group {
                    Button("Forward") { browser.go(1) }
                    Button("Reload") { browser.reload() }
                    Button("Point at an Element") { browser.togglePicking() }
                }
                .disabled(browser.showsStartPage || !usable)
                Divider()
            }
            Button("New Tab") { browser.newTab() }.disabled(!usable)
            Button("Find on Page…") { browser.startFinding() }.disabled(browser.showsStartPage || !usable)
            if let logins = browser.logins { loginItems(logins) }
            if !browser.strayPages.isEmpty {
                Section("Other Tabs") {
                    ForEach(browser.strayPages) { page in Button(page.name) { browser.show(page.id) } }
                }
            }
            Button("Open in a Window") { pane.openBrowserInWindow() }
                .disabled(!usable)
                .help("For what doesn't work here, such as passkeys. You may have to sign in again there.")
            Toggle("Show Frame Rate and Input Delay", isOn: $browser.showsStats)
            Divider()
            Button("Quit Browser") { pane.quitLiveBrowser() }
        } label: {
            Image(systemName: "ellipsis").frame(width: 26, height: 26)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Browser options")
        .confirmationDialog(
            "Save \(browser.siteToSave.isEmpty ? "this browser's logins" : browser.siteToSave) for \(browser.logins?.project ?? "this project")?",
            isPresented: $browser.confirmingSave
        ) {
            Button(browser.siteToSave.isEmpty ? "Save Logins" : "Always Save") { browser.saveLogins() }
        } message: {
            Text(!browser.siteToSave.isEmpty ? "New browsers in this project start signed in to this site, and the agent can act as you on it, and on any other site that shares its login. It is saved again each time you sign in." : "New browsers in this project start signed in to every site you're signed in to here, and the agent can act as you on them. This replaces everything saved before, so sites you aren't signed in to here are lost.")
        }
    }

    private func loginItems(_ logins: LiveBrowser.Logins) -> some View {
        Section(logins.saved ? "New browsers in \(logins.project) start signed in" : "New browsers in \(logins.project) start signed out") {
            Button(logins.saved ? "Update Saved Logins…" : "Save Logins…") { browser.askToSaveLogins() }
            let site = browser.siteToAdd
            if !site.isEmpty { Button("Always Save \(site)") { browser.askToSaveLogins(always: site) } }
            if let sites = logins.sites, !sites.isEmpty {
                Menu("Sites Always Saved") {
                    ForEach(sites, id: \.self) { site in Button("Stop Saving \(site)") { browser.stopSaving(site) } }
                }
            }
            if logins.saved { Button("Forget Saved Logins") { browser.forgetLogins() } }
        }
        .disabled(browser.changingLogins || !usable)
    }
}

/// Tracks the address bar's displayed URL across submitted (pending) CDP navigations,
/// committed page updates, tab switches, and user edits.
struct LiveBrowserAddressState: Equatable {
    struct Pending: Equatable {
        let tabID: String?
        let url: String
    }

    private(set) var pending: Pending?

    /// Resolves submitted text the same way `LiveBrowser.navigate(to:)` does.
    static func resolvedURL(for input: String) -> String? {
        LiveBrowserAddress.url(from: input) ?? LiveBrowserAddress.search(for: input)
    }

    /// Formats a URL for display: full address while editing, trimmed host/path at rest.
    static func displayURL(_ url: String, editing: Bool) -> String {
        guard !url.isEmpty else { return "" }
        if editing { return url }
        let plain = url.replacing(/^https?:\/\//, with: "")
        return plain.hasSuffix("/") && plain.dropLast().contains("/") == false ? String(plain.dropLast()) : plain
    }

    @discardableResult
    mutating func submit(_ input: String, tabID: String?) -> String? {
        guard let url = Self.resolvedURL(for: input) else {
            pending = nil
            return nil
        }
        pending = Pending(tabID: tabID, url: url)
        return url
    }

    mutating func clearPending() {
        pending = nil
    }

    mutating func pageURLDidChange(from oldURL: String?, to newURL: String?, tabID: String?) {
        guard let pending else { return }
        if pending.tabID != tabID {
            self.pending = nil
            return
        }
        guard let newURL, !newURL.isEmpty else { return }
        // A brand-new tab announcing `about:blank` before navigation commits shouldn't clear pending.
        let isBlank = newURL == "about:blank" || newURL.hasPrefix("chrome://newtab")
        let pendingIsBlank = pending.url == "about:blank" || pending.url.hasPrefix("chrome://newtab")
        if isBlank && !pendingIsBlank && (oldURL == nil || oldURL?.isEmpty == true) {
            return
        }
        self.pending = nil
    }

    mutating func tabDidChange(to tabID: String?) {
        if pending?.tabID != tabID {
            pending = nil
        }
    }

    func shownAddress(page: LiveBrowser.Page?, tabID: String?, editing: Bool) -> String {
        if let pending, pending.tabID == tabID {
            return Self.displayURL(pending.url, editing: editing)
        }
        guard let page, !page.isBlank else { return "" }
        return Self.displayURL(page.url, editing: editing)
    }
}

private struct LiveBrowserAddressField: View {
    @ObservedObject var browser: LiveBrowser
    @State private var address = ""
    @State private var addressState = LiveBrowserAddressState()
    @State private var pendingTask: Task<Void, Never>?
    @FocusState private var editing: Bool
    @State private var leaving = false

    private var shownAddress: String {
        addressState.shownAddress(page: browser.shownPage, tabID: browser.shownID, editing: editing)
    }

    var body: some View {
        TextField("Search or enter address", text: $address)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
            .lineLimit(1)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 7).fill(.primary.opacity(0.07)))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(Color.accentColor.opacity(editing ? 0.8 : 0), lineWidth: 1.5) }
            .focused($editing)
            .onSubmit {
                let submitted = address
                let pendingURL = addressState.submit(submitted, tabID: browser.shownID)
                browser.navigate(to: submitted)
                schedulePendingTimeout(for: pendingURL)
                leave()
            }
            .onExitCommand {
                clearPending()
                leave()
            }
            .onAppear { address = shownAddress }
            .onDisappear {
                browser.editingAddress = false
                pendingTask?.cancel()
                pendingTask = nil
            }
            .onChange(of: address) { _, newValue in
                if editing, addressState.pending != nil, newValue != shownAddress {
                    clearPending()
                }
            }
            .onChange(of: browser.shownPage?.url) { oldURL, newURL in
                addressState.pageURLDidChange(from: oldURL, to: newURL, tabID: browser.shownID)
                if addressState.pending == nil {
                    pendingTask?.cancel()
                    pendingTask = nil
                }
                if !editing { address = shownAddress }
            }
            .onChange(of: browser.shownID) { _, newID in
                addressState.tabDidChange(to: newID)
                if addressState.pending == nil {
                    pendingTask?.cancel()
                    pendingTask = nil
                }
                address = shownAddress
            }
            .onChange(of: browser.status) { _, status in
                if status != .live {
                    clearPending()
                    if !editing { address = shownAddress }
                }
            }
            .onChange(of: browser.addressFocusToken, initial: true) { focusIfAsked() }
            .onChange(of: editing) { _, now in
                browser.editingAddress = now
                address = shownAddress
                guard !now, leaving else { return }
                leaving = false
                DispatchQueue.main.async { browser.focusPage() }
            }
            .onChange(of: browser.showsStartPage, initial: true) { _, blank in
                // Nothing else to do on an empty page, unless the user is busy elsewhere.
                if blank, browser.surface.window?.firstResponder === browser.surface { editing = true }
            }
    }

    private func clearPending() {
        addressState.clearPending()
        pendingTask?.cancel()
        pendingTask = nil
    }

    /// Reverts the optimistic pending URL if CDP navigation silently failed or was aborted
    /// (for instance, the user chose Stay on a `beforeunload` prompt).
    private func schedulePendingTimeout(for url: String?) {
        pendingTask?.cancel()
        pendingTask = nil
        guard let url else { return }
        pendingTask = Task {
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            if addressState.pending?.url == url {
                addressState.clearPending()
                if !editing { address = shownAddress }
            }
            pendingTask = nil
        }
    }

    /// Back to the page, once the field has let go: it would leave the window with nothing.
    private func leave() {
        leaving = true
        editing = false
    }

    /// Once per request, however often the view is rebuilt.
    private func focusIfAsked() {
        guard !browser.addressFocusHandled else { return }
        browser.addressFocusHandled = true
        DispatchQueue.main.async {
            editing = true
            DispatchQueue.main.async {
                // The field's own editor only: anywhere else this would select a draft.
                if editing, let editor = browser.surface.window?.fieldEditorInUse { editor.selectAll(nil) }
            }
        }
    }
}

/// What a blank tab offers instead of white: this project's servers and the last addresses.
private struct LiveBrowserStartPage: View {
    @ObservedObject var browser: LiveBrowser
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    let project: String
    @State private var servers: [LiveBrowserServer] = []
    @State private var recents = LiveBrowserRecents.all()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Where to?").font(.title2.weight(.semibold))
                    Text("You and the agent share this browser. Send a message while a page is open and it starts on that page.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !servers.isEmpty {
                    section("Running on This Mac") {
                        ForEach(servers.prefix(8)) { server in
                            LiveBrowserStartRow(
                                url: server.url, title: "localhost:\(server.port)", detail: "\(server.folder) · \(server.command)",
                                highlighted: server.belongs(to: project)
                            ) { open(server.url) }
                        }
                    }
                }
                if !recents.isEmpty {
                    section("Recent") {
                        ForEach(recents, id: \.self) { url in
                            LiveBrowserStartRow(url: url, title: url.replacingOccurrences(of: "https://", with: ""), detail: "") { open(url) }
                        }
                    }
                }
                if servers.isEmpty, recents.isEmpty {
                    Label("Start a dev server and it shows up here.", systemImage: "bolt.horizontal")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 460, alignment: .leading)
            .padding(.horizontal, 28).padding(.vertical, 40)
            .frame(maxWidth: .infinity)
        }
        .background(surfaceColors.background)
        .task {
            while !Task.isCancelled {
                servers = LiveBrowserServer.ordered(await LiveBrowserServer.running(), project: project)
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .onAppear { recents = LiveBrowserRecents.all() }
    }

    private func open(_ url: String) {
        browser.navigate(to: url)
        browser.focusPage()
    }

    private func section<Rows: View>(_ title: String, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 10)
            rows()
        }
    }
}

private struct LiveBrowserStartRow: View {
    let url: String
    let title: String
    let detail: String
    var highlighted = false
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                SiteIcon(url: url)
                Text(title).font(.callout.weight(.medium)).lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                if highlighted {
                    Text("This project").font(.caption2.weight(.medium)).foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12), in: Capsule())
                }
                Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary).opacity(hovering ? 1 : 0)
            }
            .padding(.horizontal, 10).frame(height: 36)
            .background(RoundedRectangle(cornerRadius: 8).fill(.primary.opacity(hovering ? 0.08 : 0.035)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// Hosts a surface that outlives the view, so hiding it loses nothing.
struct LiveSurfaceHost: NSViewRepresentable {
    let surface: NSView

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ host: NSView, context: Context) {
        guard surface.superview !== host else { return }
        host.subviews.forEach { $0.removeFromSuperview() }
        surface.frame = host.bounds
        surface.autoresizingMask = [.width, .height]
        host.addSubview(surface)
    }
}
