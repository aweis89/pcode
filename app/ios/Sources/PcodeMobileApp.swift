import Network
import SwiftUI

@main
struct PcodeMobileApp: App {
    @State private var gateway = Gateway()
    @State private var store = ServerStore.launched()
    /// One a scanned code asks to add, until the user agrees: any app or page can open a link.
    @State private var offered: Server?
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
                Text(store.servers.contains { $0.url == server.url }
                    ? "This replaces its saved token. Only do this for a computer of your own."
                    : "It calls itself \(server.name). Only connect to a computer of your own.")
            }
            .alert("Couldn't save the token in the keychain", isPresented: $saveFailed) {}
            .environment(gateway)
            .environment(store)
            .onChange(of: store.selected, initial: true) {
                gateway.forget()
                reconnect()
            }
            // Tailscale came on, or there is Wi-Fi again: no need to wait for the next try.
            .task {
                for await path in NWPathMonitor() where path.status == .satisfied { gateway.retry() }
            }
            // iOS drops the socket of a suspended app, so start afresh on return.
            .onChange(of: scenePhase) {
                if scenePhase == .background {
                    gateway.leave()
                } else {
                    gateway.comeBack()
                    if gateway.status == .disconnected { reconnect() }
                }
            }
        }
    }

    private func reconnect() {
        if let server = store.selected { gateway.connect(to: server) }
    }
}

/// Asks for a computer's address and token: the first one, or another in a sheet.
struct ConnectView: View {
    var onCancel: (() -> Void)?
    var onAdd: (() -> Void)?

    @Environment(ServerStore.self) private var store
    @State private var name = ""
    @State private var address = ""
    @State private var token = ""
    @State private var saveFailed = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name (optional)", text: $name)
                    TextField("Address", text: $address)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                    // Not a SecureField: iOS offers to save what is typed in one to
                    // Passwords, which syncs, and the token must stay on this phone.
                    TextField("Token", text: $token)
                        .textInputAutocapitalization(.never)
                } footer: {
                    Text("""
                        The easy way: on your Mac, open Pcode's Settings, then Phone, and point \
                        this phone's camera at the code there.

                        By hand: run `pcode mobile` on the computer. It says where the token is. The address \
                        is the computer's name in Tailscale, like `ws://my-mac.example.ts.net:8790`.
                        """)
                }
                .autocorrectionDisabled()
                Button("Connect") {
                    guard let server else { return }
                    if store.add(server) { onAdd?() } else { saveFailed = true }
                }
                .disabled(server == nil)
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
            .alert("Couldn't save the token in the keychain", isPresented: $saveFailed) {}
        }
    }

    private var server: Server? { Server(name: name, address: address, token: token) }
}
