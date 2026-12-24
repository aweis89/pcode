import SwiftUI

/// The Inspector's Live tab: the session's live browser and who is driving it.
struct LiveBrowserInspectorView: View {
    let browser: LiveBrowser?

    var body: some View {
        if let browser {
            LiveBrowserView(browser: browser)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "globe").font(.title2).foregroundStyle(.secondary)
                Text("No live browser").font(.callout)
                Text("Type /browser live to open one you and the agent share.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct LiveBrowserView: View {
    @ObservedObject var browser: LiveBrowser

    var body: some View {
        VStack(spacing: 0) {
            LiveBrowserToolbar(browser: browser)
            if !browser.reason.isEmpty { request }
            ZStack {
                LiveBrowserSurfaceView(surface: browser.surface)
                if browser.status == .closed {
                    Text("The live browser closed. The agent's next browser action opens a new one.")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.background)
                }
            }
            .overlay { border }
            .overlay(alignment: .bottomTrailing) { statsBadge }
        }
    }

    private var request: some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
            Text(browser.reason).font(.callout).lineLimit(3)
            Spacer(minLength: 4)
            Button("Hand Back") { browser.handBack() }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
        }
        .padding(8)
        .background(.orange.opacity(0.12))
    }

    private var border: some View {
        Rectangle()
            .strokeBorder(browser.held ? Color.orange : .accentColor, lineWidth: 2)
            .opacity(browser.held || (browser.agentActive && !browser.userDriving) ? 1 : 0)
            .animation(.easeOut(duration: 0.15), value: browser.agentActive)
            .allowsHitTesting(false)
    }

    @ViewBuilder private var statsBadge: some View {
        if browser.showsStats {
            Text(browser.stats)
                .font(.caption2.monospacedDigit())
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(.black.opacity(0.7), in: Capsule())
                .foregroundStyle(.white)
                .padding(8)
                .allowsHitTesting(false)
        }
    }
}

private struct LiveBrowserToolbar: View {
    @ObservedObject var browser: LiveBrowser
    @State private var address = ""
    @FocusState private var editing: Bool

    var body: some View {
        HStack(spacing: 6) {
            button("chevron.left", "Back") { browser.go(-1) }
            button("chevron.right", "Forward") { browser.go(1) }
            button("arrow.clockwise", "Reload") { browser.reload() }
            TextField("Address", text: $address)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .focused($editing)
                .onSubmit {
                    browser.navigate(to: address)
                    editing = false
                }
            if browser.listedPages.count > 1 { tabs }
            button("scope", browser.picking ? "Cancel pointing" : "Point at an element to describe it in the composer") {
                browser.togglePicking()
            }
            .foregroundStyle(browser.picking ? Color.accentColor : .primary)
            driver
            Menu {
                Toggle("Show Frame Rate and Input Delay", isOn: $browser.showsStats)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .disabled(browser.status == .closed)
        .onAppear { address = browser.shownPage?.url ?? "" }
        .onChange(of: browser.shownPage?.url) { _, url in if !editing { address = url ?? "" } }
    }

    private func button(_ image: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: image).frame(width: 18, height: 18) }
            .buttonStyle(.plain)
            .help(help)
            .accessibilityLabel(help)
    }

    private var tabs: some View {
        Menu {
            ForEach(browser.listedPages) { page in
                Button {
                    browser.show(page.id)
                } label: {
                    let name = page.title.isEmpty ? page.url : page.title
                    Text((page.id == browser.shownID ? "✓ " : "") + name + (page.id == browser.agentPageID ? " (agent)" : ""))
                }
            }
        } label: {
            Text("\(browser.listedPages.count) tabs").font(.caption)
        }
        .menuStyle(.borderlessButton).fixedSize()
    }

    @ViewBuilder private var driver: some View {
        if browser.held {
            if browser.reason.isEmpty {
                Button("Hand Back") { browser.handBack() }
                    .controlSize(.small)
                    .help("Let the agent use the browser again")
            }
        } else {
            Button("Take Over") { browser.takeOver() }
                .controlSize(.small)
                .help("Keep the agent off the browser until you hand it back. Clicking or typing takes over for a moment.")
        }
    }
}

/// Hosts the browser's one surface, which outlives the view so hiding it loses nothing.
private struct LiveBrowserSurfaceView: NSViewRepresentable {
    let surface: LiveBrowserSurface

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ host: NSView, context: Context) {
        guard surface.superview !== host else { return }
        host.subviews.forEach { $0.removeFromSuperview() }
        surface.frame = host.bounds
        surface.autoresizingMask = [.width, .height]
        host.addSubview(surface)
    }
}

/// The Live tab's button, shown only while the session has a live browser.
struct LiveBrowserTabButton<Content: View>: View {
    @ObservedObject var browser: LiveBrowser
    @ViewBuilder let content: (_ agentActive: Bool) -> Content

    var body: some View {
        if browser.status != .closed { content(browser.agentActive) }
    }
}
