import AppKit
import Combine

/// Workspace Terminal commands, independent of the selected session's shell drawer.
final class TerminalMenu: NSObject, NSMenuItemValidation {
    static let shared = TerminalMenu()
    private var extensions: AnyCancellable?

    static func showTerminalState(for layout: SpaceLayout) -> NSControl.StateValue {
        layout.visible.contains(.terminal) ? .on : .off
    }

    static func splitTerminalValidation(for layout: SpaceLayout) -> (enabled: Bool, state: NSControl.StateValue) {
        let isSoloTerminal = layout.right == nil && layout.focused == .terminal
        let isSplitWithTerminal = layout.isSplit && layout.visible.contains(.terminal)
        return (enabled: !isSoloTerminal, state: isSplitWithTerminal ? .on : .off)
    }

    func installInViewMenu(_ menu: NSMenu) {
        guard !menu.items.contains(where: { $0.action == #selector(showTerminal(_:)) }) else { return }
        let commands: [(ShortcutAction, Selector)] = [
            (.showTerminal, #selector(showTerminal(_:))),
            (.splitTerminal, #selector(splitTerminal(_:))),
        ]
        for (offset, command) in commands.enumerated() {
            let (action, selector) = command
            let item = NSMenuItem(title: action.title, action: selector, keyEquivalent: "")
            ShortcutStore.shared.bind(item, to: action)
            item.target = self
            menu.insertItem(item, at: offset)
        }
        MainActor.assumeIsolated {
            let items = menu.items.filter { $0.target === self }
            extensions = ExtensionStore.shared.$added.sink { added in
                items.forEach { $0.isHidden = !added.contains(.terminal) }
            }
        }
    }

    @objc private func showTerminal(_ sender: Any?) {
        MainActor.assumeIsolated { WorkspaceController.existing?.workspace.performShortcut(.showTerminal) }
    }

    @objc private func splitTerminal(_ sender: Any?) {
        MainActor.assumeIsolated { WorkspaceController.existing?.workspace.performShortcut(.splitTerminal) }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        MainActor.assumeIsolated {
            guard let workspace = WorkspaceController.existing?.workspace else {
                item.state = .off
                return false
            }
            guard workspace.canPerform(.showTerminal) else { return false }
            if item.action == #selector(splitTerminal(_:)) {
                let validation = Self.splitTerminalValidation(for: workspace.spaceLayout)
                item.state = validation.state
                return validation.enabled
            }
            item.state = Self.showTerminalState(for: workspace.spaceLayout)
            return true
        }
    }
}

/// Rebrands and prunes Ghostty's nib-loaded and runtime AppKit menus for Pcode.
enum AppMenu {
    private static let appRemovedActions: Set<String> = [
        "setAsDefaultTerminal:",
    ]

    private static let fileWorkspaceRemovedActions: Set<String> = [
        "splitRight:",
        "splitLeft:",
        "splitDown:",
        "splitUp:",
        "closeTab:",
        "closeAllWindows:",
    ]

    private static let viewWorkspaceRemovedActions: Set<String> = [
        "toggleCommandPalette:",
        "changeTabTitle:",
        "changeTitle:",
        "toggleQuickTerminal:",
    ]

    private static let windowWorkspaceRemovedActions: Set<String> = [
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

    private static let windowWorkspaceRemovedSubmenus: Set<String> = [
        "Select Split",
        "Resize Split",
    ]

    private static let surfaceContextWorkspaceRemovedActions: Set<String> = [
        "splitRight:",
        "splitLeft:",
        "splitDown:",
        "splitUp:",
        "closeSurface:",
        "changeTabTitle:",
        "changeTitle:",
    ]

    static func configureMainMenu(
        _ menu: NSMenu,
        replacesTerminalWindows: Bool = WorkspaceMode.enabled
    ) {
        if let appItem = menu.items.first {
            appItem.title = "Pcode"
            if let appMenu = appItem.submenu {
                appMenu.title = "Pcode"
                renameItems(in: appMenu, map: [
                    "showAbout:": "About Pcode",
                    "hide:": "Hide Pcode",
                    "terminate:": "Quit Pcode",
                ])
                removeItems(in: appMenu, actions: appRemovedActions)
            }
        }

        if let helpMenu = submenu(named: "Help", in: menu) {
            renameItems(in: helpMenu, map: [
                "showHelp:": "Pcode Help",
            ])
        }

        if let editMenu = submenu(named: "Edit", in: menu) {
            installStandardTextItems(in: editMenu)
        }

        if replacesTerminalWindows {
            if let fileMenu = submenu(named: "File", in: menu) {
                // One "New Session" item, on New Window's ⌘N (⇧⌘N opens a project).
                // Both selectors start a session; New Tab's ⌘T is left unbound in the menu.
                renameItems(in: fileMenu, map: [
                    "newWindow:": "New Session",
                ])
                removeItems(in: fileMenu, actions: fileWorkspaceRemovedActions)
                SessionSearchMenu.shared.install(in: fileMenu)
                ForkMenu.shared.install(in: fileMenu)
                BoardMenu.shared.installInFileMenu(fileMenu)
                // After the installs above, which anchor on New Tab.
                removeItems(in: fileMenu, actions: ["newTab:"])
            }

            if let viewMenu = submenu(named: "View", in: menu) {
                removeItems(in: viewMenu, actions: viewWorkspaceRemovedActions)
                TerminalMenu.shared.installInViewMenu(viewMenu)
                BoardMenu.shared.installInViewMenu(viewMenu)
                ConductorMenu.shared.installInViewMenu(viewMenu)
                SidebarSortMenu.shared.install(in: viewMenu)
                CommandPaletteMenu.shared.installInViewMenu(viewMenu)
                QuickKeysMenu.shared.installInViewMenu(viewMenu)
            }

            if let windowMenu = submenu(named: "Window", in: menu) {
                renameItems(in: windowMenu, map: [
                    "toggleVisibility:": "Show/Hide All Windows",
                ])
                removeItems(
                    in: windowMenu,
                    actions: windowWorkspaceRemovedActions,
                    submenuTitles: windowWorkspaceRemovedSubmenus
                )
                MainActor.assumeIsolated { SpaceMenu.shared.install(in: windowMenu) }
                UnreadMenu.shared.install(in: windowMenu)
                RevealPlaygroundMenu.shared.install(in: windowMenu)
            }
        }

        rebrandRemainingGhosttyStrings(in: menu)
        collapseSeparatorsRecursively(in: menu)
    }

    static func configureDockMenu(
        _ menu: NSMenu,
        replacesTerminalWindows: Bool = WorkspaceMode.enabled
    ) {
        if replacesTerminalWindows {
            renameItems(in: menu, map: [
                "newTab:": "New Session",
            ])
        }
        rebrandRemainingGhosttyStrings(in: menu)
        collapseSeparatorsRecursively(in: menu)
    }

    static func configureSurfaceContextMenu(
        _ menu: NSMenu,
        replacesTerminalWindows: Bool = WorkspaceMode.enabled
    ) {
        if replacesTerminalWindows {
            removeItems(in: menu, actions: surfaceContextWorkspaceRemovedActions)
        }
        rebrandRemainingGhosttyStrings(in: menu)
        collapseSeparatorsRecursively(in: menu)
    }

    static func dumpMenu(_ menu: NSMenu) -> [[String: Any]] {
        menu.items.map { item in
            var entry: [String: Any] = [
                "title": item.title,
                "hidden": item.isHidden,
                "isSeparator": item.isSeparatorItem,
            ]
            if let action = item.action {
                entry["action"] = NSStringFromSelector(action)
            }
            if let submenu = item.submenu {
                entry["submenu"] = dumpMenu(submenu)
            }
            return entry
        }
    }

    // MARK: - Helpers

    /// Ghostty's Edit menu is terminal-shaped: no Cut, Paste and Match Style or Delete.
    /// AppKit text views (composer, sheets' fields, rename fields) and web pages only get
    /// those actions, and their shortcuts, from menu items, so add the standard macOS set.
    /// Nil-targeted items validate down the responder chain, so each is disabled where
    /// nothing handles it. Emoji & Symbols and Start Dictation are injected by AppKit.
    private static func installStandardTextItems(in editMenu: NSMenu) {
        let copy = #selector(NSText.copy(_:))
        let paste = #selector(NSText.paste(_:))
        let pasteAsPlainText = #selector(NSTextView.pasteAsPlainText(_:))
        let cut = #selector(NSText.cut(_:))
        let delete = #selector(NSText.delete(_:))
        insert("Cut", cut, key: "x", modifiers: .command, before: copy, in: editMenu)
        insert(
            "Paste and Match Style", pasteAsPlainText, key: "v",
            modifiers: [.command, .option, .shift], after: paste, in: editMenu
        )
        insert("Delete", delete, before: #selector(NSText.selectAll(_:)), in: editMenu)
    }

    /// Adds a nil-targeted item next to `anchor` (or at the end) unless one already
    /// sends `action`, so reconfiguring the menu stays idempotent.
    private static func insert(
        _ title: String,
        _ action: Selector,
        key: String = "",
        modifiers: NSEvent.ModifierFlags = .command,
        before anchor: Selector? = nil,
        after: Selector? = nil,
        in menu: NSMenu
    ) {
        guard menu.items.allSatisfy({ $0.action != action }) else { return }
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        var index = menu.numberOfItems
        if let anchor, let found = menu.items.firstIndex(where: { $0.action == anchor }) {
            index = found
        } else if let after, let found = menu.items.firstIndex(where: { $0.action == after }) {
            index = found + 1
        }
        menu.insertItem(item, at: index)
    }

    private static func submenu(named title: String, in menu: NSMenu) -> NSMenu? {
        for item in menu.items {
            if item.title == title || item.submenu?.title == title {
                return item.submenu
            }
        }
        return nil
    }

    private static func actionName(for item: NSMenuItem) -> String? {
        item.action.map(NSStringFromSelector)
    }

    private static func renameItems(in menu: NSMenu, map: [String: String]) {
        for item in menu.items {
            if let name = actionName(for: item), let replacement = map[name] {
                item.title = replacement
            }
            if let submenu = item.submenu {
                renameItems(in: submenu, map: map)
            }
        }
    }

    private static func removeItems(
        in menu: NSMenu,
        actions: Set<String>,
        submenuTitles: Set<String> = []
    ) {
        for item in menu.items {
            if let name = actionName(for: item), actions.contains(name) {
                menu.removeItem(item)
                continue
            }
            if let submenu = item.submenu {
                if submenuTitles.contains(item.title) || submenuTitles.contains(submenu.title) {
                    submenu.removeAllItems()
                    menu.removeItem(item)
                    continue
                }
                removeItems(in: submenu, actions: actions, submenuTitles: submenuTitles)
            }
        }
    }

    private static func rebrandRemainingGhosttyStrings(in menu: NSMenu) {
        menu.title = rebrandText(menu.title)
        for item in menu.items {
            item.title = rebrandText(item.title)
            if let submenu = item.submenu {
                rebrandRemainingGhosttyStrings(in: submenu)
            }
        }
    }

    private static func rebrandText(_ text: String) -> String {
        guard text.range(of: "ghostty", options: .caseInsensitive) != nil else {
            return text
        }
        return text.replacingOccurrences(of: "ghostty", with: "Pcode", options: .caseInsensitive)
    }

    private static func collapseSeparatorsRecursively(in menu: NSMenu) {
        collapseSeparators(in: menu)
        for item in menu.items {
            if let submenu = item.submenu {
                collapseSeparatorsRecursively(in: submenu)
            }
        }
    }

    private static func collapseSeparators(in menu: NSMenu) {
        var sawNonSeparator = false
        var lastWasSeparator = false

        for item in menu.items {
            if item.isHidden {
                continue
            }
            if item.isSeparatorItem {
                if !sawNonSeparator || lastWasSeparator {
                    menu.removeItem(item)
                } else {
                    lastWasSeparator = true
                }
            } else {
                sawNonSeparator = true
                lastWasSeparator = false
            }
        }

        while let last = menu.items.last(where: { !$0.isHidden }), last.isSeparatorItem {
            menu.removeItem(last)
        }
    }
}
