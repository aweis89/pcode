import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Which browser pcode runs, as `live_browser_app` in preferences.json keeps it: an app's path,
/// or nothing for Automatic. Mirrors `live_chrome.browser_app`.
enum BrowserChoice: Hashable {
    case automatic
    case chrome
    case edge
    case other(String)

    static let key = "live_browser_app"
    static let chromeApp = "/Applications/Google Chrome.app"
    static let edgeApp = "/Applications/Microsoft Edge.app"

    init(path: String?) {
        switch path.map({ ($0 as NSString).standardizingPath }) {
        case nil, "": self = .automatic
        case Self.chromeApp: self = .chrome
        case Self.edgeApp: self = .edge
        case let path?: self = .other(path)
        }
    }

    var path: String? {
        switch self {
        case .automatic: nil
        case .chrome: Self.chromeApp
        case .edge: Self.edgeApp
        case .other(let path): path
        }
    }

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .chrome: "Google Chrome"
        case .edge: "Microsoft Edge"
        case .other(let path): ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        }
    }

    /// What the choice comes to on this Mac, and whether something is wrong with it.
    func status(installed: (String) -> Bool) -> (text: String, wrong: Bool) {
        switch self {
        case .automatic where installed(Self.chromeApp): ("Uses Google Chrome.", false)
        case .automatic where installed(Self.edgeApp): ("Uses Microsoft Edge, as Chrome isn't installed.", false)
        case .automatic where installed("/Applications/Chromium.app"): ("Uses Chromium, as neither Chrome nor Edge is installed.", false)
        case .automatic: ("Install Google Chrome or Microsoft Edge to use the browser.", true)
        case _ where !installed(path ?? ""): ("\(title) isn't installed.", true)
        default: ("Always uses \(title).", false)
        }
    }

    /// `pcode browser-check --json`'s verdict: nil when the browser works, else why not.
    static func problem(in output: String) -> String? {
        for line in output.split(separator: "\n").reversed() {
            guard let said = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let works = said["ok"] as? Bool else { continue }
            return works ? nil : said["problem"] as? String ?? "It didn't work."
        }
        return "It couldn't be checked."
    }
}

/// Settings › Browser: what the shared browser and the agent's own window run.
struct BrowserSettingsPane: View {
    @State private var choice = BrowserChoice.automatic
    /// The app being tried before it is accepted, and why the last one wasn't.
    @State private var checking: BrowserChoice?
    @State private var refusal: String?

    private static func installed(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    var body: some View {
        let status = choice.status(installed: Self.installed)
        Form {
            Section {
                Picker(selection: Binding(get: { choice }, set: save)) {
                    Text(BrowserChoice.automatic.title).tag(BrowserChoice.automatic)
                    ForEach([BrowserChoice.chrome, .edge], id: \.self) { option in
                        if option == choice || Self.installed(option.path ?? "") { Text(option.title).tag(option) }
                    }
                    if case .other = choice { Text(choice.title).tag(choice) }
                } label: {
                    SettingLabel("Browser", detail: status.text, detailColor: status.wrong ? .red : .secondary)
                }
                .disabled(checking != nil)
                .settingsAnchor("browser.app")
                LabeledContent {
                    if let checking {
                        ProgressView().controlSize(.small)
                        Text("Checking \(checking.title)…").foregroundStyle(.secondary)
                    } else {
                        Button("Choose…", action: chooseOther)
                    }
                } label: {
                    SettingLabel(
                        "Another browser", detail: refusal ?? "Must be built on Chromium. Pcode tries it first.",
                        detailColor: refusal == nil ? .secondary : .red)
                }
                .settingsAnchor("browser.other")
            } footer: {
                Text(
                    "The browser you share with the agent, and the one its own window uses. Browsers already open "
                        + "don't change. Each browser keeps its own saved logins. If your organization manages Chrome, "
                        + "its rules and extensions apply there; Automatic doesn't switch away from it.")
                    .settingsFooter()
            }

            Section {
                SettingsResetRow(
                    title: "Reset browser settings",
                    detail: "Return the browser choice to Automatic.",
                    disabled: choice == .automatic || checking != nil
                ) {
                    save(.automatic)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: Preferences.didChange)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: SettingsChanges.didReset)) { _ in reload() }
    }

    private func reload() {
        choice = BrowserChoice(path: Preferences.load()[BrowserChoice.key] as? String)
    }

    private func save(_ next: BrowserChoice) {
        refusal = nil
        choice = next
        Preferences.set(BrowserChoice.key, value: next.path)
    }

    private func chooseOther() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let next = BrowserChoice(path: url.path)
        refusal = nil
        checking = next
        Task {
            let output = await Task.detached {
                NativeCommands.runPcode(
                    ["browser-check", "--quick", "--json", url.path], directory: NSHomeDirectory(), timeout: 60).output
            }.value
            checking = nil
            if let problem = BrowserChoice.problem(in: output) {
                refusal = "\(next.title) can't be used. \(problem)"
            } else {
                save(next)
            }
        }
    }
}
