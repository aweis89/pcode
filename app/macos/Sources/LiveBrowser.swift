import AppKit
import ImageIO

/// A session's live browser: a hidden Chrome the agent drives and this pane shows.
///
/// Frames and the user's input go straight between here and Chrome. Who may drive is the
/// session host's call (`src/pcode/live_browser.py`): input waits for its answer to `take`,
/// by which time the agent has been cut off. Hiding the view only stops the frames; the page
/// keeps its connection, size and state until the host closes the browser.
@MainActor
final class LiveBrowser: ObservableObject {
    struct Page: Identifiable, Equatable {
        let id: String
        var title: String
        var url: String
        var opener: String?

        /// The host its logins are saved under, spelled as its cookies spell it, or "" when it isn't a website.
        var site: String {
            guard let parts = URLComponents(string: url), ["http", "https"].contains(parts.scheme?.lowercased()) else { return "" }
            return parts.encodedHost?.lowercased() ?? ""
        }

        var isBlank: Bool { url.isEmpty || url == "about:blank" || url.hasPrefix("chrome://newtab") }

        /// Without the robot that marks the agent's tabs in a Chrome window of its own.
        var name: String {
            let title = title.hasPrefix("\u{1F916} ") ? String(title.dropFirst(2)) : title
            if isBlank { return "New Tab" }
            return title.isEmpty ? url : title
        }
    }

    /// A page's alert, confirm, prompt or "leave this page?", which hidden Chrome never draws.
    struct Dialog: Equatable {
        let kind: String
        let message: String
        let site: String
        let suggestion: String

        init(_ params: [String: Any]) {
            kind = params["type"] as? String ?? "alert"
            message = String((params["message"] as? String ?? "").prefix(2000))
            let url = URLComponents(string: params["url"] as? String ?? "")
            site = (url?.host).map { host in url?.port.map { "\(host):\($0)" } ?? host } ?? "This page"
            suggestion = params["defaultPrompt"] as? String ?? ""
        }
    }

    struct Logins: Equatable {
        let project: String
        let saved: Bool
        /// Hosts saved whenever the user signs in to them, or nil when the session's host is too old to.
        let sites: [String]?

        init?(_ value: Any?) {
            guard let value = value as? [String: Any], let project = value["project"] as? String else { return nil }
            self.project = project
            saved = value["saved"] as? Bool ?? false
            sites = value["sites"] as? [String]
        }
    }

    /// The browser's own organization can add extensions to it, which can read every page.
    struct Managed: Equatable {
        let browser: String
        /// Another one on this Mac that nobody manages, as an app's path, or "".
        let instead: String

        init?(_ value: Any?) {
            guard let value = value as? [String: Any], let browser = value["browser"] as? String else { return nil }
            self.browser = browser.isEmpty ? "this browser" : browser
            instead = value["instead"] as? String ?? ""
        }

        var insteadName: String { ((instead as NSString).lastPathComponent as NSString).deletingPathExtension }
    }

    struct Notice: Equatable {
        let text: String
        let failed: Bool

        init(_ text: String) { (self.text, failed) = (text, false) }

        init(action: String, site: String = "", error: String, project: String) {
            failed = !error.isEmpty
            text = switch (action, failed) {
            case ("forget", false): "Forgot the saved logins. This browser stays signed in until it closes."
            case ("forget", true): "Couldn't forget the logins: \(error)"
            case ("add", false), ("refresh", false): "Saved \(site). New browsers in \(project) start signed in to it."
            case ("add", true), ("refresh", true): "Couldn't save \(site): \(error)"
            case ("drop", false): "\(site) won't be saved again. Its last saved login stays until you choose Forget Saved Logins."
            case ("drop", true): "Couldn't stop saving \(site): \(error)"
            case (_, false): "Saved. New browsers in \(project) start with these logins."
            case (_, true): "Couldn't save the logins: \(error)"
            }
        }
    }

    static let icon = "macwindow.and.cursorarrow"

    enum Status: Equatable { case connecting, live, closed }

    @Published private(set) var status = Status.connecting
    @Published private(set) var pages: [Page] = []
    @Published private(set) var shownID: String?
    @Published private(set) var agentPageID = ""
    @Published private(set) var userDriving = false
    /// Taken with the button or at the agent's request, so it lasts until handed back.
    @Published private(set) var held = false
    @Published private(set) var reason = ""
    @Published private(set) var agentActive = false
    /// What the agent is doing, for a moment after it is done too: most actions are over in a blink.
    @Published private(set) var action: LiveAgentAction?
    private var doing: LiveAgentAction?
    private var forgetting: DispatchWorkItem?
    private var ringed: CGRect?
    @Published private(set) var picking = false
    /// What went wrong on the page last pointed at, as Chrome replays it.
    private var troubles = LiveBrowserTroubles()
    private var describing = false
    @Published var showsStats = false
    /// The project's saved logins, or nil when the host can't keep any.
    @Published private(set) var logins: Logins?
    @Published private(set) var changingLogins = false
    @Published var confirmingSave = false
    /// The one site that would be saved, always, or "" for everything once.
    @Published private(set) var siteToSave = ""
    /// The user seems to have just signed in somewhere: offer to keep it.
    @Published private(set) var offersToSave = false
    /// Where that was, or "" when only everything can be saved.
    @Published private(set) var siteOffered = ""
    private var declinedToSave = false
    /// Sites signed in to while logins were being saved, to see to after.
    private var signedInMeanwhile: [String] = []
    /// The tab a password was sent from, until it is known whether it was accepted.
    private var signingInOn: String?
    @Published private(set) var managed: Managed?
    /// Where having read the notice about `managed` is remembered, by browser.
    var defaults = UserDefaults.standard
    static let managedSeenKey = "LiveBrowserManagedSeen"
    /// How saving or forgetting them went.
    @Published private(set) var notice: Notice?
    /// The shown page is frozen until this is answered.
    @Published private(set) var dialog: Dialog?
    @Published private(set) var stats = ""

    /// Tabs either of us opened. Chrome's extensions open some of their own (`strayPages`).
    private var ours: Set<String>
    private let front: String

    /// The tabs worth listing. A blank one is only worth it while it is on screen.
    var listedPages: [Page] {
        pages.filter { $0.id == shownID || ((ours.contains($0.id) || $0.opener != nil) && !$0.isBlank) }
    }

