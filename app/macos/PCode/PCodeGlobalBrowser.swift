import Combine
import Foundation
import SwiftUI

/// A workspace-level browser that lives outside any single chat session.
///
/// Global browsers appear in their own "Browsers" section in the main sidebar, can be viewed
/// full-width or pinned into the right-hand split as you traverse sessions, and can optionally
/// be bound to a session so that session's agent drives this browser instead of its own.
@MainActor
final class PCodeGlobalBrowser: Identifiable, ObservableObject {
    let id: UUID
    let store: PCodeInspectorBrowserStore
    /// The session pane whose agent is currently bound to this browser (`nil` = human-only).
    @Published var boundPaneID: UUID?
    /// Weak back-reference so unbinding always clears the pane's routing even after it leaves `panes`.
    weak var boundPane: PCodeSessionPane?
    /// Optional user-chosen name; when nil or empty, derived from the active tab's title/host.
    @Published var customName: String?

    private var storeSub: AnyCancellable?

    init(
        id: UUID = UUID(),
        store: PCodeInspectorBrowserStore? = nil,
        customName: String? = nil
    ) {
        self.id = id
        let resolvedStore = store ?? PCodeInspectorBrowserStore(projectPath: nil)
        self.store = resolvedStore
        self.customName = customName
        self.storeSub = resolvedStore.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    deinit {
        let store = self.store
        Task { @MainActor in
            store.teardown()
        }
    }

    var displayTitle: String {
        if let customName = customName?.trimmingCharacters(in: .whitespacesAndNewlines), !customName.isEmpty {
            return customName
        }
        let title = store.pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty {
            return title
        }
        if let host = Self.host(from: store.currentURLString) {
            return host
        }
        return "Browser"
    }

    var displaySubtitle: String? {
        let host = Self.host(from: store.currentURLString)
        let title = store.pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []
        if let host, host != displayTitle, !title.isEmpty {
            parts.append(host)
        }
        if store.tabs.count > 1 {
            parts.append("\(store.tabs.count) tabs")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func host(from urlString: String) -> String? {
        guard let url = URL(string: urlString), let host = url.host, !host.isEmpty else {
            return nil
        }
        return host
    }
}

/// Bind/unbind and pin-to-split controls shown in the browser toolbar for global browsers.
struct PCodeGlobalBrowserControls: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var browser: PCodeGlobalBrowser
    /// True when rendered full-width (from selecting the browser in the sidebar), false when in the split.
    var isFullWidth: Bool

    private var isPinned: Bool {
        workspace.pinnedGlobalBrowserID == browser.id
    }

    private var boundPane: PCodeSessionPane? {
        guard let id = browser.boundPaneID else { return nil }
        return workspace.panes.first { $0.id == id }
    }

    private var activeSessionPane: PCodeSessionPane? {
        workspace.selectedPane
    }

    private func sessionLabel(for pane: PCodeSessionPane) -> String {
        let info = workspace.info(for: pane)
        return PCodeWorkspace.displayTitle(paneTitle: pane.title, savedLabel: pane.savedLabel(saved: info))
    }

    var body: some View {
        HStack(spacing: 4) {
            bindingMenu

            Button {
                if isPinned {
                    workspace.unpinGlobalBrowser()
                } else {
                    workspace.pinGlobalBrowser(browser, returnToSession: isFullWidth)
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 10.5, weight: .medium))
                    if isFullWidth {
                        Text(isPinned ? "Pinned in Split" : "Keep in Split")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                .foregroundStyle(isPinned ? Color.accentColor : Color.secondary)
                .padding(.horizontal, isFullWidth ? 7 : 5)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isPinned ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
                )
            }
            .buttonStyle(.plain)
            .help(isPinned ? "Unpin browser from split" : "Keep this browser open in the split across sessions")
        }
    }

    private var bindingMenu: some View {
        Menu {
            if let active = activeSessionPane, active.id != browser.boundPaneID {
                Button {
                    workspace.bindGlobalBrowser(browser, to: active)
                } label: {
                    Label("Bind to \(sessionLabel(for: active))", systemImage: "link")
                }
                Divider()
            }

            if boundPane != nil {
                Button {
                    workspace.unbindGlobalBrowser(browser)
                } label: {
                    Label("Unbind from session", systemImage: "link.badge.plus")
                }
                Divider()
            }

            let openPanes = workspace.panes
            if openPanes.isEmpty {
                Text("No open sessions")
            } else {
                Section("Bind Agent to Session") {
                    ForEach(openPanes) { pane in
                        Button {
                            workspace.bindGlobalBrowser(browser, to: pane)
                        } label: {
                            HStack {
                                Text(sessionLabel(for: pane))
                                if pane.id == browser.boundPaneID {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: boundPane != nil ? "link" : "globe")
                    .font(.system(size: 10.5, weight: .medium))
                if isFullWidth {
                    Text(boundPane.map { sessionLabel(for: $0) } ?? "Unbound")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 120, alignment: .leading)
                }
            }
            .foregroundStyle(boundPane != nil ? Color.accentColor : Color.secondary)
            .padding(.horizontal, isFullWidth ? 7 : 5)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(boundPane != nil ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
            )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(
            boundPane.map { "Bound to \(sessionLabel(for: $0))'s agent. Click to rebind or unbind." }
                ?? "Not bound to any session agent. Click to bind."
        )
    }
}

/// Full-width container for viewing a selected global browser from the sidebar.
struct PCodeGlobalBrowserFullView: View {
    @EnvironmentObject var ghostty: Ghostty.App
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var browser: PCodeGlobalBrowser

    private var colorScheme: ColorScheme {
        NSColor(ghostty.config.backgroundColor).isLightColor ? .light : .dark
    }

    var body: some View {
        PCodeInspectorBrowserView(store: browser.store) {
            PCodeGlobalBrowserControls(
                workspace: workspace,
                browser: browser,
                isFullWidth: true
            )
        }
        .background(ghostty.config.backgroundColor)
        .environment(\.colorScheme, colorScheme)
    }
}

/// Dedicated "Browsers" section shown at the top of the main sidebar whenever at least one
/// global browser is open.
struct PCodeBrowsersSectionView: View {
    @ObservedObject var workspace: PCodeWorkspace
    @State private var headerHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text("Browsers")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    workspace.newGlobalBrowser(selectFullWidth: true)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(headerHovering ? 1 : 0.6)
                .help("New global browser")
            }
            .padding(.horizontal, 6)
            .padding(.top, 4)
            .padding(.bottom, 2)
            .contentShape(Rectangle())
            .onHover { headerHovering = $0 }

            ForEach(workspace.globalBrowsers) { browser in
                PCodeGlobalBrowserRowView(workspace: workspace, browser: browser)
            }
        }
        .padding(.bottom, 6)
    }
}

/// One row in the sidebar's "Browsers" section.
private struct PCodeGlobalBrowserRowView: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var browser: PCodeGlobalBrowser
    @State private var hovering = false

    private var isSelected: Bool {
        workspace.selectedGlobalBrowserID == browser.id
    }

    private var isPinned: Bool {
        workspace.pinnedGlobalBrowserID == browser.id
    }

    private var isBound: Bool {
        browser.boundPaneID != nil
    }

    private var iconColor: Color {
        if browser.store.isWaitingForHuman || browser.store.isPausedByUser {
            return .orange
        }
        if browser.store.isAgentDriving || isPinned || isBound {
            return .accentColor
        }
        return .secondary
    }

    var body: some View {
        let subtitle = browser.displaySubtitle ?? ""
        HStack(spacing: 6) {
            Image(systemName: "globe")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(iconColor)
                .frame(width: 14, height: 14)

            VStack(alignment: .leading, spacing: 1) {
                Text(browser.displayTitle)
                    .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(Color.primary.opacity(isSelected ? 1 : 0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            HStack(spacing: 2) {
                if isBound {
                    Image(systemName: "link")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 14, height: 15)
                        .help("Bound to a session agent")
                }

                if isPinned || hovering {
                    Button {
                        if isPinned {
                            workspace.unpinGlobalBrowser()
                        } else {
                            workspace.pinGlobalBrowser(browser, returnToSession: isSelected)
                        }
                    } label: {
                        Image(systemName: isPinned ? "pin.fill" : "pin")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(isPinned ? Color.accentColor : Color.secondary)
                            .frame(width: 16, height: 15)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(isPinned ? "Unpin from split" : "Keep in split across sessions")
                }

                if hovering {
                    Button {
                        workspace.closeGlobalBrowser(browser)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 15)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Close browser")
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(
                    isSelected
                        ? Color.accentColor.opacity(0.22)
                        : (hovering ? Color.primary.opacity(0.06) : Color.clear)
                )
        )
        .contentShape(Rectangle())
        .onTapGesture {
            workspace.selectGlobalBrowser(browser)
        }
        .onHover { hovering = $0 }
        .contextMenu { rowContextMenu }
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    @ViewBuilder
    private var rowContextMenu: some View {
        Button {
            if isPinned {
                workspace.unpinGlobalBrowser()
            } else {
                workspace.pinGlobalBrowser(browser, returnToSession: isSelected)
            }
        } label: {
            Label(isPinned ? "Unpin from Split" : "Keep in Split", systemImage: isPinned ? "pin.slash" : "pin")
        }

        if let active = workspace.selectedPane, active.id != browser.boundPaneID {
            Button {
                workspace.bindGlobalBrowser(browser, to: active)
            } label: {
                Label("Bind to Current Session", systemImage: "link")
            }
        }

        if isBound {
            Button {
                workspace.unbindGlobalBrowser(browser)
            } label: {
                Label("Unbind from Session", systemImage: "link.badge.plus")
            }
        }

        Divider()

        Button(role: .destructive) {
            workspace.closeGlobalBrowser(browser)
        } label: {
            Label("Close Browser", systemImage: "xmark")
        }
    }
}

/// Compact clickable globe icon shown on a session sidebar row when a browser is attached
/// (either a bound global browser or the session's own open/active inspector browser).
struct PCodeSidebarBrowserIndicator: View {
    @ObservedObject var pane: PCodeSessionPane
    @ObservedObject var inspectorState: PCodeInspectorState
    @ObservedObject var browserStore: PCodeInspectorBrowserStore
    var boundGlobalBrowser: PCodeGlobalBrowser?
    var action: () -> Void

    init(
        pane: PCodeSessionPane,
        boundGlobalBrowser: PCodeGlobalBrowser?,
        action: @escaping () -> Void
    ) {
        self.pane = pane
        self.inspectorState = pane.inspectorState
        self.browserStore = pane.browserStore
        self.boundGlobalBrowser = boundGlobalBrowser
        self.action = action
    }

    var body: some View {
        if let bound = boundGlobalBrowser {
            PCodeSidebarBoundBrowserButton(browser: bound, action: action)
        } else if browserStore.isAgentDriving
            || browserStore.isWaitingForHuman
            || (inspectorState.isOpen && inspectorState.activeTab == .browser)
        {
            Button(action: action) {
                Image(systemName: "globe")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(
                        (browserStore.isWaitingForHuman || browserStore.isPausedByUser)
                            ? Color.orange
                            : (browserStore.isAgentDriving ? Color.accentColor : Color.secondary)
                    )
                    .frame(width: 16, height: 15)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open session browser")
        }
    }
}

private struct PCodeSidebarBoundBrowserButton: View {
    @ObservedObject var browser: PCodeGlobalBrowser
    var action: () -> Void

    private var tint: Color {
        if browser.store.isWaitingForHuman || browser.store.isPausedByUser {
            return .orange
        }
        return .accentColor
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: "globe")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 16, height: 15)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open attached browser (\(browser.displayTitle))")
    }
}

/// Title bar content shown when viewing a global browser full-width.
struct PCodeGlobalBrowserTitleContent: View {
    @ObservedObject var browser: PCodeGlobalBrowser
    var leadingClearance: CGFloat

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "globe")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            Text(browser.displayTitle)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.leading, leadingClearance)
        .padding(.trailing, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
}
