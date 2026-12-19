import AppKit

/// The main menu is shared by all windows. Resolve the current presentation on each opening.
@MainActor
final class PCodeSpaceMenu: NSObject, NSMenuDelegate {
    static let shared = PCodeSpaceMenu()
    static let showEditor = Notification.Name("PCodeSpaceMenu.showEditor")

    private var workspace: PCodeWorkspace? {
        guard let workspace = PCodeWorkspaceController.existing?.workspace,
              let window = workspace.window, window.isKeyWindow, window.attachedSheet == nil,
              !workspace.showingDirectoryPicker, !workspace.showingQuickAddTask else { return nil }
        return workspace
    }

    func install(in windowMenu: NSMenu) {
        guard !windowMenu.items.contains(where: { $0.submenu?.delegate === self }) else { return }
        windowMenu.addItem(.separator())
        let item = windowMenu.addItem(withTitle: "Spaces", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: item.title)
        menu.delegate = self
        item.submenu = menu
        menuNeedsUpdate(menu)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let current = workspace
        populate(menu, spaces: current?.browserRegistry.spaces ?? [], activeID: current?.activeSpaceID)
    }

    func populate(_ menu: NSMenu, spaces: [PCodeSpace], activeID: UUID?) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        func command(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = self
            return item
        }
        command("New Space…", #selector(newSpace(_:))).isEnabled = activeID != nil
        command("Edit Space and Projects…", #selector(editSpace(_:))).isEnabled = activeID != nil
        let previous = command("Previous Space", #selector(previousSpace(_:)), key: "\t")
        previous.keyEquivalentModifierMask = [.control, .option]
        previous.isEnabled = spaces.count > 1
        guard !spaces.isEmpty else { return }

        menu.addItem(.separator())
        let open = NSMenu(title: "Open Space in New Window")
        for space in spaces {
            let select = command(space.name, #selector(switchSpace(_:)))
            select.state = space.id == activeID ? .on : .off
            select.representedObject = space.id
            let separate = open.addItem(withTitle: space.name, action: #selector(openSpace(_:)), keyEquivalent: "")
            separate.target = self
            separate.representedObject = space.id
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: open.title, action: nil, keyEquivalent: "").submenu = open
    }

    @objc private func newSpace(_ sender: NSMenuItem) {
        guard let workspace else { return }
        NotificationCenter.default.post(name: Self.showEditor, object: workspace, userInfo: ["draft": PCodeSpaceDraft()])
    }

    @objc private func editSpace(_ sender: NSMenuItem) {
        guard let workspace else { return }
        let draft = PCodeSpaceDraft(space: workspace.activeSpace)
        NotificationCenter.default.post(name: Self.showEditor, object: workspace, userInfo: ["draft": draft])
    }

    @objc private func previousSpace(_ sender: NSMenuItem) {
        workspace?.switchToPreviousSpace()
    }

    @objc private func switchSpace(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID else { return }
        workspace?.switchSpace(id)
    }

    @objc private func openSpace(_ item: NSMenuItem) {
        guard let id = item.representedObject as? UUID else { return }
        workspace?.openSpaceInNewWindow(id)
    }
}
