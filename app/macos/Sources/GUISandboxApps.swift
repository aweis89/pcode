import Foundation

/// An app as the user decides about it. Whether Pcode starts a copy or uses the one already
/// open is not part of the question: either way the agent acts with what the app has.
struct GUISandboxApp: Equatable {
    let name: String
    /// Nil for a plain executable, which nothing identifies from one build to the next: it can
    /// be allowed for a session, but not for good.
    let bundleID: String?
    let path: String

    init(name: String, bundleID: String?, path: String) {
        self.name = name
        self.bundleID = bundleID
        self.path = path
    }

    init(_ target: GUILauncher.Target) {
        let app = target.appURL
        name = app?.deletingPathExtension().lastPathComponent ?? target.name
        bundleID = target.bundleID
        path = (app ?? target.url).path
    }

    /// What answers and rules are kept by.
    var key: String { bundleID.map(Self.key) ?? path }
    /// Launch Services ignores the case of a bundle ID.
    static func key(_ bundleID: String) -> String { bundleID.lowercased() }
}

/// What the user chose for one app in Settings, or with Always Allow.
struct GUISandboxAppRule: Codable, Equatable, Identifiable {
    enum Choice: String, Codable, CaseIterable, Identifiable {
        case allow, ask, deny

        var id: String { rawValue }
        var label: String {
            switch self {
            case .allow: "Allow"
            case .ask: "Ask"
            case .deny: "Deny"
            }
        }
    }

    let bundleID: String
    var name: String
    var choice: Choice

    var id: String { GUISandboxApp.key(bundleID) }
}

/// The user's answer to "Let the agent use this app?".
enum GUISandboxAnswer { case session, always, no }

/// A prompt about one app, and the actions waiting for its answer.
struct GUISandboxAppPrompt {
    let app: GUISandboxApp
    var waiters: [CheckedContinuation<Bool?, Never>] = []
}

extension GUISandbox {
    enum Decision: Equatable { case allowed, denied, declined, ask }

    /// The app's own rule comes first, then the setting for every app, then what the user
    /// answered in this session.
    static func decide(access: Access, rule: GUISandboxAppRule.Choice?, answer: Bool?) -> Decision {
        switch (access, rule) {
        case (.off, _), (_, .deny): .denied
        case (_, .allow), (.allow, nil): .allowed
        case (_, .ask), (.ask, nil): answer.map { $0 ? .allowed : .declined } ?? .ask
        }
    }

    static func savedAppRules(_ defaults: UserDefaults) -> [GUISandboxAppRule] {
        defaults.data(forKey: appRulesKey).flatMap { try? JSONDecoder().decode([GUISandboxAppRule].self, from: $0) } ?? []
    }

    func decision(on app: GUISandboxApp, session: GUISandboxSession) -> Decision {
        Self.decide(
            access: access, rule: app.bundleID.flatMap { id in appRules.first { $0.id == GUISandboxApp.key(id) } }?.choice,
            answer: session.answers[app.key])
    }

    func setRule(_ choice: GUISandboxAppRule.Choice, bundleID: String, name: String) {
        let rule = GUISandboxAppRule(bundleID: bundleID, name: name, choice: choice)
        if let index = appRules.firstIndex(where: { $0.id == rule.id }) {
            appRules[index] = rule
        } else {
            appRules.append(rule)
        }
    }

    /// Allowed here, but macOS doesn't let Pcode control them yet. The others wait for the
    /// user's answer first, or need nothing.
    func appsMissingPermission() -> [GUISandboxAppRule.ID: GUISandboxPermission] {
        guard enabled else { return [:] }
        return appRules.filter { $0.choice == .allow }.reduce(into: [:]) { missing, rule in
            let permission = Self.control(rule.bundleID, name: rule.name)
            if !isGranted(permission) { missing[rule.id] = permission }
        }
    }

    func removeRule(_ id: GUISandboxAppRule.ID) { appRules.removeAll { $0.id == id } }

    /// Why `session` may not use `app`, asking the user if they haven't decided.
    func approve(_ app: GUISandboxApp, session: GUISandboxSession) async -> [String: Any]? {
        if decision(on: app, session: session) == .ask {
            _ = await ask(app, session: session)
            // The answer may have come long after the sandbox was turned off or the pane closed.
            guard isLive(session) else {
                return Self.failure(.disabled, "The GUI Sandbox is off, or this session closed.")
            }
        }
        switch decision(on: app, session: session) {
        case .allowed: return nil
        case .denied: return Self.failure(.denied, "The user doesn't let agents use \(app.name).")
        case .declined: return Self.failure(.declined, "The user declined \(app.name) for this session.")
        case .ask: return Self.failure(.unanswered, "The user hasn't said yet whether you may use \(app.name).")
        }
    }

    /// Ask once, however many actions arrive while the prompt shows: later ones for the same app
    /// wait for the same answer. Only an explicit "Don't Allow" sticks; a dismissed or replaced
    /// prompt (nil) asks again next time.
    private func ask(_ app: GUISandboxApp, session: GUISandboxSession) async -> Bool? {
        guard let request = session.requestApp else {
            session.answers[app.key] = true
            return true
        }
        // One question at a time: an answer must never count for another app.
        if let showing = session.prompt, showing.app.key != app.key { return nil }
        let first = session.prompt == nil
        return await withCheckedContinuation { continuation in
            if first { session.prompt = GUISandboxAppPrompt(app: app) }
            session.prompt?.waiters.append(continuation)
            guard first else { return }
            request(app) { [weak self, weak session] answer in
                guard let session, let prompt = session.prompt, prompt.app == app else { return }
                session.prompt = nil
                session.answers[app.key] = answer.map { $0 != .no }
                if answer == .always, let id = app.bundleID { self?.setRule(.allow, bundleID: id, name: app.name) }
                for waiter in prompt.waiters { waiter.resume(returning: answer.map { $0 != .no }) }
            }
        }
    }

    /// Settings changed under prompts still showing: take down those they answer.
    func settlePrompts() {
        for session in sessions.values {
            guard let app = session.prompt?.app else { continue }
            switch decision(on: app, session: session) {
            case .allowed: session.settlePrompt?(true)
            case .denied, .declined: session.settlePrompt?(nil)
            case .ask: break
            }
        }
    }
}
