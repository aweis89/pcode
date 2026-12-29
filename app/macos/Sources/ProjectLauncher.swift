import AppKit
import Combine
import GhosttyKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

/// Owns the local keyDown monitor for the project launcher and session search.
final class PickerKeyMonitor: ObservableObject {
    private var monitor: Any?
    var handler: ((NSEvent) -> NSEvent?)?
    /// Monitors now running, for the debug socket: AppKit runs none for a key it sends a
    /// window in the background.
    private(set) static var running = NSHashTable<PickerKeyMonitor>.weakObjects()

    func start() {
        stop()
        Self.running.add(self)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    func handle(_ event: NSEvent) -> NSEvent? {
        guard let handler else { return event }
        // A nil result means consumed. Never forward Return or Escape to the newly
        // focused composer after opening a result or dismissing Peek.
        return handler(event)
    }

    func stop() {
        Self.running.remove(self)
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    deinit { stop() }
}

/// Unified Project Command Center: rendered inline as the empty-state launcher
/// when no session is open, or as a floating ⌘⇧N overlay over an active session.
///
/// - Fuzzy-filters known projects, or lists filesystem subdirectories when typing `/` or `~/`.
/// - A name or path that doesn't exist yet offers to create it, with git set up (`ProjectSetup`).
/// - `Tab` completes filesystem paths (and drills into a selected project's subdirectories).
/// - `↩` starts a new session in the selected project.
/// - `⌘↩` pins/adds the selected project to the sidebar without starting a session.
/// - `⌘O` opens the selected project in the external editor (`ExternalEditor.openDirectory`).
/// - Browse… opens the macOS folder chooser (`NSOpenPanel`); folders can also be dropped onto the card.
struct ProjectLauncher: View {
    enum Mode {
        case inline
        case overlay
    }

    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @ObservedObject var workspace: Workspace
    let mode: Mode

    @StateObject private var keyMonitor = PickerKeyMonitor()
    @State private var query = ""
    @State private var cachedPathSuggestions: [String] = []
    @State private var selectedIndex = 0
    @State private var hoveredID: String?
    @State private var isDropTargeted = false
    @State private var statusBanner: String?
    @State private var statusIcon = "pin.fill"
    @State private var statusClearWork: DispatchWorkItem?
    @FocusState private var searchFocused: Bool
    /// After "New Project…": the field names a project instead of filtering them.
    @State private var isNaming = false
    @State private var isCreating = false
    /// Whether the launcher is still up when a project finishes being created.
    @State private var presence = Presence()

    private final class Presence {
        var isShowing = false
    }

    private var filteredCandidates: [DirectoryCandidate] {
        let matches = isNaming ? [] : matchingCandidates
        guard !query.isEmpty,
              let typed = ProjectSetup.candidate(
                  query: query, parent: newProjectParent, listed: matches, known: workspace.pickerCandidates)
        else { return matches }
        return matches + [typed]
    }

    private var newProjectParent: String {
        ProjectSetup.defaultParent(projects: workspace.pickerCandidates.map(\.path))
    }

    private var matchingCandidates: [DirectoryCandidate] {
        let base = workspace.pickerCandidates
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return base }

        if PathCompleter.isPathQuery(query) {
            let knownByPath = Dictionary(base.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
            let home = Paths.normalize(NSHomeDirectory())
            var result: [DirectoryCandidate] = []
            var seen: Set<String> = []

            for path in cachedPathSuggestions where seen.insert(path).inserted {
                if let known = knownByPath[path] {
                    result.append(known)
                } else {
                    let last = (path as NSString).lastPathComponent
                    result.append(DirectoryCandidate(
                        path: path,
                        name: path == home ? "~" : (last.isEmpty ? path : last),
                        abbreviatedPath: Paths.abbreviate(path),
                        openCount: 0,
                        recentCount: 0,
                        isCurrent: false,
                        isPinned: false,
                        isRawPath: true))
                }
            }
            return result
        }

        let terms = PickMatch.terms(trimmed)
        let folded = PickMatch.casefold(trimmed)
        return base.compactMap { candidate -> (DirectoryCandidate, Int)? in
            CommandPalette.projectScore(terms, query: folded, name: candidate.name,
                                             paths: [candidate.abbreviatedPath, candidate.path])
                .map { (candidate, $0) }
        }.sorted { $0.1 < $1.1 }.map(\.0)
    }

    private func refreshPathSuggestions(for newQuery: String) {
        if PathCompleter.isPathQuery(newQuery) {
            cachedPathSuggestions = PathCompleter.directorySuggestions(for: newQuery)
        } else if !cachedPathSuggestions.isEmpty {
            cachedPathSuggestions = []
        }
    }

    private var cardBackground: Color {
        Color(nsColor: NSColor(surfaceColors.background).blended(
            withFraction: 0.08, of: .white) ?? .windowBackgroundColor)
    }

    var body: some View {
        let items = filteredCandidates
        let activeIndex = items.isEmpty ? 0 : min(selectedIndex, items.count - 1)

        Group {
            switch mode {
            case .overlay:
                launcherCard(items: items, activeIndex: activeIndex)
                    .frame(width: 540)
                    .shadow(color: .black.opacity(0.35), radius: 20, y: 10)
                    .padding(.top, 72)

            case .inline:
                VStack(spacing: 18) {
                    VStack(spacing: 4) {
                        Text("Open a project")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("Press ↩ to start a session, type a name to create a project, or drop a folder here.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 24)

                    ProviderSetupNotice()
                        .frame(maxWidth: 520)

                    launcherCard(items: items, activeIndex: activeIndex)
                        .frame(maxWidth: 520)
                        .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
                }
                .padding(.horizontal, 32)
                .padding(.vertical, 36)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
        }
        .onChange(of: query) { newQuery in
            refreshPathSuggestions(for: newQuery)
            selectedIndex = 0
        }
        .onChange(of: items.count) { count in
            if count == 0 {
                selectedIndex = 0
            } else if selectedIndex >= count {
                selectedIndex = count - 1
            }
        }
        .onChange(of: workspace.launcherFocusTrigger) { _ in
            if mode == .inline {
                DispatchQueue.main.async { searchFocused = true }
            }
        }
        .onAppear {
            presence.isShowing = true
            refreshPathSuggestions(for: query)
            selectedIndex = 0
            DispatchQueue.main.async { searchFocused = true }
            keyMonitor.handler = handleKeyEvent
            keyMonitor.start()
        }
        .onDisappear {
            presence.isShowing = false
            statusClearWork?.cancel()
            statusClearWork = nil
            keyMonitor.stop()
            keyMonitor.handler = nil
        }
    }

    private func launcherCard(items: [DirectoryCandidate], activeIndex: Int) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: isNaming ? "folder.badge.plus" : "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField(isNaming ? "New project name" : "Filter projects, or type a name or path…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.body)
                    .focused($searchFocused)
                    .onSubmit {
                        let currentItems = filteredCandidates
                        let idx = currentItems.isEmpty ? 0 : min(selectedIndex, currentItems.count - 1)
                        if currentItems.indices.contains(idx) {
                            selectCandidate(currentItems[idx])
                        }
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                        searchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider()

            if items.isEmpty {
                VStack(spacing: 6) {
                    Text(isNaming ? "Name the project, then press ↩" : "No matching projects")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text(isNaming
                        ? "It's created in \(Paths.abbreviate(newProjectParent)) with git set up. Type a path to put it elsewhere."
                        : "Type a path like ~/p/app (Tab to complete) or click Browse….")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                OpenOnPressButton { selectCandidate(item) } label: {
                                    candidateRow(item, isSelected: index == activeIndex)
                                }
                                    .focusable(false)
                                    .id(item.id)
                                    .onHover { inside in
                                        hoveredID = inside ? item.id : (hoveredID == item.id ? nil : hoveredID)
                                    }
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: mode == .inline ? 340 : 280)
                    .onChange(of: activeIndex) { newIndex in
                        if items.indices.contains(newIndex) {
                            proxy.scrollTo(items[newIndex].id, anchor: .center)
                        }
                    }
                }
            }

            Divider()

            HStack(spacing: 10) {
                if let statusBanner {
                    HStack(spacing: 5) {
                        Image(systemName: statusIcon)
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                        Text(statusBanner)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                } else {
                    Text(workspace.pickerDraft == nil ? "↩ session" : "↩ move draft")
                    Text("⌘↩ pin")
                    Text("⌘O editor")
                    Text("⇥ complete")
                    if mode == .overlay {
                        Text("esc close")
                    }
                }
                Spacer(minLength: 8)
                Button(action: startNaming) {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                        Text("New Project…")
                    }
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .disabled(isCreating)
                Button {
                    browseFromPicker()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                        Text("Browse…")
                    }
                    .fixedSize()
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background {
                if mode == .overlay {
                    Button("") { workspace.dismissDirectoryPicker() }
                        .keyboardShortcut(.cancelAction)
                        .opacity(0)
                        .frame(width: 0, height: 0)
                }
            }
        }
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(
                    isDropTargeted ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.14),
                    lineWidth: isDropTargeted ? 2 : 1
                )
        )
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers)
        }
        .onTapGesture { searchFocused = true }
    }

