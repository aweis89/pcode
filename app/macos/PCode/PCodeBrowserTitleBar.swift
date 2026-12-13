import AppKit
import SwiftUI

/// Which optional controls the Browser's title bar shows inline at a given width. Anything
/// left out moves into the ⋯ menu, so the bar stays one line instead of wrapping.
enum PCodeBrowserTitleBarLayout {
    enum Item: CaseIterable, Hashable {
        // Listed by priority: earlier items keep their inline slot longest.
        case navigationExtras
        case tabControls
        case split
        case fill
        case assistantLabel
    }

    /// Back, Point, the ⋯ menu, the agent icon and spacing. Point needs a live overlay.
    static let fixedWidth: CGFloat = 124
    static let restingAddressWidth: CGFloat = 180
    /// Focus widens the address floor, folding more controls away to make room to edit.
    static let focusedAddressWidth: CGFloat = 380
    static let spacing: CGFloat = 6

    /// `widths` holds each available item's width; items missing from it are unavailable.
    static func inlineItems(width: CGFloat, widths: [Item: CGFloat], addressFocused: Bool) -> Set<Item> {
        var remaining = width - fixedWidth - (addressFocused ? focusedAddressWidth : restingAddressWidth)
        var shown: Set<Item> = []
        for item in Item.allCases {
            guard let itemWidth = widths[item] else { continue }
            let needed = itemWidth + spacing
            if needed <= remaining {
                shown.insert(item)
                remaining -= needed
            }
        }
        return shown
    }
}

