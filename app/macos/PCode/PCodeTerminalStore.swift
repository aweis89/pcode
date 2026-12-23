import AppKit
import Combine
import Foundation

/// One live terminal tab in a Space's shared terminal pool.
/// Terminals belong to the Space rather than any individual session: switching or closing
/// sessions never hides or kills a terminal.
struct PCodeTerminalTab: Identifiable {
    let id: UUID
    let surface: Ghostty.SurfaceView
    /// Directory the shell started in, used before Ghostty reports `pwd`.
    let initialDirectory: String
    /// Optional project root metadata from the session that spawned it (for links / search).
    let projectPath: String?

    init(surface: Ghostty.SurfaceView, initialDirectory: String, projectPath: String? = nil) {
        self.id = surface.id
        self.surface = surface
        self.initialDirectory = initialDirectory
        self.projectPath = projectPath
    }

    var effectivePath: String {
        PCodeShellDrawerLayout.effectivePath(pwd: surface.pwd, fallback: initialDirectory)
    }

    var displayLabel: String {
        PCodeShellTab.label(title: surface.title, pwd: surface.pwd, fallback: initialDirectory)
    }

    static func label(title: String, pwd: String?, fallback: String) -> String {
        PCodeShellTab.label(title: title, pwd: pwd, fallback: fallback)
    }
}

/// Application-wide terminal store, bucketed by Space ID.
///
/// Each Space owns a shared list of terminal tabs and an active tab index. A Space's active
/// terminal can be shown in the Terminal surface (full-width or side split) or docked in the
/// bottom drawer under Sessions — always the same live Ghostty surface, never nested under a
/// single session.
final class PCodeTerminalStore: ObservableObject {
    private struct Bucket {
        var tabs: [PCodeTerminalTab] = []
        var activeIndex: Int = 0

        var activeTab: PCodeTerminalTab? {
            tabs.indices.contains(activeIndex) ? tabs[activeIndex] : nil
        }
    }

    private var buckets: [UUID: Bucket] = [:]
    private weak var ghostty: Ghostty.App?

    /// A different shell is on screen (or tabs changed), so occlusion must be synced.
    var shownTabChanged: () -> Void = {}
    /// A Space's last shell went away, and whether it had the keyboard.
    var lastTabClosed: (_ spaceID: UUID, _ hadFocus: Bool) -> Void = { _, _ in }

    init(ghostty: Ghostty.App? = nil) {
        self.ghostty = ghostty
    }

    func attach(ghostty: Ghostty.App) {
        if self.ghostty == nil {
            self.ghostty = ghostty
        }
    }

    // MARK: - Queries

    func tabs(in spaceID: UUID) -> [PCodeTerminalTab] {
        buckets[spaceID]?.tabs ?? []
    }

    func activeTab(in spaceID: UUID) -> PCodeTerminalTab? {
        buckets[spaceID]?.activeTab
    }

    func activeSurface(in spaceID: UUID) -> Ghostty.SurfaceView? {
        activeTab(in: spaceID)?.surface
    }

    var allTabs: [PCodeTerminalTab] {
        buckets.values.flatMap(\.tabs)
    }

    var allSurfaces: [Ghostty.SurfaceView] {
        allTabs.map(\.surface)
    }

    func spaceID(containing surface: Ghostty.SurfaceView) -> UUID? {
        buckets.first { _, bucket in bucket.tabs.contains { $0.surface === surface } }?.key
    }

    func tab(for surface: Ghostty.SurfaceView) -> PCodeTerminalTab? {
        for bucket in buckets.values {
            if let tab = bucket.tabs.first(where: { $0.surface === surface }) {
                return tab
            }
        }
        return nil
    }

    // MARK: - Pure helpers

    /// Index to activate after removing `removed`, given the prior `active` index and `remaining` count.
    /// Closing the active tab selects its right neighbour, else its left.
    static func activeIndex(afterRemoving removed: Int, active: Int, remaining: Int) -> Int {
        let next = removed < active || active >= remaining ? active - 1 : active
        return max(0, next)
    }

