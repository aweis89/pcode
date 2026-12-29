import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Phone access as `pcode mobile status` tells it (`src/pcode/mobile_setup.py`), which does
/// all the work. The network behind it is named there too: nothing here knows it is Tailscale.
struct PhoneAccess: Decodable, Equatable {
    struct Reach: Decodable, Equatable {
        var ready = false
        var detail = ""
        /// What to open to fix it, an app or a web page; empty when Try Again is the fix.
        var fixTitle = ""
        var fixTarget = ""

        private enum CodingKeys: String, CodingKey {
            case ready, detail
            case fixTitle = "fix_title"
            case fixTarget = "fix_target"
        }
    }

    /// The relay phones can come through when they can't reach this Mac. No `address` without one.
    struct Relay: Decodable, Equatable {
        var address = ""
        var ready = false
        var detail = ""

        var host: String { URL(string: address)?.host() ?? address }
    }

    /// A phone that may connect.
    struct Device: Decodable, Equatable, Identifiable {
        let id: String
        let name: String
        let added: Double
        let lastSeen: Double
        let connected: Bool

        private enum CodingKeys: String, CodingKey {
            case id, name, added, connected
            case lastSeen = "last_seen"
        }

        func detail(now: Date = .now) -> String {
            let seen = connected ? "Connected now" : PhoneAccess.seen(lastSeen, now: now)
            let day = Date(timeIntervalSince1970: added).formatted(date: .abbreviated, time: .omitted)
            return "\(seen) · Added \(day)"
        }
    }

    var enabled = false
    var running = false
    var network = ""
    var reach = Reach()
    /// Nil from a pcode without relays.
    var relay: Relay?
    /// The phones that may connect, and the IDs of codes nobody has used yet.
    var devices: [Device] = []
    var codes: [String] = []
    var error = ""

    private enum CodingKeys: String, CodingKey {
        case enabled, running, network, reach, relay, devices, codes, error
    }

    static func seen(_ time: Double, now: Date) -> String {
        guard time > 0 else { return "Not connected yet" }
        let seen = Date(timeIntervalSince1970: time)
        guard now.timeIntervalSince(seen) >= 60 else { return "Last seen just now" }
        return "Last seen \(RelativeDateTimeFormatter().localizedString(for: seen, relativeTo: now))"
    }
}

@MainActor
final class PhoneAccessStore: ObservableObject {
    static let shared = PhoneAccessStore()

    @Published private(set) var access: PhoneAccess?
    /// The `pcode mobile` action running, to show and to keep a second one from starting.
    @Published private(set) var running: String?
    @Published private(set) var failure: String?
    /// What was wrong with the relay's address, until the next one: a look at the state doesn't know.
    @Published private(set) var relayFailure: String?
    /// What the code holds, while it is shown.
    @Published private(set) var link: String?
    /// A phone used the code that was shown.
    @Published private(set) var didConnect = false
    /// The code that is shown, as `PhoneAccess.codes` has it, and when it stops working.
    private var code: (id: String, expires: Date)?
    /// The phones there were when it was first shown.
    private var known: Set<String> = []

    /// Whether to hold the controls: not for a look at a state that is already on screen.
    var isBusy: Bool { running != nil && !(running == "status" && access != nil) }

    /// False once the pane closed, so a late answer doesn't leave the code up.
    private var wantsCode = false

    private let run: @Sendable ([String]) -> CLIOutput

    init(run: @escaping @Sendable ([String]) -> CLIOutput = { ProfileStore.runPcodeCLI($0, stdin: nil, timeout: 120) }) {
        self.run = run
    }

    func refresh() async {
        guard running == nil else { return }
        guard let output = await perform("status") else { return }
        read(output)
    }

