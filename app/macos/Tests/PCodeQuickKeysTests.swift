import AppKit
import Foundation
import Testing
@testable import Pcode

struct PCodeQuickKeysTests {
    typealias Map = PCodeQuickKeyMap

    private func freshDefaults() -> UserDefaults {
        let name = "PCodeQuickKeysTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func binding(_ id: String) throws -> PCodeQuickBinding {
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
            for surface in PCodeSurface.allCases where binding.scope == .workspace || binding.scope == .surface(surface) {
                #expect(map.match(binding.defaultKeys, surface: surface) == .command(binding), "\(binding.id)")
            }
        }
    }

    @Test func workspaceLettersMeanTheSameOnEverySurface() {
        for surface in PCodeSurface.allCases {
            for (key, action) in [("s", PCodeShortcutAction.showSessions), ("t", .showTerminal),
                                  ("b", .showBrowser), ("k", .showBoard)] {
                guard case .command(let shown) = Map().match(key, surface: surface),
                      case .command(let split) = Map().match("w" + key, surface: surface) else {
                    Issue.record("\(key) is unbound")
                    continue
                }
                #expect(shown.command == .app(action))
                // The same letter after w opens that surface alongside.
                #expect(PCodeSurface.allCases.contains { $0.showAction == action && .app($0.splitAction) == split.command })
            }
        }
    }

    @Test func rebindingRejectsKeysThatWouldHideAnother() throws {
        let store = PCodeQuickKeysStore(defaults: freshDefaults())
        let find = try binding("sessions.f")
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
        // Free in Sessions, though the Browser uses it.
        #expect(store.set("[", for: find) == nil)
        // A workspace key has to be free on every surface.
        #expect(try store.set("y", for: binding("workspace.n")) != nil)
    }

    @Test func rebindingsPersistAndUnbindAndReset() throws {
        let defaults = freshDefaults()
        let store = PCodeQuickKeysStore(defaults: defaults)
        let find = try binding("sessions.f"), fork = try binding("sessions.y")
        #expect(store.set("", for: fork) == nil)
        #expect(store.set("y", for: find) == nil)

        let reloaded = PCodeQuickKeysStore(defaults: defaults)
        #expect(reloaded.map.match("y", surface: .sessions) == .command(find))
        #expect(reloaded.map.keys(for: fork) == "")
        #expect(reloaded.map.match("f", surface: .sessions) == nil)
        reloaded.resetBindings()
        #expect(PCodeQuickKeysStore(defaults: defaults).map == Map())
    }

    @Test func savedClashesFallBackToDefaults() {
        let map = PCodeQuickKeysStore.map(from: ["sessions.f": "n", "sessions.gone": "z", "board.a": "z"])
        #expect(map.overrides == ["board.a": "z"])
    }

    @Test func hintsShowTheShortestSequenceFromAnywhere() {
        let store = PCodeQuickKeysStore(defaults: freshDefaults())
        #expect(store.label(for: .app(.showTerminal)) == "⌃ T")
        #expect(store.label(for: .app(.splitBoard)) == "⌃ W K")
        #expect(store.label(for: .app(.moveSplitLeft)) == "⌃ W ⇧H")
        #expect(store.label(for: .app(.modelPicker)) == "⌃ M")
        #expect(store.label(for: .app(.dictate)) == nil)
        store.trigger = .command
        #expect(store.label(for: .app(.showTerminal)) == "⌘ T")
    }

    // MARK: Tap

    private func tapped(_ steps: [(UInt16, NSEvent.ModifierFlags, TimeInterval)]) -> Bool {
        var tap = PCodeModifierTap(trigger: .control)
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

    @Test func aKeyOrClickInBetweenIsNotATap() {
        var tap = PCodeModifierTap(trigger: .control)
        _ = tap.flagsChanged(keyCode: 59, flags: .control, at: 0)
        tap.cancel()
        #expect(tap.flagsChanged(keyCode: 59, flags: [], at: 0.1) == nil)
        _ = tap.flagsChanged(keyCode: 59, flags: .control, at: 1)
        #expect(tap.flagsChanged(keyCode: 59, flags: [], at: 1.1) != nil)
    }

    // MARK: Panel

    private func item(_ key: String, enabled: Bool = true) -> PCodeQuickItem {
        PCodeQuickItem(key: key, title: key, target: .group(key), enabled: enabled)
    }

    @Test func arrowKeysFollowTheLayout() {
        // a b c / d · · / S T B K / 1 2
        var menu = PCodeQuickMenu(
            local: ["a", "b", "c", "d"].map { item($0) }, surfaces: ["S", "T", "B", "K"].map { item($0) },
            shared: ["1", "2"].map { item($0) })
        func go(_ direction: PCodeQuickMenu.Direction, _ key: String) -> String? {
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
        _ body: (PCodeQuickKeys, PCodeWorkspace) throws -> Void
    ) throws {
        let ghostty = try #require((NSApp.delegate as? AppDelegate)?.ghostty)
        let workspace = PCodeWorkspace(ghostty: ghostty)
        defer { workspace.browserRegistry.stop() }
        let keys = PCodeQuickKeys(store: PCodeQuickKeysStore(defaults: freshDefaults()))
        try body(keys, workspace)
        keys.end()
    }

    @MainActor @Test func lettersShowAndSplitSurfaces() throws {
        try withKeys { keys, workspace in
            keys.begin(in: workspace)
            #expect(keys.state?.visible == false)
            #expect(keys.press(.character("b")))
            #expect(keys.state == nil)
            #expect(workspace.spaceLayout.focused == .browser)

            keys.begin(in: workspace)
            _ = keys.press(.character("w"))
            _ = keys.press(.character("s"))
            #expect(workspace.spaceLayout.visible.sorted { $0.rawValue < $1.rawValue } == [.browser, .sessions])

            // Pressed again, it is already open: nothing closes.
            let before = workspace.spaceLayout
            keys.begin(in: workspace)
            _ = keys.press(.character("w"))
            _ = keys.press(.character("s"))
            #expect(workspace.spaceLayout.sameArrangement(as: before))
        }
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
            workspace.splitWith(.browser)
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
            workspace.activateSurface(.browser)
            #expect(title("m") == nil)
            #expect(title("r") == "Reload")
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

    // MARK: Board

    @MainActor @Test func boardArrowsSkipEmptyLanes() {
        typealias Lane = PCodeBoardKeyboard.Lane
        let lanes = [
            Lane(column: .backlog, cards: ["a", "b", "c"]), Lane(column: .running, cards: []),
            Lane(column: .needsYou, cards: ["d"]), Lane(column: .done, cards: ["e", "f"]),
        ]
        func go(_ direction: PCodeBoardKeyboard.Direction, _ id: String?) -> String? {
            PCodeBoardKeyboard.next(direction, from: id, in: lanes)
        }
        #expect(go(.down, nil) == "a")
        #expect(go(.down, "c") == "c")
        #expect(go(.up, "b") == "a")
        #expect(go(.right, "c") == "d")
        #expect(go(.left, "d") == "a")
        #expect(go(.left, "a") == "a")
        #expect(PCodeBoardKeyboard.next(.down, from: "x", in: []) == nil)
    }

    @MainActor @Test func aCardThatLeavesHandsOverToItsNeighbour() {
        typealias Lane = PCodeBoardKeyboard.Lane
        let keyboard = PCodeBoardKeyboard()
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
        typealias Lane = PCodeBoardKeyboard.Lane
        let keyboard = PCodeBoardKeyboard()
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
        let keyboard = PCodeBoardKeyboard()
        let board = PCodeBoardKeyView.KeyView(frame: frame)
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

    @Test func lettersNeverRepeat() {
        // Typed straight after a command, the same letter has to reach the composer.
        for binding in Map.defaults where binding.command.repeats {
            #expect(binding.defaultKeys.last?.isLetter == false, "\(binding.id)")
        }
    }
}
