import SwiftUI

/// ⌘F in the page: Chrome's own `window.find`, which selects a match and scrolls to it.
/// It looks through the page itself, not frames from other sites.
struct LiveBrowserFindBar: View {
    @ObservedObject var browser: LiveBrowser
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find on this page", text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
                .onSubmit { browser.find(text) }
                .onExitCommand(perform: close)
            if browser.findMissed, !text.isEmpty { Text("Not found").foregroundStyle(.secondary) }
            LiveStageButton(image: "chevron.up", help: "Previous match (⇧⌘G)") { browser.find(text, backwards: true) }
            LiveStageButton(image: "chevron.down", help: "Next match (⌘G)") { browser.find(text) }
            LiveStageButton(image: "xmark", help: "Close", action: close)
        }
        .font(.callout)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .onAppear { focused = true }
        .onChange(of: browser.findFocusToken) { focused = true }
        .onChange(of: focused) { _, now in browser.editingFind = now }
        .onChange(of: text) { browser.find(text, fromHere: true) }
        .onDisappear { browser.editingFind = false }
    }

    private func close() {
        browser.finding = false
        browser.focusPage()
    }
}

enum LiveBrowserFind {
    /// Goes round at the end. `fromHere` keeps the match while its text is still being typed.
    static func script(_ text: String, backwards: Bool, fromHere: Bool) -> String {
        """
        (() => { if (\(fromHere)) { const s = getSelection(); if (s.rangeCount) s.collapseToStart(); }
          return window.find(\(LiveBrowserClipboard.literal(text)), false, \(backwards), true); })()
        """
    }
}
