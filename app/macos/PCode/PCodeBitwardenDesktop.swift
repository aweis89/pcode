import Foundation
import Security
import WebKit

/// Bitwarden's registered WebExtension host, not a general native messaging launcher.
/// Only the publisher-pinned Firefox extension can opt in; neither the executable
/// nor its arguments are supplied by the web page or the extension.
enum PCodeBitwardenDesktop {
    static let name = "com.8bit.bitwarden"
    static let addonID = "{446900e4-71c2-419f-a6a7-df9c091e268b}"
    static let executable = URL(fileURLWithPath: "/Applications/Bitwarden.app/Contents/MacOS/desktop_proxy")
    static let manifest = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Mozilla/NativeMessagingHosts/\(name).json")

    private struct Registration: Decodable {
        let name: String
        let type: String
        let path: String
        let allowed_extensions: [String]
    }

    static func authorizesAddon(_ data: Data) -> Bool {
        guard let registration = try? JSONDecoder().decode(Registration.self, from: data) else { return false }
        return registration.name == name && registration.type == "stdio"
            && registration.path == executable.path && registration.allowed_extensions.contains(addonID)
    }

    /// The Mac App Store signs with Apple's distribution certificate, not the
    /// Developer ID leaf. Check the signing team independently in both cases.
    private static func signedByBitwarden(_ code: SecStaticCode) -> Bool {
        let requirement = """
        anchor apple generic and identifier "com.bitwarden.desktop" and
        (certificate leaf[field.1.2.840.113635.100.6.1.9] exists or
        (certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists))
        """
        var rule: SecRequirement?
        var info: CFDictionary?
        let flags = SecCSFlags()
        guard SecRequirementCreateWithString(requirement as CFString, flags, &rule) == errSecSuccess, let rule,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), rule) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any] else { return false }
        return values[kSecCodeInfoTeamIdentifier as String] as? String == "LTZ2PFU5D6"
    }

    static func isRegistered() -> Bool {
        guard executable.resolvingSymlinksInPath().path == executable.path,
              let data = try? Data(contentsOf: manifest), authorizesAddon(data) else { return false }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(executable as CFURL, [], &code) == errSecSuccess, let code else { return false }
        return signedByBitwarden(code)
    }

    /// Revalidate the actual child, not another lookup of its path, before it
    /// can run. The app may have been replaced since the settings preflight.
    static func verifiedChild(_ pid: pid_t) -> Bool {
        var guest: SecCode?
        var code: SecStaticCode?
        let attributes = [kSecGuestAttributePid as String: pid] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest,
              SecCodeCopyStaticCode(guest, [], &code) == errSecSuccess, let code,
              signedByBitwarden(code) else { return false }
        return SecCodeCheckValidity(guest, [], nil) == errSecSuccess
    }

    /// Four-byte native-endian length and UTF-8 JSON, as used by WebExtension
    /// native messaging on macOS. Reject unrelated commands and never log frames.
    static let limit = 1_048_576

    static func frame(_ message: Any) -> Data? {
        guard let object = message as? [String: Any], object["type"] as? String == "bitwarden-ipc-message",
              let body = object["message"] as? [String: Any],
              let destination = body["destination"] as? String, ["DesktopMain", "DesktopRenderer"].contains(destination),
              let payload = body["payload"] as? [UInt8], payload.count <= limit else { return nil }
        var fields: [String: Any] = ["destination": destination, "payload": payload]
        fields["topic"] = body["topic"]
        let clean: [String: Any] = ["type": "bitwarden-ipc-message", "message": fields]
        guard JSONSerialization.isValidJSONObject(clean), let data = try? JSONSerialization.data(withJSONObject: clean),
              data.count <= limit else { return nil }
        var size = UInt32(data.count)
        var frame = withUnsafeBytes(of: &size) { Data($0) }
        frame.append(data)
        return frame
    }

    /// Retain both ends until disconnect, then close them even on a failed launch.
    struct Endpoint {
        let input: FileHandle
        let output: FileHandle
        let stop: () -> Void

        static func launch() throws -> Self {
            let toDesktop = Pipe(), fromDesktop = Pipe()
            let input = toDesktop.fileHandleForWriting
            guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw CocoaError(.fileWriteUnknown) }
            var actions: posix_spawn_file_actions_t?
            var attributes: posix_spawnattr_t?
            guard posix_spawn_file_actions_init(&actions) == 0 else { throw CocoaError(.fileWriteUnknown) }
            defer { posix_spawn_file_actions_destroy(&actions) }
            guard posix_spawnattr_init(&attributes) == 0 else { throw CocoaError(.fileWriteUnknown) }
            defer { posix_spawnattr_destroy(&attributes) }
            let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_SETSIGMASK)
            var mask = sigset_t()
            guard posix_spawnattr_setflags(&attributes, flags) == 0,
                  posix_spawnattr_setsigmask(&attributes, &mask) == 0,
                  posix_spawn_file_actions_adddup2(&actions, toDesktop.fileHandleForReading.fileDescriptor, STDIN_FILENO) == 0,
                  posix_spawn_file_actions_adddup2(&actions, fromDesktop.fileHandleForWriting.fileDescriptor, STDOUT_FILENO) == 0,
                  posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0) == 0,
                  posix_spawn_file_actions_addchdir_np(&actions, executable.deletingLastPathComponent().path) == 0
            else { throw CocoaError(.fileWriteUnknown) }
            // Firefox WebExtension protocol: the registered manifest and the verified add-on ID.
            let args = [executable.path, manifest.path, addonID].map { strdup($0) } + [nil]
            let environment = ["HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(), "PATH": "/usr/bin:/bin"]
            let env = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
            defer { (args + env).forEach { free($0) } }
            var child: pid_t = 0
            guard posix_spawn(&child, executable.path, &actions, &attributes, args, env) == 0, child > 0 else {
                throw CocoaError(.executableNotLoadable)
            }
            let pid = child
            try? toDesktop.fileHandleForReading.close()
            try? fromDesktop.fileHandleForWriting.close()
            guard verifiedChild(pid), kill(pid, SIGCONT) == 0 else {
                kill(pid, SIGKILL)
                reap(pid)
                throw CocoaError(.executableNotLoadable)
            }
            return Self(input: input, output: fromDesktop.fileHandleForReading) {
                // This connector belongs to a single port. Do not wait on the UI
                // thread or leave a blocked reader behind after the trial closes.
                kill(pid, SIGTERM)
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                    if waitpid(pid, nil, WNOHANG) == 0 {
                        kill(pid, SIGKILL)
                        reap(pid)
                    }
                }
            }
        }

        private static func reap(_ pid: pid_t) {
            while waitpid(pid, nil, 0) == -1 && errno == EINTR {}
        }
    }

    struct Reader {
        private var buffer = Data()

        mutating func receive(_ data: Data) throws -> [[String: Any]] {
            buffer.append(data)
            var messages: [[String: Any]] = []
            while buffer.count >= 4 {
                let count = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
                guard count > 0, count <= limit else { throw CocoaError(.fileReadCorruptFile) }
                guard buffer.count >= 4 + count else { break }
                let bytes = buffer.dropFirst(4).prefix(count)
                guard let message = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                buffer.removeFirst(4 + count)
                if message["command"] as? String == "connected" {
                    messages.append(["command": "connected"])
                } else if let type = message["type"] as? String,
                          type == "bitwarden-ipc-message" || type == "forwarded-bitwarden-ipc-message" {
                    messages.append(message)
                }
            }
            return messages
        }
    }
}