    var strayPages: [Page] {
        pages.filter { page in !page.isBlank && !listedPages.contains { $0.id == page.id } }
    }

    /// Nothing is open on the shown tab yet, so there is somewhere to type an address instead.
    /// A popup is blank too while the page that opened it fills it in.
    var showsStartPage: Bool {
        status == .live && (shownPage.map { $0.isBlank && $0.opener == nil } ?? true)
    }

    /// The address field has the keyboard: page shortcuts work there too.
    var editingAddress = false
    /// Bumped by ⌘L.
    @Published private(set) var addressFocusToken = 0
    /// The field takes a request once, however often its view is rebuilt.
    var addressFocusHandled = true
    /// The user closed the last tab.
    var onLastTabClosed: (() -> Void)?

    var shownPage: Page? { pages.first { $0.id == shownID } }

    /// Chrome is started at this scale (`--force-device-scale-factor`): frames only come at the
    /// scale it started with, whatever a page is told. A 1x display draws them scaled down.
    static let frameScale: CGFloat = 2

    let surface = LiveBrowserSurface()
    /// The element the user pointed at, as text for the composer.
    var onPicked: ((String) -> Void)?

    private let chromeURL: URL
    private let controlURL: URL
    private var chrome: LiveBrowserSocket?
    private var control: LiveBrowserSocket?
    private var page: LiveBrowserSocket?
    private var visible = false
    private var size = CGSize.zero
    /// Follow the agent's tab until the user picks another.
    private var followsAgent = true

    private var takes = 0
    private var takeAnswered = Date.distantPast
    private var takePending = false
    private var queued: [() -> Void] = []
    private var checkingPress = false
    /// Buttons whose press reached the page; only those are released there.
    private var pressedInPage: Set<String> = []
    private var handBackWaiters: [() -> Void] = []
    /// Open on the shown page, perhaps not on screen yet.
    private var openDialog: Dialog?
    private var noticesShown = 0
    private var dialogsHeard = 0
    private var pickingFiles = false
    /// The tab the user last drove, until the agent acts there.
    private var usersTab = ""
    private var dragTimer: Timer?

    private let decoder = LiveBrowserFrameDecoder()
    private var meter = LiveBrowserMeter()

    /// `front` and `tabs` are what the host brought back in a Chrome it had closed: the tab to
    /// show first, and those that are ours rather than an extension's.
    init(chrome: URL, control: URL, front: String = "", tabs: [String] = []) {
        chromeURL = chrome
        controlURL = control
        self.front = front
        ours = Set(tabs)
        surface.browser = self
        decoder.onFrame = { [weak self] image in self?.show(image) }
    }

    func matches(chrome: URL, control: URL) -> Bool {
        status != .closed && chrome == chromeURL && control == controlURL
    }

    func open() {
        let control = LiveBrowserSocket(url: controlURL, label: "control") { [weak self] message in
            Task { @MainActor in self?.heardFromHost(message) }
        } onClose: { [weak self] in
            Task { @MainActor in self?.close() }
        }
        let chrome = LiveBrowserSocket(url: chromeURL, label: "chrome") { [weak self] message in
            Task { @MainActor in self?.heardFromChrome(message) }
        } onClose: { [weak self] in
            Task { @MainActor in self?.close() }
        }
        self.control = control
        self.chrome = chrome
        control.open()
        tellVisible()
        chrome.open()
        chrome.call("Target.setDiscoverTargets", ["discover": true])
        // The pages already open have all been announced by the time this is answered.
        chrome.call("Target.getTargets") { [weak self] _ in Task { @MainActor in self?.showFirstPage() } }
    }

    /// The agent's tab, else a blank one to start from, else what was left open when the app
    /// last looked: it may have restarted since.
    private func showFirstPage() {
        guard shownID == nil, status != .closed else { return }
        let first = pages.first { $0.id == front } ?? pages.first { $0.id == agentPageID } ?? pages.first(where: \.isBlank) ?? pages.first
        if let first { attach(first.id) } else { newTab() }
    }

    func close() {
        guard status != .closed else { return }
        status = .closed
        (dialog, openDialog) = (nil, nil)
        changingLogins = false
        for socket in [control, chrome, page] { socket?.close() }
        (control, chrome, page) = (nil, nil, nil)
        dragTimer?.invalidate()
        queued = []
        userDriving = false
        held = false
        reason = ""
        agentActive = false
        forgetting?.cancel()
        (action, doing) = (nil, nil)
        surface.agent.hide()
        answerHandBack()
    }

    /// The agent has the browser again. Not when the view merely closes: it may still wait then.
    var onHandedBack: (() -> Void)?

    /// Calls `done` once the user has handed back, or the browser is gone.
    func whenHandedBack(_ done: @escaping () -> Void) {
        if status == .closed { done() } else { handBackWaiters.append(done) }
    }

    private func answerHandBack() {
        let waiting = handBackWaiters
        handBackWaiters = []
        waiting.forEach { $0() }
    }

    // MARK: Tabs

    private func heardFromChrome(_ message: LiveBrowserSocket.Message) {
        guard let method = message["method"] as? String, let params = message["params"] as? [String: Any] else { return }
        switch method {
        case "Target.targetCreated", "Target.targetInfoChanged":
            guard let info = params["targetInfo"] as? [String: Any], info["type"] as? String == "page",
                  let id = info["targetId"] as? String else { return }
            let seen = Page(
                id: id, title: info["title"] as? String ?? "", url: info["url"] as? String ?? "",
                opener: info["openerId"] as? String)
            if let index = pages.firstIndex(where: { $0.id == id }) {
                if pages[index] != seen { pages[index] = seen }
            } else {
                pages.append(seen)
                // A sign-in popup belongs to whoever is looking at the page that opened it.
                if let opener = seen.opener, opener == shownID { attach(id) }
            }
            if shownID == nil, id == agentPageID { attach(id) }
        case "Target.targetDestroyed":
            guard let id = params["targetId"] as? String else { return }
            let opener = pages.first { $0.id == id }?.opener
            pages.removeAll { $0.id == id }
            guard id == shownID else { return }
            let next = [opener, agentPageID].compactMap { $0 }.first { candidate in pages.contains { $0.id == candidate } }
                ?? pages.last { ours.contains($0.id) && !$0.isBlank }?.id
            if let next { attach(next) } else {
                detach()
                newTab()  // The page went, not the browser: leave somewhere to go from.
            }
        default: break
        }
    }