    /// Look again without being asked to. Keeps an action's failure and reach detail only while
    /// the same unready state persists; clears stale failures once status loads or recovers.
    func poll() async {
        guard running == nil, let output = await perform("status"),
              var now = Self.decode(PhoneAccess.self, from: output) else { return }
        let keepingActionProblem = access.map {
            !$0.reach.ready && !now.reach.ready && ($0.enabled, $0.running) == (now.enabled, now.running)
        } ?? false
        if keepingActionProblem, let access {
            now.reach = access.reach
        }
        access = now
        if !now.error.isEmpty {
            failure = now.error
        } else if !keepingActionProblem {
            failure = nil
        }
        await renewCode()
    }

    /// Once a phone used the code it is of no use to another, and goes. One that is about to
    /// expire is replaced, so what is on screen always works.
    private func renewCode(now: Date = .now) async {
        guard link != nil, let code, let waiting = access?.codes else { return }
        let isNew = access?.devices.contains { !known.contains($0.id) } ?? false
        if !waiting.contains(code.id), isNew || now < code.expires {
            hideCode()
            // Else it was a phone that is known, or the code was reset.
            didConnect = isNew
        } else if now >= code.expires.addingTimeInterval(-30) {
            await showCode()
        }
    }

    func setEnabled(_ on: Bool) async {
        hideCode()
        guard let output = await perform(on ? "on" : "off") else { return }
        read(output)
    }

    /// Through the relay at `address`, or none. True when it was taken.
    func setRelay(_ address: String?) async -> Bool {
        hideCode()
        struct Reply: Decodable { let error: String }
        relayFailure = nil
        guard let output = await perform("relay", address ?? "off") else { return false }
        guard Self.decode(PhoneAccess.self, from: output) != nil else {
            relayFailure = Self.decode(Reply.self, from: output)?.error ?? output.errorMessage
                ?? "pcode did not answer."
            return false
        }
        read(output)
        return true
    }

    func reset() async {
        hideCode()
        guard let output = await perform("reset") else { return }
        read(output)
    }

    func remove(_ device: PhoneAccess.Device) async {
        guard let output = await perform("remove", device.id) else { return }
        read(output)
    }

    func showCode() async {
        struct Reply: Decodable { let link, code, error: String?; let expires: Double? }
        if link == nil { known = Set(access?.devices.map(\.id) ?? []) }
        wantsCode = true
        didConnect = false
        guard let output = await perform("link"), wantsCode else { return }
        let reply = Self.decode(Reply.self, from: output)
        link = reply?.link.flatMap { $0.isEmpty ? nil : $0 }
        code = nil
        if let id = reply?.code, let expires = reply?.expires {
            code = (id, Date(timeIntervalSince1970: expires))
        }
        failure = link == nil ? reply?.error ?? output.errorMessage ?? "pcode did not answer." : nil
    }

    func hideCode() {
        wantsCode = false
        link = nil
        code = nil
        didConnect = false
    }

    private func read(_ output: CLIOutput) {
        guard let access = Self.decode(PhoneAccess.self, from: output) else {
            struct Problem: Decodable { let error: String }
            failure = Self.decode(Problem.self, from: output)?.error ?? output.errorMessage
                ?? "pcode did not answer."
            return
        }
        self.access = access
        failure = access.error.isEmpty ? nil : access.error
    }

    /// Run `action` once the one before is done: a click is never dropped.
    private func perform(_ action: String, _ argument: String? = nil) async -> CLIOutput? {
        while running != nil {
            try? await Task.sleep(for: .milliseconds(100))
            if Task.isCancelled { return nil }
        }
        running = action
        defer { running = nil }
        let run = run
        return await Task.detached { run(["mobile", action] + (argument.map { [$0] } ?? [])) }.value
    }

    /// The last line of stdout: a login shell may print above it.
    private static func decode<Value: Decodable>(_ type: Value.Type, from output: CLIOutput) -> Value? {
        output.stdout.split(separator: "\n").last
            .flatMap { try? JSONDecoder().decode(type, from: Data($0.utf8)) }
    }
}

/// Settings › Phone: follow and drive sessions from the iPhone app.
struct PhoneSettingsPane: View {
    @ObservedObject var store = PhoneAccessStore.shared
    @State private var confirmsReset = false
    @State private var removing: PhoneAccess.Device?
    @State private var relayAddress = ""
    @State private var isAppeared = false
    @State private var activationTask: Task<Void, Never>?

