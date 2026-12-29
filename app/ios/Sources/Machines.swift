import Foundation
import Observation

/// What the phone knows of a computer, and what its mark says. Only `connected` is green:
/// that is the one computer the app can control right now.
enum MachineState: Equatable {
    case connected
    /// Connected, but what is on screen may be from before.
    case updating
    case connecting
    case reconnecting
    /// It answered a check, and the app is connected to another one.
    case available
    case checking
    case unreachable(String)
    case refused
    case incompatible
    case unknown

    var title: String {
        switch self {
        case .connected: "Connected"
        case .updating: "Updating"
        case .connecting: "Connecting"
        case .reconnecting: "Reconnecting"
        case .available: "Available"
        case .checking: "Checking"
        case .unreachable: "Can't be reached"
        case .refused: "Needs a new code"
        case .incompatible: "Needs an update"
        case .unknown: "Not checked"
        }
    }

    /// What the user can do about it.
    var advice: String? {
        switch self {
        case .unreachable(let reason): reason
        case .refused: "On that Mac, open Pcode's Settings, then Phone, and scan the code there."
        case .incompatible: "This app and that computer's pcode are too far apart. Update both."
        default: nil
        }
    }
}

/// When each computer last answered, and how checks of those not connected to went.
@MainActor @Observable
final class Machines {
    enum Check: Equatable {
        case answered
        case refused
        case failed(String)
    }

    private static let key = "lastSeen"

    private(set) var lastSeen: [UUID: Date]
    /// How long the last answer took, in milliseconds.
    private(set) var latency: [UUID: Int] = [:]
    private(set) var checks: [UUID: Check] = [:]
    /// Those being asked now.
    private(set) var asking: Set<UUID> = []
    private let defaults: UserDefaults
    /// Changes when the results so far are dropped, and with them those still to come.
    private var round = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.dictionary(forKey: Self.key) as? [String: Double] ?? [:]
        lastSeen = Dictionary(uniqueKeysWithValues: saved.compactMap { id, time in
            UUID(uuidString: id).map { ($0, Date(timeIntervalSince1970: time)) }
        })
    }

    /// The computer answered, with proof that it is the one the phone knows.
    func heard(from id: UUID, after milliseconds: Int? = nil, at date: Date = .now) {
        lastSeen[id] = date
        if let milliseconds { latency[id] = milliseconds }
        defaults.set(
            Dictionary(uniqueKeysWithValues: lastSeen.map { ($0.uuidString, $1.timeIntervalSince1970) }),
            forKey: Self.key)
    }

    func check(_ server: Server) async {
        await asking(server.id) {
            let asked = round
            let (check, milliseconds) = await Self.ask(server)
            // The sheet closed meanwhile, or the computer was removed.
            guard !Task.isCancelled, asked == round else { return }
            checks[server.id] = check
            if check == .answered { heard(from: server.id, after: milliseconds) }
        }
    }

    /// Show `id` as being asked while `work` runs. Once at a time.
    func asking(_ id: UUID, _ work: () async -> Void) async {
        guard asking.insert(id).inserted else { return }
        await work()
        asking.remove(id)
    }

    /// Nothing is checked in the background, so an old result says nothing.
    func forgetChecks() {
        round += 1
        checks = [:]
        latency = [:]
    }

    func forget(_ id: UUID) {
        round += 1
        lastSeen[id] = nil
        latency[id] = nil
        checks[id] = nil
        defaults.set(
            Dictionary(uniqueKeysWithValues: lastSeen.map { ($0.uuidString, $1.timeIntervalSince1970) }),
            forKey: Self.key)
    }

    /// The state of a computer the app is not connected to.
    func state(of id: UUID) -> MachineState {
        switch checks[id] {
        case .answered: .available
        case .refused: .refused
        case .failed(let reason): .unreachable(reason)
        case nil: asking.contains(id) ? .checking : .unknown
        }
    }

    // MARK: Asking

    /// Asks at every address at once, which takes as long as the best of them.
    private static func ask(_ server: Server) async -> (Check, Int) {
        await withTaskGroup(of: (Check, Int).self) { group in
            for address in server.addresses { group.addTask { await ask(address, of: server) } }
            var last = (Check.failed(NoAnswer.other), 0)
            for await answer in group {
                if answer.0 == .answered {
                    group.cancelAll()
                    return answer
                }
                if last.0 != .refused { last = answer }
            }
            return last
        }
    }

    /// Asks without saying who this is. The answer proves which computer it is, and starts
    /// nothing there (`_screen` in `src/pcode/mobile.py`).
    static func ask(_ address: URL, of server: Server) async -> (Check, Int) {
        let start = ContinuousClock.now
        let challenge = UUID().uuidString
        guard var parts = URLComponents(url: address, resolvingAgainstBaseURL: false) else {
            return (.failed(NoAnswer.other), 0)
        }
        parts.scheme = address.scheme == "wss" ? "https" : "http"
        guard let url = parts.url else { return (.failed(NoAnswer.other), 0) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        request.setValue(challenge, forHTTPHeaderField: "X-Pcode-Identity")
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            let answer = String(decoding: data.prefix(200), as: UTF8.self)
            let check = read(answer, to: challenge, computer: server.access.computer)
            if server.hasRelay, case .failed = check { return (.failed(NoAnswer.absent), 0) }
            return (check, milliseconds(since: start))
        } catch {
            return (.failed(NoAnswer.reason(for: error, hasRelay: server.hasRelay)), 0)
        }
    }

    nonisolated static func read(_ answer: String, to challenge: String, computer: String) -> Check {
        // `REFUSAL` in `src/pcode/mobile_network.py`.
        let refusal = "This phone isn't connected to pcode here."
        guard answer.hasPrefix(refusal) else { return .failed(NoAnswer.notPcode) }
        let given = answer.dropFirst(refusal.count).trimmingCharacters(in: .whitespacesAndNewlines)
        let check = Data("pcode mobile check\n\(challenge)".utf8)
        return PhoneKey.isSigned(check, given, by: computer) ? .answered : .refused
    }

    nonisolated static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        Int((ContinuousClock.now - start) / .milliseconds(1))
    }
}

/// Why a computer did not answer, as far as the phone can tell, and what to do.
enum NoAnswer {
    static let silent = """
        It may be asleep or offline. Wake it, and check that Tailscale is on there and on this device.
        """
    static let notPcode = "Pcode isn't answering there. On that Mac, turn on Phone access in Pcode's Settings, under Phone."
    static let other = """
        Check that it is awake, that Tailscale is on there and on this phone, and that Phone \
        access is on in its Pcode Settings.
        """

    /// Of one that a relay reaches too, so Tailscale is not what is missing.
    static let absent = """
        It may be asleep or offline. Wake it, and check that it is online and that Phone access \
        is on in its Pcode Settings.
        """

    static func reason(for error: Error, hasRelay: Bool = false) -> String {
        switch (error as? URLError)?.code {
        case .notConnectedToInternet, .dataNotAllowed: "This device is offline."
        case _ where hasRelay: absent
        case .timedOut: silent
        case .cannotFindHost, .dnsLookupFailed: "This device can't find it. Turn on Tailscale on this device."
        // Something at its address refused, so the computer itself is up.
        case .cannotConnectToHost, .badServerResponse: notPcode
        default: other
        }
    }
}
