import AppKit
import Foundation
import Testing
@testable import Pcode

@Suite
struct MenuTests {
    // MARK: - Fixtures mirroring MainMenu.xib, AppDelegate, and SurfaceView

    private static func makeItem(_ title: String, action: String? = nil) -> NSMenuItem {
        NSMenuItem(
            title: title,
            action: action.map(NSSelectorFromString),
            keyEquivalent: ""
        )
    }

    private static func makeSubmenuItem(_ title: String, items: [NSMenuItem]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        for child in items {
            submenu.addItem(child)
        }
        item.submenu = submenu
        return item
    }

    private static func makeMainMenu() -> NSMenu {
        let main = NSMenu(title: "Main Menu")

        main.addItem(makeSubmenuItem("Ghostty", items: [
            makeItem("About Ghostty", action: "showAbout:"),
            makeItem("Check for Updates...", action: "checkForUpdates:"),
            makeItem("Restart Pcode…", action: "restartPcode:"),
            .separator(),
            makeItem("Preferences…", action: "openConfig:"),
            .separator(),
            makeItem("Reload Configuration", action: "reloadConfig:"),
            makeItem("Secure Keyboard Entry", action: "toggleSecureInput:"),
            makeItem("Make Ghostty the Default Terminal", action: "setAsDefaultTerminal:"),
            .separator(),
            makeSubmenuItem("Services", items: []),
            .separator(),
            makeItem("Hide Ghostty", action: "hide:"),
            makeItem("Hide Others", action: "hideOtherApplications:"),
            makeItem("Show All", action: "unhideAllApplications:"),
            .separator(),
            makeItem("Quit Ghostty", action: "terminate:"),
        ]))

        main.addItem(makeSubmenuItem("File", items: [
            makeItem("New Window", action: "newWindow:"),
            makeItem("New Tab", action: "newTab:"),
            .separator(),
            makeItem("Split Right", action: "splitRight:"),
            makeItem("Split Left", action: "splitLeft:"),
            makeItem("Split Down", action: "splitDown:"),
            makeItem("Split Up", action: "splitUp:"),
            .separator(),
            makeItem("Close", action: "close:"),
            makeItem("Close Tab", action: "closeTab:"),
            makeItem("Close Window", action: "closeWindow:"),
            makeItem("Close All Windows", action: "closeAllWindows:"),
        ]))

        main.addItem(makeSubmenuItem("Edit", items: [
            makeItem("Undo", action: "undo:"),
            makeItem("Redo", action: "redo:"),
            .separator(),
            makeItem("Copy", action: "copy:"),
            makeItem("Paste", action: "paste:"),
            makeItem("Paste Selection", action: "pasteSelection:"),
            makeItem("Select All", action: "selectAll:"),
            .separator(),
            makeSubmenuItem("Find", items: [
                makeItem("Find...", action: "find:"),
                makeItem("Find Next", action: "findNext:"),
                makeItem("Find Previous", action: "findPrevious:"),
                .separator(),
                makeItem("Hide Find Bar", action: "findHide:"),
                .separator(),
                makeItem("Use Selection for Find", action: "selectionForFind:"),
                makeItem("Jump to Selection", action: "scrollToSelection:"),
            ]),
            .separator(),
        ]))

        main.addItem(makeSubmenuItem("View", items: [
            makeItem("Reset Font Size", action: "resetFontSize:"),
            makeItem("Increase Font Size", action: "increaseFontSize:"),
            makeItem("Decrease Font Size", action: "decreaseFontSize:"),
            .separator(),
            makeItem("Command Palette", action: "toggleCommandPalette:"),
            makeItem("Change Tab Title...", action: "changeTabTitle:"),
            makeItem("Change Terminal Title...", action: "changeTitle:"),
            makeItem("Terminal Read-only", action: "toggleReadonly:"),
            .separator(),
            makeItem("Quick Terminal", action: "toggleQuickTerminal:"),
            .separator(),
            makeItem("Terminal Inspector", action: "toggleTerminalInspector:"),
        ]))

        main.addItem(makeSubmenuItem("Window", items: [
            makeItem("Minimize", action: "performMiniaturize:"),
            makeItem("Zoom", action: "performZoom:"),
            .separator(),
            makeItem("Toggle Full Screen", action: "toggleGhosttyFullScreen:"),
            makeItem("Show/Hide All Terminals", action: "toggleVisibility:"),
            .separator(),
            makeItem("Zoom Split", action: "splitZoom:"),
            makeItem("Select Previous Split", action: "splitMoveFocusPrevious:"),
            makeItem("Select Next Split", action: "splitMoveFocusNext:"),
            makeSubmenuItem("Select Split", items: [
                makeItem("Select Split Above", action: "splitMoveFocusAbove:"),
                makeItem("Select Split Below", action: "splitMoveFocusBelow:"),
                makeItem("Select Split Left", action: "splitMoveFocusLeft:"),
                makeItem("Select Split Right", action: "splitMoveFocusRight:"),
            ]),
            makeSubmenuItem("Resize Split", items: [
                makeItem("Equalize Splits", action: "equalizeSplits:"),
                .separator(),
                makeItem("Move Divider Up", action: "moveSplitDividerUp:"),
                makeItem("Move Divider Down", action: "moveSplitDividerDown:"),
                makeItem("Move Divider Left", action: "moveSplitDividerLeft:"),
                makeItem("Move Divider Right", action: "moveSplitDividerRight:"),
            ]),
            .separator(),
            makeItem("Return To Default Size", action: "returnToDefaultSize:"),
            .separator(),
            makeItem("Float on Top", action: "floatOnTop:"),
            makeItem("Use as Default", action: "useAsDefault:"),
            .separator(),
            makeItem("Bring All to Front", action: "arrangeInFront:"),
        ]))

        main.addItem(makeSubmenuItem("Help", items: [
            makeItem("Ghostty Help", action: "showHelp:"),
        ]))

        return main
    }

