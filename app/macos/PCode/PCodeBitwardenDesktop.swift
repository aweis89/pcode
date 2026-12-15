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
    private static func signedByBitwarden(_ url: URL) -> Bool {
        let requirement = """
        anchor apple generic and identifier "com.bitwarden.desktop" and
        (certificate leaf[field.1.2.840.113635.100.6.1.9] exists or
        (certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists))
        """
        var code: SecStaticCode?
        var rule: SecRequirement?
        var info: CFDictionary?
        let flags = SecCSFlags()
        guard SecStaticCodeCreateWithPath(url as CFURL, flags, &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, flags, &rule) == errSecSuccess, let rule,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures), rule) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any] else { return false }
        return values[kSecCodeInfoTeamIdentifier as String] as? String == "LTZ2PFU5D6"
    }

    static func isRegistered() -> Bool {
        guard executable.resolvingSymlinksInPath().path == executable.path,
              let data = try? Data(contentsOf: manifest), authorizesAddon(data) else { return false }
        return signedByBitwarden(executable)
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
            let process = Process()
            let toDesktop = Pipe(), fromDesktop = Pipe()
            process.executableURL = executable
            // Standard Firefox WebExtension native-messaging arguments. The actual
            // add-on ID must match the extension authorized by the installed host.
            process.arguments = [manifest.path, addonID]
            process.environment = ["HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(), "PATH": "/usr/bin:/bin"]
            process.currentDirectoryURL = executable.deletingLastPathComponent()
            process.standardInput = toDesktop
            process.standardOutput = fromDesktop
            process.standardError = FileHandle.nullDevice
            let input = toDesktop.fileHandleForWriting
            guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw CocoaError(.fileWriteUnknown) }
            try process.run()
            return Self(input: input, output: fromDesktop.fileHandleForReading) {
                if process.isRunning { process.terminate() }
            }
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
    private let writer = DispatchQueue(label: "pcode.bitwarden-desktop.write")
    private var pendingBytes = 0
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
        candidate.messageHandler = { [weak self, weak candidate] message, error in
            guard let self, let candidate, self.port === candidate else { return }
            guard error == nil, self.isCurrent(candidate), let message,
                  let bytes = PCodeBitwardenDesktop.frame(message),
                  self.pendingBytes + bytes.count <= 2 * PCodeBitwardenDesktop.limit else {
                self.disconnect()
                return
            }
            self.write(bytes, to: channel.input, for: candidate)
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

    private func write(_ frame: Data, to handle: FileHandle, for candidate: WKWebExtension.MessagePort) {
        pendingBytes += frame.count
        writer.async { [weak self, weak candidate] in
            let success = (try? handle.write(contentsOf: frame)) != nil
            DispatchQueue.main.async {
                guard let self, let candidate, self.port === candidate else { return }
                self.pendingBytes -= frame.count
                if !success { self.disconnect() }
            }
        }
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
            channel.stop()
            let handle = channel.input
            writer.async { try? handle.close() }
        }
        pendingBytes = 0
        reader = PCodeBitwardenDesktop.Reader()
        state = .unavailable
    }

    func stop() {
        context = nil
        disconnect()
    }
}