/// A single trial-owned port. The extension and Desktop conduct authentication;
/// Pcode doesn't request an unlock, handle a password or know any CLI session.
@available(macOS 15.4, *)
@MainActor
final class PCodeBitwardenDesktopLink: ObservableObject {
    enum State: String {
        case waiting = "Waiting for Desktop"
        case connected = "Desktop connected"
        case unavailable = "Desktop unavailable"
    }

    @Published private(set) var state = State.waiting
    private weak var context: WKWebExtensionContext?
    private var port: WKWebExtension.MessagePort?
    private var endpoint: PCodeBitwardenDesktop.Endpoint?
    private var reader = PCodeBitwardenDesktop.Reader()
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var pending = Data()
    private let verify: @Sendable () -> Bool
    private let launch: () throws -> PCodeBitwardenDesktop.Endpoint

    init(verify: @escaping @Sendable () -> Bool = { PCodeBitwardenDesktop.isRegistered() },
         launch: @escaping () throws -> PCodeBitwardenDesktop.Endpoint = PCodeBitwardenDesktop.Endpoint.launch) {
        self.verify = verify
        self.launch = launch
    }

    func bind(_ context: WKWebExtensionContext) { self.context = context }

    func connect(_ candidate: WKWebExtension.MessagePort, from source: WKWebExtensionContext) async throws {
        let unavailable = PCodeBrowserExtensions.error(PCodeBrowserExtensions.nativeHostMissing)
        guard source === context, source.hasPermission(.nativeMessaging),
              candidate.applicationIdentifier == PCodeBitwardenDesktop.name,
              !candidate.isDisconnected, port == nil else { throw unavailable }
        port = candidate
        candidate.disconnectHandler = { [weak self, weak candidate] _ in
            guard let self, let candidate, self.port === candidate else { return }
            self.disconnect()
        }
        let verify = verify
        let ok = await Task.detached { verify() }.value
        guard ok, isCurrent(candidate), !Task.isCancelled else {
            if port === candidate { disconnect() }
            throw unavailable
        }
        let channel: PCodeBitwardenDesktop.Endpoint
        do {
            channel = try launch()
        } catch {
            disconnect()
            throw unavailable
        }
        endpoint = channel
        let writeFD = channel.input.fileDescriptor
        guard fcntl(writeFD, F_SETFL, O_NONBLOCK) != -1 else {
            disconnect()
            throw unavailable
        }
        let output = DispatchSource.makeWriteSource(fileDescriptor: writeFD, queue: .main)
        output.setEventHandler { [weak self, weak candidate] in
            guard let self, let candidate, self.port === candidate else { return }
            guard self.isCurrent(candidate) else { self.disconnect(); return }
            let count = self.pending.withUnsafeBytes { Darwin.write(writeFD, $0.baseAddress, $0.count) }
            if count < 0 && (errno == EINTR || errno == EAGAIN) { return }
            guard count > 0 else { self.disconnect(); return }
            self.pending.removeFirst(count)
            if self.pending.isEmpty { self.writeSource?.suspend() }
        }
        output.setCancelHandler { try? channel.input.close() }
        writeSource = output // suspended exactly while pending is empty
        candidate.messageHandler = { [weak self, weak candidate] message, error in
            guard let self, let candidate, self.port === candidate else { return }
            guard error == nil, self.isCurrent(candidate), let message,
                  let bytes = PCodeBitwardenDesktop.frame(message),
                  self.pending.count + bytes.count <= 2 * PCodeBitwardenDesktop.limit else {
                self.disconnect()
                return
            }
            let wasEmpty = self.pending.isEmpty
            self.pending.append(bytes)
            if wasEmpty { self.writeSource?.resume() }
        }
        // FileHandle.read(upToCount:) waits for the entire requested length on
        // macOS pipes. This is a live stream: deliver even a short hello immediately.
        let fd = channel.output.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else {
            disconnect()
            throw unavailable
        }
        let input = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        input.setEventHandler { [weak self, weak candidate] in
            guard let self, let candidate, self.port === candidate else { return }
            var bytes = Data(count: 64 * 1024)
            let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 && (errno == EINTR || errno == EAGAIN) { return }
            guard count > 0 else { self.disconnect(); return }
            bytes.count = count
            self.receive(bytes, for: candidate)
        }
        input.setCancelHandler { try? channel.output.close() }
        readSource = input
        input.resume()
    }

    private func isCurrent(_ candidate: WKWebExtension.MessagePort) -> Bool {
        port === candidate && !candidate.isDisconnected && context?.isLoaded == true
            && context?.hasPermission(.nativeMessaging) == true
    }

    private func receive(_ data: Data, for candidate: WKWebExtension.MessagePort) {
        guard !data.isEmpty, isCurrent(candidate), let messages = try? reader.receive(data) else {
            disconnect()
            return
        }
        for message in messages {
            if message["command"] as? String == "connected" { state = .connected }
            candidate.sendMessage(message) { [weak self, weak candidate] error in
                guard error != nil, let self, let candidate, self.port === candidate else { return }
                self.disconnect()
            }
        }
    }

    private func disconnect() {
        let previous = port
        port = nil
        previous?.messageHandler = nil
        previous?.disconnectHandler = nil
        previous?.disconnect()
        if let channel = endpoint {
            endpoint = nil
            readSource?.cancel()
            readSource = nil
            writeSource?.cancel()
            if pending.isEmpty { writeSource?.resume() }
            writeSource = nil
            channel.stop()
        }
        pending = Data()
        reader = PCodeBitwardenDesktop.Reader()
        state = .unavailable
    }

    func stop() {
        context = nil
        disconnect()
    }
}