    /// The user chose a tab. The agent stays on its own.
    func show(_ id: String) {
        followsAgent = id == agentPageID
        attach(id)
    }

    func newTab(_ url: String = "about:blank") {
        chrome?.call("Target.createTarget", ["url": url]) { [weak self] result in
            guard let id = result?["targetId"] as? String else { return }
            Task { @MainActor in
                self?.ours.insert(id)
                self?.show(id)
            }
        }
    }

    func closeTab(_ id: String) {
        let others = listedPages.filter { $0.id != id }
        if others.isEmpty {
            onLastTabClosed?()
            return
        }
        if id == shownID, let index = listedPages.firstIndex(where: { $0.id == id }) {
            show(others[min(index, others.count - 1)].id)
        }
        chrome?.call("Target.closeTarget", ["targetId": id])
    }

    func showNextTab(_ step: Int) {
        let tabs = listedPages
        guard tabs.count > 1, let index = tabs.firstIndex(where: { $0.id == shownID }) else { return }
        show(tabs[(index + step + tabs.count) % tabs.count].id)
    }

    /// A message was sent: have the agent start on the tab the user is looking at. Without
    /// one, an empty offer takes back the last, which the agent may never have used.
    func offerShownTab() {
        guard status == .live else { return }
        let page = visible ? shownPage.flatMap { $0.isBlank || $0.id == agentPageID ? nil : $0 } : nil
        control?.send(["type": "offer", "target": page?.id ?? ""])
        if page != nil { followsAgent = true }
    }

    func focusAddress() {
        addressFocusHandled = false
        addressFocusToken += 1
    }

    private func detach() {
        closePage()
        shownID = nil
        control?.send(["type": "shown", "target": ""])
        surface.show(nil)
    }

    private func attach(_ id: String) {
        guard status != .closed, id != shownID,
              var parts = URLComponents(url: chromeURL, resolvingAgainstBaseURL: false) else { return }
        parts.path = "/devtools/page/\(id)"
        guard let url = parts.url else { return }
        closePage()
        shownID = id
        // Not this one until it can hear the page: a dialog left to the user has to be heard.
        control?.send(["type": "shown", "target": ""])
        ours.insert(id)
        surface.agent.hide()
        surface.show(nil)  // Never the last tab's picture under this one's name.
        let decoder = decoder
        // The socket's own queue handles frames, so a busy main thread never holds up Chrome.
        weak var socket: LiveBrowserSocket?
        let opened = LiveBrowserSocket(url: url, label: "page") { [weak self] message in
            guard let params = message["params"] as? [String: Any] else { return }
            if message["method"] as? String == "Page.screencastFrame" {
                if let session = params["sessionId"] as? Int {
                    socket?.call("Page.screencastFrameAck", ["sessionId": session])
                }
                if let data = params["data"] as? String { decoder.decode(data, from: id) }
                return
            }
            switch message["method"] as? String {
            case "Inspector.targetCrashed":
                Task { @MainActor in
                    guard let self, self.shownID == id else { return }
                    self.surface.show(nil)
                    self.dialogClosed()
                }
            case "Page.javascriptDialogOpening":
                let dialog = Dialog(params)
                Task { @MainActor in if self?.shownID == id { self?.dialogOpened(dialog) } }
            case "Page.javascriptDialogClosed":
                Task { @MainActor in if self?.shownID == id { self?.dialogClosed() } }
            case "Page.fileChooserOpened":
                guard let input = params["backendNodeId"] as? Int else { return }
                let many = params["mode"] as? String == "selectMultiple"
                Task { @MainActor in if self?.shownID == id { self?.pickFiles(for: input, many: many) } }
            case let event? where LiveBrowserTroubles.events.contains(event):
                Task { @MainActor in if self?.shownID == id { self?.troubles.hear(event, params) } }
            default: break
            }
        } onClose: { [weak self] in
            // The tab closed (Chrome says so too) or the browser did.
            Task { @MainActor in if self?.shownID == id { self?.page = nil } }
        }
        socket = opened
        page = opened
        decoder.page = id
        opened.open()
        opened.call("Page.enable") { [weak self] result in
            guard result != nil else { return }
            Task { @MainActor in
                if let self, self.shownID == id { self.control?.send(["type": "shown", "target": id]) }
            }
        }
        opened.call("Page.setInterceptFileChooserDialog", ["enabled": true])
        // Another tab in front would otherwise hide this page, and Chrome stops drawing it.
        opened.call("Emulation.setFocusEmulationEnabled", ["enabled": true])
        applySize()
        if visible { startFrames() }
        status = .live
    }

    /// Leaves the shown page. An open dialog is cancelled first: only a client that heard it
    /// open can answer it, and the page stays frozen until one does. Asked even when none is
    /// known, since word of one may be on its way.
    private func closePage() {
        let page = page
        self.page = nil
        dialogClosed()
        page?.call("Page.handleJavaScriptDialog", ["accept": false]) { _ in page?.close() }
    }

    // MARK: What a page asks

