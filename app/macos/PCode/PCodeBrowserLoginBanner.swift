import AppKit
import SwiftUI

@available(macOS 15.4, *)
struct PCodeBrowserLoginBanner: View {
    @ObservedObject var boundary: PCodeBrowserAuthHandoff
    @ObservedObject private var browser = PCodeBitwardenBrowser.shared
    @ObservedObject private var access = PCodeModelAccess.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(reviewFirst ? "Approve page · Browser automation paused" : "Sign in · Browser automation paused",
                  systemImage: "hand.raised.fill")
                .foregroundStyle(.orange).fontWeight(.medium)
            if access.mode != .off || !browser.allowed {
                Text("Turn off Model Access and close any debug socket to continue securely.")
            } else {
                if reviewFirst {
                    Text("Agent requests \(boundary.origin.absoluteString). Review the page to share it with the agent."
                         + (browser.profileID == nil ? "" : " If the site has signed you out, sign in with Bitwarden first."))
                } else {
                    Text("Agent requests \(boundary.origin.absoluteString). Open the site in your profile to review one page. Sign in here with Bitwarden to keep this profile’s session.")
                }
                if browser.profileID == nil, !reviewFirst {
                    Text("To sign in again, cancel this request, set up Bitwarden using the Extensions menu, then retry.")
                } else if let error = browser.error {
                    Text(error).foregroundStyle(.orange)
                }
            }
            HStack {
                Button("Cancel") { boundary.stop() }
                Spacer()
                if browser.busy { ProgressView().controlSize(.small) }
                if boundary.scoped {
                    let review = Button(boundary.suggestedPage.map { "Review \($0.path)" } ?? "Review site") {
                        browser.openReview(boundary, url: boundary.suggestedPage ?? boundary.origin)
                    }
                        .lineLimit(1)
                        .disabled(!browser.allowed || browser.busy || browser.reviewBrowser != nil)
                    if reviewFirst {
                        signIn.buttonStyle(.bordered)
                        // No Return shortcut: this banner stays beside the terminal and prompt.
                        review.buttonStyle(.borderedProminent)
                    } else {
                        review
                        signIn.buttonStyle(.borderedProminent)
                    }
                } else {
                    Button("Keep Separate (no shared login)") { browser.openLogin(boundary) }
                        .disabled(!browser.allowed || browser.busy || browser.loginSession != nil)
                    signIn.buttonStyle(.borderedProminent)
                }
            }
        }
        .font(.callout).controlSize(.small).padding(10).background(.orange.opacity(0.09))
    }

    /// A precautionary pause in a shared profile: no login was seen, so the likely next
    /// step is approving a page the user is already signed in to.
    private var reviewFirst: Bool { boundary.scoped && !boundary.loginDetected }

    private var signIn: some View {
        Button("Sign in with Bitwarden", systemImage: "shield.lefthalf.filled") {
            browser.openLogin(boundary, share: true)
        }
        .disabled(!browser.allowed || browser.busy || browser.loginSession != nil || browser.profileID == nil)
    }
}

@available(macOS 15.4, *)
struct PCodeBrowserLoginReview: View {
    @ObservedObject var boundary: PCodeBrowserAuthHandoff
    @ObservedObject var tab: PCodeBrowserTab
    @State private var includeOffscreen = false

    var body: some View {
        HStack {
            Label {
                Text(boundary.sharing ? (boundary.interactive ? "Sharing fixed preview · Confirm each click or edit" : "Agent resumed · Reviewed text only") : boundary.problem ?? "Finish sign-in, including verification, then review the page before resuming.")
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
                if boundary.interactive {
                    Button("Review changes") { boundary.pauseReview() }
                }
                Button("Stop sharing") { if let store = boundary.destination { PCodeBitwardenBrowser.shared.finish(in: store) } }
            } else {
                if boundary.interactive {
                    Menu("Options") {
                        Toggle("Include rendered text below the viewport", isOn: $includeOffscreen)
                        if let destination = boundary.suggestedPage, destination != tab.committedURL {
                            Button("Open requested page: \(destination.absoluteString)") { tab.open(destination) }
                        }
                        Button("Sign in again…") { PCodeBitwardenBrowser.shared.retryLogin(boundary) }
                    }
                    .fixedSize()
                    .disabled(boundary.checking)
                }
                Button("Review & Resume…") {
                    Task { await boundary.review(tab, includeOffscreen: includeOffscreen, confirm: confirm) }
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
            ? "Bitwarden is closed. Share the text and controls below from \(boundary.origin.absoluteString). Scrolling won’t share new text. Each click or edit to a [text] field needs your confirmation. No screenshots or keyboard submission."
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