    /// Returns the normalized session directory when the user is viewing a session whose
    /// directory differs from the active terminal's current working directory, so the header
    /// can offer a one-click "New tab in <worktree>" chip.
    static func sessionDirectoryToOffer(
        shellPWD: String?,
        shellFallback: String,
        sessionDirectory: String?
    ) -> String? {
        guard let rawSession = sessionDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawSession.isEmpty else { return nil }
        let normalizedSession = PCodePaths.normalize(rawSession)
        let current = PCodeShellDrawerLayout.effectivePath(pwd: shellPWD, fallback: shellFallback)
        guard !normalizedSession.isEmpty, normalizedSession != current else { return nil }
        return normalizedSession
    }

    /// Resolves the directory and project path for a new tab. When `directory` is nil (the `+`
    /// button), inherits both from the active tab so a tab opened from project A keeps project A's
    /// identity even if the user selected a session in project B.
    static func resolvedTabContext(
        directory: String?,
        projectPath: String?,
        currentPath: String?,
        currentProject: String?,
        fallbackDirectory: String?,
        fallbackProject: String?
    ) -> (directory: String, projectPath: String?) {
        if let directory, !directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (PCodePaths.normalize(directory), projectPath)
        }
        if let currentPath, !currentPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (PCodePaths.normalize(currentPath), projectPath ?? currentProject)
        }
        if let fallbackDirectory, !fallbackDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (PCodePaths.normalize(fallbackDirectory), projectPath ?? fallbackProject)
        }
        return (PCodePaths.normalize(NSHomeDirectory()), projectPath ?? fallbackProject)
    }

    // MARK: - Mutations

    @discardableResult
    func ensureTab(
        in spaceID: UUID,
        directory: String,
        projectPath: String? = nil,
        profileID: UUID? = nil,
        fallbackProfileID: UUID? = nil
    ) -> PCodeTerminalTab? {
        if let existing = activeTab(in: spaceID) {
            return existing
        }
        return newTab(
            in: spaceID,
            directory: directory,
            projectPath: projectPath,
            profileID: profileID,
            fallbackProfileID: fallbackProfileID,
            focus: false
        )
    }

    /// Open a new shell tab in `spaceID` starting in `directory` (or the active tab's cwd when nil).
    @discardableResult
    func newTab(
        in spaceID: UUID,
        directory: String? = nil,
        projectPath: String? = nil,
        profileID: UUID? = nil,
        fallbackProfileID: UUID? = nil,
        fallbackDirectory: String? = nil,
        fallbackProject: String? = nil,
        focus: Bool = true
    ) -> PCodeTerminalTab? {
        let current = activeTab(in: spaceID)
        let resolved = Self.resolvedTabContext(
            directory: directory,
            projectPath: projectPath,
            currentPath: current?.effectivePath,
            currentProject: current?.projectPath,
            fallbackDirectory: fallbackDirectory,
            fallbackProject: fallbackProject
        )
        guard let surface = makeShell(
            directory: resolved.directory,
            projectPath: resolved.projectPath,
            profileID: profileID,
            fallbackProfileID: fallbackProfileID
        ) else {
            return nil
        }
        let tab = PCodeTerminalTab(surface: surface, initialDirectory: resolved.directory, projectPath: resolved.projectPath)
        objectWillChange.send()
        var bucket = buckets[spaceID] ?? Bucket()
        bucket.tabs.append(tab)
        bucket.activeIndex = bucket.tabs.count - 1
        buckets[spaceID] = bucket
        shownTabChanged()
        if focus {
            DispatchQueue.main.async { Ghostty.moveFocus(to: surface) }
        }
        return tab
    }

    func selectTab(_ tabID: UUID, in spaceID: UUID, focus: Bool = true) {
        guard var bucket = buckets[spaceID],
              let index = bucket.tabs.firstIndex(where: { $0.id == tabID }) else { return }
        objectWillChange.send()
        bucket.activeIndex = index
        buckets[spaceID] = bucket
        shownTabChanged()
        if focus, let surface = bucket.activeTab?.surface {
            DispatchQueue.main.async { Ghostty.moveFocus(to: surface) }
        }
    }

    func selectTab(_ surface: Ghostty.SurfaceView, in spaceID: UUID, focus: Bool = true) {
        selectTab(surface.id, in: spaceID, focus: focus)
    }

    func stepTab(_ offset: Int, in spaceID: UUID, focus: Bool = true) {
        guard let bucket = buckets[spaceID], bucket.tabs.count > 1 else { return }
        let nextIndex = (bucket.activeIndex + offset + bucket.tabs.count) % bucket.tabs.count
        selectTab(bucket.tabs[nextIndex].id, in: spaceID, focus: focus)
    }

    /// Move every open terminal tab from a deleted Space into its heir Space.
    func moveAllTabs(from sourceSpaceID: UUID, to destinationSpaceID: UUID) {
        guard sourceSpaceID != destinationSpaceID,
              let moved = buckets.removeValue(forKey: sourceSpaceID),
              !moved.tabs.isEmpty else { return }
        objectWillChange.send()
        var destination = buckets[destinationSpaceID] ?? Bucket()
        let wasEmpty = destination.tabs.isEmpty
        destination.tabs.append(contentsOf: moved.tabs)
        if wasEmpty {
            destination.activeIndex = min(moved.activeIndex, max(0, destination.tabs.count - 1))
        }
        buckets[destinationSpaceID] = destination
        shownTabChanged()
    }

    /// Close one shell tab, asking first if a process is still running in it.
    func closeTab(_ surface: Ghostty.SurfaceView) {
        guard let ghostty, let raw = surface.surface else { return }
        ghostty.requestClose(surface: raw)
    }

    /// Ghostty asked to close `view`: confirm if a process is still running in it.
    func surfaceClosed(_ view: Ghostty.SurfaceView, processAlive: Bool) {
        guard let spaceID = spaceID(containing: view) else { return }
        if processAlive, let window = view.window ?? activeSurface(in: spaceID)?.window ?? NSApp.keyWindow {
            let alert = NSAlert()
            alert.messageText = "Close this terminal tab?"
            alert.informativeText = "A process is still running in it."
            alert.addButton(withTitle: "Close")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard response == .alertFirstButtonReturn, let self,
                      self.spaceID(containing: view) != nil else { return }
                self.removeTab(view)
            }
            return
        }
        removeTab(view)
    }

    private func removeTab(_ view: Ghostty.SurfaceView) {
        guard let spaceID = spaceID(containing: view),
              var bucket = buckets[spaceID],
              let index = bucket.tabs.firstIndex(where: { $0.surface === view }) else { return }
        let responder = view.window?.firstResponder as? NSView
        let hadFocus = responder === view || responder?.isDescendant(of: view) == true
        objectWillChange.send()
        bucket.tabs.remove(at: index)
        bucket.activeIndex = Self.activeIndex(
            afterRemoving: index,
            active: bucket.activeIndex,
            remaining: bucket.tabs.count
        )
        if bucket.tabs.isEmpty {
            buckets.removeValue(forKey: spaceID)
        } else {
            buckets[spaceID] = bucket
        }
        view.freeSurface()
        if let next = bucket.activeTab?.surface {
            shownTabChanged()
            if hadFocus { DispatchQueue.main.async { Ghostty.moveFocus(to: next) } }
            return
        }
        shownTabChanged()
        lastTabClosed(spaceID, hadFocus)
    }

    func retireAll() {
        let all = allSurfaces
        guard !all.isEmpty else { return }
        objectWillChange.send()
        buckets.removeAll()
        for surface in all {
            PCode.retire(surface)
        }
    }

    // MARK: - Surface construction

    private func makeShell(
        directory: String,
        projectPath: String?,
        profileID: UUID?,
        fallbackProfileID: UUID?
    ) -> Ghostty.SurfaceView? {
        guard let ghostty, let app = ghostty.app else { return nil }
        var config = Ghostty.SurfaceConfiguration()
        config.workingDirectory = directory
        let profile: PCodeBrowserProfile = MainActor.assumeIsolated {
            if let profileID, let explicit = PCodeBrowserSettingsStore.shared.profile(id: profileID) {
                return explicit
            }
            if let projectPath, !projectPath.isEmpty {
                return PCodeBrowserSettingsStore.shared.defaultProfile(forProject: projectPath)
            }
            if let fallbackProfileID, let fallback = PCodeBrowserSettingsStore.shared.profile(id: fallbackProfileID) {
                return fallback
            }
            return PCodeBrowserSettingsStore.shared.defaultProfile(forProject: nil)
        }
        let enableShims = MainActor.assumeIsolated {
            PCodeBrowserSettingsStore.shared.isTerminalOpenRoutingEnabled
        }
        var existingForShell = ProcessInfo.processInfo.environment
        let profileBrowser = PCodeProfileStore.shellVisibleBrowser(forProfileID: profile.id)
        if let profileBrowser,
           (existingForShell["BROWSER"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            existingForShell["BROWSER"] = profileBrowser
            config.environmentVariables["BROWSER"] = profileBrowser
        }
        let openURLEnv = PCodeOpenURLServer.terminalEnvironment(
            projectPath: projectPath,
            profileID: profile.id,
            profileName: profile.name,
            paneID: nil,
            hostID: nil,
            socketPath: PCodeOpenURLServer.shared.socketPath,
            enableShims: enableShims,
            pcodeBinaryPath: PCodeWorkspaceMode.cachedCommandPath,
            existingEnv: existingForShell,
            prependPath: false
        )
        for (key, value) in openURLEnv {
            config.environmentVariables[key] = value
        }
        let shell = Ghostty.SurfaceView(app, baseConfig: config)
        PCode.applyColorScheme(to: shell)
        applyCurrentFontSize(to: shell)
        return shell
    }

    /// Apply the current `PCodeTypography.shared` delta (relative to `defaultSize`) to a newly created surface.
    private func applyCurrentFontSize(to view: Ghostty.SurfaceView) {
        guard let ghostty, let surface = view.surface else { return }
        let delta = Int((PCodeTypography.shared.size - PCodeTypography.defaultSize).rounded())
        if delta > 0 {
            ghostty.changeFontSize(surface: surface, .increase(delta))
        } else if delta < 0 {
            ghostty.changeFontSize(surface: surface, .decrease(-delta))
        }
    }
}

