import SwiftUI

@main
struct PcodeMobileApp: App {
    @State private var gateway = Gateway()
    @State private var server = Server.saved()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if server != nil {
                    SessionListView(onForget: forget)
                } else {
                    ConnectView { server = $0 }
                }
            }
            .environment(gateway)
            .onChange(of: server, initial: true) { reconnect() }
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
        if let server { gateway.connect(to: server) } else { gateway.forget() }
    }

    private func forget() {
        Server.forget()
        server = nil
    }
}

/// Asks for the Mac's address and token.
struct ConnectView: View {
    let onConnect: (Server) -> Void

    @State private var address = Server.defaultAddress
    @State private var token = ""
    @State private var saveFailed = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Address", text: $address)
                        .keyboardType(.URL)
                    // Not a SecureField: iOS offers to save what is typed in one to
                    // Passwords, which syncs, and the token must stay on this phone.
                    TextField("Token", text: $token)
                } footer: {
                    Text("Run `pcode mobile` on your Mac. It prints the address and where the token is.")
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                Button("Connect") {
                    guard let server = Server(address: address, token: token) else { return }
                    if server.save() { onConnect(server) } else { saveFailed = true }
                }
                .disabled(Server(address: address, token: token) == nil)
            }
            .navigationTitle("Connect to Mac")
            .alert("Couldn't save the token in the keychain", isPresented: $saveFailed) {}
        }
    }
}