    private var access: PhoneAccess { store.access ?? PhoneAccess() }

    /// Only refresh/poll when the Phone pane itself is mounted and its Settings window is visible.
    static func shouldPollOnActivation(isAppeared: Bool, windowVisible: Bool) -> Bool {
        isAppeared && windowVisible
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { access.enabled }, set: { on in
                    Task { await store.setEnabled(on) }
                })) {
                    HStack(spacing: 6) {
                        Text("Phone access")
                        if store.isBusy { ProgressView().controlSize(.mini) }
                    }
                }
                .disabled(store.access == nil || store.isBusy)
                .settingsAnchor("phone.access")
                if access.enabled || access.running {
                    check("Running on this Mac", isDone: access.running,
                          detail: access.running ? "Starts again when you log in." : "It isn't answering.")
                    check(access.network, isDone: access.reach.ready, detail: access.reach.detail)
                }
                if let failure = store.failure {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                        if store.access == nil {
                            Spacer(minLength: 8)
                            Button("Retry") { Task { await store.refresh() } }
                                .disabled(store.isBusy)
                        }
                    }
                }
            } footer: {
                Text("See your sessions in the Pcode iPhone app, send messages and start new ones. "
                    + "Whoever has a connected phone can run commands on this Mac.")
                    .settingsFooter()
            }
            if access.running, let relay = access.relay { relaySection(relay) }
            if access.reach.ready || access.relay?.ready == true { codeSection }
            if !access.devices.isEmpty { devicesSection(access.devices) }
            if access.enabled { resetSection }
        }
        .formStyle(.grouped)
        .onAppear { isAppeared = true }
        .task {
            isAppeared = true
            // Phones come and go while it is open.
            await store.refresh()
            while !Task.isCancelled {
                // Someone is waiting for a code to be taken.
                try? await Task.sleep(for: .seconds(store.link == nil ? 5 : 2))
                guard !Task.isCancelled else { break }
                // A closed Settings window is only hidden, and this goes on.
                if Self.shouldPollOnActivation(
                    isAppeared: isAppeared,
                    windowVisible: SettingsController.shared.window?.isVisible == true
                ) {
                    await store.poll()
                } else {
                    store.hideCode()
                }
            }
        }
        // Back from the app that was to be turned on.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            guard Self.shouldPollOnActivation(
                isAppeared: isAppeared,
                windowVisible: SettingsController.shared.window?.isVisible == true
            ) else { return }
            activationTask?.cancel()
            activationTask = Task { await store.refresh() }
        }
        .onDisappear {
            isAppeared = false
            activationTask?.cancel()
            activationTask = nil
            store.hideCode()
        }
    }

    private func relaySection(_ relay: PhoneAccess.Relay) -> some View {
        Section {
            if relay.address.isEmpty {
                LabeledContent("Address") {
                    HStack {
                        TextField("Address", text: $relayAddress, prompt: Text("wss://relay.example.com"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            .onSubmit(connectRelay)
                        Button("Connect", action: connectRelay)
                            .disabled(store.isBusy || relayAddress.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                if let failure = store.relayFailure {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: relay.ready ? "checkmark.circle.fill" : "circle.dashed")
                        .foregroundStyle(relay.ready ? .green : .secondary)
                        .accessibilityLabel(relay.ready ? "Done" : "Not done")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(relay.host)
                        Text(relay.detail).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Button("Turn Off") { Task { _ = await store.setRelay(nil) } }.disabled(store.isBusy)
                }
            }
        } header: {
            Text("Relay").settingsAnchor("phone.relay")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("""
                    Lets your iPhone in from anywhere without \(access.network), which it still uses when it can. \
                    The relay passes on what the two say, encrypted, and can't read it.
                    """)
                    .settingsFooter()
                Link("Run your own", destination: URL(string: "https://github.com/aweis89/pcode/blob/master/dev/relay.md")!)
                    .font(.caption)
            }
        }
    }

    private func connectRelay() {
        let address = relayAddress.trimmingCharacters(in: .whitespaces)
        guard !address.isEmpty, !store.isBusy else { return }
        Task { if await store.setRelay(address) { relayAddress = "" } }
    }

    private var codeSection: some View {
        Section {
            if let link = store.link, let image = Self.code(for: link) {
                VStack(spacing: 10) {
                    Image(nsImage: image)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 220, height: 220)
                        .padding(12)
                        .background(.white, in: .rect(cornerRadius: 10))
                        .accessibilityLabel("QR code that connects the iPhone app")
                    Text("Scan it in the Pcode app, or with your iPhone's camera.")
                        .foregroundStyle(.secondary)
                    Button("Hide Code") { store.hideCode() }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            } else {
                if store.didConnect {
                    Label("Phone connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
                LabeledContent(store.didConnect ? "Connect another phone" : "Connect a phone") {
                    Button("Show QR Code") { Task { await store.showCode() } }
                        .disabled(store.isBusy)
                }
            }
        } header: {
            Text("Connect").settingsAnchor("phone.connect")
        } footer: {
            Text("Each code connects one phone, within 10 minutes. "
                + (access.relay?.ready == true
                    ? "Your iPhone needs the Pcode app."
                    : "Your iPhone needs the Pcode app, and \(access.network) on the same account."))
                .settingsFooter()
        }
    }

    private func devicesSection(_ devices: [PhoneAccess.Device]) -> some View {
        Section {
            ForEach(devices) { device in
                HStack {
                    deviceRow(device)
                    Spacer()
                    Button("Remove…") { removing = device }
                        .disabled(store.isBusy)
                        .accessibilityLabel("Remove \(device.name)")
                }
            }
        } header: {
            Text("Phones").settingsAnchor("phone.devices")
        } footer: {
            Text("Each phone has a key of its own. Removing one leaves the others connected.").settingsFooter()
        }
        .confirmationDialog(
            "Remove \(removing?.name ?? "")?",
            isPresented: Binding { removing != nil } set: { if !$0 { removing = nil } },
            presenting: removing
        ) { device in
            Button("Remove", role: .destructive) { Task { await store.remove(device) } }
        } message: { _ in
            Text("It is disconnected now, and has to scan a new code to get back in.")
        }
    }

    private var resetSection: some View {
        Section {
            LabeledContent("Disconnect every phone") {
                Button("Reset Access…") { confirmsReset = true }.disabled(store.isBusy)
            }
            .settingsAnchor("phone.reset")
            .confirmationDialog("Disconnect every phone?", isPresented: $confirmsReset) {
                Button("Reset Access", role: .destructive) { Task { await store.reset() } }
            } message: {
                Text("Each one has to scan a new code to get back in.")
            }
        }
    }

    private func deviceRow(_ device: PhoneAccess.Device) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: device.connected ? "circle.fill" : "circle")
                .foregroundStyle(device.connected ? .green : .secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name)
                Text(device.detail()).font(.callout).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func check(_ title: String, isDone: Bool, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: isDone ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(isDone ? .green : .secondary)
                .accessibilityLabel(isDone ? "Done" : "Not done")
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if !isDone {
                if let url = Self.target(access.reach.fixTarget), title == access.network {
                    Button(access.reach.fixTitle) { NSWorkspace.shared.open(url) }
                } else {
                    Button("Try Again") { Task { await store.setEnabled(true) } }
                }
            }
        }
        .disabled(store.isBusy)
    }

    static func target(_ target: String) -> URL? {
        if target.isEmpty { return nil }
        return target.hasPrefix("/") ? URL(fileURLWithPath: target) : URL(string: target)
    }

    static func code(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        // Drawn once as pixels: a Core Image representation is smoothed when it is scaled.
        guard let output = filter.outputImage,
              let pixels = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: pixels, size: output.extent.size)
    }
}
