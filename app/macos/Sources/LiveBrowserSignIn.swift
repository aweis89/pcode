import SwiftUI

/// A site's own request for a name and password (HTTP authentication), which hidden Chrome
/// can't show and answers with a blank error page.
///
/// Hearing of one means holding up every page load, so nothing listens until a page of the
/// user's comes up blank. That page is then asked for once more, and Chrome says if it was this.
@MainActor
final class LiveBrowserSignIn {
    struct Question: Equatable {
        let request: String
        let site: String
        /// The last answer was wrong.
        let again: Bool
    }

    private let page: LiveBrowserSocket
    private let show: (Question?) -> Void
    private var question: Question? { didSet { if question != oldValue { show(question) } } }
    private var trying = false
    /// The load that came of the last try: its failure is the answer, not another reason to try.
    private var tried = ""
    private var answered = false

    init(page: LiveBrowserSocket, show: @escaping (Question?) -> Void) {
        (self.page, self.show) = (page, show)
    }

    /// The page at `url` came up blank instead of loading.
    func failed(_ url: String, load: String) {
        guard !trying, load != tried, url.hasPrefix("http://") || url.hasPrefix("https://") else { return }
        (trying, answered) = (true, false)
        page.call("Fetch.enable", ["handleAuthRequests": true, "patterns": [["urlPattern": "*", "resourceType": "Document"]]])
        page.call("Page.navigate", ["url": url]) { [weak self] reply in
            let load = reply?["loaderId"] as? String ?? ""
            Task { @MainActor in self?.finish(load) }
        }
    }

    func heard(_ event: String, _ params: [String: Any]) {
        guard let request = params["requestId"] as? String else { return }
        switch event {
        case "Fetch.requestPaused": page.call("Fetch.continueRequest", ["requestId": request])
        case "Fetch.authRequired":
            let challenge = params["authChallenge"] as? [String: Any]
            let url = URLComponents(string: challenge?["origin"] as? String ?? "")
            let site = (url?.host).map { host in url?.port.map { "\(host):\($0)" } ?? host } ?? "This site"
            question = Question(request: request, site: site, again: answered)
        default: break
        }
    }

    /// Nil to not sign in.
    func answer(_ login: (name: String, password: String)?) {
        guard let question else { return }
        answered = true
        let response = login.map { ["response": "ProvideCredentials", "username": $0.name, "password": $0.password] }
        page.call(
            "Fetch.continueWithAuth",
            ["requestId": question.request, "authChallengeResponse": response ?? ["response": "CancelAuth"]])
        self.question = nil
    }

    private func finish(_ load: String) {
        (trying, tried) = (false, load)
        question = nil
        page.call("Fetch.disable")
    }
}

struct LiveBrowserSignInView: View {
    let question: LiveBrowserSignIn.Question
    let answer: ((name: String, password: String)?) -> Void
    @Environment(\.pcodeSurfaceColors) private var surfaceColors
    @State private var name = ""
    @State private var password = ""
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.25).contentShape(Rectangle()).onTapGesture {}
            VStack(alignment: .leading, spacing: 12) {
                Text("Sign in to \(question.site)").font(.headline)
                Text(question.again ? "That name or password wasn't accepted." : "The site asks for a name and password.")
                    .foregroundStyle(question.again ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                TextField("Name", text: $name).focused($focused).onSubmit(signIn)
                SecureField("Password", text: $password).onSubmit(signIn)
                HStack {
                    Spacer()
                    Button("Cancel") { answer(nil) }
                    Button("Sign In", action: signIn).buttonStyle(.borderedProminent)
                }
            }
            .textFieldStyle(.roundedBorder)
            .onExitCommand { answer(nil) }
            .font(.callout)
            .padding(16)
            .frame(maxWidth: 340)
            .background(surfaceColors.background, in: RoundedRectangle(cornerRadius: 10))
            .shadow(radius: 12)
            .padding(16)
        }
        .onAppear { focused = true }
        .onChange(of: question) { password = "" }
    }

    private func signIn() { answer((name, password)) }
}