/// The docked Browser's toolbar, drawn inside the main window's title bar: navigation, a
/// focus-expanding address field, and the controls that fit; the rest overflow into ⋯.
/// Empty stretches stay draggable, like any title bar.
struct PCodeBrowserTitleBarChrome: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var store: PCodeInspectorBrowserStore
    let leadingClearance: CGFloat
    let trailingClearance: CGFloat

    var body: some View {
        PCodeBrowserTitleBarTabChrome(
            workspace: workspace, store: store, tab: store.activeTab, settings: store.settings)
            .padding(.leading, leadingClearance)
            .padding(.trailing, trailingClearance)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PCodeBrowserTitleBarTabChrome: View {
    @ObservedObject var workspace: PCodeWorkspace
    @ObservedObject var store: PCodeInspectorBrowserStore
    @ObservedObject var tab: PCodeBrowserTab
    @ObservedObject var settings: PCodeBrowserSettingsStore
    @State private var width: CGFloat = 0
    @State private var addressFocused = false

    private var scope: PCodeBrowserScopeMode { PCodeBrowserScopeMode(workspace: workspace, pane: nil) }

    private var isConnectedOrBusy: Bool {
        workspace.panes.contains { $0.browserStore === store }
            || tab.isWaitingForHuman || tab.isPausedByUser || tab.isAgentDriving
    }

    private var inline: Set<PCodeBrowserTitleBarLayout.Item> {
        var widths: [PCodeBrowserTitleBarLayout.Item: CGFloat] = [
            .navigationExtras: 50,
            // Profile pill, connection pill (a link icon until connected) and New Tab.
            .tabControls: 96 + (isConnectedOrBusy ? 112 : 28) + 22 + 10,
            .split: 22,
            .assistantLabel: 64,
        ]
        if PCodeBrowserFill.showsInline(store) { widths[.fill] = 22 }
        return PCodeBrowserTitleBarLayout.inlineItems(width: width, widths: widths, addressFocused: addressFocused)
    }

    var body: some View {
        let inline = self.inline
        HStack(spacing: PCodeBrowserTitleBarLayout.spacing) {
            iconButton("chevron.left", help: "Back", action: tab.goBack)
                .disabled(!tab.canGoBack)
            if inline.contains(.navigationExtras) {
                iconButton("chevron.right", help: "Forward", action: tab.goForward)
                    .disabled(!tab.canGoForward)
                iconButton(
                    tab.isLoading ? "xmark" : "arrow.clockwise",
                    help: tab.isLoading ? "Stop loading" : "Reload",
                    action: tab.reloadOrStop)
            }

            Spacer(minLength: 0)
            addressField
            Spacer(minLength: 0)

            BrowserPointButton(workspace: workspace, tab: tab)
            if inline.contains(.tabControls) {
                PCodeBrowserTabControls(
                    workspace: workspace, store: store, tab: tab, settings: settings, pane: nil,
                    fullRow: false, agentEnabled: false, canToggleAgent: false, onSetAgentEnabled: nil)
            }
            if inline.contains(.fill) {
                PCodeBrowserFillButton(store: store)
            }
            if inline.contains(.split) {
                PCodeBrowserSplitMenu(registry: workspace.browserRegistry, excluding: tab.id) { id in
                    PCodeBrowserSplitRequest.post(workspace: workspace, tabID: id)
                }
            }
            PCodeBrowserAssistantToggle(workspace: workspace, compact: !inline.contains(.assistantLabel))
                .fixedSize()
            // Appears only once something has downloaded this run.
            PCodeBrowserDownloadsButton()
            overflowMenu(inline)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { next in
            guard next.isFinite, abs(next - width) >= 1 else { return }
            width = next
        }
        .animation(.easeOut(duration: 0.15), value: addressFocused)
        .background {
            // Folded into ⋯, New Tab keeps the ⌘T it has inline.
            if !inline.contains(.tabControls) {
                Button("") { workspace.newContextualBrowserTab(beside: nil) }
                    .keyboardShortcut("t", modifiers: .command)
                    .hidden()
                    .accessibilityHidden(true)
            }
        }
        .floatingCard(
            isPresented: Binding(
                get: { !store.credentialChoices.isEmpty },
                set: { if !$0 { store.dismissCredentialChoices() } }
            ),
            edge: .below,
            alignment: .trailing
        ) {
            PCodeBrowserCredentialPicker(store: store)
        }
    }

    private var addressField: some View {
        PCodeBrowserAddressField(
            tab: tab,
            askAgent: { tab, prompt in workspace.askBrowserAgent(tabIDs: [tab.id], prompt: prompt) },
            compactAtRest: true,
            onFocusChange: { addressFocused = $0 },
            commandLEnabled: { [weak workspace = workspace] in
                // Only while this bar is what the window shows; the Conductor and Peek keep ⌘L.
                guard let workspace else { return false }
                return workspace.isGlobalBrowserFullWidth && !workspace.showingBoard
                    && !workspace.peek.isShowing && !workspace.isConductorFocused
                    && !workspace.isConductorSplitOverlay
            }
        )
        // At rest the field is a centered pill; focused, it takes the bar's free space.
        .frame(minWidth: 80, maxWidth: addressFocused ? .infinity : 420)
        .layoutPriority(1)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(addressFocused ? 0.1 : 0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(Color.accentColor.opacity(addressFocused ? 0.6 : 0), lineWidth: 1)
        )
    }

    private func overflowMenu(_ inline: Set<PCodeBrowserTitleBarLayout.Item>) -> some View {
        Menu {
            if !inline.contains(.navigationExtras) {
                PCodeBrowserNavigationMenuItems(tab: tab)
                Divider()
            }
            if !inline.contains(.tabControls) {
                Button { workspace.newContextualBrowserTab(beside: nil) } label: {
                    Label("New Tab", systemImage: "plus")
                }
                Menu("Profile: \(store.profile(for: tab).name)") {
                    PCodeBrowserProfileActions(workspace: workspace, store: store, tab: tab)
                }
                Menu("Connection") {
                    if tab.isWaitingForHuman || tab.isPausedByUser {
                        Button("Resume Agent") { store.resumeAgent(tabID: tab.id) }
                            .disabled(tab.handoff?.kind == .approval)
                    } else if tab.isAgentDriving {
                        Button("Pause on This Tab") { store.takeControl(tabID: tab.id) }
                    }
                    PCodeBrowserConnectionActions(workspace: workspace, store: store, tab: tab)
                }
            }
            if !inline.contains(.split) {
                Menu("Split View") {
                    PCodeBrowserSplitTabChoices(registry: workspace.browserRegistry, excluding: [tab.id]) { id in
                        PCodeBrowserSplitRequest.post(workspace: workspace, tabID: id)
                    }
                }
            }
            if !inline.contains(.navigationExtras) || !inline.contains(.tabControls) || !inline.contains(.split) {
                Divider()
            }
            PCodeBrowserPageMenuItems(store: store, tab: tab, asksAgent: true, includeFill: !inline.contains(.fill))
            Divider()
            Menu("Workspace History") {
                Button("Back (⌘[)") { workspace.navigateBack() }.disabled(!workspace.canNavigateBack)
                Button("Forward (⌘])") { workspace.navigateForward() }.disabled(!workspace.canNavigateForward)
            }
            Button { workspace.popOutGlobalBrowser() } label: {
                Label("Pop Out into Separate Window", systemImage: "macwindow")
            }
            Button { workspace.dismissGlobalBrowser() } label: {
                Label("Close Browser", systemImage: "xmark")
            }
        } label: {
            PCodeBrowserOverflowLabel(tab: tab)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("More browser controls")
        .accessibilityLabel("More browser controls")
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}
