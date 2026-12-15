import AppKit
import Foundation
import WebKit

extension PCodeBrowserTab {
    // MARK: - Login Forms

    /// Which sign-in fields the page currently shows. Booleans only; never field values.
    struct LoginFormShape: Equatable {
        /// `location.origin` / `location.href` as the loaded document reports them. Unlike
        /// `webView.url`, these don't jump ahead to a navigation that has only started.
        var origin: String = ""
        var href: String = ""
        var targetID: String = ""
        var username = false
        var password = false
        var otp = false
        /// The document's `self.origin` is opaque or differs from `location.origin` (a sandboxed
        /// frame or a CSP-sandbox page). Such a document is never a fill target.
        var opaqueOrigin = false

        var isAuthWall: Bool { password || otp }
        var hasFillableFields: Bool { username || password || otp }
        var isFillable: Bool { hasFillableFields && !opaqueOrigin }

        /// The document's own URL, when it is a real http(s) page.
        var pageURL: URL? {
            guard origin != "null", !origin.isEmpty, let url = URL(string: href),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? "")
            else { return nil }
            return url
        }
    }

    func describeLoginForm() async -> LoginFormShape {
        let raw = await evalBridge(
            "window.__pcodeBrowser ? window.__pcodeBrowser.describeLoginForm() : {ok: false}",
            arguments: [:]
        )
        guard (raw["ok"] as? Bool) == true else { return LoginFormShape() }
        return LoginFormShape(
            origin: (raw["origin"] as? String) ?? "",
            href: (raw["href"] as? String) ?? "",
            targetID: (raw["targetID"] as? String) ?? "",
            username: (raw["username"] as? Bool) ?? false,
            password: (raw["password"] as? Bool) ?? false,
            otp: (raw["otp"] as? Bool) ?? false,
            // Fail closed: a bridge that doesn't say its origin is real counts as opaque.
            opaqueOrigin: (raw["opaque"] as? Bool) ?? true
        )
    }

    /// What trust checks judge the shown document by: the URL it committed at (never a
    /// provisional one), or for a `blob:` / `about:` document the origin it carries or
    /// inherited. Nil when nothing has committed.
    func currentTrustURL() async -> URL? {
        guard !isClosed, let url = committedURL, url.scheme != nil else { return nil }
        guard url.scheme?.lowercased() == "about" else { return PCodeBrowserTrust.trustURL(for: url) }
        // `about:blank` inherits its creator's origin, which only the document knows.
        let raw = await evalBridge("location.origin", arguments: [:], in: nil, timeoutSeconds: 2)
        guard !isClosed else { return nil }
        guard committedURL == url else { return committedURL.map { PCodeBrowserTrust.trustURL(for: $0) } }
        let origin = (raw["value"] as? String).flatMap { $0 == "null" ? nil : URL(string: $0) }
        return PCodeBrowserTrust.trustURL(for: url, origin: origin)
    }

    /// Wait for a click-triggered navigation or SPA render to settle before looking for a form.
    /// A trusted-sites prompt the navigation raised is waited out first (the user may take a
    /// while), and so is the load the user allowed, including redirects that prompt again.
    func waitForPageToSettle() async {
        // A restored page held for extensions hasn't started yet (bounded by its timeout).
        while !isClosed, let wait = extensionWait { await wait.value }
        try? await Task.sleep(nanoseconds: 300_000_000)
        var rounds = 0
        repeat {
            while !isClosed && pendingNavigationChecks > 0 {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            for _ in 0..<50 where !isClosed && _webView?.isLoading == true {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            rounds += 1
        } while !isClosed && pendingNavigationChecks > 0 && rounds < 10
    }

    /// Injects a credential into the loaded page. The bridge refuses unless `location.origin`
    /// still equals `origin`. Secrets go straight into the call and are never stored.
    func injectCredentials(
        origin: String, secret: PCodeCredentialSecret, expectedURL: String? = nil, expectedTarget: String? = nil
    ) async -> [String: Any] {
        protectCredentialDiagnostics()
        return await evalBridge(
            "window.__pcodeBrowser ? window.__pcodeBrowser.fillCredentials(origin, username, password, totp, undefined, expectedURL, expectedTarget) : {ok: false, error: 'Browser bridge not ready.'}",
            arguments: [
                "origin": origin,
                "expectedURL": expectedURL ?? "",
                "expectedTarget": expectedTarget ?? "",
                "username": secret.username,
                "password": secret.password,
                "totp": secret.totp,
            ]
        )
    }

    func refreshLoginFormState() async {
        let form = await describeLoginForm()
        if form.isFillable {
            pageHasLoginForm = true
            return
        }
        if form.opaqueOrigin {
            pageHasLoginForm = false
            return
        }
        pageHasLoginForm = await bestEmbeddedLoginFrame() != nil
    }

    // MARK: - Embedded Login Frames

    /// A subframe document that registered itself. `frameInfo` and `origin` come from the
    /// `WKScriptMessage` WebKit delivered, never from anything the page said.
    struct RegisteredFrame {
        let frameInfo: WKFrameInfo
        /// `WKFrameInfo.securityOrigin` as `scheme://host[:port]`.
        let origin: String
        let order: Int
        /// Its last describe timed out (say, WebKit suspended a hidden frame). Evicted first.
        var unresponsive = false
    }

    /// A subframe that shows sign-in fields, as described just now.
    struct EmbeddedLoginFrame {
        /// The frame document's bridge token; a fill refuses once another document replaced it.
        let token: String
        let frameInfo: WKFrameInfo
        /// WebKit's security origin for the frame document (`scheme://host[:port]`).
        let origin: String
        /// Origin-only URL built from that security origin. Vault items are matched against
        /// this, never against the top page.
        let pageURL: URL
        let shape: LoginFormShape
        let width: Double
        let height: Double
        /// A fill target intersects the top-level viewport.
        let isVisible: Bool

        var host: String { pageURL.host?.lowercased() ?? "" }

        var candidate: PCodeLoginFrameSelector.Candidate {
            PCodeLoginFrameSelector.Candidate(
                isMainFrame: false,
                hasFillableFields: shape.hasFillableFields,
                isVisible: isVisible,
                width: width,
                height: height
            )
        }
    }

    func handleFrameMessage(_ message: WKScriptMessage) {
        // Popups share this configuration (and handler); only frames of this tab's view count.
        guard let view = _webView, message.webView === view, !message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any],
              let token = body["token"] as? String,
              Self.isFrameToken(token)
        else { return }
        let origin = message.frameInfo.securityOrigin
        guard let originString = Self.originString(scheme: origin.protocol, host: origin.host, port: origin.port)
        else { return }
        frameRegistrationCount += 1
        registeredFrames[token] = RegisteredFrame(
            frameInfo: message.frameInfo,
            origin: originString,
            order: frameRegistrationCount
        )
        if registeredFrames.count > Self.maxRegisteredFrames {
            // Frames that stopped answering go first, so a page can't push out a live login
            // frame by stacking up suspended ones.
            let byOrder: ((key: String, value: RegisteredFrame), (key: String, value: RegisteredFrame)) -> Bool = {
                $0.value.order < $1.value.order
            }
            let victim = registeredFrames.filter { $0.value.unresponsive }.min(by: byOrder)?.key
                ?? registeredFrames.min(by: byOrder)?.key
            if let victim {
                registeredFrames.removeValue(forKey: victim)
            }
        }
    }

    /// Forgets every subframe registration. Called when the main frame commits a new document.
    func clearFrameRegistry() {
        registeredFrames.removeAll()
    }

    /// Number of subframe documents currently registered (for tests).
    var registeredFrameCount: Int { registeredFrames.count }

    nonisolated static func isFrameToken(_ token: String) -> Bool {
        token.count == 32 && token.allSatisfy { $0.isHexDigit && ($0.isNumber || $0.isLowercase) }
    }

    /// `scheme://host[:port]` the way `location.origin` spells it, for http(s) origins only.
    nonisolated static func originString(scheme: String, host: String, port: Int) -> String? {
        let scheme = scheme.lowercased()
        guard scheme == "http" || scheme == "https", !host.isEmpty else { return nil }
        var host = host.lowercased()
        if host.contains(":") && !host.hasPrefix("[") {
            host = "[\(host)]"
        }
        let defaultPort = scheme == "https" ? 443 : 80
        let portPart = (port == 0 || port == defaultPort) ? "" : ":\(port)"
        return "\(scheme)://\(host)\(portPart)"
    }

    /// Collects parallel frame descriptions until all answered, the deadline passed, the
    /// caller moved on, or the task was cancelled, whichever comes first.
    @MainActor
    private final class FrameDescribeCollector {
        var results: [Int: EmbeddedLoginFrame] = [:]
        var remaining: Int
        var continuation: CheckedContinuation<Void, Never>?
        private(set) var isFinished = false

        init(count: Int) {
            remaining = count
        }

        func deliver(_ frame: EmbeddedLoginFrame?, at index: Int) {
            guard !isFinished else { return }
            if let frame { results[index] = frame }
            remaining -= 1
            if remaining <= 0 { finish() }
        }

        func finish() {
            guard !isFinished else { return }
            isFinished = true
            continuation?.resume()
            continuation = nil
        }
    }

    /// Every registered subframe that still answers, described in its current document.
    ///
    /// Frames are asked in parallel, and the whole pass ends after `deadlineSeconds` even if a
    /// frame never answers (WebKit can suspend a hidden frame's event loop). It also ends early
    /// once `isCurrent` turns false (the user moved on) or the calling task is cancelled.
    func describeEmbeddedLoginFrames(
        deadlineSeconds: Double = PCodeBrowserTab.frameEnumerationDeadlineSeconds,
        isCurrent: @escaping @MainActor () -> Bool = { true }
    ) async -> [EmbeddedLoginFrame] {
        guard !isClosed, isCurrent(), !Task.isCancelled else { return [] }
        let ordered = registeredFrames.sorted { $0.value.order < $1.value.order }
        guard !ordered.isEmpty else { return [] }
        let collector = FrameDescribeCollector(count: ordered.count)
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                // Cancellation may already have finished the collector; never wait then.
                if collector.isFinished {
                    cont.resume()
                    return
                }
                collector.continuation = cont
                for (index, (token, entry)) in ordered.enumerated() {
                    Task { @MainActor [weak self] in
                        let frame = await self?.describeFrame(
                            registeredAs: token,
                            entry: entry,
                            timeoutSeconds: deadlineSeconds
                        )
                        collector.deliver(frame, at: index)
                    }
                }
                let deadline = Date().addingTimeInterval(deadlineSeconds)
                Task { @MainActor [weak self] in
                    while !collector.isFinished {
                        if (self?.isClosed ?? true) || !isCurrent() || Date() >= deadline {
                            collector.finish()
                            return
                        }
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in collector.finish() }
        }
        guard !isClosed, isCurrent(), !Task.isCancelled else { return [] }
        var seen = Set<String>()
        var frames: [EmbeddedLoginFrame] = []
        for index in ordered.indices {
            guard let frame = collector.results[index] else { continue }
            if seen.insert(frame.token).inserted {
                frames.append(frame)
            }
        }
        return frames
    }

    /// The best subframe to fill when the main frame has nothing (see `PCodeLoginFrameSelector`).
    func bestEmbeddedLoginFrame(isCurrent: @escaping @MainActor () -> Bool = { true }) async -> EmbeddedLoginFrame? {
        let frames = await describeEmbeddedLoginFrames(isCurrent: isCurrent)
        guard let index = PCodeLoginFrameSelector.pick(frames.map(\.candidate)) else { return nil }
        return frames[index]
    }

    /// Describes the frame again, only if it still shows the same document.
    func redescribe(_ frame: EmbeddedLoginFrame) async -> EmbeddedLoginFrame? {
        guard let entry = registeredFrames[frame.token],
              let current = await describeFrame(
                  registeredAs: frame.token,
                  entry: entry,
                  timeoutSeconds: Self.frameDescribeTimeoutSeconds
              ),
              current.token == frame.token
        else { return nil }
        return current
    }

    private func describeFrame(
        registeredAs token: String,
        entry: RegisteredFrame,
        timeoutSeconds: Double
    ) async -> EmbeddedLoginFrame? {
        // WebKit can suspend a hidden cross-origin frame's event loop, and then this call never
        // returns. A frame that doesn't answer in time is skipped (but kept for next time, and
        // evicted before live frames when the registry is full).
        let raw = await evalBridge(
            "window.__pcodeBrowser && window.__pcodeBrowser.describeFrame ? await window.__pcodeBrowser.describeFrame() : {ok: false}",
            arguments: [:],
            in: entry.frameInfo,
            timeoutSeconds: timeoutSeconds
        )
        if (raw["timed_out"] as? Bool) == true {
            registeredFrames[token]?.unresponsive = true
            return nil
        }
        registeredFrames[token]?.unresponsive = false
        guard (raw["ok"] as? Bool) == true, let answered = raw["token"] as? String else {
            // The frame is gone (removed, or its page navigated away). A sandboxed document
            // answers `{ok: false}` without an error and is simply never a fill target.
            if raw["error"] != nil { registeredFrames.removeValue(forKey: token) }
            return nil
        }
        // The frame now shows another document: trust only that document's own registration.
        if answered != token {
            registeredFrames.removeValue(forKey: token)
        }
        guard let current = registeredFrames[answered],
              (raw["origin"] as? String) == current.origin,
              let pageURL = URL(string: current.origin + "/")
        else { return nil }
        return EmbeddedLoginFrame(
            token: answered,
            frameInfo: current.frameInfo,
            origin: current.origin,
            pageURL: pageURL,
            shape: LoginFormShape(
                origin: current.origin,
                // The bridge sends only the origin; the frame's full URL never leaves the page.
                href: pageURL.absoluteString,
                targetID: (raw["targetID"] as? String) ?? "",
                username: (raw["username"] as? Bool) ?? false,
                password: (raw["password"] as? Bool) ?? false,
                otp: (raw["otp"] as? Bool) ?? false
            ),
            width: (raw["width"] as? Double) ?? 0,
            height: (raw["height"] as? Double) ?? 0,
            isVisible: (raw["visible"] as? Bool) ?? false
        )
    }

    /// Injects a credential into an embedded frame. The bridge there refuses unless it is still
    /// the same document (`token`) on the same origin. Secrets are never stored.
    func injectCredentials(into frame: EmbeddedLoginFrame, secret: PCodeCredentialSecret) async -> [String: Any] {
        protectCredentialDiagnostics()
        return await evalBridge(
            "window.__pcodeBrowser ? window.__pcodeBrowser.fillCredentials(origin, username, password, totp, token, undefined, expectedTarget) : {ok: false, error: 'Browser bridge not ready.'}",
            arguments: [
                "origin": frame.origin,
                "token": frame.token,
                "expectedTarget": frame.shape.targetID,
                "username": secret.username,
                "password": secret.password,
                "totp": secret.totp,
            ],
            in: frame.frameInfo
        )
    }

    static let closedResult: [String: Any] = ["ok": false, "error": "The browser tab was closed."]
    private static let frameDescribeTimeoutSeconds: Double = 2
    /// Overall budget for describing every registered frame (they're asked in parallel).
    static let frameEnumerationDeadlineSeconds: Double = 2

    /// `evalBridge`, but gives up after `timeoutSeconds` with `{ok: false, timed_out: true}`.
    /// The script keeps running in the page; only the wait ends.
    func evalBridge(
        _ body: String,
        arguments: [String: Any],
        in frame: WKFrameInfo?,
        timeoutSeconds: Double
    ) async -> [String: Any] {
        final class Once {
            var done = false
        }
        let once = Once()
        return await withCheckedContinuation { (cont: CheckedContinuation<[String: Any], Never>) in
            Task { @MainActor in
                let result = await self.evalBridge(body, arguments: arguments, in: frame)
                guard !once.done else { return }
                once.done = true
                cont.resume(returning: result)
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                guard !once.done else { return }
                once.done = true
                cont.resume(returning: ["ok": false, "timed_out": true])
            }
        }
    }

    /// Runs `body` in the agent content world of the main frame, or of `frame`.
    func evalBridge(_ body: String, arguments: [String: Any], in frame: WKFrameInfo? = nil) async -> [String: Any] {
        guard !isClosed else { return Self.closedResult }
        let view = webView
        do {
            let raw = try await view.callAsyncJavaScript(
                "return (\(body));",
                arguments: arguments,
                in: frame,
                contentWorld: PCodeInspectorBrowserStore.agentWorld
            )
            if var dict = raw as? [String: Any] {
                if let err = dict["error"] as? String {
                    dict["error"] = PCodeInspectorBrowserStore.sanitizeAgentText(err)
                }
                return dict
            }
            return ["ok": true, "value": raw ?? NSNull()]
        } catch {
            return [
                "ok": false,
                "error": PCodeInspectorBrowserStore.sanitizeAgentText("Browser script error: \(error.localizedDescription)"),
            ]
        }
    }
}

/// Picks which frame the Fill button targets: the main frame whenever it has sign-in fields,
/// otherwise the largest visible subframe big enough to hold a login form.
enum PCodeLoginFrameSelector {
    static let minimumWidth: Double = 200
    static let minimumHeight: Double = 100

    struct Candidate: Equatable {
        var isMainFrame: Bool
        var hasFillableFields: Bool
        var isVisible: Bool
        var width: Double
        var height: Double
    }

    static func qualifies(_ candidate: Candidate) -> Bool {
        guard candidate.hasFillableFields else { return false }
        if candidate.isMainFrame { return true }
        return candidate.isVisible && candidate.width >= minimumWidth && candidate.height >= minimumHeight
    }

    /// Index of the frame to fill, or nil when none qualifies.
    static func pick(_ candidates: [Candidate]) -> Int? {
        if let main = candidates.firstIndex(where: { $0.isMainFrame && qualifies($0) }) {
            return main
        }
        var best: Int?
        for (index, candidate) in candidates.enumerated() where !candidate.isMainFrame && qualifies(candidate) {
            if let current = best, candidates[current].width * candidates[current].height >= candidate.width * candidate.height {
                continue
            }
            best = index
        }
        return best
    }
}