    private func dialogOpened(_ dialog: Dialog) {
        openDialog = dialog
        dialogsHeard += 1
        let heard = dialogsHeard
        // One the agent set off is answered on its side within milliseconds: don't flash it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.openDialog != nil, self.dialogsHeard == heard else { return }
                guard self.visible else { return self.answerDialog(false) }
                self.dialog = dialog
                self.reportBusy()
            }
        }
    }

    private func dialogClosed() {
        openDialog = nil
        guard dialog != nil else { return }
        dialog = nil
        reportBusy()
    }

    func answerDialog(_ accept: Bool, text: String? = nil) {
        guard openDialog != nil else { return }
        page?.call("Page.handleJavaScriptDialog", ["accept": accept, "promptText": text ?? ""])
        dialogClosed()
    }

    /// The user is deciding something outside the page: the agent waits, however long it takes.
    private func reportBusy() { control?.send(["type": "busy", "on": dialog != nil || pickingFiles]) }

    /// Hidden Chrome has no file picker. The agent's uploads open one too, and answer it themselves.
    private func pickFiles(for input: Int, many: Bool) {
        guard visible, userDriving || usersTab == shownID, !pickingFiles, let window = surface.window, let page else { return }
        pickingFiles = true
        reportBusy()
        page.call("DOM.describeNode", ["backendNodeId": input]) { [weak self] result in
            let attributes = (result?["node"] as? [String: Any])?["attributes"] as? [String] ?? []
            Task { @MainActor in
                let panel = NSOpenPanel()
                panel.canChooseDirectories = LiveBrowserFiles.wantsFolder(attributes)
                panel.canChooseFiles = !panel.canChooseDirectories
                panel.allowsMultipleSelection = many
                panel.prompt = "Choose"
                panel.beginSheetModal(for: window) { response in
                    if response == .OK {
                        page.call("DOM.setFileInputFiles", ["files": panel.urls.map(\.path), "backendNodeId": input])
                    }
                    self?.pickingFiles = false
                    self?.reportBusy()
                }
            }
        }
    }

    // MARK: What the user sees

    func setVisible(_ visible: Bool) {
        guard visible != self.visible else { return }
        self.visible = visible
        tellVisible()
        if visible {
            startFrames()
        } else {
            page?.call("Page.stopScreencast")
            holdWhileDragging(false)  // The button can't be let go of here any more.
            addressFocusHandled = true
            // Unseen, it would keep the agent waiting for good. Not at once: a view that only
            // moves, as when the pane is maximized, leaves the window for a moment.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                MainActor.assumeIsolated { if let self, !self.visible { self.answerDialog(false) } }
            }
        }
    }

    /// Out of sight and unused for long enough, the host closes Chrome until it is needed.
    private func tellVisible() { control?.send(["type": "visible", "on": visible]) }

    private func startFrames() {
        // A ceiling, not a size: frames come at the page's own size, whatever it is resized to.
        page?.call(
            "Page.startScreencast",
            ["format": "jpeg", "quality": 90, "maxWidth": 8192, "maxHeight": 8192, "everyNthFrame": 1])
    }

    func resize(to size: CGSize) {
        let rounded = CGSize(width: size.width.rounded(.down), height: size.height.rounded(.down))
        guard rounded.width >= 50, rounded.height >= 50, rounded != self.size else { return }
        self.size = rounded
        applySize()
    }

    private func applySize() {
        guard size.width > 0 else { return }
        page?.call(
            "Emulation.setDeviceMetricsOverride",
            ["width": Int(size.width), "height": Int(size.height), "deviceScaleFactor": Self.frameScale, "mobile": false])
    }

    private func show(_ image: CGImage) {
        surface.show(image)
        if meter.frame(), showsStats { stats = meter.summary }
    }

    // MARK: Who drives

    func heardFromHost(_ message: LiveBrowserSocket.Message) {
        switch message["type"] as? String {
        case "state":
            let driving = message["driver"] as? String == "user"
            if driving != userDriving { userDriving = driving }
            let held = message["held"] as? Bool ?? false
            if held != self.held {
                self.held = held
                if !held {
                    answerHandBack()
                    onHandedBack?()
                }
            }
            let reason = message["reason"] as? String ?? ""
            if reason != self.reason { self.reason = reason }
            let active = message["agent_active"] as? Bool ?? false
            if active != agentActive { agentActive = active }
            usersTab = message["users_tab"] as? String ?? ""
            let logins = Logins(message["logins"])
            if logins != self.logins { self.logins = logins }
            let managed = Managed(message["managed"]).flatMap { hasRead($0) ? nil : $0 }
            if managed != self.managed { self.managed = managed }
            agentDoes(LiveAgentAction(message["action"]))
            let target = message["target"] as? String ?? ""
            if target != agentPageID {
                agentPageID = target
                ours.insert(target)
                if (followsAgent || shownID == nil), pages.contains(where: { $0.id == target }) { attach(target) }
            }
        case "pointer":
            guard shownID == agentPageID, !userDriving, let x = message["x"] as? Double, let y = message["y"] as? Double else { return }
            let pressed = message["pressed"] as? Bool ?? false
            surface.agent.move(to: CGPoint(x: x, y: y), pressed: pressed)
            // Before the press: that may take the page away.
            if !pressed { ring(LiveBrowserScripts.box(at: CGPoint(x: x, y: y))) }
        case "logins":
            changingLogins = false
            show(Notice(
                action: message["action"] as? String ?? "", site: message["site"] as? String ?? "",
                error: message["error"] as? String ?? "", project: logins?.project ?? "this project"))
            while !changingLogins, !signedInMeanwhile.isEmpty { signedIn(to: signedInMeanwhile.removeFirst()) }
        case "taken":
            guard message["id"] as? Int == takes else { return }
            takePending = false
            takeAnswered = Date()
            runQueued()
        default: break
        }
    }

    // MARK: Showing what the agent does

    /// The agent asked the user to do something here, and waits for them.
    var isAsking: Bool { held && !reason.isEmpty }
    private var showsAgent: Bool { shownID == agentPageID && !userDriving }

    private func agentDoes(_ next: LiveAgentAction?) {
        if userDriving {
            forgetting?.cancel()
            doing = nil
            if action != nil { action = nil }
            return surface.agent.hide()
        }
        guard next != doing else { return }
        let last = doing
        doing = next
        if let next {
            forgetting?.cancel()
            ringed = nil
            action = next
            guard showsAgent else { return }
            surface.agent.begin(next)
            // Typing moves no mouse: show the field it went to, now and as it ends.
            if next.isTyping {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    if self?.doing == next { self?.ring(LiveBrowserScripts.focusedBox, moving: true) }
                }
            }
            return
        }
        if last?.isTyping == true { ring(LiveBrowserScripts.focusedBox, moving: true) }
        let forget = DispatchWorkItem { [weak self] in self?.action = nil }
        forgetting = forget
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: forget)
    }

    /// Highlights the element `script` finds in the agent's page, moving the cursor there if asked.
    private func ring(_ script: String, moving: Bool = false) {
        guard showsAgent else { return }
        let page = shownID
        evaluate(script) { [weak self] value in
            guard let self, showsAgent, shownID == page, let box = value as? [Double], box.count == 4 else { return }
            let rect = CGRect(x: box[0], y: box[1], width: box[2], height: box[3])
            guard rect != ringed else { return }
            ringed = rect
            surface.agent.mark(rect)
            if moving { surface.agent.move(to: CGPoint(x: rect.minX + min(rect.width / 2, 60), y: rect.midY), pressed: false) }
        }
    }

    // MARK: Saved logins

    /// The first save is when the agent first gets to act as the user later on: they confirm it.
    /// And always for everything, which may be far more than the sites they agreed to before.
    func askToSaveLogins(always site: String = "") {
        siteToSave = site
        if !site.isEmpty, logins?.saved == true { saveLogins() } else { confirmingSave = true }
    }

    func saveLogins() {  // The host refuses an update of none.
        if siteToSave.isEmpty { changeLogins("save_logins") } else { changeLogins("add_site", site: siteToSave) }
    }

    func stopSaving(_ site: String) { changeLogins("drop_site", site: site) }

    /// The site of the page on screen, if it could be added to those always saved.
    var siteToAdd: String {
        guard let sites = logins?.sites, let site = pages.first(where: { $0.id == shownID })?.site, !sites.contains(site) else { return "" }
        return site
    }

    func forgetLogins() { changeLogins("forget_logins") }

    /// Called as the user presses Return or the mouse button, before the page hears of it.
    private func watchForSignIn() {
        let offers = !offersToSave && !declinedToSave
        guard let logins, offers || logins.sites?.isEmpty == false, signingInOn == nil, let id = shownID else { return }
        let asking = pages.first { $0.id == id }?.site ?? ""  // The page may be gone by the answer.
        evaluate(LiveBrowserScripts.passwordFilled) { [weak self] filled in
            guard let self, filled as? Bool == true, signingInOn == nil, shownID == id else { return }
            signingInOn = id
            checkSignIn(on: id, from: asking, tries: 48)  // Two minutes, for a code sent to a phone.
        }
    }

    /// Signed in once the page no longer asks for a password or a code, however it got there.
    private func checkSignIn(on id: String, from asking: String, tries: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard tries > 0, self.shownID == id, self.status == .live else { return self.signingInOn = nil }
                // No answer, as between two pages, counts for nothing.
                var asks = true
                self.evaluate(LiveBrowserScripts.asksForPassword) { asks = $0 as? Bool ?? true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    MainActor.assumeIsolated {
                        guard !asks, self.shownID == id else { return self.checkSignIn(on: id, from: asking, tries: tries - 1) }
                        self.signingInOn = nil
                        self.signedIn(to: self.pages.first { $0.id == id }?.site ?? "", from: asking)
                    }
                }
            }
        }
    }

    /// `asking` is where the password was typed, when that was elsewhere, as with single sign-on. It is
    /// saved too if it is on the list, but never offered: it may open every site that uses it.
    func signedIn(to site: String = "", from asking: String = "") {
        guard let logins else { return }
        if asking != site, logins.sites?.contains(asking) == true { signedIn(to: asking) }
        guard !changingLogins else { return signedInMeanwhile.append(site) }
        if logins.sites?.contains(site) == true { return changeLogins("refresh_site", site: site) }
        guard !declinedToSave else { return }
        siteOffered = logins.sites == nil ? "" : site
        offersToSave = true
    }

    func declineToSave() {
        offersToSave = false
        declinedToSave = true  // For as long as this browser runs.
    }

    // MARK: A managed browser

    private func hasRead(_ managed: Managed) -> Bool {
        (defaults.stringArray(forKey: Self.managedSeenKey) ?? []).contains(managed.browser)
    }

    func dismissManaged() {
        guard let managed else { return }
        defaults.set((defaults.stringArray(forKey: Self.managedSeenKey) ?? []) + [managed.browser], forKey: Self.managedSeenKey)
        self.managed = nil
    }

    /// From the next browser on: this one may have pages open, and the agent at work in them.
    func useInstead(savePreference: (String, String) -> Void = { NativeCommands.savePreference($0, $1) }) {
        guard let managed, !managed.instead.isEmpty else { return }
        savePreference("live_browser_app", managed.instead)
        dismissManaged()
        show(Notice("Set. To switch to \(managed.insteadName) now, choose Quit Browser in the … menu, then open it again."))
    }

    private func changeLogins(_ type: String, site: String = "") {
        guard status != .closed, !changingLogins else { return }
        offersToSave = false
        changingLogins = true
        notice = nil
        control?.send(["type": type, "site": site, "update": logins?.saved == true])
    }

    private func show(_ notice: Notice) {
        self.notice = notice
        noticesShown += 1
        let shown = noticesShown
        guard !notice.failed else { return }  // A failure stays until it is read.
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            MainActor.assumeIsolated { if self?.noticesShown == shown { self?.notice = nil } }
        }
    }

    func dismissNotice() { notice = nil }

    // MARK: Taking over

    /// Take over until `handBack`.
    func takeOver() { take(held: true) }

    func handBack() {
        guard status != .closed else { return }
        answerDialog(false)  // The agent could do nothing behind it.
        control?.send(["type": "release"])
        takes += 1  // An answer still on its way is to a take this undoes.
        takePending = false
        queued = []
        takeAnswered = .distantPast
    }

    private func take(held: Bool) {
        takes += 1
        takePending = true
        control?.send(["type": "take", "id": takes, "held": held])
    }

    /// Runs `input` once the user has control: at once while they hold it, else when the
    /// host answers. Input keeps the brief hold alive; the host drops it 2.5 s after the last.
    private func whenDriving(_ input: @escaping () -> Void) {
        guard status == .live, dialog == nil else { return }
        let age = Date().timeIntervalSince(takeAnswered)
        let mayDrive = held || age < 1.5
        if !queued.isEmpty || checkingPress || !mayDrive {
            queued.append(input)
            if !mayDrive, !takePending { take(held: false) }
            return
        }
        input()
        if !held, !takePending, age > 0.5 { take(held: false) }
    }

    /// Everything that waited, in order, stopping again at a press that has to be checked.
    private func runQueued() {
        while !queued.isEmpty, !checkingPress, !takePending { queued.removeFirst()() }
    }

    // MARK: Input

    func mouse(_ type: String, at point: CGPoint, button: String, buttons: Int, clicks: Int, modifiers: Int) {
        var params: [String: Any] = [
            "type": type, "x": point.x, "y": point.y, "button": button, "buttons": buttons,
            "clickCount": clicks, "modifiers": modifiers,
        ]
        params["pointerType"] = "mouse"
        if type == "mouseMoved", buttons == 0 {
            // Hovering is no reason to take over, and would disturb an agent mid-action.
            guard userDriving || !agentActive, queued.isEmpty else { return }
            page?.call("Input.dispatchMouseEvent", params)
            return
        }
        if type == "mousePressed" { holdWhileDragging(true) }
        if type == "mouseReleased" {
            holdWhileDragging(buttons != 0)
            whenDriving { [weak self] in
                guard let self else { return }
                if pressedInPage.remove(button) != nil { page?.call("Input.dispatchMouseEvent", params) }
            }
            return
        }
        if type == "mousePressed", button == "left" {
            whenDriving { [weak self] in self?.press(at: point, params) }
            return
        }
        whenDriving { [weak self] in
            if type == "mousePressed" {
                self?.meter.input()
                self?.pressedInPage.insert(button)
            }
            self?.page?.call("Input.dispatchMouseEvent", params)
        }
    }

    /// Hidden Chrome never draws a dropdown's menu, so a press on one opens a menu here instead.
    /// Later input waits for the answer, or the release would overtake the press.
    private func press(at point: CGPoint, _ params: [String: Any]) {
        meter.input()
        watchForSignIn()
        checkingPress = true
        var answered = false
        let finish: @MainActor (Any?) -> Void = { [weak self] value in
            guard let self, !answered else { return }
            answered = true
            checkingPress = false
            if let options = LiveBrowserDropdown(value) {
                runQueued()
                // From the run loop, not this task: a menu holds up whatever opened it, and the
                // main queue has to keep running for frames and for control to stay the user's.
                RunLoop.main.perform { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        let choice = self.surface.choose(from: options, at: point)
                        self.holdWhileDragging(false)
                        if let choice { self.choose(choice, at: point) }
                    }
                }
            } else {
                pressedInPage.insert("left")
                page?.call("Input.dispatchMouseEvent", params)
                runQueued()
            }
        }
        evaluate(LiveBrowserScripts.dropdown(at: point), finish)
        // A page too busy to answer still gets the click.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { MainActor.assumeIsolated { finish(nil) } }
    }

    func choose(_ index: Int, at point: CGPoint) {
        whenDriving { [weak self] in self?.evaluate(LiveBrowserScripts.choose(index, at: point)) { _ in } }
    }

    /// A button held still sends no events, but the user is still driving.
    private func holdWhileDragging(_ dragging: Bool) {
        dragTimer?.invalidate()
        dragTimer = nil
        guard dragging else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.whenDriving {} }
        }
        RunLoop.main.add(timer, forMode: .common)  // An open menu runs the loop in its own mode.
        dragTimer = timer
    }

    func scroll(at point: CGPoint, by delta: CGSize, modifiers: Int) {
        // Scrolling while watching mustn't cut the agent off; clicking and typing do.
        guard userDriving || !agentActive else { return }
        whenDriving { [weak self] in
            self?.meter.input()
            self?.page?.call(
                "Input.dispatchMouseEvent",
                ["type": "mouseWheel", "x": point.x, "y": point.y, "deltaX": -delta.width, "deltaY": -delta.height,
                 "modifiers": modifiers, "pointerType": "mouse"])
        }
    }

    func key(_ params: [String: Any]) {
        let up = params["type"] as? String == "keyUp"
        whenDriving { [weak self] in
            if !up, params["key"] as? String == "Enter" { self?.watchForSignIn() }
            if !up { self?.meter.input() }  // Letting go rarely changes the page.
            self?.page?.call("Input.dispatchKeyEvent", params)
        }
    }

    func insertText(_ text: String) {
        whenDriving { [weak self] in
            self?.meter.input()
            self?.page?.call("Input.insertText", ["text": text])
        }
    }

    func compose(_ text: String, selection: NSRange) {
        whenDriving { [weak self] in
            self?.page?.call(
                "Input.imeSetComposition",
                ["text": text, "selectionStart": selection.location, "selectionEnd": NSMaxRange(selection)])
        }
    }

    /// Hidden Chrome keeps a clipboard of its own, so copying goes through the page's selection.
    func copySelection(cut: Bool) {
        evaluate(LiveBrowserScripts.selection) { [weak self] value in
            guard let text = value as? String, !text.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            if cut { self?.key(["type": "rawKeyDown", "commands": ["delete"]]) }
        }
    }

    func navigate(to address: String) {
        guard let url = LiveBrowserAddress.url(from: address)
            ?? LiveBrowserAddress.search(for: address) else { return }
        LiveBrowserRecents.add(address, url: url)
        answerDialog(false)
        whenDriving { [weak self] in self?.page?.call("Page.navigate", ["url": url]) }
    }

    /// Opened by the user, who wants to type an address or carry on in the page.
    func takeKeyboard() { if showsStartPage || status == .connecting { focusAddress() } else { focusPage() } }

    func focusPage() { surface.takeKeyboard() }

    func reload() {
        answerDialog(false)
        whenDriving { [weak self] in self?.page?.call("Page.reload") }
    }

    func go(_ step: Int) {
        answerDialog(false)
        whenDriving { [weak self] in
            let page = self?.page
            page?.call("Page.getNavigationHistory") { history in
                guard let index = history?["currentIndex"] as? Int, let entries = history?["entries"] as? [[String: Any]],
                      entries.indices.contains(index + step), let id = entries[index + step]["id"] as? Int else { return }
                page?.call("Page.navigateToHistoryEntry", ["entryId": id])
            }
        }
    }

    /// For the debug socket's `live_state`, so a test can measure the real surface.
    var debugState: [String: Any] {
        let frame = surface.convert(surface.bounds, to: nil)
        let height = surface.window?.contentView?.bounds.height ?? 0
        return [
            "ok": true, "status": "\(status)", "stats": meter.summary, "driver": userDriving ? "user" : "agent",
            "held": held, "reason": reason, "action": action?.caption ?? "", "agent": surface.agent.debugState, "start_page": showsStartPage, "url": shownPage?.url ?? "", "tabs": listedPages.map(\.url), "input_ms": meter.recent,
            "dialog": dialog?.message ?? "", "logins_saved": logins?.saved ?? false, "notice": notice?.text ?? "",
            "offers_to_save": offersToSave, "managed": managed?.browser ?? "",
            "menu": surface.menuForTesting?.items.map(\.title) ?? [],
            "frame": [frame.minX, height - frame.maxY, frame.width, frame.height],
        ]
    }

    // MARK: Looking into the page

    func cursor(at point: CGPoint, _ found: @escaping (String) -> Void) {
        evaluate(LiveBrowserScripts.cursor(at: point)) { value in if let name = value as? String { found(name) } }
    }

    func togglePicking() { picking.toggle() }

    func pick(at point: CGPoint) {
        picking = false
        guard !describing, let page, let url = shownPage?.url else { return }
        describing = true
        troubles = LiveBrowserTroubles()
        Task {
            let draft = await LiveBrowserPoint(page: page, point: point, url: url).draft { self.troubles }
            describing = false
            if let draft { onPicked?(draft) } else { NSSound.beep() }
        }
    }

    private func evaluate(_ expression: String, _ done: @escaping @MainActor (Any?) -> Void) {
        page?.call("Runtime.evaluate", ["expression": expression, "returnByValue": true]) { result in
            let value = (result?["result"] as? [String: Any])?["value"]
            Task { @MainActor in done(value) }
        }
    }
}

