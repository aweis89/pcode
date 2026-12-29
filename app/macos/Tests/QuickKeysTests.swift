import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
@testable import Pcode

struct QuickKeysTests {
    typealias Map = QuickKeyMap

    private func freshDefaults() -> UserDefaults {
        let name = "PCodeQuickKeysTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func binding(_ id: String) throws -> QuickBinding {
        try #require(Map.defaults.first { $0.id == id })
    }

    // MARK: Key map

    /// Every shipped sequence is reachable: no clash, no key that is both a command and a
    /// group, and no surface key hidden by a workspace one.
    @Test func defaultsHaveNoClashes() {
        let map = Map()
        #expect(Set(Map.defaults.map(\.id)).count == Map.defaults.count)
        for binding in Map.defaults {
            #expect(map.problem(with: binding.defaultKeys, for: binding) == nil, "\(binding.id)")
            for surface in WorkspaceSurface.allCases where binding.scope == .workspace || binding.scope == .surface(surface) {
                #expect(map.match(binding.defaultKeys, surface: surface) == .command(binding), "\(binding.id)")
            }
        }
    }

    @Test func workspaceLettersMeanTheSameOnEverySurface() {
        for surface in WorkspaceSurface.allCases {
            for (key, action) in [("s", ShortcutAction.showSessions), ("t", .showTerminal), ("k", .showBoard)] {
                guard case .command(let shown) = Map().match(key, surface: surface),
                      case .command(let split) = Map().match("w" + key, surface: surface) else {
                    Issue.record("\(key) is unbound")
                    continue
                }
                #expect(shown.command == .app(action))
                // The same letter after w opens that surface alongside.
                #expect(WorkspaceSurface.allCases.contains { $0.showAction == action && .app($0.splitAction) == split.command })
            }
        }
    }

    /// The sidebar puts these on its own rows, which stay up whatever surface has focus.
    @Test func sidebarLettersWorkOnEverySurface() {
        let commands: [(String, QuickCommand)] = [
            ("j", .quick(.jump)), ("n", .quick(.newSession)), ("c", .app(.toggleConductor)),
        ]
        for surface in WorkspaceSurface.allCases {
            for (key, command) in commands {
                guard case .command(let binding) = Map().match(key, surface: surface) else {
                    Issue.record("\(key) is unbound")
                    continue
                }
                #expect(binding.command == command)
            }
        }
    }

    @Test func rebindingRejectsKeysThatWouldHideAnother() throws {
        let store = QuickKeysStore(defaults: freshDefaults())
        let find = try binding("sessions.y")
        #expect(store.set("n", for: find) != nil)  // Workspace: new session.
        #expect(store.set("w", for: find) != nil)  // A group.
        #expect(store.set("m", for: find) != nil)  // Another Sessions key.
        #expect(store.set("zz", for: find) != nil)  // No such group.
        #expect(store.set("xr", for: find) != nil)  // Kept for /bind.
        #expect(store.set("/", for: find) != nil)
        #expect(store.set("é", for: find) != nil)
        #expect(store.set("i?", for: find) != nil)
        #expect(try store.set("g1", for: binding("workspace.gu")) != nil)  // Space 1.
        #expect(store.map.overrides.isEmpty)
        // Free in Sessions, though the Board uses it.
        #expect(store.set("ii", for: find) != nil)
        #expect(store.set("~", for: find) == nil)
        // A workspace key has to be free on every surface.
        #expect(try store.set("a", for: binding("workspace.n")) != nil)
    }

    @Test func rebindingsPersistAndUnbindAndReset() throws {
        let defaults = freshDefaults()
        let store = QuickKeysStore(defaults: defaults)
        let find = try binding("sessions.o"), fork = try binding("sessions.y")
        #expect(store.set("", for: fork) == nil)
        #expect(store.set("y", for: find) == nil)

        let reloaded = QuickKeysStore(defaults: defaults)
        #expect(reloaded.map.match("y", surface: .sessions) == .command(find))
        #expect(reloaded.map.keys(for: fork) == "")
        #expect(reloaded.map.match("o", surface: .sessions) == nil)
        reloaded.resetBindings()
        #expect(QuickKeysStore(defaults: defaults).map == Map())
    }

    @Test func savedClashesFallBackToDefaults() {
        let map = QuickKeysStore.map(from: [
            "sessions.y": "w", "sessions.q": "/", "sessions.gone": "z",
            "sessions.a": "~", "sessions.m": "~", "board.a": "z",
        ])
        #expect(map.overrides == ["sessions.a": "~", "board.a": "z"])
    }

