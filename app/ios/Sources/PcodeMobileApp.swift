import SwiftUI

@main
struct PcodeMobileApp: App {
    @State private var gateway = Gateway()
    @State private var store = ServerStore.launched()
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
            .environment(gateway)
            .environment(store)
            .onChange(of: store.selected, initial: true) {
                gateway.forget()
                reconnect()
            }
            // iOS drops the socket of a suspended app, so start afresh on return.
            .onChange(of: scenePhase) {
                if scenePhase == .background {
                    gateway.disconnect()
                } else if gateway.status == .disconnected {
                    reconnect()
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
                        Run `pcode mobile` on the computer. It says where the token is. The address \
                        is the computer's name in Tailscale, like `ws://my-mac.example.ts.net:8790`.
                        """)
                }
                .autocorrectionDisabled()
                Button("Connect") {
                    guard let server else { return }
                    if store.add(server) { onCancel?() } else { saveFailed = true }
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
