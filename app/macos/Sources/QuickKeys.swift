import AppKit
import Combine

/// One row of the panel: a key and what it does right now.
struct QuickItem: Identifiable, Equatable {
    enum Target: Equatable {
        case command(QuickCommand)
        case group(String)
        case search
    }

    let key: String
    var title: String
    var target: Target
    var enabled = true
    var id: String { key }
    var isGroup: Bool { if case .group = target { true } else { false } }
}

/// What the panel offers after the keys typed so far.
struct QuickMenu: Equatable {
    /// The focused surface's own keys. Empty inside a workspace group.
    var local: [QuickItem] = []
    /// Sessions, Terminal, Board: to show, or in `w` to open alongside.
    var surfaces: [QuickItem] = []
    /// The rest of the workspace's keys.
    var shared: [QuickItem] = []
    /// The Board card the local keys act on, by title.
    var subject: String?

    /// In the order the panel lays them out.
    var all: [QuickItem] { local + surfaces + shared }

    static let columns = 3

    /// Indexes into `all`, as the panel's rows: a line of surfaces between two grids.
    private var rows: [[Int]] {
        func lines(_ range: Range<Int>, by width: Int) -> [[Int]] {
            stride(from: range.lowerBound, to: range.upperBound, by: width).map {
                Array($0..<min($0 + width, range.upperBound))
            }
        }
        let tiles = local.count + surfaces.count
        return lines(0..<local.count, by: Self.columns)
            + lines(local.count..<tiles, by: max(1, surfaces.count))
            + lines(tiles..<all.count, by: Self.columns)
    }

    enum Direction { case up, down, left, right }

    /// Where an arrow key lands from `index`: along the row or to the row above or below,
    /// passing over what can't run. Stays put at an edge.
    func step(_ direction: Direction, from index: Int?) -> Int? {
        let all = all, rows = rows
        guard let index, let row = rows.firstIndex(where: { $0.contains(index) }),
              let column = rows[row].firstIndex(of: index) else { return all.firstIndex(where: \.enabled) }
        let found: Int?
        switch direction {
        case .left: found = rows[row][..<column].last { all[$0].enabled }
        case .right: found = rows[row][(column + 1)...].first { all[$0].enabled }
        case .up, .down:
            let beyond = direction == .up ? Array(rows[..<row].reversed()) : Array(rows[(row + 1)...])
            // Rows hold three or four, so compare by how far along each one is.
            let place = (Double(column) + 0.5) / Double(max(rows[row].count, Self.columns))
            found = beyond.lazy.compactMap { line in
                line.enumerated().filter { all[$0.element].enabled }.min {
                    let width = Double(max(line.count, Self.columns))
                    return abs((Double($0.offset) + 0.5) / width - place) < abs((Double($1.offset) + 0.5) / width - place)
                }?.element
            }.first
        }
        return found ?? index
    }
}

/// Quick Keys while it is listening, for one window.
struct QuickState: Equatable {
    var path = ""
    var surface: WorkspaceSurface
    var visible = false
    /// The row picked with the arrow keys.
    var selection: Int?
    /// A repeatable command just ran: only another one continues, anything else types.
    var repeating = false
    /// Letters are on the sidebar's rows and the next one opens a row.
    var jumping = false
    /// Letters are on what can be clicked in the transcript.
    var clicking = false
    /// Bumped on a key that does nothing here, which shakes the panel.
    var misses = 0
}

/// Listens for the trigger, then takes plain keys until a command runs. It reads keys from
/// an event monitor and never takes focus, so the caret is still where it was afterwards.
@MainActor
final class QuickKeys: ObservableObject {
    static let shared = QuickKeys()

    @Published private(set) var state: QuickState?
    /// The window it is listening in.
    private(set) weak var workspace: Workspace?

    /// The numbers on the editors, while the first key is awaited.
    @Published private(set) var editors = QuickEditors()

    /// The letters on the sidebar's rows.
    let jump = QuickJump()

    /// The letters in the transcript.
    @Published private(set) var click = QuickClick()

    /// How long a repeatable command waits for its next press.
    static let repeatWindow: TimeInterval = 0.9