    private static func makeDockMenu() -> NSMenu {
        let menu = NSMenu(title: "Dock")
        menu.addItem(makeItem("New Window", action: "newWindow:"))
        menu.addItem(makeItem("New Tab", action: "newTab:"))
        return menu
    }

    private static func makeSurfaceContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(makeItem("Copy", action: "copy:"))
        menu.addItem(makeItem("Paste", action: "paste:"))
        menu.addItem(.separator())
        menu.addItem(makeItem("Split Right", action: "splitRight:"))
        menu.addItem(makeItem("Split Left", action: "splitLeft:"))
        menu.addItem(makeItem("Split Down", action: "splitDown:"))
        menu.addItem(makeItem("Split Up", action: "splitUp:"))
        menu.addItem(.separator())
        menu.addItem(makeItem("Close Split", action: "closeSurface:"))
        menu.addItem(.separator())
        menu.addItem(makeItem("Reset Terminal", action: "resetTerminal:"))
        menu.addItem(makeItem("Toggle Terminal Inspector", action: "toggleTerminalInspector:"))
        menu.addItem(makeItem("Terminal Read-only", action: "toggleReadonly:"))
        menu.addItem(.separator())
        menu.addItem(makeItem("Change Tab Title...", action: "changeTabTitle:"))
        menu.addItem(makeItem("Change Terminal Title...", action: "changeTitle:"))
        return menu
    }

    // MARK: - Inspection helpers

    private static func allTitles(in menu: NSMenu) -> [String] {
        var titles = [menu.title]
        for item in menu.items {
            titles.append(item.title)
            if let submenu = item.submenu {
                titles.append(contentsOf: allTitles(in: submenu))
            }
        }
        return titles
    }

    private static func allItems(in menu: NSMenu) -> [NSMenuItem] {
        var result: [NSMenuItem] = []
        for item in menu.items {
            result.append(item)
            if let submenu = item.submenu {
                result.append(contentsOf: allItems(in: submenu))
            }
        }
        return result
    }

    private static func item(withAction selector: String, in menu: NSMenu) -> NSMenuItem? {
        allItems(in: menu).first { item in
            item.action.map(NSStringFromSelector) == selector
        }
    }

    private static func assertCleanSeparators(in menu: NSMenu) {
        let items = menu.items
        if let first = items.first {
            #expect(!first.isSeparatorItem, "Leading separator in menu '\(menu.title)'")
        }
        if let last = items.last {
            #expect(!last.isSeparatorItem, "Trailing separator in menu '\(menu.title)'")
        }
        if items.count > 1 {
            for index in 1..<items.count {
                let consecutive = items[index - 1].isSeparatorItem && items[index].isSeparatorItem
                #expect(!consecutive, "Consecutive separators in menu '\(menu.title)' at index \(index)")
            }
        }
        for item in items {
            if let submenu = item.submenu {
                assertCleanSeparators(in: submenu)
            }
        }
    }

    // MARK: - Main menu tests

    @Test @MainActor
    func mainMenuWorkspaceModeRebrandsPrunesAndCleansSeparators() throws {
        let menu = Self.makeMainMenu()
        // Capture child items of dropped submenus so we can verify they detach too.
        let droppedSubmenuChild = try #require(Self.item(withAction: "equalizeSplits:", in: menu))
        // Add an extra stray Ghostty-branded item to verify the recursive safety net.
        let helpMenu = try #require(menu.items.last?.submenu)
        helpMenu.addItem(Self.makeItem("Ghostty Community", action: "openCommunity:"))

        AppMenu.configureMainMenu(menu, replacesTerminalWindows: true)
        #expect(droppedSubmenuChild.menu == nil)

        // Zero "ghostty" strings anywhere in the configured menu tree.
        for title in Self.allTitles(in: menu) {
            #expect(
                title.range(of: "ghostty", options: .caseInsensitive) == nil,
                "Found unexpected Ghostty reference in title '\(title)'"
            )
        }

        // App menu title and renamed items keep their original actions.
        let appItem = try #require(menu.items.first)
        #expect(appItem.title == "Pcode")
        #expect(appItem.submenu?.title == "Pcode")

        let expectedRenames: [(selector: String, title: String)] = [
            ("showAbout:", "About Pcode"),
            ("hide:", "Hide Pcode"),
            ("terminate:", "Quit Pcode"),
            ("showHelp:", "Pcode Help"),
            ("newWindow:", "New Session"),
            ("toggleVisibility:", "Show/Hide All Windows"),
            ("openCommunity:", "Pcode Community"),
        ]
        for expected in expectedRenames {
            let found = try #require(
                Self.item(withAction: expected.selector, in: menu),
                "Missing item for selector \(expected.selector)"
            )
            #expect(found.title == expected.title)
        }

        // New Tab goes, but the session items that anchored on it stay right under New Session.
        let newSession = try #require(Self.item(withAction: "newWindow:", in: menu))
        let fileMenu = try #require(newSession.menu)
        let newSessionIndex = fileMenu.index(of: newSession)
        #expect(fileMenu.items[newSessionIndex + 1].title == BoardMenu.quickAddTitle)
        #expect(fileMenu.items[newSessionIndex + 2].title == SessionSearchMenu.title)

        // Removed items are gone.
        let removedSelectors = [
            "setAsDefaultTerminal:",
            "newTab:",
            "splitRight:",
            "splitLeft:",
            "splitDown:",
            "splitUp:",
            "closeTab:",
            "closeAllWindows:",
            "toggleCommandPalette:",
            "changeTabTitle:",
            "changeTitle:",
            "toggleQuickTerminal:",
            "splitZoom:",
            "splitMoveFocusPrevious:",
            "splitMoveFocusNext:",
            "splitMoveFocusAbove:",
            "splitMoveFocusBelow:",
            "splitMoveFocusLeft:",
            "splitMoveFocusRight:",
            "equalizeSplits:",
            "moveSplitDividerUp:",
            "moveSplitDividerDown:",
            "moveSplitDividerLeft:",
            "moveSplitDividerRight:",
            "returnToDefaultSize:",
            "floatOnTop:",
            "useAsDefault:",
        ]
        for selector in removedSelectors {
            #expect(
                Self.item(withAction: selector, in: menu) == nil,
                "Expected selector \(selector) to be removed"
            )
        }

        // Select Split and Resize Split submenus are removed.
        let titles = Set(Self.allTitles(in: menu))
        #expect(!titles.contains("Select Split"))
        #expect(!titles.contains("Resize Split"))

        // Kept items and their actions remain intact.
        for kept in [
            "checkForUpdates:",
            "restartPcode:",
            "openConfig:",
            "reloadConfig:",
            "toggleSecureInput:",
            "newWindow:",
            "close:",
            "closeWindow:",
            "resetFontSize:",
            "increaseFontSize:",
            "decreaseFontSize:",
            "toggleReadonly:",
            "toggleTerminalInspector:",
            "performMiniaturize:",
            "performZoom:",
            "toggleGhosttyFullScreen:",
            "arrangeInFront:",
        ] {
            #expect(Self.item(withAction: kept, in: menu) != nil, "Expected selector \(kept) to remain")
        }
        #expect(titles.contains("Services"))

        // Unread navigation + Mark as Unread (⌥⌘U) in Window, and Sort Within Projects in View.
        let toggleUnread = try #require(Self.item(withAction: "toggleUnread:", in: menu))
        #expect(toggleUnread.title == UnreadMenu.markUnreadTitle)
        #expect(toggleUnread.keyEquivalent == "u")
        #expect(toggleUnread.keyEquivalentModifierMask == [.command, .option])

        let sortMenu = try #require(Self.item(withAction: "selectSort:", in: menu)?.menu)
        #expect(sortMenu.title == SidebarSortMenu.title)
        #expect(sortMenu.items.map(\.title) == ["Stable", "Status", "Recent"])
        #expect(sortMenu.items.compactMap { $0.representedObject as? String } == ["stable", "status", "classic"])
        let terminal = try #require(Self.item(withAction: "showTerminal:", in: menu))
        #expect(terminal.title == "Show Terminal")
        #expect(terminal.keyEquivalent == "4")
        #expect(terminal.keyEquivalentModifierMask == [.command, .control])
        let split = try #require(Self.item(withAction: "splitTerminal:", in: menu))
        #expect(split.title == "Split with Terminal")
        #expect(split.keyEquivalent == "4")
        #expect(split.keyEquivalentModifierMask == [.command, .control, .option])
        let conductor = try #require(Self.item(withAction: "toggleConductor:", in: menu))
        #expect(conductor.title == ConductorMenu.title)
        #expect(conductor.keyEquivalent == "k")
        #expect(conductor.keyEquivalentModifierMask == [.command, .option])
        let palette = try #require(Self.item(withAction: "showCommandPalette:", in: menu))
        #expect(palette.title == CommandPaletteMenu.title)
        #expect(palette.keyEquivalent == "k")
        #expect(palette.keyEquivalentModifierMask == [.command])
        #expect(UnreadMenu.toggleTitle(isUnread: false) == UnreadMenu.markUnreadTitle)
        #expect(UnreadMenu.toggleTitle(isUnread: true) == UnreadMenu.markReadTitle)

        // No leading, trailing, or consecutive separators anywhere.
        Self.assertCleanSeparators(in: menu)
    }

    @Test @MainActor
    func mainMenuNonWorkspaceModeRebrandsAndKeepsTerminalItems() throws {
        let menu = Self.makeMainMenu()
        AppMenu.configureMainMenu(menu, replacesTerminalWindows: false)

        for title in Self.allTitles(in: menu) {
            #expect(
                title.range(of: "ghostty", options: .caseInsensitive) == nil,
                "Found unexpected Ghostty reference in title '\(title)'"
            )
        }

        #expect(menu.items.first?.title == "Pcode")
        #expect(Self.item(withAction: "showAbout:", in: menu)?.title == "About Pcode")
        #expect(Self.item(withAction: "hide:", in: menu)?.title == "Hide Pcode")
        #expect(Self.item(withAction: "terminate:", in: menu)?.title == "Quit Pcode")
        #expect(Self.item(withAction: "showHelp:", in: menu)?.title == "Pcode Help")
        #expect(Self.item(withAction: "setAsDefaultTerminal:", in: menu) == nil)

        // Terminal split/tab/window items stay intact in non-workspace mode.
        #expect(Self.item(withAction: "newTab:", in: menu)?.title == "New Tab")
        #expect(Self.item(withAction: "toggleVisibility:", in: menu)?.title == "Show/Hide All Terminals")
        for kept in [
            "splitRight:",
            "splitLeft:",
            "splitDown:",
            "splitUp:",
            "closeTab:",
            "closeAllWindows:",
            "toggleCommandPalette:",
            "changeTabTitle:",
            "changeTitle:",
            "toggleQuickTerminal:",
            "splitZoom:",
            "splitMoveFocusPrevious:",
            "splitMoveFocusNext:",
            "equalizeSplits:",
            "returnToDefaultSize:",
            "floatOnTop:",
            "useAsDefault:",
        ] {
            #expect(Self.item(withAction: kept, in: menu) != nil, "Expected \(kept) in non-workspace mode")
        }

        let titles = Set(Self.allTitles(in: menu))
        #expect(titles.contains("Select Split"))
        #expect(titles.contains("Resize Split"))
        #expect(Self.item(withAction: "toggleUnread:", in: menu) == nil)
        #expect(Self.item(withAction: "selectSort:", in: menu) == nil)
        #expect(Self.item(withAction: "showTerminal:", in: menu) == nil)
        #expect(Self.item(withAction: "splitTerminal:", in: menu) == nil)

        Self.assertCleanSeparators(in: menu)
    }

    @Test @MainActor
    func mainMenuAddsCutBeforeCopyOnce() throws {
        let menu = Self.makeMainMenu()
        AppMenu.configureMainMenu(menu, replacesTerminalWindows: true)
        AppMenu.configureMainMenu(menu, replacesTerminalWindows: true)

        let edit = try #require(menu.items.first { $0.title == "Edit" }?.submenu)
        let actions = edit.items.compactMap { $0.action.map(NSStringFromSelector) }
        #expect(actions.filter { $0 == "cut:" }.count == 1)
        let cutIndex = try #require(actions.firstIndex(of: "cut:"))
        #expect(actions[cutIndex + 1] == "copy:")
        let cut = try #require(edit.items.first { $0.action == #selector(NSText.cut(_:)) })
        #expect(cut.keyEquivalent == "x")
        #expect(cut.keyEquivalentModifierMask == .command)
    }

    @Test @MainActor
    func spacesMenuInstallsOnceInWorkspaceWindowMenuOnly() throws {
        let main = Self.makeMainMenu()
        AppMenu.configureMainMenu(main, replacesTerminalWindows: true)
        AppMenu.configureMainMenu(main, replacesTerminalWindows: true)
        let window = try #require(main.item(withTitle: "Window")?.submenu)
        #expect(window.items.filter { $0.title == "Spaces" }.count == 1)
        let spaces = try #require(window.item(withTitle: "Spaces")?.submenu)
        #expect(spaces.delegate === SpaceMenu.shared)
        #expect(spaces.item(withTitle: "New Space…")?.keyEquivalent == "")
        #expect(spaces.item(withTitle: "Edit Space and Projects…") != nil)
        let previous = try #require(spaces.item(withTitle: "Previous Space"))
        #expect(previous.keyEquivalent == "\t")
        #expect(previous.keyEquivalentModifierMask == [.control, .option])
        Self.assertCleanSeparators(in: window)

        let terminal = Self.makeMainMenu()
        AppMenu.configureMainMenu(terminal, replacesTerminalWindows: false)
        #expect(!Self.allTitles(in: terminal).contains("Spaces"))
    }

    @Test @MainActor
    func spacesMenuRebuildsBothListsAndMarksCurrentSpaceByID() throws {
        let menu = NSMenu()
        let first = Space(name: "Work")
        let second = Space(name: "Personal")
        SpaceMenu.shared.populate(menu, spaces: [first, second], activeID: second.id)
        let choices = menu.items.filter { $0.representedObject is UUID }
        #expect(choices.map(\.title) == [first.name, second.name])
        #expect(choices.map(\.state) == [.off, .on])
        let open = try #require(menu.item(withTitle: "Open Space in New Window")?.submenu)
        #expect(open.items.compactMap { $0.representedObject as? UUID } == [first.id, second.id])
        #expect(open.items.first?.action != choices.first?.action)

        SpaceMenu.shared.populate(menu, spaces: [first], activeID: first.id)
        #expect(menu.item(withTitle: first.name)?.state == .on)
        #expect(!Self.allTitles(in: menu).contains(second.name))
        #expect(menu.item(withTitle: "Previous Space")?.isEnabled == false)
        Self.assertCleanSeparators(in: menu)
    }

    @Test @MainActor
    func mainMenuAddsStandardTextEditingItemsInMacOSOrderOnce() throws {
        let menu = Self.makeMainMenu()
        AppMenu.configureMainMenu(menu, replacesTerminalWindows: true)
        AppMenu.configureMainMenu(menu, replacesTerminalWindows: true)

        let edit = try #require(menu.items.first { $0.title == "Edit" }?.submenu)
        let actions = edit.items.compactMap { $0.action.map(NSStringFromSelector) }
        #expect(Array(actions.prefix(8)) == [
            "undo:", "redo:", "cut:", "copy:", "paste:", "pasteAsPlainText:",
            "pasteSelection:", "delete:",
        ])
        #expect(actions.filter { $0 == "pasteAsPlainText:" }.count == 1)
        #expect(actions.filter { $0 == "delete:" }.count == 1)
        #expect(actions[actions.firstIndex(of: "delete:")! + 1] == "selectAll:")

        let match = try #require(edit.items.first { $0.action == #selector(NSTextView.pasteAsPlainText(_:)) })
        #expect(match.title == "Paste and Match Style")
        #expect(match.keyEquivalent == "v")
        #expect(match.keyEquivalentModifierMask == [.command, .option, .shift])
        let delete = try #require(edit.items.first { $0.action == #selector(NSText.delete(_:)) })
        #expect(delete.keyEquivalent.isEmpty)
    }

    // MARK: - Dock menu tests

    @Test @MainActor
    func dockMenuRenamesNewTabOnlyInWorkspaceMode() throws {
        let workspaceDock = Self.makeDockMenu()
        AppMenu.configureDockMenu(workspaceDock, replacesTerminalWindows: true)
        #expect(Self.item(withAction: "newWindow:", in: workspaceDock)?.title == "New Window")
        #expect(Self.item(withAction: "newTab:", in: workspaceDock)?.title == "New Session")

        let terminalDock = Self.makeDockMenu()
        AppMenu.configureDockMenu(terminalDock, replacesTerminalWindows: false)
        #expect(Self.item(withAction: "newWindow:", in: terminalDock)?.title == "New Window")
        #expect(Self.item(withAction: "newTab:", in: terminalDock)?.title == "New Tab")
    }

    // MARK: - Surface context menu tests

    @Test @MainActor
    func surfaceContextMenuPrunesSplitsAndTitlesInWorkspaceMode() {
        let menu = Self.makeSurfaceContextMenu()
        AppMenu.configureSurfaceContextMenu(menu, replacesTerminalWindows: true)

        for removed in [
            "splitRight:",
            "splitLeft:",
            "splitDown:",
            "splitUp:",
            "closeSurface:",
            "changeTabTitle:",
            "changeTitle:",
        ] {
            #expect(Self.item(withAction: removed, in: menu) == nil)
        }

        for kept in [
            "copy:",
            "paste:",
            "resetTerminal:",
            "toggleTerminalInspector:",
            "toggleReadonly:",
        ] {
            #expect(Self.item(withAction: kept, in: menu) != nil)
        }

        Self.assertCleanSeparators(in: menu)
        #expect(menu.items.filter(\.isSeparatorItem).count == 1)
    }

    @Test @MainActor
    func surfaceContextMenuKeepsItemsInNonWorkspaceMode() {
        let menu = Self.makeSurfaceContextMenu()
        AppMenu.configureSurfaceContextMenu(menu, replacesTerminalWindows: false)

        #expect(Self.item(withAction: "splitRight:", in: menu) != nil)
        #expect(Self.item(withAction: "closeSurface:", in: menu) != nil)
        #expect(Self.item(withAction: "changeTabTitle:", in: menu) != nil)
        #expect(Self.item(withAction: "changeTitle:", in: menu) != nil)
        Self.assertCleanSeparators(in: menu)
    }

    // MARK: - Dump helper test

    @Test @MainActor
    func dumpMenuSerializesTreeForDebugSocket() throws {
        let menu = Self.makeMainMenu()
        AppMenu.configureMainMenu(menu, replacesTerminalWindows: true)

        let dumped = AppMenu.dumpMenu(menu)
        #expect(JSONSerialization.isValidJSONObject(dumped))
        #expect(dumped.count == 6)

        let appEntry = try #require(dumped.first)
        #expect(appEntry["title"] as? String == "Pcode")
        #expect(appEntry["isSeparator"] as? Bool == false)
        #expect(appEntry["hidden"] as? Bool == false)

        let appSubmenu = try #require(appEntry["submenu"] as? [[String: Any]])
        let aboutEntry = try #require(appSubmenu.first)
        #expect(aboutEntry["title"] as? String == "About Pcode")
        #expect(aboutEntry["action"] as? String == "showAbout:")
    }

    // MARK: - Terminal menu validation tests

    @Test
    func terminalMenuValidationMatrix() {
        let soloSessions = SpaceLayout()
        #expect(TerminalMenu.showTerminalState(for: soloSessions) == .off)
        let soloSessionsSplit = TerminalMenu.splitTerminalValidation(for: soloSessions)
        #expect(soloSessionsSplit.enabled)
        #expect(soloSessionsSplit.state == .off)

        var soloTerminal = SpaceLayout()
        soloTerminal.activate(.terminal)
        #expect(TerminalMenu.showTerminalState(for: soloTerminal) == .on)
        let soloTerminalSplit = TerminalMenu.splitTerminalValidation(for: soloTerminal)
        #expect(!soloTerminalSplit.enabled)
        #expect(soloTerminalSplit.state == .off)

        var splitFocusedTerminal = SpaceLayout()
        splitFocusedTerminal.split(with: .terminal)
        #expect(TerminalMenu.showTerminalState(for: splitFocusedTerminal) == .on)
        let splitFocusedTerminalValidation = TerminalMenu.splitTerminalValidation(for: splitFocusedTerminal)
        #expect(splitFocusedTerminalValidation.enabled)
        #expect(splitFocusedTerminalValidation.state == .on)

        var splitFocusedSessions = splitFocusedTerminal
        splitFocusedSessions.activate(.sessions)
        #expect(TerminalMenu.showTerminalState(for: splitFocusedSessions) == .on)
        let splitFocusedSessionsValidation = TerminalMenu.splitTerminalValidation(for: splitFocusedSessions)
        #expect(splitFocusedSessionsValidation.enabled)
        #expect(splitFocusedSessionsValidation.state == .on)

        var splitTerminalOnLeft = SpaceLayout()
        splitTerminalOnLeft.split(with: .terminal, onLeft: true)
        #expect(TerminalMenu.showTerminalState(for: splitTerminalOnLeft) == .on)
        let splitTerminalOnLeftValidation = TerminalMenu.splitTerminalValidation(for: splitTerminalOnLeft)
        #expect(splitTerminalOnLeftValidation.enabled)
        #expect(splitTerminalOnLeftValidation.state == .on)

        var splitOtherSpaces = SpaceLayout()
        splitOtherSpaces.split(with: .board)
        #expect(TerminalMenu.showTerminalState(for: splitOtherSpaces) == .off)
        let splitOtherSpacesValidation = TerminalMenu.splitTerminalValidation(for: splitOtherSpaces)
        #expect(splitOtherSpacesValidation.enabled)
        #expect(splitOtherSpacesValidation.state == .off)

        var maximizedTerminal = splitFocusedTerminal
        maximizedTerminal.maximize()
        #expect(TerminalMenu.showTerminalState(for: maximizedTerminal) == .on)
        let maximizedTerminalValidation = TerminalMenu.splitTerminalValidation(for: maximizedTerminal)
        #expect(maximizedTerminalValidation.enabled)
        #expect(maximizedTerminalValidation.state == .off)

        var maximizedSessions = splitFocusedSessions
        maximizedSessions.maximize()
        #expect(TerminalMenu.showTerminalState(for: maximizedSessions) == .off)
        let maximizedSessionsValidation = TerminalMenu.splitTerminalValidation(for: maximizedSessions)
        #expect(maximizedSessionsValidation.enabled)
        #expect(maximizedSessionsValidation.state == .off)

        var maximizedLeftTerminal = splitTerminalOnLeft
        maximizedLeftTerminal.maximize()
        #expect(TerminalMenu.showTerminalState(for: maximizedLeftTerminal) == .on)
        let maximizedLeftTerminalValidation = TerminalMenu.splitTerminalValidation(for: maximizedLeftTerminal)
        #expect(maximizedLeftTerminalValidation.enabled)
        #expect(maximizedLeftTerminalValidation.state == .off)

        var maximizedLeftTerminalSessionsFocused = splitTerminalOnLeft
        maximizedLeftTerminalSessionsFocused.activate(.sessions)
        maximizedLeftTerminalSessionsFocused.maximize()
        #expect(TerminalMenu.showTerminalState(for: maximizedLeftTerminalSessionsFocused) == .off)
        let maximizedLeftSessionsValidation = TerminalMenu.splitTerminalValidation(for: maximizedLeftTerminalSessionsFocused)
        #expect(maximizedLeftSessionsValidation.enabled)
        #expect(maximizedLeftSessionsValidation.state == .off)
    }

    @Test @MainActor
    func terminalMenuValidateResetsStateWithoutWorkspace() throws {
        #expect(WorkspaceController.existing == nil)
        let viewMenu = NSMenu(title: "View")
        TerminalMenu.shared.installInViewMenu(viewMenu)

        let showItem = try #require(viewMenu.items.first {
            $0.action.map(NSStringFromSelector) == "showTerminal:"
        })
        let splitItem = try #require(viewMenu.items.first {
            $0.action.map(NSStringFromSelector) == "splitTerminal:"
        })

        showItem.state = .on
        splitItem.state = .on

        #expect(!TerminalMenu.shared.validateMenuItem(showItem))
        #expect(showItem.state == .off)
        #expect(!TerminalMenu.shared.validateMenuItem(splitItem))
        #expect(splitItem.state == .off)
    }

    @Test @MainActor
    func terminalMenuItemsOmittedWhenNotReplacingTerminalWindows() {
        let menu = Self.makeMainMenu()
        AppMenu.configureMainMenu(menu, replacesTerminalWindows: false)
        #expect(Self.item(withAction: "showTerminal:", in: menu) == nil)
        #expect(Self.item(withAction: "splitTerminal:", in: menu) == nil)
    }

    @Test @MainActor
    func editFindMenuItemsValidateAndDispatchOnNativeTranscript() throws {
        let pb = NSPasteboard(name: .find)
        let savedPasteboard = pb.string(forType: .string)
        defer {
            pb.clearContents()
            if let savedPasteboard { pb.setString(savedPasteboard, forType: .string) }
        }
        pb.clearContents()

        let menu = Self.makeMainMenu()
        AppMenu.configureMainMenu(menu, replacesTerminalWindows: true)
        let findItem = try #require(Self.item(withAction: "find:", in: menu))
        let findNextItem = try #require(Self.item(withAction: "findNext:", in: menu))
        let findPreviousItem = try #require(Self.item(withAction: "findPrevious:", in: menu))
        let findHideItem = try #require(Self.item(withAction: "findHide:", in: menu))
        let useSelectionItem = try #require(Self.item(withAction: "selectionForFind:", in: menu))
        let jumpSelectionItem = try #require(Self.item(withAction: "scrollToSelection:", in: menu))

        let scroll = TranscriptScrollView(
            typography: .shared,
            theme: .make(background: .black, foreground: .white))
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = scroll
        scroll.layoutSubtreeIfNeeded()
        let doc = scroll.transcriptDocumentView
        doc.setItems([
            TranscriptItem(id: "p0", payload: .prompt(label: "", text: "Find alpha here", isSide: false)),
            TranscriptItem(id: "m0", payload: .prose(markdown: "Another alpha match.", referenceDefinitions: "", copyMarkdown: nil)),
        ], pinToBottom: false)
        scroll.layoutSubtreeIfNeeded()

        // Both document view and scroll view validate Find actions consistently.
        #expect(doc.validateUserInterfaceItem(findItem))
        #expect(scroll.validateUserInterfaceItem(findItem))
        #expect(!doc.validateUserInterfaceItem(findHideItem))
        #expect(!scroll.validateUserInterfaceItem(findHideItem))
        #expect(!doc.validateUserInterfaceItem(useSelectionItem))
        #expect(!doc.validateUserInterfaceItem(jumpSelectionItem))

        // Select "alpha" -> Use Selection for Find and Jump to Selection become enabled.
        let p0Text = doc.plainTextForCopy(at: 0) as NSString
        let alphaRange = p0Text.range(of: "alpha")
        #expect(alphaRange.location != NSNotFound)
        doc.textSelection.select(TranscriptSelection(
            anchor: .init(itemIndex: 0, utf16Offset: alphaRange.location),
            focus: .init(itemIndex: 0, utf16Offset: NSMaxRange(alphaRange))))
        #expect(doc.validateUserInterfaceItem(useSelectionItem))
        #expect(doc.validateUserInterfaceItem(jumpSelectionItem))

        // Use Selection for Find loads "alpha" and enables Find Next / Previous.
        doc.selectionForFind(useSelectionItem)
        #expect(pb.string(forType: .string) == "alpha")
        #expect(doc.validateUserInterfaceItem(findNextItem))
        #expect(doc.validateUserInterfaceItem(findPreviousItem))

        // Find... opens the find bar and enables Hide Find Bar; Hide Find Bar closes it.
        scroll.find(findItem)
        scroll.layoutSubtreeIfNeeded()
        #expect(scroll.isFindBarVisible)
        #expect(doc.validateUserInterfaceItem(findHideItem))
        #expect(scroll.validateUserInterfaceItem(findHideItem))

        scroll.findHide(findHideItem)
        #expect(!scroll.isFindBarVisible)
        #expect(!scroll.validateUserInterfaceItem(findHideItem))
    }
}