    @Test func savedKeysBeatNewDefaults() throws {
        let surfaceMap = QuickKeysStore.map(from: ["sessions.q": "b", "terminal.a": "F"])
        let side = try binding("sessions.q"), fork = try binding("sessions.b")
        let newTab = try binding("terminal.a"), termClick = try binding("terminal.F")
        let boardClick = try binding("board.F")
        #expect(surfaceMap.keys(for: side) == "b")
        #expect(surfaceMap.keys(for: fork) == "")
        #expect(surfaceMap.keys(for: newTab) == "F")
        #expect(surfaceMap.keys(for: termClick) == "")
        #expect(surfaceMap.keys(for: boardClick) == "F")

        let workspaceMap = QuickKeysStore.map(from: ["workspace.p": "F"])
        let project = try binding("workspace.p")
        #expect(workspaceMap.keys(for: project) == "F")
        #expect(workspaceMap.keys(for: termClick) == "")
        #expect(workspaceMap.keys(for: boardClick) == "")
    }

    /// Plan used to be on `v`: a change saved then is still Plan's, not Dictate's.
    @Test func savedPlanKeyStaysWithPlan() throws {
        let map = QuickKeysStore.map(from: ["sessions.v": "~"])
        let plan = try #require(Map.defaults.first { $0.command == .app(.togglePlan) })
        let dictate = try #require(Map.defaults.first { $0.command == .app(.dictate) })
        #expect(map.keys(for: plan) == "~")
        #expect(map.keys(for: dictate) == "v")
    }

    /// `f` used to find a session: a key saved for that must not move Click by letter.
    @Test func savedFindKeyDoesNotMoveClickByLetter() throws {
        let map = QuickKeysStore.map(from: ["sessions.f": "~"])
        let click = try #require(Map.defaults.first { $0.command == .quick(.clickByLetter) })
        #expect(map.keys(for: click) == "f")
    }

    @Test func hintsShowTheShortestSequenceFromAnywhere() {
        let store = QuickKeysStore(defaults: freshDefaults())
        #expect(store.label(for: .app(.showTerminal)) == "tap ⌃, T")
        #expect(store.label(for: .app(.splitBoard)) == "tap ⌃, W K")
        #expect(store.label(for: .app(.moveSplitLeft)) == "tap ⌃, W ⇧H")
        #expect(store.label(for: .app(.modelPicker)) == "tap ⌃, M")
        #expect(store.label(for: .app(.dictate)) == "tap ⌃, V")
        #expect(store.label(for: .app(.togglePlan)) == "tap ⌃, I P")
        #expect(store.label(for: .app(.commandPalette)) == nil)
        store.trigger = .command
        #expect(store.label(for: .app(.showTerminal)) == "tap ⌘, T")
    }

    // MARK: Tap

    private func tapped(_ steps: [(UInt16, NSEvent.ModifierFlags, TimeInterval)]) -> Bool {
        var tap = ModifierTap(trigger: .control)
        return steps.map { tap.flagsChanged(keyCode: $0.0, flags: $0.1, at: $0.2) }.last! != nil
    }

    @Test func onlyAShortLonePressIsATap() {
        #expect(tapped([(59, .control, 0), (59, [], 0.1)]))
        #expect(tapped([(62, .control, 0), (62, [], 0.1)]))
        // Caps Lock being on doesn't matter.
        #expect(tapped([(59, [.control, .capsLock], 0), (59, .capsLock, 0.1)]))
        #expect(!tapped([(59, .control, 0), (59, [], 0.6)]))
        #expect(!tapped([(55, .command, 0), (55, [], 0.1)]))
        // ⌃⇧, whichever goes down or up first.
        #expect(!tapped([(59, .control, 0), (56, [.control, .shift], 0.02), (56, .control, 0.05), (59, [], 0.1)]))
        #expect(!tapped([(56, .shift, 0), (59, [.control, .shift], 0.02), (56, .control, 0.05), (59, [], 0.1)]))
    }

    /// Every length of press does something: a tap up to where a hold starts talking.
    @Test func aTapLastsUntilAHoldTalks() {
        let hold = DictationHoldKey.quickKeys.threshold
        #expect(tapped([(59, .control, 0), (59, [], hold - 0.01)]))
        #expect(!tapped([(59, .control, 0), (59, [], hold)]))
        // ⌥ under its own name talks sooner, so its tap is shorter; another key's is not.
        #expect(DictationHoldKey.option.longestTap(trigger: .option) == DictationHoldKey.option.threshold)
        #expect(DictationHoldKey.option.longestTap(trigger: .control) == hold)
        #expect(DictationHoldKey.off.longestTap(trigger: .control) == hold)
    }

    @Test func aKeyOrClickInBetweenIsNotATap() {
        var tap = ModifierTap(trigger: .control)
        _ = tap.flagsChanged(keyCode: 59, flags: .control, at: 0)
        tap.cancel()
        #expect(tap.flagsChanged(keyCode: 59, flags: [], at: 0.1) == nil)
        _ = tap.flagsChanged(keyCode: 59, flags: .control, at: 1)
        #expect(tap.flagsChanged(keyCode: 59, flags: [], at: 1.1) != nil)
    }

    // MARK: Panel

    private func item(_ key: String, enabled: Bool = true) -> QuickItem {
        QuickItem(key: key, title: key, target: .group(key), enabled: enabled)
    }