    private let store: QuickKeysStore
    private var tap: ModifierTap
    /// Shorter while holding the same key starts something sooner; whoever does that sets it.
    var longestTap = ModifierTap.longestTap
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var subscriptions: Set<AnyCancellable> = []
    private var showTimer: DispatchWorkItem?
    private var repeatTimer: DispatchWorkItem?
    private var clickTimer: Timer?
    /// Letters typed before they show; nil once they do.
    private var earlyClicks: [Character]?
    /// When the tap that began this ended, for telling a letter that only just missed it.
    private var tappedAt: TimeInterval?
    /// When a click last put the panel away: the title bar button's own press does.
    private var dismissedByClickAt: TimeInterval = -1
    /// Keys taken here, whose key-up and repeats must not reach the app either.
    private var swallowed: Set<UInt16> = []

    init(store: QuickKeysStore = .shared) {
        self.store = store
        tap = ModifierTap(trigger: store.trigger)
        store.$trigger.dropFirst().sink { [weak self] trigger in
            self?.tap = ModifierTap(trigger: trigger)
            self?.end()
        }.store(in: &subscriptions)
    }

    /// Call once at launch. AppKit runs local monitors oldest first, so installing before any
    /// other lets Quick Keys see Escape and plain letters ahead of Peek, pickers and pages.
    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
        ]) { event in
            MainActor.assumeIsolated {
                let keys = QuickKeys.shared
                if let chord = keys.lateChord(event) { return chord }
                return keys.intercept(event) ? nil : event
            }
        }
        for name in [NSWindow.didResignKeyNotification, NSApplication.didResignActiveNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                MainActor.assumeIsolated {
                    let keys = QuickKeys.shared
                    keys.tap.cancel()
                    // Whatever is held now is let go in another window or app.
                    keys.swallowed.removeAll()
                    if let window = note.object as? NSWindow, window !== keys.workspace?.window { return }
                    keys.end()
                }
            })
        }
    }

    /// Typing ⌃C fast, the ⌃ can come up just before the C goes down. Nobody taps, lets go and
    /// reaches for another key this fast, so it was the shortcut.
    static let rollover: TimeInterval = 0.035

    func tapEnded(at time: TimeInterval) { tappedAt = state == nil ? nil : time }

    /// `event` as the shortcut it was meant to be, once Quick Keys has stepped aside for it.
    func lateChord(_ event: NSEvent) -> NSEvent? {
        guard event.type == .keyDown, !event.isARepeat, let tappedAt, let current = state, current.path.isEmpty,
              event.timestamp - tappedAt < Self.rollover,
              event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]),
              case .character? = Self.key(of: event) else { return nil }
        let flags = event.modifierFlags.union(store.trigger.flag)
        guard let chord = NSEvent.keyEvent(
            with: .keyDown, location: event.locationInWindow, modifierFlags: flags, timestamp: event.timestamp,
            windowNumber: event.windowNumber, context: nil,
            characters: event.characters(byApplyingModifiers: store.trigger.flag) ?? "",
            charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "", isARepeat: false,
            keyCode: event.keyCode) else { return nil }
        end()
        return chord
    }

    // MARK: Events

    /// Handles `event`; true means nothing else should see it. `target` names the window
    /// when the event can't (the debug socket).
    func intercept(_ event: NSEvent, in target: NSWindow? = nil) -> Bool {
        let window = target ?? event.window ?? NSApp.keyWindow
        switch event.type {
        case .flagsChanged:
            let held = tap.flagsChanged(
                keyCode: event.keyCode, flags: event.modifierFlags, at: event.timestamp,
                longest: longestTap)
            // macOS keeps some shortcuts to itself (⌃→ switches desktops), so the app sees
            // only the modifier. Ask the system whether a key went down in the meantime.
            if let held, target != nil || !Self.keyPressed(from: event.timestamp - held, to: event.timestamp) {
                trigger(in: QuickKeys.workspace(for: window))
                tapEnded(at: event.timestamp)
            }
            return false
        case .keyDown:
            tap.cancel()
            return keyDown(event, window: window)
        case .keyUp:
            return swallowed.remove(event.keyCode) != nil
        case .scrollWheel:
            // A flick coasts on after the fingers lift; that isn't scrolling with the key held.
            if event.momentumPhase.isEmpty { tap.cancel() }
            if state?.jumping == true { jump.scrolled(by: event) }
            // The letters would be left behind; ⌃ f again letters what is there now.
            if state?.clicking == true { end() }
            return false
        default:
            tap.cancel()
            // The panel's own rows run on mouse-up; a click elsewhere puts it away.
            if state != nil, !covers(event) {
                end()
                dismissedByClickAt = event.timestamp
            }
            return false
        }
    }

    /// The panel on screen, kept by the panel.
    weak var panelView: NSView?

    /// Whether the panel is up under this click, so what it covers mustn't react.
    func covers(_ event: NSEvent) -> Bool {
        guard state?.visible == true, let panelView, let window = panelView.window, event.window === window else { return false }
        return panelView.bounds.contains(panelView.convert(event.locationInWindow, from: nil))
    }

    /// Not one pressed since `end`: that may already have happened by the time this is asked.
    private static func keyPressed(from start: TimeInterval, to end: TimeInterval) -> Bool {
        let last = ProcessInfo.processInfo.systemUptime
            - CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        return last > start && last < end
    }

    private static func workspace(for window: NSWindow?) -> Workspace? {
        (window?.windowController as? WorkspaceController)?.workspace
    }

    private func keyDown(_ event: NSEvent, window: NSWindow?) -> Bool {
        if event.isARepeat {
            // Held arrows keep paging; a held letter must not pick a second row.
            let paging = (state?.jumping == true || state?.clicking == true) && [125, 126].contains(event.keyCode)
            if swallowed.contains(event.keyCode), state?.repeating != true, !paging { return true }
        } else {
            swallowed.remove(event.keyCode)
        }
        let shortcuts = ShortcutStore.shared
        // Someone who had already given these keys to another action keeps it.
        if shortcuts.matches(.quickKeys, event),
           shortcuts.isCustomized(.quickKeys) || !shortcuts.conflicts(for: .quickKeys).contains(where: \.isOffered),
           let workspace = Self.workspace(for: window), state != nil || workspace.canStartQuickKeys {
            if !event.isARepeat { trigger(in: workspace) }
            swallowed.insert(event.keyCode)
            return true
        }
        guard state != nil, let workspace, window === workspace.window else { return false }
        // A real shortcut ends this and still works.
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
            end()
            return false
        }
        guard press(Self.key(of: event) ?? .other) else { return false }
        swallowed.insert(event.keyCode)
        return true
    }

    enum Key: Equatable {
        case character(Character)
        case escape, delete, enter, up, down, left, right
        /// Space, Tab, a function key: nothing here, but still not the composer's.
        case other
    }

    static func key(of event: NSEvent) -> Key? {
        switch event.keyCode {
        case 53: return .escape
        case 51: return .delete
        case 36, 76: return .enter
        case 126: return .up
        case 125: return .down
        case 123: return .left
        case 124: return .right
        default: break
        }
        let shift = event.modifierFlags.intersection(.shift)
        var typed = event.characters(byApplyingModifiers: shift) ?? event.charactersIgnoringModifiers ?? ""
        // Cyrillic, Greek and similar layouts type Latin letters with ⌘ held.
        if typed.first?.isASCII != true, let latin = event.characters(byApplyingModifiers: .command) {
            typed = shift.isEmpty ? latin : latin.uppercased()
        }
        guard typed.count == 1, let character = typed.first, let ascii = character.asciiValue,
              ascii > 32, ascii < 127 else { return nil }
        return .character(character)
    }

    // MARK: Listening

    /// The modifier was tapped or the chord pressed. A second time straight away goes back to
    /// the last session; deeper in, or after a wrong key, it starts over.
    func trigger(in target: Workspace?) {
        guard let target, target.canStartQuickKeys else { return end() }
        if let state, workspace === target, state.path.isEmpty, state.misses == 0, !state.repeating, !state.jumping,
           !state.clicking {
            end()
            perform(.quick(.lastSession), in: target)
        } else {
            begin(in: target, immediately: state?.visible == true)
        }
    }

    /// `immediately` for a click on the button or the menu item: nothing was typed from memory.
    func begin(in target: Workspace, immediately: Bool = false) {
        end()
        workspace = target
        editors = QuickEditors(in: target.window)
        state = QuickState(surface: target.quickSurface, visible: immediately || store.delay <= 0)
        if state?.visible == false {
            let show = DispatchWorkItem { [weak self] in self?.state?.visible = true }
            showTimer = show
            DispatchQueue.main.asyncAfter(deadline: .now() + store.delay, execute: show)
        }
    }

    /// The title bar button. Its mouse-down has already closed an open panel.
    func toggleFromButton(in target: Workspace) {
        guard ProcessInfo.processInfo.systemUptime - dismissedByClickAt > 0.6, target.canStartQuickKeys else { return }
        begin(in: target, immediately: true)
    }

    func end() {
        showTimer?.cancel()
        repeatTimer?.cancel()
        clickTimer?.invalidate()
        showTimer = nil
        repeatTimer = nil
        clickTimer = nil
        tappedAt = nil
        earlyClicks = nil
        if !click.isEmpty { click = QuickClick() }
        let jumped = state?.jumping == true ? workspace : nil
        jump.end()
        if state != nil { state = nil }
        if !editors.tags.isEmpty { editors = QuickEditors() }
        // Held open while there were letters on it.
        jumped?.sidebar.scheduleHideIfPointerOutside()
    }

    /// Put a letter on every sidebar row in view; the next keys pick one.
    func startJump(in target: Workspace, settling: Bool = false) {
        end()
        workspace = target
        state = QuickState(surface: target.quickSurface, jumping: true)
        target.endSessionSearch()
        target.sidebar.reveal(keepingFocus: true)
        jump.start(in: target, settling: settling) { [weak self] early in
            guard let self, self.state?.jumping == true else { return }
            guard let early else {
                self.end()
                return AlertSound.play()
            }
            for character in early where self.state?.jumping == true { _ = self.press(.character(character)) }
        }
    }

    func isJumping(in target: Workspace) -> Bool { state?.jumping == true && workspace === target }

    private func pressJump(_ key: Key, in workspace: Workspace) {
        switch key {
        case .escape: return end()
        case .delete:
            if !jump.delete() { begin(in: workspace, immediately: true) }
            return
        case .up, .down:
            if jump.page(down: key == .down) { return }
        case .character("/"):
            end()
            return workspace.perform(.findSession)
        case .character(let character):
            switch jump.press(character) {
            case .waiting: return
            case .open(let open):
                end()
                return open()
            case .miss: break
            }
        case .left, .right, .enter, .other: break
        }
        state?.misses += 1
    }

    /// Put a letter on everything in the window a click would act on.
    /// After `paging`, a page of plain prose may have none, and the next one some again.
    func startClicking(in target: Workspace, paging: Bool = false, covered: Bool = false) {
        let waitForPanel = covered || state?.visible == true
        end()
        workspace = target
        state = QuickState(surface: target.quickSurface, clicking: true)
        // The panel lies over what it was opened from until the window is next drawn.
        if waitForPanel { letterOncePanelIsGone(in: target) } else { letter(in: target, paging: paging) }
    }

    private func letterOncePanelIsGone(in target: Workspace) {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.5
        earlyClicks = []
        func attempt() {
            let wait = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.state?.clicking == true, self.workspace === target else { return }
                    if self.panelView?.window != nil, ProcessInfo.processInfo.systemUptime < deadline { return attempt() }
                    let keys = self.earlyClicks ?? []
                    self.earlyClicks = nil
                    self.letter(in: target)
                    for key in keys where self.state?.clicking == true { self.pressClick(.character(key), in: target) }
                }
            }
            showTimer = wait
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: wait)
        }
        attempt()
    }

    private func letter(in target: Workspace, paging: Bool = false) {
        let found = QuickClick(in: target.window)
        guard paging || !found.isEmpty else {
            end()
            return AlertSound.play()
        }
        click = found
        found.announce(in: target.window)
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.followClicks() }
        }
        RunLoop.main.add(timer, forMode: .common)
        clickTimer = timer
    }

    private func followClicks() {
        guard state?.clicking == true else { return }
        var next = click
        next.follow()
        if next.tags != click.tags { click = next }
    }

    private func pressClick(_ key: Key, in workspace: Workspace) {
        switch key {
        case .escape: return end()
        case .delete:
            if earlyClicks != nil {
                if earlyClicks?.isEmpty == false { earlyClicks?.removeLast() }
                else { begin(in: workspace, immediately: true) }
                return
            }
            if !click.delete() { begin(in: workspace, immediately: true) }
            return
        case .up, .down:
            if earlyClicks != nil { return }
            if workspace.quickTranscript?.page(down: key == .down) == true {
                return startClicking(in: workspace, paging: true)
            }
        case .character(let character) where earlyClicks != nil: earlyClicks?.append(character)
            return
        case .character(let character):
            switch click.press(character) {
            case .waiting: return
            case .open(let open):
                end()
                return open()
            case .miss: break
            }
        case .left, .right, .enter, .other: break
        }
        state?.misses += 1
    }

    /// A plain key while listening. False hands it to the app after all.
    func press(_ key: Key) -> Bool {
        guard let current = state, let workspace else { return false }
        if current.repeating {
            // Only the repeated command's neighbours count now; anything else is typing.
            guard case .character(let character) = key,
                  case .command(let command)? = item(for: character, in: current, workspace)?.target,
                  command.repeats else {
                end()
                return key == .escape
            }
            run(command, in: workspace)
            return true
        }
        if current.jumping {
            pressJump(key, in: workspace)
            return true
        }
        if current.clicking {
            pressClick(key, in: workspace)
            return true
        }
        let menu = workspace.quickMenu(after: current.path, surface: current.surface, map: store.map)
        switch key {
        case .escape:
            end()
        case .delete:
            if current.path.isEmpty { end() } else { open(String(current.path.dropLast())) }
        case .down: select(.down, in: menu)
        case .up: select(.up, in: menu)
        case .left: select(.left, in: menu)
        case .right: select(.right, in: menu)
        case .enter:
            if let index = current.selection, menu.all.indices.contains(index) { choose(menu.all[index]) } else { miss() }
        case .other: miss()
        case .character("?"):
            end()
            perform(.quick(.shortcutSettings), in: workspace)
        case .character(let character) where current.path.isEmpty && editors.focus(character, in: workspace):
            end()
        case .character(let character):
            if let item = item(for: character, in: current, workspace) { choose(item) } else { miss() }
        }
        return true
    }

    private func item(
        for character: Character, in state: QuickState, _ workspace: Workspace
    ) -> QuickItem? {
        workspace.quickMenu(after: state.path, surface: state.surface, map: store.map).all
            .first { $0.key == String(character) }
    }

    private func select(_ direction: QuickMenu.Direction, in menu: QuickMenu) {
        state?.visible = true
        state?.selection = menu.step(direction, from: state?.selection)
    }

    /// Run a row, by its key, Return or a click.
    func choose(_ item: QuickItem) {
        guard item.enabled, let workspace else { return miss() }
        switch item.target {
        case .group(let path): open(path)
        case .search:
            end()
            workspace.toggleCommandPalette()
        case .command(let command): run(command, in: workspace)
        }
    }

    private func open(_ path: String) {
        state?.path = path
        state?.selection = nil
    }

    private func miss() {
        showTimer?.cancel()
        state?.visible = true
        state?.misses += 1
    }

    private func run(_ command: QuickCommand, in workspace: Workspace) {
        let path = state?.path ?? ""
        let surface = state?.surface ?? workspace.quickSurface
        let covered = state?.visible == true
        // Gone before the command runs, so a sheet or picker it opens starts clean.
        end()
        if command == .quick(.clickByLetter) { return startClicking(in: workspace, covered: covered) }
        perform(command, in: workspace)
        guard command.repeats else { return }
        self.workspace = workspace
        // Keep the surface it began on: focus may have moved, but the keys shouldn't.
        state = QuickState(path: path, surface: surface, repeating: true)
        let expire = DispatchWorkItem { [weak self] in self?.end() }
        repeatTimer = expire
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.repeatWindow, execute: expire)
    }

    private func perform(_ command: QuickCommand, in workspace: Workspace) {
        let card = workspace.quickSurface == .board ? workspace.selectedBoardCard : nil
        if workspace.canPerformQuick(command, card: card) { workspace.performQuick(command) } else { AlertSound.play() }
    }
}

/// View > Quick Keys (⌘;), which also makes it findable from the Help menu's search.
final class QuickKeysMenu: NSObject, NSMenuItemValidation {
    static let shared = QuickKeysMenu()

    func installInViewMenu(_ viewMenu: NSMenu) {
        guard !viewMenu.items.contains(where: { $0.action == #selector(showQuickKeys(_:)) }) else { return }
        let item = NSMenuItem(title: "Quick Keys", action: #selector(showQuickKeys(_:)), keyEquivalent: "")
        ShortcutStore.shared.bind(item, to: .quickKeys)
        item.target = self
        viewMenu.insertItem(item, at: 0)
    }

    @objc private func showQuickKeys(_ sender: Any?) {
        MainActor.assumeIsolated {
            guard let workspace = WorkspaceController.existing?.workspace, workspace.canStartQuickKeys else { return }
            QuickKeys.shared.begin(in: workspace, immediately: true)
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        MainActor.assumeIsolated { WorkspaceController.existing?.workspace.canStartQuickKeys == true }
    }
}
