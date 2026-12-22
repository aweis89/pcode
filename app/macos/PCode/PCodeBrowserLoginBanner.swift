import SwiftUI

@available(macOS 15.4, *)
struct PCodeBrowserLoginBanner: View {
    @ObservedObject var boundary: PCodeBrowserAuthHandoff
    @ObservedObject private var browser = PCodeBitwardenBrowser.shared
    @ObservedObject private var access = PCodeModelAccess.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(reviewFirst ? "The agent wants to see a page" : "The agent needs you to sign in",
                  systemImage: "hand.raised.fill")
                .foregroundStyle(.orange).fontWeight(.medium)
            if access.mode != .off || !browser.allowed {
                Text("Turn off Model Access and close any debug socket to continue securely.")
            } else {
                Text(detail).fixedSize(horizontal: false, vertical: true)
                if browser.profileID == nil, !reviewFirst {
                    Text("To sign in again, cancel this request, set up Bitwarden using the Extensions menu, then retry.")
                } else if let error = browser.error {
                    Text(error).foregroundStyle(.orange)
                }
            }
            HStack {
                Button("Don’t Allow") { boundary.stop(declined: true) }
                Spacer()
                if browser.busy { ProgressView().controlSize(.small) }
                if boundary.scoped {
                    // No Return shortcut: this banner stays beside the terminal and prompt.
                    if !reviewFirst {
                        // Opens a view that can't sign in, so it's only for someone who already is.
                        Button("I’m already signed in") {
                            browser.openReview(boundary, url: boundary.suggestedPage ?? boundary.origin)
                        }
                        .disabled(!canOpen)
                        signIn.buttonStyle(.borderedProminent)
                    } else if let page = boundary.suggestedPage {
                        Menu("Options") {
                            Button("See the text first") { browser.openReview(boundary, url: page) }
                                .disabled(!canOpen)
                            signIn
                        }
                        .fixedSize()
                        Button("Allow") { browser.openReview(boundary, url: page, allowing: true) }
                            .buttonStyle(.borderedProminent).disabled(!canOpen)
                    } else {
                        Menu("Options") { signIn }.fixedSize()
                        Button("Open \(boundary.origin.host ?? "site") home page") {
                            browser.openReview(boundary, url: boundary.origin)
                        }
                        .buttonStyle(.borderedProminent).disabled(!canOpen)
                        .lineLimit(1).truncationMode(.middle)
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

    private var detail: String {
        guard boundary.scoped else {
            return "It asked for \(boundary.origin.absoluteString). Sign in here with Bitwarden to keep this profile’s session."
        }
        let asked = boundary.suggestedPage?.absoluteString ?? boundary.requestedAddress ?? boundary.origin.absoluteString
        if !reviewFirst {
            return "It asked for \(asked). Sign in first if you need to. Nothing is shared until you choose Allow on a later step."
        }
        if boundary.suggestedPage != nil {
            return "It asked for \(asked). Allow opens the page and sends its visible text to the agent."
        }
        if !boundary.requestedCanBeShared {
            return "It asked for \(asked), with extra details in the address that can’t be shared. Start from the home page and go to the page you want to share. Nothing is shared until you choose Allow on the next step."
        }
        return "It asked for \(asked). Pcode can’t open that address directly. Start from the home page and go to the page you want to share. Nothing is shared until you choose Allow on the next step."
    }

    private var canOpen: Bool { browser.allowed && !browser.busy && browser.reviewBrowser == nil }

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

/// The text that would be shared, and Allow. After sharing, what was shared.
@available(macOS 15.4, *)
struct PCodeBrowserLoginReview: View {
    @ObservedObject var boundary: PCodeBrowserAuthHandoff
    @ObservedObject var tab: PCodeBrowserTab
    @State private var includeOffscreen = false

    private struct WatchKey: Equatable {
        let boundary: ObjectIdentifier
        let tab: UUID
        let includeOffscreen: Bool
        let signingIn: Bool
    }

    /// The vault view still has Bitwarden loaded, so its page reopens without it first.
    private var signingIn: Bool {
        boundary.scoped && !boundary.interactive && tab.dataStore === boundary.source?.dataStore
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(title).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: boundary.sharing ? "doc.text" : "hand.raised.fill")
            }
            if boundary.sharing, let text = boundary.approvedText {
                DisclosureGroup("What the agent got") { textBox(text) }
            } else if !signingIn, let preview = boundary.preview {
                textBox(preview.text)
            }
            HStack {
                if boundary.sharing {
                    Spacer()
                    if boundary.interactive {
                        Button("Share updated page…") { boundary.pauseReview() }
                    }
                    Button("Stop sharing") {
                        if let store = boundary.destination { PCodeBitwardenBrowser.shared.finish(in: store) }
                    }
                } else {
                    Button(boundary.arriving ? "Cancel" : "Don’t Allow") { boundary.stop(declined: true) }
                    Spacer()
                    if signingIn {
                        Button("I’m signed in") {
                            Task {
                                guard let url = await boundary.reviewLoginPage(tab) else { return }
                                PCodeBitwardenBrowser.shared.openReview(boundary, url: url)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(boundary.checking || tab.isLoading || tab.isAgentBlocked)
                    } else {
                        if boundary.interactive { options }
                        Button("Refresh text", systemImage: "arrow.clockwise") { boundary.refreshPreview() }
                            .labelStyle(.iconOnly).help("Read the page again")
                            .disabled(boundary.preview == nil)
                        if !boundary.arriving {
                            Button("Allow") {
                                guard let preview = boundary.preview else { return }
                                Task { await boundary.allow(preview.id) }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(boundary.preview?.settled != true)
                        }
                    }
                }
            }
        }
        .font(.callout).controlSize(.small).padding(10).background(.blue.opacity(0.08))
        .task(id: WatchKey(boundary: ObjectIdentifier(boundary), tab: tab.id,
                           includeOffscreen: includeOffscreen, signingIn: signingIn)) {
            guard !signingIn else { return }
            await boundary.watch(tab, includeOffscreen: includeOffscreen)
        }
    }

    private func textBox(_ text: String) -> some View {
        ScrollView {
            Text(text)
                .font(.caption).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }
        .frame(height: 96)
        .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
    }

    private var title: String {
        if boundary.sharing {
            return boundary.interactive
                ? "Shared with the agent. You’ll confirm each click or edit."
                : "Shared with the agent: the text you allowed, and nothing else."
        }
        if boundary.arriving {
            return "You allowed this page. Its text goes to the agent when it finishes loading." + (boundary.problem.map { " " + $0 } ?? "")
        }
        if let problem = boundary.problem { return problem }
        if signingIn { return "Sign in, then choose I’m signed in." }
        guard boundary.preview != nil else { return "Reading the page…" }
        return "Allow the agent to see this? It gets only the text below."
    }

    private var options: some View {
        Menu("Options") {
            Toggle("Include rendered text below the viewport", isOn: $includeOffscreen)
            if let destination = boundary.suggestedPage, destination != tab.committedURL {
                Button("Open requested page: \(destination.absoluteString)") { tab.open(destination) }
            }
            Button("Sign in again…") { PCodeBitwardenBrowser.shared.retryLogin(boundary) }
        }
        .fixedSize()
    }
}