extension PCodeWorkspace {
    var terminalTabs: [PCodeTerminalTab] {
        terminals.tabs(in: activeSpaceID)
    }

    var activeTerminalTab: PCodeTerminalTab? {
        terminals.activeTab(in: activeSpaceID)
    }

    var activeTerminalSurface: Ghostty.SurfaceView? {
        activeTerminalTab?.surface
    }

    /// True when the shared terminal is mounted and visible in the bottom drawer under Sessions.
    var isTerminalDrawerMounted: Bool {
        shellDrawerVisible
            && spaceLayout.visible.contains(.sessions)
            && !spaceLayout.visible.contains(.terminal)
            && activeTerminalSurface != nil
    }

    var terminalDefaultDirectory: String {
        if let dir = selectedPane?.directory, !dir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return PCodePaths.normalize(dir)
        }
        return PCodePaths.normalize(NSHomeDirectory())
    }

    var terminalDefaultProjectPath: String? {
        selectedPane.map { projectPath(for: $0) }
    }

    var terminalSpaceFallbackProfileID: UUID? {
        MainActor.assumeIsolated { activeSpace.profileID }
    }

    /// The presentation currently showing the Space that owns `surface`, if any.
    func presentation(forTerminal surface: Ghostty.SurfaceView) -> PCodeWorkspace? {
        guard let spaceID = terminals.spaceID(containing: surface) else { return nil }
        return presentations.first { $0.activeSpaceID == spaceID } ?? self
    }

    @discardableResult
    func ensureTerminal() -> PCodeTerminalTab? {
        terminals.ensureTab(
            in: activeSpaceID,
            directory: terminalDefaultDirectory,
            projectPath: terminalDefaultProjectPath,
            fallbackProfileID: terminalSpaceFallbackProfileID
        )
    }

    /// Called after a Space's selected session has been restored so saved drawers and Terminal
    /// surfaces start in that session's directory instead of falling back to `~`.
    func ensureRestoredTerminalIfNeeded() {
        guard shellDrawerVisible || spaceLayout.visible.contains(.terminal) else { return }
        ensureTerminal()
    }

    @discardableResult
    func newTerminalTab(
        directory: String? = nil,
        projectPath: String? = nil,
        reveal: Bool = false
    ) -> PCodeTerminalTab? {
        let resolvedProject = projectPath ?? (directory == nil ? nil : terminalDefaultProjectPath)
        let tab = terminals.newTab(
            in: activeSpaceID,
            directory: directory,
            projectPath: resolvedProject,
            fallbackProfileID: terminalSpaceFallbackProfileID,
            fallbackDirectory: terminalDefaultDirectory,
            fallbackProject: terminalDefaultProjectPath,
            focus: true
        )
        if reveal {
            if spaceLayout.visible.contains(.terminal) {
                spaceLayout.activate(.terminal)
            } else if !isTerminalDrawerMounted {
                if spaceLayout.visible.contains(.sessions) {
                    shellDrawerVisible = true
                } else {
                    spaceLayout.activate(.terminal)
                }
            }
            syncOcclusion()
        }
        return tab
    }

    func selectTerminalTab(_ id: UUID, reveal: Bool = false) {
        terminals.selectTab(id, in: activeSpaceID, focus: true)
        if spaceLayout.visible.contains(.terminal) {
            spaceLayout.activate(.terminal)
        } else if reveal, !isTerminalDrawerMounted {
            spaceLayout.activate(.terminal)
        }
        syncOcclusion()
    }

    func toggleShell() {
        if spaceLayout.visible.contains(.terminal) {
            dockTerminal()
            return
        }
        guard !browser.isFullWidth else { return }
        spaceLayout.activate(.sessions)
        ensureTerminal()
        guard let shell = activeTerminalSurface else { return }
        shellDrawerVisible.toggle()
        syncOcclusion()
        if shellDrawerVisible {
            DispatchQueue.main.async { Ghostty.moveFocus(to: shell) }
        } else {
            DispatchQueue.main.async { [weak self] in self?.selectedPane?.focusInput() }
        }
    }

    func dockTerminal() {
        spaceLayout.dockTerminal()
        ensureTerminal()
        shellDrawerVisible = true
        syncOcclusion()
        if let shell = activeTerminalSurface {
            DispatchQueue.main.async { Ghostty.moveFocus(to: shell) }
        }
    }

    func hideShell() {
        shellDrawerVisible = false
        syncOcclusion()
        DispatchQueue.main.async { [weak self] in self?.selectedPane?.focusInput() }
    }

    func undockTerminal() {
        shellDrawerVisible = false
        ensureTerminal()
        spaceLayout.undockTerminal()
        syncOcclusion()
        if let shell = activeTerminalSurface {
            DispatchQueue.main.async { Ghostty.moveFocus(to: shell) }
        }
    }

    private func finishClosingTerminalSpace() {
        syncOcclusion()
        if spaceLayout.focused == .sessions {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.spaceLayout.focused == .sessions, !self.isConductorSplitOverlay else { return }
                self.selectedPane?.focusInput()
            }
        }
    }

    func closeTerminalSpace() {
        guard spaceLayout.left == .terminal || spaceLayout.right == .terminal else { return }
        spaceLayout.remove(.terminal)
        finishClosingTerminalSpace()
    }

    @MainActor func toggleTerminalSpace() {
        if spaceLayout.visible.contains(.terminal) {
            closeTerminalSpace()
        } else {
            activateSurface(.terminal)
        }
    }

    @MainActor func toggleTerminalSplit() {
        var next = spaceLayout
        next.toggleSplit(with: .terminal)
        guard next != spaceLayout else { return }
        let removedTerminal = !next.visible.contains(.terminal)
        if !removedTerminal && !spaceLayout.visible.contains(.terminal) {
            activateSurface(.terminal)
        }
        spaceLayout = next
        if removedTerminal {
            finishClosingTerminalSpace()
        }
    }

    func lastShellTabClosed(in spaceID: UUID, hadFocus: Bool) {
        for workspace in presentations where workspace.activeSpaceID == spaceID {
            if workspace.spaceLayout.visible.contains(.terminal) {
                workspace.spaceLayout.remove(.terminal)
            }
            workspace.shellDrawerVisible = false
            if hadFocus && workspace.spaceLayout.focused == .sessions {
                workspace.selectedPane?.focusInput()
            }
        }
    }
}