/// Turns frames into images off the main thread, skipping to the newest when it falls behind.
final class LiveBrowserFrameDecoder: @unchecked Sendable {
    /// Called on the main thread, in order.
    @MainActor var onFrame: ((CGImage) -> Void)?
    private let queue = DispatchQueue(label: "pcode.live-browser.decode", qos: .userInteractive)
    private let lock = NSLock()
    private var newest: (data: String, page: String)?
    private var current: String?

    /// The page on screen; frames still arriving from another are dropped.
    var page: String? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue; newest = nil } }
    }

    func decode(_ data: String, from page: String) {
        let idle = lock.withLock {
            let idle = newest == nil
            newest = (data, page)
            return idle
        }
        guard idle else { return }  // The decode already queued will pick this one up.
        queue.async { [self] in
            guard let frame = lock.withLock({ () -> (data: String, page: String)? in
                defer { newest = nil }
                return newest
            }), let image = Self.image(frame.data) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { if self.page == frame.page { self.onFrame?(image) } }
            }
        }
    }

    static func image(_ base64: String) -> CGImage? {
        guard let data = Data(base64Encoded: base64),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        // Decode here: a lazy image would decode on the main thread, when it is first drawn.
        return CGImageSourceCreateImageAtIndex(
            source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}

/// How the surface feels, in numbers: frames in the last second, and the wait from an input
/// to the next frame shown. On a page that moves by itself that frame may not be the input's.
struct LiveBrowserMeter {
    private var frames: [CFTimeInterval] = []
    private var waits: [Double] = []
    private var pending: CFTimeInterval?
    private var reported: CFTimeInterval = 0

    mutating func input(at now: CFTimeInterval = CACurrentMediaTime()) { if pending == nil { pending = now } }

    /// True when `summary` is due a refresh.
    mutating func frame(at now: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        frames.append(now)
        frames.removeAll { now - $0 > 1 }
        if let start = pending {
            waits.append((now - start) * 1000)
            waits = waits.suffix(60)
            pending = nil
        }
        guard now - reported > 0.25 else { return false }
        reported = now
        return true
    }

    var recent: [Int] { waits.map { Int($0) } }

    var summary: String {
        guard !waits.isEmpty else { return "\(frames.count) fps" }
        let sorted = waits.sorted()
        let slow = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        return String(format: "%d fps · input %.0f ms · p95 %.0f ms", frames.count, sorted[sorted.count / 2], slow)
    }
}

enum LiveBrowserAddress {
    /// What to open for typed text: an address, or a local server for a bare host and port.
    static func url(from text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }
        if text.hasPrefix("http://") || text.hasPrefix("https://") || text == "about:blank" { return text }
        let host = text.prefix { !":/?#".contains($0) }.lowercased()
        let local = host == "localhost" || host.hasSuffix(".localhost") || host == "127.0.0.1"
        guard local || host.contains(".") else { return nil }
        return (local ? "http://" : "https://") + text
    }

    /// The results page for text that is no address, or nil if it is blank.
    static func search(for text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        // Only unreserved characters stay as they are, so none can end the query early.
        let plain = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return text.addingPercentEncoding(withAllowedCharacters: plain).map { "https://www.google.com/search?q=" + $0 }
    }
}