    private func startNaming() {
        isNaming = true
        query = ""
        searchFocused = true
    }

    private func create(_ item: DirectoryCandidate, then open: @escaping () -> Void) {
        guard !isCreating else { return }
        isCreating = true
        showStatus("Creating \(item.name)…", icon: "folder.badge.plus", seconds: nil)
        ProjectSetup.run(item.path) { [workspace, presence] result in
            guard presence.isShowing else {
                // The user has moved on: list the project, but leave what they're looking at.
                switch result {
                case .success: workspace.addFolder(item.path)
                case .failure(let error): workspace.selectedPane?.composer.showToast(error.message, seconds: 8)
                }
                return
            }
            isCreating = false
            switch result {
            case .success:
                showStatus("Created \(item.name)", icon: "checkmark")
                isNaming = false
                query = ""
                open()
            case .failure(let error):
                showStatus(error.message, icon: "exclamationmark.triangle", seconds: 8)
                searchFocused = true
            }
        }
    }

    private func browseFromPicker() {
        workspace.browseForFolder(startSession: true) {
            searchFocused = true
        }
    }

    private func candidateRow(_ item: DirectoryCandidate, isSelected: Bool) -> some View {
        let showPinButton = (isSelected || hoveredID == item.id) && !item.isPinned && !item.isNew
        return HStack(spacing: 10) {
            Image(systemName: item.isRawPath ? "folder.badge.plus" : "folder.fill")
                .font(.system(size: 13))
                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(item.isNew ? "Create “\(item.name)”" : item.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    if item.isCurrent {
                        Text("current")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.primary.opacity(0.08))
                            .clipShape(Capsule())
                    } else if item.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .help("Pinned in sidebar")
                    }
                }
                Text(item.abbreviatedPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            if showPinButton {
                Button {
                    pinCandidate(item)
                } label: {
                    Image(systemName: "pin")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Add project to sidebar (⌘↩)")
            }

            if item.isRawPath {
                Text(item.isNew ? "New project" : "Open path")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                let parts = [
                    item.openCount > 0 ? "\(item.openCount) open" : nil,
                    item.recentCount > 0 ? "\(item.recentCount) saved" : nil,
                ].compactMap { $0 }
                if !parts.isEmpty {
                    Text(parts.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
        )
        .contentShape(Rectangle())
    }

    private func selectCandidate(_ item: DirectoryCandidate) {
        guard !isCreating else { return }
        guard !item.isNew else {
            return create(item) {
                guard workspace.addFolder(item.path) else { return }
                workspace.newSession(directory: item.path, fromPicker: true)
            }
        }
        guard addProject(item) else { return }
        workspace.newSession(directory: item.path, fromPicker: true)
    }

    private func addProject(_ item: DirectoryCandidate) -> Bool {
        guard workspace.addFolder(item.path) else {
            showStatus("Folder unavailable: \(item.abbreviatedPath)", icon: "exclamationmark.triangle")
            searchFocused = true
            return false
        }
        return true
    }

    private func openCandidateInEditor(_ item: DirectoryCandidate) {
        var isDir: ObjCBool = false
        let path = Paths.normalize(item.path)
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue,
              ExternalEditor.openDirectory(path: path)
        else {
            AlertSound.play()
            return
        }
        if mode == .overlay {
            workspace.dismissDirectoryPicker()
        } else {
            showStatus("Opened \(item.name) in editor")
        }
    }

    private func pinCandidate(_ item: DirectoryCandidate) {
        guard !item.isNew else { return create(item) { workspace.addFolder(item.path) } }
        if addProject(item) {
            showStatus("Pinned \(item.name) to sidebar")
        }
        searchFocused = true
    }

    private func showStatus(_ message: String, icon: String = "pin.fill", seconds: TimeInterval? = 2) {
        statusClearWork?.cancel()
        statusIcon = icon
        statusBanner = message
        guard let seconds else { return }
        let work = DispatchWorkItem {
            statusBanner = nil
            statusClearWork = nil
        }
        statusClearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func completePath() {
        let items = filteredCandidates
        let idx = items.isEmpty ? 0 : min(selectedIndex, items.count - 1)
        let selectedPath = items.indices.contains(idx) && !items[idx].isNew ? items[idx].path : nil
        guard let result = PathCompleter.complete(query: query, selectedPath: selectedPath) else {
            searchFocused = true
            return
        }
        query = result.completed
        refreshPathSuggestions(for: result.completed)
        searchFocused = true
        let cursorLocation = result.completed.utf16.count
        DispatchQueue.main.async {
            if let editor = workspace.window?.firstResponder as? NSTextView {
                let safeLocation = min(cursorLocation, (editor.string as NSString).length)
                editor.setSelectedRange(NSRange(location: safeLocation, length: 0))
            }
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let direct = item as? URL {
                    url = direct
                } else {
                    url = nil
                }
                guard let url else { return }
                let path = url.standardizedFileURL.path
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                    return
                }
                DispatchQueue.main.async {
                    workspace.addFolder(path)
                    workspace.newSession(directory: path, fromPicker: true)
                }
            }
            break
        }
        return accepted
    }

    private func handleKeyEvent(_ event: NSEvent) -> NSEvent? {
        // Let modal sheets (like NSOpenPanel), Peek, and other windows handle their own keys.
        guard event.window === workspace.window,
              event.window?.attachedSheet == nil,
              !workspace.peek.isShowing
        else { return event }
        // In inline mode, only intercept while the launcher search field has focus
        // (so keys typed into a session's terminal stay untouched).
        if mode == .inline && (workspace.showingDirectoryPicker || workspace.selectedPane != nil || !searchFocused) {
            return event
        }
        // Don't hijack keys during IME composition.
        if let client = event.window?.firstResponder as? NSTextInputClient, client.hasMarkedText() {
            return event
        }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let chars = event.charactersIgnoringModifiers?.lowercased()

        // Bare Escape (quick-add above the picker closes first, in the window's monitor)
        if flags.isEmpty && event.keyCode == 53 {
            if workspace.showingQuickAddTask {
                return event
            }
            if !query.isEmpty {
                query = ""
                searchFocused = true
                return nil
            }
            if isNaming {
                isNaming = false
                return nil
            }
            if mode == .overlay {
                workspace.dismissDirectoryPicker()
                return nil
            }
            return event
        }
        // ⌘O -> open the selected project in the external editor
        if flags == .command && chars == "o" {
            let items = filteredCandidates
            let idx = items.isEmpty ? 0 : min(selectedIndex, items.count - 1)
            if items.indices.contains(idx) {
                openCandidateInEditor(items[idx])
            } else {
                AlertSound.play()
            }
            return nil
        }
        // Bare Up arrow or Ctrl+P
        if (flags.isEmpty && event.keyCode == 126) || (flags == .control && chars == "p") {
            let items = filteredCandidates
            if !items.isEmpty {
                let idx = min(selectedIndex, items.count - 1)
                selectedIndex = (idx - 1 + items.count) % items.count
            }
            return nil
        }
        // Bare Down arrow or Ctrl+N
        if (flags.isEmpty && event.keyCode == 125) || (flags == .control && chars == "n") {
            let items = filteredCandidates
            if !items.isEmpty {
                let idx = min(selectedIndex, items.count - 1)
                selectedIndex = (idx + 1) % items.count
            }
            return nil
        }
        // ⌘Return / ⌘Keypad Enter -> pin/add project to sidebar without starting a session
        if flags == .command && (event.keyCode == 36 || event.keyCode == 76) {
            let items = filteredCandidates
            let idx = items.isEmpty ? 0 : min(selectedIndex, items.count - 1)
            if items.indices.contains(idx) {
                pinCandidate(items[idx])
            }
            return nil
        }
        // Bare Return / Keypad Enter -> start new session in selected project
        if flags.isEmpty && (event.keyCode == 36 || event.keyCode == 76) {
            let items = filteredCandidates
            let idx = items.isEmpty ? 0 : min(selectedIndex, items.count - 1)
            if items.indices.contains(idx) {
                selectCandidate(items[idx])
            }
            return nil
        }
        // Bare Tab -> filesystem path completion (or drill into selected project)
        if flags.isEmpty && event.keyCode == 48 {
            completePath()
            return nil
        }
        return event
    }
}
