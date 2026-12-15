#if DEBUG
import AppKit
import CryptoKit
import SwiftUI
import WebKit

/// Branch-only comparison harness. It does not launch a workspace, model or CLI.
@available(macOS 15.4, *)
@MainActor
enum PCodeBitwardenLab {
    private static var window: NSWindow?
    private static var screenObservation: NSObjectProtocol?

    static func show() {
        let testing = ProcessInfo.processInfo.environment["PCODE_BACKGROUND_LAUNCH"] != nil
        if let window {
            if !testing { window.makeKeyAndOrderFront(nil) }
            return
        }
        // Background automation is never allowed to fall back to a physical screen.
        var testScreen: NSScreen?
        if testing {
            guard case .success = PCodeVirtualDisplay.shared.acquire("vault-lab"),
                  let screen = PCodeVirtualDisplay.shared.waitForScreen() else { return }
            testScreen = screen
        }
        let settings = PCodeBrowserSettingsStore()
        settings.setLoginChoice(.manual)
        settings.setAllowAgent(false, forProfile: PCodeBrowserProfile.defaultID)
        settings.setExtensionsEnabled(true)
        let store = PCodeInspectorBrowserStore(supportsAgent: false, settings: settings)
        store.installedCredentialProviders = []
        let view = BitwardenLabView(store: store, fixture: store.activeTab)
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 730),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        panel.title = "Bitwarden Lab · Disposable accounts only"
        panel.contentView = NSHostingView(rootView: view)
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 740, height: 480)
        window = panel
        if let testScreen {
            let bounds = testScreen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: bounds.midX - panel.frame.width / 2, y: bounds.midY - panel.frame.height / 2))
            guard let displayID = PCodeVirtualDisplay.shared.displayID,
                  testScreen.frame.contains(panel.frame), panel.screen == testScreen else { return }
            screenObservation = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeScreenNotification, object: panel, queue: .main
            ) { [weak panel] _ in
                MainActor.assumeIsolated {
                    guard let panel, panel.isVisible else { return }
                    if panel.screen.flatMap(PCodeVirtualDisplay.displayID(of:)) != displayID {
                        panel.orderOut(nil)
                    }
                }
            }
            PCodeVirtualDisplay.shared.addRescuer("vault-lab") { [weak panel] _ in panel?.orderOut(nil) }
            panel.orderFront(nil)
        } else {
            panel.center()
            panel.makeKeyAndOrderFront(nil)
        }
    }
}

@available(macOS 15.4, *)
private struct BitwardenLabView: View {
    @ObservedObject var store: PCodeInspectorBrowserStore
    let fixture: PCodeBrowserTab
    @State private var installed = false
    @State private var busy = false
    @State private var error: String?
    @State private var otherTabID: UUID?

    private var host: PCodeBrowserExtensionHost? { store.settings.extensionHost as? PCodeBrowserExtensionHost }
    private let archive = "bit-dist-firefox-2026.11.1.zip"
    private let digest = "a3f23b7c8677f7d6a014407e913448e52ca10e638955918fa6395a48dd87566a"

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Disposable account only", systemImage: "exclamationmark.shield.fill").font(.headline)
                Text("Native Fill and agents off").foregroundStyle(.secondary)
                Spacer()
                Button("Reset test page") { loadTestPage() }
                Button("Unrelated site") { openUnrelatedSite() }
                Button(installed ? "Open Bitwarden" : "Install Bitwarden…") {
                    if installed { openPopup() } else { Task { await install() } }
                }
                .disabled(busy)
                .buttonStyle(.borderedProminent)
            }
            .padding(12)
            .background(Color.orange.opacity(0.12))
            if let error { Text(error).foregroundStyle(.red).padding(8) }
            if store.tabs.count > 1 {
                HStack {
                    ForEach(store.tabs) { tab in
                        Button(tab === fixture ? "Test page" : tab.webView.url?.host ?? "New tab") { store.selectTab(tab.id) }
                            .disabled(tab === store.activeTab)
                    }
                    Spacer()
                }.padding(8)
            }
            Divider()
            PCodeInspectorBrowserView(store: store)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            installed = host?.installedURLs(profileID: fixture.historyProfileID).isEmpty == false
            loadTestPage()
        }
    }

    private func loadTestPage() {
        store.selectTab(fixture.id)
        fixture.webView.loadHTMLString(Self.testForm, baseURL: URL(string: "https://login.example.test/"))
    }

    private func openUnrelatedSite() {
        let tab = otherTabID.flatMap { store.tab(withID: $0) } ?? store.newTab(profileID: fixture.historyProfileID)
        otherTabID = tab.id
        store.selectTab(tab.id)
        let html = Self.testForm.replacingOccurrences(of: "Test extension autofill", with: "Unrelated site: expect no match")
        tab.webView.loadHTMLString(html, baseURL: URL(string: "https://unrelated.test/"))
    }

    private func openPopup() {
        let tab = store.activeTab
        guard let context = tab.extensionActions.first else {
            error = "Bitwarden isn’t ready. Return to the test page and retry."
            return
        }
        error = nil
        tab.performExtensionAction(context)
    }

    private func install() async {
        guard !busy, let host else { return }
        busy = true
        defer { busy = false }
        error = nil
        do {
            // Never install a replacement by filename alone. Verify the exact bytes
            // handed to the regular archive installer and leave consent to the user.
            let source = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(archive)
            let data = try Data(contentsOf: source)
            guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else {
                self.error = "Archive verification failed. Nothing was installed."
                return
            }
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: scratch) }
            let zip = scratch.appendingPathComponent(archive)
            try data.write(to: zip)
            installed = try await host.install(from: zip, profileID: fixture.historyProfileID, window: fixture.webView.window) != nil
            // Content scripts must see document start, not just the pre-install page.
            if installed { loadTestPage() }
        } catch {
            self.error = "Could not install the verified Firefox package: \(error.localizedDescription)"
        }
    }

    private static let testForm = """
    <!doctype html><html lang="en"><head><meta charset="utf-8">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; form-action 'none'; base-uri 'none'">
    <style>
    :root {color-scheme:light dark} body {margin: 9vh auto; width: min(440px,90%); font: 16px/1.55 system-ui}
    input {box-sizing:border-box; width:100%; display:block; margin:6px 0 20px; padding:10px; font:inherit}
    code {font-size:14px} h1 {font-size:28px; margin-bottom:6px} p {margin:6px 0 24px}
    </style></head><body><h1>Test extension autofill</h1>
    <p>This local form cannot submit. Use a disposable Bitwarden account and a fake login saved for <code>https://login.example.test/</code>. Never enter your vault password here.</p>
    <form><label>Test username<input type="text" autocomplete="username" name="username"></label>
    <label>Test password<input type="password" autocomplete="current-password" name="password"></label></form>
    <p>Install Bitwarden above, then choose Open Bitwarden to sign in to the extension. Reset test page clears these fields and reloads the form.</p>
    </body></html>
    """
}
#endif