/// The choices of a `<select>`, as the page lists them.
struct LiveBrowserDropdown: Equatable {
    struct Option: Equatable {
        var label: String
        var enabled: Bool
        /// The option's index, or nil for a group's heading.
        var index: Int?
    }

    var options: [Option]
    var selected: Int

    init?(_ value: Any?) {
        guard let value = value as? [String: Any], let options = value["options"] as? [[String: Any]] else { return nil }
        self.options = options.map {
            Option(label: $0["label"] as? String ?? "", enabled: $0["enabled"] as? Bool ?? true, index: $0["index"] as? Int)
        }
        selected = value["selected"] as? Int ?? -1
    }
}

enum LiveBrowserFiles {
    /// From a file input's attributes, which Chrome lists as name, value, name, value.
    static func wantsFolder(_ attributes: [String]) -> Bool {
        stride(from: 0, to: attributes.count, by: 2).contains { attributes[$0] == "webkitdirectory" }
    }
}

enum LiveBrowserScripts {
    private static func select(at point: CGPoint) -> String {
        "document.elementFromPoint(\(point.x), \(point.y))?.closest('select:not([multiple]):enabled')"
    }

    static func dropdown(at point: CGPoint) -> String {
        """
        (() => { const s = \(select(at: point));
          if (!s || s.size > 1) return null;
          s.focus();
          const options = [];
          const add = (o, on) => options.push({ label: o.label, enabled: on && !o.disabled, index: o.index });
          for (const c of s.children) {
            if (c.localName !== 'optgroup') { if (c.localName === 'option') add(c, true); continue; }
            options.push({ label: c.label, enabled: false });
            for (const o of c.children) if (o.localName === 'option') add(o, !c.disabled);
          }
          return { options, selected: s.selectedIndex }; })()
        """
    }

