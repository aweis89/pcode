import Network
import SwiftUI

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication, configurationForConnecting session: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = HomeScreenActions.self
        return configuration
    }
}

/// SwiftUI puts the scene delegate in this window's environment. Keep the request until
/// there's a session list to handle it, even if the phone has yet to add its first Mac.
final class HomeScreenActions: NSObject, UIWindowSceneDelegate, ObservableObject {
    enum Action: String {
        case newSession = "com.pcode.mobile.new"
        case search = "com.pcode.mobile.search"
    }

    @Published var pending: Action?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        if let item = options.shortcutItem { pending = Action(rawValue: item.type) }
    }

    func windowScene(
        _ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        pending = Action(rawValue: shortcutItem.type)
        completionHandler(pending != nil)
    }
}

/// What the screens and the actions for Siri share: iOS can run one of those with no screen up.
@MainActor
enum AppModel {
    static let store = ServerStore.launched()
    static let gateway: Gateway = {
        let gateway = Gateway(reports: .launched())
        gateway.onAccess = { store.update($0) }
        store.onRemove = { gateway.forgetKept(for: $0) }
        gateway.onProjects = { PcodeShortcuts.updateAppShortcutParameters() }
        return gateway
    }()
}

@main
struct PcodeMobileApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var gateway = AppModel.gateway
    @State private var store = AppModel.store
    /// One a scanned code asks to add, until the user agrees: any app or page can open a link.
    @State private var offered: Server?
    @State private var isBadLink = false
    @State private var saveFailed = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if let server = store.selected {
                    // Starts over for each computer: an open session is only on its own.
                    SessionListView().id(server.id)
                } else {
                    ConnectView()
                }
            }
            .onOpenURL { link in
                // The sheet that says to scan a code would hide the question.
                store.isAdding = false
                store.isShowingComputers = false
                Task {
                    try? await Task.sleep(for: .seconds(0.6))
                    offered = Server(link: link)
                    isBadLink = offered == nil
                }
            }
            .alert(
                "Connect to \(offered?.url.host() ?? "")?",
                isPresented: Binding { offered != nil } set: { if !$0 { offered = nil } },
                presenting: offered
            ) { server in
                Button("Connect") { saveFailed = !store.add(server) }
                Button("Cancel", role: .cancel) {}
            } message: { server in
                Text(store.replaced(by: server) != nil
                    ? "This replaces how it was connected before. Only do this for a computer of your own."
                    : "It calls itself \(server.name). Only connect to a computer of your own.")
            }
            .alert("Couldn't save it in the keychain", isPresented: $saveFailed) {}
            .alert("Can't use that code", isPresented: $isBadLink) {} message: {
                Text("Update Pcode on your Mac, then show a new code in its Settings, under Phone.")
            }
            .environment(gateway)
            .environment(store)
            .onChange(of: store.selection, initial: true) { old, new in
                // At first, unless an action for Siri has connected already: its prompt is on the way.
                if old == new, gateway.status != .disconnected { return }
                if old.id != new.id {
                    gateway.forget()
                    // Siri only knows the projects of the one in use.
                    PcodeShortcuts.updateAppShortcutParameters()
                }
                reconnect()
            }
            // Tailscale came on, or there is Wi-Fi again: no need to wait for the next try.
            .task {
                for await path in NWPathMonitor() where path.status == .satisfied { gateway.networkChanged() }
            }
            // Nobody is reading behind the app switcher or another app.
            .onChange(of: scenePhase, initial: true) { gateway.isActive = scenePhase == .active }
            // iOS drops the socket of a suspended app, so start afresh on return.
            .onChange(of: scenePhase) {
                gateway.trail.note("scene \(scenePhase)")
                if scenePhase == .background {
                    gateway.leave()
                } else {
                    store.readKeychain()
                    gateway.comeBack()
                    if gateway.status == .disconnected { reconnect() }
                }
            }
        }
        .commands { SessionCommands() }
    }

    private func reconnect() {
        if let server = store.selected { gateway.connect(to: server) }
    }
}

/// Adds a computer: the first one, or another in a sheet.
struct ConnectView: View {
    var onCancel: (() -> Void)?
    var onAdd: (() -> Void)?

    @Environment(ServerStore.self) private var store
    @State private var link = ""
    @State private var isScanning = false
    @State private var saveFailed = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    step(1, "Open Pcode's Settings on your Mac, then Phone.")
                    step(2, "Turn on Phone access and click Show QR Code.")
                    step(3, "Scan it with this device.")
                    if CodeScanner.isSupported {
                        Button { isScanning = true } label: {
                            // Not a Label: a list tints its icon, and lines it up with the steps'.
                            HStack {
                                Image(systemName: "qrcode.viewfinder").accessibilityHidden(true)
                                Text("Scan the Code")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .listRowSeparator(.hidden)
                    }
                } footer: {
                    Text("This device then has a key of its own for that Mac. You can remove it there at any time.")
                }
                Section {
                    TextField("pcode://connect?…", text: $link)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("link")
                    Button("Connect") { if let server = Self.server(link) { add(server) } }
                        .disabled(Self.server(link) == nil)
                } header: {
                    Text("Or paste a link")
                } footer: {
                    Text("`pcode mobile link` prints one on the computer. It works once, for 10 minutes.")
                }
            }
            .navigationTitle("Add a Computer")
            .navigationBarTitleDisplayMode(onCancel == nil ? .large : .inline)
            .toolbar {
                if let onCancel {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", action: onCancel)
                    }
                }
            }
            .fullScreenCover(isPresented: $isScanning) {
                CodeScanner { text in
                    guard let server = Self.server(text) else { return false }
                    isScanning = false
                    add(server)
                    return true
                }
            }
            .alert("Couldn't save it in the keychain", isPresented: $saveFailed) {}
        }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        Label { Text(text) } icon: { Image(systemName: "\(number).circle.fill").foregroundStyle(.tint) }
    }

    private func add(_ server: Server) {
        if store.add(server) { onAdd?() } else { saveFailed = true }
    }

    private static func server(_ link: String) -> Server? {
        URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap(Server.init(link:))
    }
}
