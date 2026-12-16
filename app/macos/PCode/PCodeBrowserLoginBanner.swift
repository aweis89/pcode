import AppKit
import SwiftUI

@available(macOS 15.4, *)
struct PCodeBrowserLoginBanner: View {
    @ObservedObject var boundary: PCodeBrowserAuthHandoff
    @ObservedObject private var browser = PCodeBitwardenBrowser.shared
    @ObservedObject private var access = PCodeModelAccess.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("Sign in · Browser automation paused", systemImage: "hand.raised.fill")
                .foregroundStyle(.orange).fontWeight(.medium)
            if access.mode != .off || !browser.allowed {
                Text("Turn off Model Access and close any debug socket to continue securely.")
            } else {
                Text("Agent requests \(boundary.origin.absoluteString). Open the site in your profile to review one page. Sign in only in the protected Bitwarden view.")
                if browser.profileID == nil {
                    Text("To sign in again, cancel this request, set up Bitwarden using the blue shield, then retry.")
                } else if let error = browser.error {
                    Text(error).foregroundStyle(.orange)
                }
            }
            HStack {
                Button("Cancel") { boundary.stop() }
                Spacer()
                if browser.busy { ProgressView().controlSize(.small) }
                if boundary.scoped {
                    Button("Review site") { browser.openReview(boundary, url: boundary.origin) }
                        .disabled(!browser.allowed || browser.busy || browser.embedded != nil)
                } else {
                    Button("Keep Separate") { browser.openLogin(boundary) }
                        .disabled(!browser.allowed || browser.busy || browser.session != nil)
                }
                Button("Sign in with Bitwarden", systemImage: "shield.lefthalf.filled") {
                    if !boundary.scoped {
                        let alert = NSAlert()
                        alert.messageText = "Use this profile with Bitwarden?"
                        alert.informativeText = "Use the profile’s cookies and sign-ins. Agent control stays on, but every page will require your approval from now on, even if you remove Bitwarden."
                        alert.addButton(withTitle: "Cancel")
                        alert.addButton(withTitle: "Use This Profile")
                        guard alert.runModal() == .alertSecondButtonReturn else { return }
                    }
                    browser.openLogin(boundary, share: true)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!browser.allowed || browser.busy || browser.session != nil || browser.profileID == nil)
            }
        }
        .font(.callout).controlSize(.small).padding(10).background(.orange.opacity(0.09))
    }
}

@available(macOS 15.4, *)
struct PCodeBrowserLoginReview: View {
    @ObservedObject var boundary: PCodeBrowserAuthHandoff
    @ObservedObject var tab: PCodeBrowserTab

    var body: some View {
        HStack {
            Label {
                Text(boundary.sharing ? (boundary.interactive ? "Agent resumed · Confirm each click" : "Agent resumed · Reviewed text only") : boundary.problem ?? "Finish sign-in, including verification, then review the page before resuming.")
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: boundary.sharing ? "doc.text" : "hand.raised.fill")
            }
            Spacer()
            if boundary.scoped && !boundary.interactive && tab.dataStore === boundary.source?.dataStore {
                Button("Close Bitwarden & Review…") {
                    Task {
                        guard let url = await boundary.reviewLoginPage(tab) else { return }
                        PCodeBitwardenBrowser.shared.openReview(boundary, url: url)
                    }
                }
                .disabled(boundary.checking || tab.isLoading || tab.isAgentBlocked)
                .help("Reopen this page without Bitwarden. Review the new page before granting access.")
            } else if boundary.sharing {
                Button("Stop sharing") { PCodeBitwardenBrowser.shared.end() }
            } else {
                Button("Review & Resume…") {
                    Task { await boundary.review(tab, confirm: confirm) }
                }
                .disabled(boundary.checking || tab.isLoading || tab.isAgentBlocked)
            }
        }
        .font(.callout).controlSize(.small).padding(10).background(.blue.opacity(0.08))
    }

    private func confirm(_ text: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Resume agent on this signed-in page?"
        alert.informativeText = boundary.interactive
            ? "Bitwarden is closed. Share the text and controls below from \(boundary.origin.absoluteString). The agent may scroll or ask you to confirm a click. No typing or screenshots."
            : "Only the text below from \(boundary.origin.host ?? "this site") will be sent. Check for private information. The agent cannot click, type, navigate or take screenshots here."
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 210))
        scroll.hasVerticalScroller = true
        let preview = NSTextView(frame: scroll.bounds)
        preview.isEditable = false
        preview.font = .systemFont(ofSize: 12)
        preview.textContainerInset = NSSize(width: 6, height: 6)
        preview.string = text
        preview.isVerticallyResizable = true
        preview.textContainer?.widthTracksTextView = true
        scroll.documentView = preview
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Stay paused")
        alert.addButton(withTitle: "Resume agent")
        return alert.runModal() == .alertSecondButtonReturn
    }
}