    static func choose(_ index: Int, at point: CGPoint) -> String {
        """
        (() => { const s = \(select(at: point));
          if (!s || s.selectedIndex === \(index)) return;
          s.selectedIndex = \(index);
          for (const type of ['input', 'change']) s.dispatchEvent(new Event(type, { bubbles: true })); })()
        """
    }

    /// The control at `point`, or whatever is there: `[x, y, width, height]`.
    static func box(at point: CGPoint) -> String {
        """
        (() => { const x = \(point.x), y = \(point.y);
          let e = document.elementFromPoint(x, y);
          for (let i; (i = e?.shadowRoot?.elementFromPoint(x, y)) && i !== e;) e = i;
          e = e?.closest('a, button, input, select, textarea, label, summary, [role], [tabindex], [contenteditable]') ?? e;
          \(measured) })()
        """
    }

    static let focusedBox = """
        (() => { let e = document.activeElement;
          while (e?.shadowRoot?.activeElement) e = e.shadowRoot.activeElement;
          \(measured) })()
        """

    /// Nothing for what fills the page: a ring around that points at nothing.
    private static let measured = """
        if (!e || e.matches('html, body, iframe')) return null;
          const r = e.getBoundingClientRect();
          if (!r.width || !r.height || r.width * r.height > innerWidth * innerHeight * 0.4) return null;
          return [r.x, r.y, r.width, r.height];
        """