    @Test func arrowKeysFollowTheLayout() {
        // a b c / d · · / S T B K / 1 2
        var menu = QuickMenu(
            local: ["a", "b", "c", "d"].map { item($0) }, surfaces: ["S", "T", "B", "K"].map { item($0) },
            shared: ["1", "2"].map { item($0) })
        func go(_ direction: QuickMenu.Direction, _ key: String) -> String? {
            menu.step(direction, from: menu.all.firstIndex { $0.key == key }).map { menu.all[$0].key }
        }
        #expect(menu.step(.down, from: nil) == 0)
        #expect(go(.right, "a") == "b")
        #expect(go(.right, "c") == "c")
        #expect(go(.down, "a") == "d")
        #expect(go(.down, "d") == "S")
        #expect(go(.down, "K") == "2")
        #expect(go(.up, "S") == "d")
        #expect(go(.up, "a") == "a")
        // Rows that can't run are passed over.
        menu.local[3].enabled = false
        #expect(go(.down, "a") == "S")
        menu.local[1].enabled = false
        #expect(go(.right, "a") == "c")
    }

    // MARK: Running, in a workspace

    @MainActor private func withKeys(
        _ body: (QuickKeys, Workspace) throws -> Void
    ) throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let keys = QuickKeys(store: QuickKeysStore(defaults: freshDefaults()))
        try body(keys, workspace)
        keys.end()
    }

    @Test func editorsAreNumberedInReadingOrder() {
        let main = CGRect(x: 0, y: 700, width: 500, height: 40)
        let beside = CGRect(x: 520, y: 690, width: 300, height: 60)
        let sideThread = CGRect(x: 30, y: 500, width: 400, height: 40)
        #expect(QuickEditors.readingOrder([beside, main, sideThread]) == [2, 1, 0])
    }

    /// Tap, then a number: the keyboard moves to that editor.
    @MainActor @Test func aNumberMovesToThatEditor() throws {
        try withKeys { keys, workspace in
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 800, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let left = ComposerEditorView(), right = ComposerEditorView(), hidden = ComposerEditorView()
            left.frame = NSRect(x: 10, y: 20, width: 300, height: 40)
            right.frame = NSRect(x: 400, y: 20, width: 300, height: 40)
            hidden.frame = NSRect(x: 400, y: 200, width: 300, height: 40)
            hidden.isHidden = true
            window.contentView?.addSubview(right)
            window.contentView?.addSubview(hidden)
            workspace.window = window
            defer { workspace.window = nil }

            keys.begin(in: workspace)
            #expect(keys.editors.tags.isEmpty)  // just the one
            keys.end()

            window.contentView?.addSubview(left)
            window.makeFirstResponder(right.textView)
            keys.begin(in: workspace)
            #expect(keys.editors.tags.map(\.focused) == [false, true])
            #expect(keys.editors.tags.first?.frame.minX == 10)
            #expect(keys.press(.character("1")))
            #expect(window.firstResponder === left.textView)
            #expect(keys.state == nil)
            #expect(keys.editors.tags.isEmpty)

            // One under a scrim can't be picked.
            let scrim = NSView(frame: right.frame)
            window.contentView?.addSubview(scrim)
            keys.begin(in: workspace)
            #expect(keys.editors.tags.isEmpty)
            keys.end()
            scrim.removeFromSuperview()

            // Nor under a file preview, which sits above the content view.
            WorkspacePreview.show(NSAttributedString(string: "sample"), background: .white, from: left)
            keys.begin(in: workspace)
            #expect(keys.editors.tags.isEmpty)
            keys.end()
            #expect(WorkspacePreview.dismissActive(in: window))

            // No third editor: nothing moves and the panel stays.
            keys.begin(in: workspace)
            #expect(keys.press(.character("3")))
            #expect(window.firstResponder === left.textView)
            #expect(keys.state?.misses == 1)
        }
    }

    @MainActor private func withExtension(_ item: AppExtension, added: Bool, _ body: () throws -> Void) rethrows {
        let was = ExtensionStore.shared.isAdded(item)
        ExtensionStore.shared.set(item, added: added)
        defer { ExtensionStore.shared.set(item, added: was) }
        try body()
    }

    /// With no extension there is one page: no keys for the others, and none for this one.
    @MainActor @Test func pagesAreOfferedOnlyOnceAdded() throws {
        try withExtension(.terminal, added: false) { try withExtension(.board, added: false) { try withKeys { keys, workspace in
            @MainActor func menu(_ path: String) -> QuickMenu {
                workspace.quickMenu(after: path, surface: workspace.quickSurface, map: Map())
            }
            for path in ["", "w"] {
                #expect(menu(path).surfaces.isEmpty)
                #expect(!menu(path).all.contains { ["s", "t", "k"].contains($0.key) })
            }
            // The shell drawer is not the Terminal page.
            #expect(menu("").local.contains { $0.key == "d" })
            keys.begin(in: workspace)
            #expect(keys.press(.character("t")))
            #expect(keys.state?.misses == 1)
            workspace.performShortcut(.showTerminal)
            workspace.performShortcut(.toggleSpaceSplit)
            #expect(workspace.spaceLayout.visible == [.sessions])
            #expect(!ShortcutAction.showTerminal.isOffered && !GlobalAction.space(.board).isOffered)
            #expect(ShortcutAction.toggleShell.isOffered && GlobalAction.space(.sessions).isOffered)
            // Open, it can always be left and closed.
            workspace.activateSurface(.terminal)
            #expect(menu("").surfaces.map(\.key) == ["s", "t"])
        } } }
    }

    /// ⌃C with the ⌃ let go a moment early is still ⌃C.
    @MainActor @Test func aLetterRightAfterTheTapWasAShortcut() throws {
        try withKeys { keys, workspace in
            func key(_ time: TimeInterval) throws -> NSEvent {
                try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: time, windowNumber: 0, context: nil,
                    characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8))
            }
            keys.begin(in: workspace)
            keys.tapEnded(at: 10)
            #expect(try keys.lateChord(key(10.12)) == nil)
            #expect(keys.state != nil)
            let chord = try #require(try keys.lateChord(key(10.02)))
            #expect(chord.modifierFlags.contains(.control))
            #expect(chord.characters == "\u{3}")
            #expect(keys.state == nil)
            // Started by the button or ⌘;, there was no tap to be late for.
            keys.begin(in: workspace, immediately: true)
            #expect(try keys.lateChord(key(10.02)) == nil)
        }
    }

    @MainActor @Test func lettersShowAndSplitSurfaces() throws {
        try withExtension(.terminal, added: true) { try withKeys { keys, workspace in
            keys.begin(in: workspace)
            #expect(keys.state?.visible == false)
            #expect(keys.press(.character("t")))
            #expect(keys.state == nil)
            #expect(workspace.spaceLayout.focused == .terminal)

            keys.begin(in: workspace)
            _ = keys.press(.character("w"))
            _ = keys.press(.character("s"))
            #expect(workspace.spaceLayout.visible.sorted { $0.rawValue < $1.rawValue } == [.sessions, .terminal])

            // Pressed again, it is already open: nothing closes.
            let before = workspace.spaceLayout
            keys.begin(in: workspace)
            _ = keys.press(.character("w"))
            _ = keys.press(.character("s"))
            #expect(workspace.spaceLayout.sameArrangement(as: before))
        } }
    }

    @MainActor @Test func unknownKeysNeitherTypeNorClose() throws {
        try withKeys { keys, workspace in
            keys.begin(in: workspace)
            #expect(keys.press(.character("~")))
            #expect(keys.state?.misses == 1)
            #expect(keys.state?.visible == true)
            // Unavailable counts too: there is no split to zoom.
            _ = keys.press(.character("w"))
            _ = keys.press(.character("z"))
            #expect(keys.state?.misses == 2)
            #expect(keys.press(.delete))
            #expect(keys.state?.path == "")
            #expect(keys.press(.other))  // Space and Tab stay out of the composer too.
            #expect(keys.state?.misses == 3)
            #expect(keys.press(.escape))
            #expect(keys.state == nil)
            // Not listening: keys are the app's.
            #expect(!keys.press(.character("s")))
        }
    }

    @MainActor @Test func repeatableCommandsHandBackTheFirstOtherKey() throws {
        try withKeys { keys, workspace in
            workspace.splitWith(.terminal)
            workspace.spaceFraction = 0.5
            keys.begin(in: workspace)
            _ = keys.press(.character("w"))
            _ = keys.press(.character("."))
            #expect(keys.state?.repeating == true)
            #expect(abs(workspace.spaceFraction - 0.45) < 0.001)
            #expect(keys.press(.character(".")))
            #expect(abs(workspace.spaceFraction - 0.4) < 0.001)
            // Not a repeatable key: it goes to whatever has the caret.
            #expect(!keys.press(.character("h")))
            #expect(keys.state == nil)
        }
    }

    @MainActor @Test func surfaceKeysFollowFocus() throws {
        try withKeys { _, workspace in
            @MainActor func title(_ key: String) -> String? {
                workspace.quickMenu(after: "", surface: workspace.quickSurface, map: Map()).all
                    .first { $0.key == key }?.title
            }
            #expect(title("m") == "Model…")
            workspace.activateSurface(.terminal)
            #expect(title("m") == nil)
            #expect(title("a") == "New tab")
            #expect(title("n")?.hasPrefix("New session") == true)
        }
    }

    @MainActor @Test func tappingAgainStartsOverOnceYouAreLost() throws {
        try withKeys { keys, workspace in
            keys.begin(in: workspace, immediately: true)
            _ = keys.press(.character("w"))
            keys.begin(in: workspace, immediately: true)
            #expect(keys.state?.path == "")
            #expect(keys.state?.visible == true)
        }
    }

    // MARK: Jump

    @MainActor @Test func jumpLabelsAreShortAndNeverStartAnother() {
        #expect(QuickJump.labels(0).isEmpty)
        #expect(QuickJump.labels(3) == ["a", "s", "d"])
        for count in [1, 26, 27, 51, 52, 200, 676] {
            let labels = QuickJump.labels(count)
            #expect(labels.count == count)
            #expect(Set(labels).count == count)
            let short = Set(labels.filter { $0.count == 1 })
            #expect(!labels.contains { $0.count == 2 && short.contains(String($0.prefix(1))) }, "\(count)")
        }
        // One row too many costs one letter, not all of them.
        #expect(QuickJump.labels(27).filter { $0.count == 1 }.count == 25)
    }

    /// A list of 40pt rows in a 200pt scroll view, five to a page.
    @MainActor private func withRows(
        _ count: Int, _ body: (QuickKeys, Workspace, NSScrollView, @escaping () -> [String]) async throws -> Void
    ) async throws {
        final class Document: NSView { override var isFlipped: Bool { true } }
        final class Log { var opened: [String] = [] }
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let keys = QuickKeys(store: QuickKeysStore(defaults: freshDefaults()))
        let frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: frame)
        let document = Document(frame: NSRect(x: 0, y: 0, width: 300, height: CGFloat(count) * 40))
        scroll.documentView = document
        window.contentView?.addSubview(scroll)
        let log = Log()
        for row in 0..<count {
            let marker = QuickJumpMarker(frame: NSRect(x: 0, y: CGFloat(row) * 40, width: 300, height: 40))
            marker.open = { log.opened.append("\(row)") }
            marker.alongside = { log.opened.append("beside \(row)") }
            document.addSubview(marker)
            keys.jump.targets.add(marker)
        }
        try await body(keys, workspace, scroll) { log.opened }
        keys.end()
    }

    /// Start, with every row drawn again for it as SwiftUI would.
    @MainActor private func jump(_ keys: QuickKeys, _ workspace: Workspace) {
        keys.startJump(in: workspace)
        for marker in keys.jump.targets.allObjects { marker.round = keys.jump.round }
    }

    @MainActor private func waitForLabels(_ keys: QuickKeys) async throws {
        for _ in 0..<100 where keys.jump.labels.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!keys.jump.labels.isEmpty)
    }

    @MainActor @Test func jumpLettersOnlyWhatIsOnScreen() async throws {
        try await withRows(20) { keys, workspace, _, opened in
            jump(keys, workspace)
            try await waitForLabels(keys)
            #expect(Set(keys.jump.labels.values) == ["a", "s", "d", "f", "g"])
            #expect(keys.press(.character("z")))  // No such row, and not the composer's either.
            #expect(keys.state?.misses == 1)
            #expect(keys.press(.character("d")))
            #expect(opened() == ["2"])
            #expect(keys.state == nil)
            #expect(keys.jump.labels.isEmpty)

            // Shift opens it beside the current one.
            jump(keys, workspace)
            try await waitForLabels(keys)
            _ = keys.press(.character("S"))
            #expect(opened() == ["2", "beside 1"])
        }
    }

    @MainActor @Test func jumpKeepsLettersTypedBeforeTheyShow() async throws {
        try await withRows(20) { keys, workspace, _, opened in
            jump(keys, workspace)
            #expect(keys.press(.character("f")))
            #expect(opened().isEmpty)
            for _ in 0..<100 where keys.state != nil { try await Task.sleep(for: .milliseconds(10)) }
            #expect(opened() == ["3"])
        }
    }

    @MainActor @Test func jumpWaitsForTheListToHoldStill() async throws {
        try await withRows(20) { keys, workspace, scroll, opened in
            let rows = scroll.documentView?.subviews.compactMap { $0 as? QuickJumpMarker } ?? []
            jump(keys, workspace)
            // Rows opening up above push the first five down and away.
            for _ in 0..<10 {
                for row in rows.prefix(5) { row.frame.origin.y += 40 }
                #expect(keys.jump.labels.isEmpty)
                try await Task.sleep(for: .milliseconds(5))
            }
            for row in rows.dropFirst(5) { row.frame.origin.y -= 200 }
            try await waitForLabels(keys)
            #expect(Set(keys.jump.labels.values) == ["a", "s", "d", "f", "g"])
            _ = keys.press(.character("a"))
            #expect(opened() == ["5"])
        }
    }

    /// Halfway through "ma", a scroll must not hand plain "a" to another row.
    @MainActor @Test func jumpKeepsAHalfTypedLabelThroughAScroll() async throws {
        try await withRows(40) { keys, workspace, scroll, opened in
            scroll.setFrameSize(NSSize(width: 300, height: 1600))
            jump(keys, workspace)
            try await waitForLabels(keys)
            #expect(keys.jump.labels.count == 40)
            _ = keys.press(.character("m"))
            keys.jump.reletter(after: 0)
            try await Task.sleep(for: .milliseconds(50))
            #expect(keys.jump.typed == "m")
            _ = keys.press(.character("a"))
            #expect(opened() == ["25"])
        }
    }

    @MainActor @Test func jumpSkipsRowsThatAreFadingOut() async throws {
        try await withRows(20) { keys, workspace, scroll, opened in
            jump(keys, workspace)
            let rows = scroll.documentView?.subviews.compactMap { $0 as? QuickJumpMarker } ?? []
            rows[0].round -= 1
            try await waitForLabels(keys)
            _ = keys.press(.character("a"))
            #expect(opened() == ["1"])
        }
    }

    @MainActor @Test func jumpPagesToRowsBelow() async throws {
        try await withRows(20) { keys, workspace, scroll, opened in
            jump(keys, workspace)
            try await waitForLabels(keys)
            _ = keys.press(.up)  // Already at the top.
            #expect(keys.state?.misses == 1)
            _ = keys.press(.down)
            #expect(scroll.contentView.bounds.minY == 160)
            try await Task.sleep(for: .milliseconds(100))
            _ = keys.press(.character("a"))
            #expect(opened() == ["4"])
        }
    }

    @MainActor @Test func jumpWithNothingToOpenGivesUp() async throws {
        try await withRows(0) { keys, workspace, _, _ in
            jump(keys, workspace)
            #expect(keys.isJumping(in: workspace))
            for _ in 0..<200 where keys.state != nil { try await Task.sleep(for: .milliseconds(10)) }
            #expect(keys.state == nil)
        }
    }

    // MARK: Board

    @MainActor @Test func boardArrowsSkipEmptyLanes() {
        typealias Lane = BoardKeyboard.Lane
        let lanes = [
            Lane(column: .backlog, cards: ["a", "b", "c"]), Lane(column: .running, cards: []),
            Lane(column: .needsYou, cards: ["d"]), Lane(column: .done, cards: ["e", "f"]),
        ]
        func go(_ direction: BoardKeyboard.Direction, _ id: String?) -> String? {
            BoardKeyboard.next(direction, from: id, in: lanes)
        }
        #expect(go(.down, nil) == "a")
        #expect(go(.down, "c") == "c")
        #expect(go(.up, "b") == "a")
        #expect(go(.right, "c") == "d")
        #expect(go(.left, "d") == "a")
        #expect(go(.left, "a") == "a")
        #expect(BoardKeyboard.next(.down, from: "x", in: []) == nil)
    }

    @MainActor @Test func aCardThatLeavesHandsOverToItsNeighbour() {
        typealias Lane = BoardKeyboard.Lane
        let keyboard = BoardKeyboard()
        keyboard.select("b", in: [Lane(column: .backlog, cards: ["a", "b", "c"])])
        #expect(keyboard.current(in: [Lane(column: .backlog, cards: ["a", "c"])]) == "c")
        #expect(keyboard.current(in: [Lane(column: .backlog, cards: ["a"])]) == "a")
        #expect(keyboard.current(in: [Lane(column: .backlog, cards: [])]) == nil)
        // Moved to another lane, it is still the selected card.
        #expect(keyboard.current(in: [
            Lane(column: .backlog, cards: ["a"]), Lane(column: .done, cards: ["b"]),
        ]) == "b")
    }

    @MainActor @Test func theRingFollowsWhatTheKeysActOn() {
        typealias Lane = BoardKeyboard.Lane
        let keyboard = BoardKeyboard()
        let lanes = [Lane(column: .backlog, cards: ["a", "b", "c"])]
        keyboard.cardsChanged(to: lanes, project: "/one")
        #expect(keyboard.selectedID == nil)
        keyboard.select("b", in: lanes)
        // Done, deleted or filtered out: the neighbour is ringed, not just used.
        keyboard.cardsChanged(to: [Lane(column: .backlog, cards: ["a", "c"])], project: "/one")
        #expect(keyboard.selectedID == "c")
        // Another project's card in the same place is not selected.
        keyboard.cardsChanged(to: [Lane(column: .backlog, cards: ["x", "y"])], project: "/two")
        #expect(keyboard.selectedID == nil)
        #expect(keyboard.current(in: [Lane(column: .backlog, cards: ["x", "y"])]) == nil)
    }

    /// A click on the filter makes the Board the focused surface and the field first
    /// responder; the Board must not then take the caret back.
    @MainActor @Test func theFilterKeepsTheCaretWhenItsClickFocusesTheBoard() async throws {
        let frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = try #require(window.contentView)
        let keyboard = BoardKeyboard()
        let board = BoardKeyView.KeyView(frame: frame)
        board.keyboard = keyboard
        let field = NSTextField(frame: NSRect(x: 20, y: 250, width: 120, height: 22))
        content.addSubview(board)
        content.addSubview(field)

        #expect(window.makeFirstResponder(field))
        board.active = true
        try await Task.sleep(for: .milliseconds(50))
        #expect(field.currentEditor() != nil)
        // Leaving the filter on purpose does take it.
        keyboard.takeFocus()
        try await Task.sleep(for: .milliseconds(50))
        #expect(window.firstResponder === board)
    }

    /// Clicking empty lane/board space resigns focus from `Filter cards…` so board keyboard
    /// shortcuts work again, while clicking inside the filter pill keeps the caret.
    @MainActor @Test func clickingEmptyBoardSpaceResignsFilterFocus() async throws {
        let frame = NSRect(x: 0, y: 0, width: 500, height: 400)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try #require(window.contentView)
        let keyboard = BoardKeyboard()
        let board = BoardKeyView.KeyView(frame: frame)
        board.keyboard = keyboard
        // Filter pill spans x: 20...200 (clear button lives at the trailing edge of the pill).
        let filterPill = BoardFilterAnchor.AnchorView(frame: NSRect(x: 20, y: 350, width: 180, height: 26))
        filterPill.keyboard = keyboard
        let field = NSTextField(frame: NSRect(x: 40, y: 352, width: 130, height: 22))
        content.addSubview(board)
        content.addSubview(filterPill)
        content.addSubview(field)

        #expect(window.makeFirstResponder(field))
        #expect(field.currentEditor() != nil)

        // Clicks inside the filter field or its surrounding pill (icon/clear button) keep focus.
        #expect(!BoardKeyboard.shouldResignFilter(
            forClickAt: NSPoint(x: 100, y: 363), in: board,
            firstResponder: window.firstResponder, filterView: filterPill))
        #expect(!BoardKeyboard.shouldResignFilter(
            forClickAt: NSPoint(x: 190, y: 363), in: board,
            firstResponder: window.firstResponder, filterView: filterPill))

        // A click outside the Board itself does not trigger board filter resignation.
        #expect(!BoardKeyboard.shouldResignFilter(
            forClickAt: NSPoint(x: 550, y: 200), in: board,
            firstResponder: window.firstResponder, filterView: filterPill))

        // A click in empty lane/board space resigns filter focus back to the Board.
        #expect(BoardKeyboard.shouldResignFilter(
            forClickAt: NSPoint(x: 250, y: 150), in: board,
            firstResponder: window.firstResponder, filterView: filterPill))
        keyboard.takeFocus()
        try await Task.sleep(for: .milliseconds(50))
        #expect(window.firstResponder === board)

        // Once the Board already holds focus, clicking empty space is a no-op.
        #expect(!BoardKeyboard.shouldResignFilter(
            forClickAt: NSPoint(x: 250, y: 150), in: board,
            firstResponder: window.firstResponder, filterView: filterPill))
    }

    @Test func lettersNeverRepeat() {
        // Typed straight after a command, the same letter has to reach the composer.
        for binding in Map.defaults where binding.command.repeats {
            #expect(binding.defaultKeys.last?.isLetter == false, "\(binding.id)")
        }
    }

    @MainActor @Test func aFollowedForkHasItsOwnKey() {
        guard case .command(let binding) = Map().match("b", surface: .sessions) else {
            Issue.record("b is unbound")
            return
        }
        #expect(binding.command == .quick(.openFork))
        // Off the panel until there is a fork to open.
        #expect(binding.command.needsLayout)
    }

    /// Controls that never opted in, drawn by SwiftUI, under a scroller.
    private struct Controls: View {
        let pressed: (String) -> Void

        var body: some View {
            VStack(spacing: 4) {
                Button("One") { pressed("One") }.buttonStyle(.plain)
                Button("Off") { pressed("Off") }.disabled(true)
                Button("Unseen") { pressed("Unseen") }.opacity(0)
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(0..<30, id: \.self) { index in
                            Button("Row \(index)") { pressed("Row \(index)") }.buttonStyle(.plain).frame(height: 20)
                        }
                    }
                }
                .frame(height: 60)
            }
            .frame(width: 240, height: 200)
        }
    }

    @MainActor @Test func everyControlInSightGetsALetter() async throws {
        var pressed: [String] = []
        let frame = NSRect(x: 0, y: 0, width: 240, height: 200)
        let window = NSWindow(
            contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: frame)
        let hosting = NSHostingView(rootView: Controls { pressed.append($0) })
        hosting.frame = frame
        container.addSubview(hosting)
        window.contentView = container
        window.orderFront(nil)
        defer { window.close() }
        let content = try #require(window.contentView)

        var controls: [QuickControl] = []
        for _ in 0..<100 where controls.isEmpty {
            try await Task.sleep(for: .milliseconds(30))
            controls = QuickControl.inSight(in: content)
        }
        let titles = controls.map(\.title)
        #expect(titles.first == "One" && titles.contains("Row 0"))
        #expect(!titles.contains("Off") && !titles.contains("Unseen") && !titles.contains("Row 20"))

        let row = try #require(controls.first { $0.title == "Row 1" }?.target(in: content))
        #expect(content.bounds.contains(row.frame))
        row.open()
        #expect(pressed == ["Row 1"])

        // Covered by a scrim or a file preview, controls don't get letters.
        let scrim = NSView(frame: content.bounds)
        content.addSubview(scrim)
        #expect(QuickControl.inSight(in: content).isEmpty)
        scrim.removeFromSuperview()

        WorkspacePreview.show(NSAttributedString(string: "sample"), background: .white, from: content)
        #expect(QuickControl.inSight(in: content).isEmpty)
        #expect(WorkspacePreview.dismissActive(in: window))
    }

    private final class MutableControlsModel: ObservableObject {
        @Published var showGone = true
        @Published var send = true
    }

    private struct MutableControls: View {
        @ObservedObject var model: MutableControlsModel
        let pressed: (String) -> Void

        var body: some View {
            VStack(spacing: 4) {
                Button("Keep") { pressed("Keep") }.buttonStyle(.plain)
                if model.showGone {
                    Button("Gone") { pressed("Gone") }.buttonStyle(.plain)
                }
                Button(model.send ? "Send" : "Stop") { pressed(model.send ? "Send" : "Stop") }.buttonStyle(.plain)
            }
            .frame(width: 240, height: 140)
        }
    }

    @MainActor @Test func removedOrChangedControlsDropTheirLetters() async throws {
        var pressed: [String] = []
        let model = MutableControlsModel()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 140), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: MutableControls(model: model) { pressed.append($0) })
        window.orderFront(nil)
        defer { window.close() }
        let content = try #require(window.contentView)

        var click = QuickClick()
        for _ in 0..<100 where click.tags.count < 3 {
            try await Task.sleep(for: .milliseconds(30))
            click = QuickClick(in: window)
        }
        #expect(click.tags.count == 3)
        let goneTarget = try #require(QuickControl.inSight(in: content).first { $0.title == "Gone" }?.target(in: content))
        let sendTarget = try #require(QuickControl.inSight(in: content).first { $0.title == "Send" }?.target(in: content))

        model.showGone = false
        model.send = false
        for _ in 0..<100 where click.tags.count > 1 {
            try await Task.sleep(for: .milliseconds(30))
            click.follow()
        }
        #expect(click.tags.count == 1)
        // Even with a previously captured target, pressing refuses to fire the removed or swapped button.
        goneTarget.open()
        sendTarget.open()
        #expect(pressed.isEmpty)
    }

    @MainActor @Test func clickByLetterWaitsForTheVisiblePanelToLeave() async throws {
        var pressed: [String] = []
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = Workspace(ghostty: ghostty)
        let keys = QuickKeys(store: QuickKeysStore(defaults: freshDefaults()))
        defer { keys.end() }

        let frame = NSRect(x: 0, y: 0, width: 240, height: 200)
        let window = NSWindow(
            contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = NSView(frame: frame)
        let hosting = NSHostingView(rootView: Controls { pressed.append($0) })
        hosting.frame = frame
        container.addSubview(hosting)
        window.contentView = container
        window.orderFront(nil)
        defer {
            workspace.window = nil
            window.close()
        }
        let content = try #require(window.contentView)
        workspace.window = window

        // Wait for SwiftUI to populate accessibility before starting.
        for _ in 0..<100 where QuickControl.inSight(in: content).isEmpty {
            try await Task.sleep(for: .milliseconds(30))
        }

        let panel = NSView(frame: content.bounds)
        content.addSubview(panel)
        keys.panelView = panel

        keys.begin(in: workspace, immediately: true)
        #expect(keys.state?.visible == true)
        #expect(keys.press(.character("f")))
        #expect(keys.state?.clicking == true)
        #expect(keys.click.tags.isEmpty)

        // While waiting: arrows don't cancel the wait, and Delete edits buffered early keys.
        #expect(keys.press(.down))
        #expect(keys.click.tags.isEmpty)
        #expect(keys.press(.character("z")))
        #expect(keys.press(.delete))
        #expect(keys.state?.clicking == true)
        #expect(keys.press(.character("a")))
        #expect(pressed.isEmpty)

        panel.removeFromSuperview()
        for _ in 0..<100 where keys.state != nil {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(pressed == ["One"])
    }

    @MainActor @Test func quickKeysPanelSizesGridColumnsToItemCount() throws {
        #expect(QuickKeysPanel.gridColumnCount(for: 0) == 1)
        #expect(QuickKeysPanel.gridColumnCount(for: 1) == 1)
        #expect(QuickKeysPanel.gridColumnCount(for: 2) == 2)
        #expect(QuickKeysPanel.gridColumnCount(for: 3) == 3)
        #expect(QuickKeysPanel.gridColumnCount(for: 7) == 3)

        // When unsplit, the "Panes & windows" submenu has 2 shared actions ("New window" and
        // "Open Space in new window") and should use 2 columns instead of an empty 3rd column.
        try withKeys { _, workspace in
            let menu = workspace.quickMenu(after: "w", surface: .sessions, map: Map())
            if menu.shared.count < QuickMenu.columns, !menu.shared.isEmpty {
                #expect(QuickKeysPanel.gridColumnCount(for: menu.shared.count) == menu.shared.count)
            }
        }
    }
}
