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

    var enabled = false
    var running = false
    var network = ""
    var reach = Reach()
    /// How many phones are connected now, and when one last was (0 for never). Nil from a
    /// pcode that doesn't say.
    var phones: Int?
    var phoneLastSeen: Double?
    var error = ""

    private enum CodingKeys: String, CodingKey {
        case enabled, running, network, reach, phones, error
        case phoneLastSeen = "phone_last_seen"
    }

    func phonesDetail(now: Date = .now) -> String {
        if let phones, phones > 0 { return phones == 1 ? "1 connected now" : "\(phones) connected now" }
        guard let phoneLastSeen, phoneLastSeen > 0 else { return "None has connected yet" }
        let seen = Date(timeIntervalSince1970: phoneLastSeen)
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
    /// The code's text, while it is shown. It has the token in it.
    @Published private(set) var link: String?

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

    /// Look again without being asked to. What the last action said went wrong stays: a
    /// plain status doesn't know it.
    func poll() async {
        guard running == nil, let output = await perform("status"),
              var now = Self.decode(PhoneAccess.self, from: output) else { return }
        if let access, !access.reach.ready, !now.reach.ready,
           (access.enabled, access.running) == (now.enabled, now.running) {
            now.reach = access.reach
        }
        access = now
    }

    func setEnabled(_ on: Bool) async {
        link = nil
        guard let output = await perform(on ? "on" : "off") else { return }
        read(output)
    }

    func reset() async {
        link = nil
        guard let output = await perform("reset") else { return }
        read(output)
    }

    func showCode() async {
        struct Reply: Decodable { let link: String?; let error: String? }
        wantsCode = true
        guard let output = await perform("link"), wantsCode else { return }
        let reply = Self.decode(Reply.self, from: output)
        link = reply?.link.flatMap { $0.isEmpty ? nil : $0 }
        failure = link == nil ? reply?.error ?? output.errorMessage ?? "pcode did not answer." : nil
    }

    func hideCode() {
        wantsCode = false
        link = nil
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
    private func perform(_ action: String) async -> CLIOutput? {
        while running != nil {
            try? await Task.sleep(for: .milliseconds(100))
            if Task.isCancelled { return nil }
        }
        running = action
        defer { running = nil }
        let run = run
        return await Task.detached { run(["mobile", action]) }.value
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

    private var access: PhoneAccess { store.access ?? PhoneAccess() }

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
                    if access.running, let phones = access.phones { phonesRow(phones) }
                }
                if let failure = store.failure {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
            } footer: {
                Text("See your sessions in the Pcode iPhone app, send messages and start new ones. "
                    + "Whoever has a connected phone can run commands on this Mac.")
                    .settingsFooter()
            }
            if access.reach.ready { codeSection }
            if access.enabled { resetSection }
        }
        .formStyle(.grouped)
        .task {
            // Phones come and go while it is open.
            await store.refresh()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                // A closed Settings window is only hidden, and this goes on.
                if SettingsController.shared.window?.isVisible == true {
                    await store.poll()
                } else {
                    store.hideCode()
                }
            }
        }
        // Back from the app that was to be turned on.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await store.refresh() }
        }
        .onDisappear { store.hideCode() }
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
                    Text("Point your iPhone's camera at it, then tap the link.")
                        .foregroundStyle(.secondary)
                    Button("Hide Code") { store.hideCode() }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            } else {
                LabeledContent("Connect a phone") {
                    Button("Show QR Code") { Task { await store.showCode() } }
                        .disabled(store.isBusy)
                }
            }
        } header: {
            Text("Connect").settingsAnchor("phone.connect")
        } footer: {
            Text("The code lets any phone that scans it in, so don't share a picture of it. "
                + "Your iPhone needs the Pcode app, and \(access.network) on the same account.")
                .settingsFooter()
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

    private func phonesRow(_ phones: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: phones > 0 ? "circle.fill" : "circle")
                .foregroundStyle(phones > 0 ? .green : .secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Phones")
                Text(access.phonesDetail()).font(.callout).foregroundStyle(.secondary)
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