    private static func passwords(_ test: String, or other: String = "false") -> String {
        """
        (() => { const key = Symbol.for('pcode.credentialInputs');
          if (!window[key]) Object.defineProperty(window, key, { value: new WeakSet() });
          const seen = window[key];  // One shown as text by "show password" still asks for it.
          const asks = (e) => { if (e.matches('input[type=password]')) seen.add(e); return seen.has(e); };
          const find = (root) => [...root.querySelectorAll('*')].some(e =>
            (e.getClientRects().length && ((asks(e) && (\(test))) || (\(other)))) || (e.shadowRoot && find(e.shadowRoot)));
          return document.readyState === 'loading' ? null : find(document); })()
        """
    }

    static let passwordFilled = passwords("e.value.length > 0")
    static let asksForPassword = passwords("true", or: "e.matches('input[autocomplete~=one-time-code]')")

    static let selection = """
        (() => { const e = document.activeElement;
          if (e && e.type !== 'password' && typeof e.selectionStart === 'number' && e.selectionEnd > e.selectionStart)
            return e.value.slice(e.selectionStart, e.selectionEnd);
          return String(getSelection()); })()
        """

    /// The CSS cursor, with `auto` over text resolved as browsers do.
    static func cursor(at point: CGPoint) -> String {
        """
        (() => { const x = \(point.x), y = \(point.y), e = document.elementFromPoint(x, y);
          if (!e) return 'default';
          const c = getComputedStyle(e).cursor;
          if (c !== 'auto') return c;
          if (e.closest('a[href]')) return 'pointer';
          if (e.matches('textarea, [contenteditable], input:not([type=button],[type=submit],[type=reset],[type=checkbox],[type=radio],[type=range],[type=color],[type=file],[type=image])')) return 'text';
          if (e.matches('button, select, input, label')) return 'default';
          const r = document.caretRangeFromPoint(x, y);
          if (!r || r.startContainer.nodeType !== 3) return 'default';
          r.selectNodeContents(r.startContainer);
          return [...r.getClientRects()].some(b => x >= b.left && x <= b.right && y >= b.top && y <= b.bottom)
            ? 'text' : 'default'; })()
        """
    }

    static func describe(at point: CGPoint) -> String {
        """
        (() => { const e = document.elementFromPoint(\(point.x), \(point.y));
          if (!e) return null;
          const parts = [];
          for (let n = e; n && n.nodeType === 1 && parts.length < 6; n = n.parentElement) {
            if (n.id) { parts.unshift('#' + CSS.escape(n.id)); break; }
            const same = n.parentElement ? [...n.parentElement.children].filter(c => c.localName === n.localName) : [];
            parts.unshift(n.localName + (same.length > 1 ? `:nth-of-type(${same.indexOf(n) + 1})` : ''));
          }
          const copy = e.cloneNode(true), b = e.getBoundingClientRect();
          for (const i of [copy, ...copy.querySelectorAll('input, textarea')]) i.removeAttribute('value');
          // With a little around it, to show what it sits against.
          const x = Math.max(0, b.left - 24), y = Math.max(0, b.top - 24);
          // From the top of the document, as a screenshot's clip is, not of what is scrolled to.
          const clip = [x + scrollX, y + scrollY, Math.min(innerWidth, b.right + 24) - x, Math.min(innerHeight, b.bottom + 24) - y];
          return { clip, selector: parts.join(' > '), html: copy.outerHTML.slice(0, 1500),
            rect: [b.left, b.top, b.width, b.height], text: (e.innerText || '').slice(0, 300),
            box: `${Math.round(b.width)}x${Math.round(b.height)} at ${Math.round(b.left)},${Math.round(b.top)}` }; })()
        """
    }
}

extension ComposerSession {
    /// Tell the host what the user did with the GUI Sandbox's apps. An older one just refuses.
    func reportGUIControl(_ event: String) {
        client?.request("gui_control", [event]) { _, _ in }
    }

    /// Open or quit the session's live browser. `completion` gets nil on success, else why not.
    func setLiveBrowser(_ open: Bool, completion: @escaping @MainActor (String?) -> Void) {
        setLiveBrowser([open], completion)
    }

    /// Quit it, and go on at `url` in an ordinary browser window.
    func openBrowserWindow(at url: String, completion: @escaping @MainActor (String?) -> Void) {
        setLiveBrowser([false, url], completion)
    }

    private func setLiveBrowser(_ arguments: [Any], _ completion: @escaping @MainActor (String?) -> Void) {
        guard let client, connection == .attached else {
            MainActor.assumeIsolated { completion("The session isn't connected yet.") }
            return
        }
        client.request("set_live_browser", arguments) { result, error in
            let reply = result as? [String: Any]
            let failure = reply?["ok"] as? Bool == true ? nil
                : reply?["error"] as? String ?? error.map { "\($0)" } ?? "The session didn't answer."
            Task { @MainActor in completion(failure) }
        }
    }
}
