import AppKit
import Foundation
import WebKit

extension PCodeInspectorBrowserStore {
    // MARK: - Password Manager Fill (user-initiated only)

    /// Toolbar / banner "Fill" button. Pauses the agent, then lists matching logins.
    /// Fill only makes sense on a loaded http(s) page; the toolbar button is disabled otherwise.
    var canFill: Bool {
        let lower = activeTab.currentURLString.lowercased()
        return !isFetchingCredentials && !credentialProviders.isEmpty
            && (lower.hasPrefix("http://") || lower.hasPrefix("https://"))
    }

    func beginFill(from provider: PCodeCredentialProviderKind) {
        guard canFill, credentialProviders.contains(provider) else { return }
        let tab = activeTab
        let expectedCommittedURL = tab.committedURL
        if isAgentAllowed(tab) {
            tab.beginAuthControl(
                reason: "Agent paused while you fill credentials. Submit the form, then click Resume Agent.",
                preserveHandoff: true
            )
            objectWillChange.send()
        }
        invalidateFill()
        isFetchingCredentials = true
        fillStatus = "Looking up logins in \(provider.displayName)…"
        let generation = fillGeneration
        Task { @MainActor [weak self] in
            await self?.lookUpCredentials(
                in: tab,
                provider: provider,
                generation: generation,
                expectedCommittedURL: expectedCommittedURL
            )
            if self?.fillGeneration == generation { self?.isFetchingCredentials = false }
        }
    }

    /// A handoff already shows the status inline. Unshared tabs need their own banner.
    var standaloneFillStatus: String? {
        activeTab.isWaitingForHuman || activeTab.isPausedByUser ? nil : fillStatus
    }

    func clearFillStatus() {
        fillStatus = nil
    }

    /// Picker click. Choosing a login the picker offered is the user's explicit confirmation,
    /// which is what an embedded frame from another site (or a parent-domain match) needs.
    func chooseCredential(_ item: PCodeCredentialItem) {
        guard let deadline = pickerDeadline, ContinuousClock.now < deadline else {
            expireCredentialChoices()
            return
        }
        guard credentialProviders.contains(item.provider), credentialChoices.contains(item),
              let service = pickerService, let pending = pendingFill,
              !isFetchingCredentials, let tab = tab(withID: pending.tabID) else { return }
        dismissCredentialChoices()
        isFetchingCredentials = true
        let generation = fillGeneration
        Task { @MainActor [weak self] in
            await self?.fill(item, target: pending, in: tab, generation: generation, confirmed: true, service: service)
            if self?.fillGeneration == generation { self?.isFetchingCredentials = false }
        }
    }

    func dismissCredentialChoices() {
        pickerExpiry?.cancel()
        pickerExpiry = nil
        pickerDeadline = nil
        pickerService = nil
        credentialChoices = []
        if fillStatus?.hasPrefix("Choose") == true {
            fillStatus = nil
        }
    }

    func expireCredentialChoices() {
        guard pickerService != nil else { return }
        invalidateFill()
        fillStatus = "Login selection expired. Click Fill again."
    }

    private func clearFillState() {
        dismissCredentialChoices()
        credentialConfirmation = nil
        credentialChoiceNotes = [:]
        fillStatus = nil
        pendingFill = nil
    }

    /// Clears fill state and stops any lookup or fill still running for it.
    func invalidateFill() {
        fillGeneration += 1
        isFetchingCredentials = false
        clearFillState()
    }

    /// Where a fill goes: the main document, or one embedded frame matched on its own origin.
    struct FillTarget {
        let tabID: UUID
        /// What vault items are matched against: the main document's URL, or the frame's
        /// WebKit security origin. Never the top page's URL for a frame.
        let url: URL
        let origin: String
        let targetID: String
        let frame: PCodeBrowserTab.EmbeddedLoginFrame?
        /// Host of the top document the frame is embedded in (the page's own host otherwise).
        var topHost: String = ""
        /// The top document's URL, for comparing scheme and port as well as host.
        var topURL: URL?

        var host: String { url.host?.lowercased() ?? "" }
        /// An embedded frame from another origin than the top page (scheme, host ignoring
        /// `www.`, and port). Never filled without the user confirming in the picker.
        var isCrossSite: Bool {
            guard frame != nil else { return false }
            guard let topURL else { return !PCodeCredentialMatcher.isSameSite(host, topHost) }
            return !PCodeCredentialMatcher.isSameSite(frame: url, top: topURL)
        }
        /// Names the host in status text and the picker.
        var label: String {
            guard frame != nil else { return host }
            return isCrossSite ? "\(host) (embedded in \(topHost))" : "\(host) (embedded)"
        }
        /// The picker's confirmation line for a fill that needs one.
        var confirmationPrompt: String {
            guard frame != nil else { return "Fill login for \(host)?" }
            return "Fill login for \(host) inside \(topHost)?"
        }
    }

    /// What Fill does with the logins that matched: nothing, fill one at once, or ask.
    struct FillPlan {
        enum Action: Equatable {
            case none
            case fill(PCodeCredentialItem)
            case choose
        }

        var action: Action = .none
        /// Picker contents, exact-host matches first.
        var choices: [PCodeCredentialItem] = []
        /// Confirmation line above the picker, when choosing also confirms the fill.
        var confirmation: String?
        /// Item id → note, for logins saved only for a parent domain of the frame's host
        /// or a bare shared-hosting suffix.
        var notes: [String: String] = [:]
    }

    /// Decides between filling at once and asking. The main frame fills a single match at once
    /// unless the vault entry only matched via a bare shared-hosting suffix (such as `vercel.app`
    /// or `github.io`), in which case it downgrades to `.choose` for one-click confirmation. An
    /// embedded frame fills at once only when it is on the same site as the top page, exactly one
    /// login is saved for the frame's exact host, and that match is not a bare shared-hosting
    /// suffix; a cross-site frame or parent-domain match always goes through the picker with a
    /// confirmation line. `remembered` is the login just filled on this host (an OTP step), used
    /// instead of `items`.
    nonisolated static func planFill(
        items: [PCodeCredentialItem],
        target: FillTarget,
        remembered: PCodeCredentialItem? = nil
    ) -> FillPlan {
        planFill(
            items: items,
            frameURL: target.frame?.pageURL,
            isCrossSite: target.isCrossSite,
            confirmationPrompt: target.confirmationPrompt,
            remembered: remembered,
            pageURL: target.url
        )
    }

    /// `planFill` on plain values: `frameURL` is the embedded frame's origin URL, nil for the
    /// main document. `pageURL` is the main document's URL when known.
    nonisolated static func planFill(
        items: [PCodeCredentialItem],
        frameURL: URL?,
        isCrossSite: Bool,
        confirmationPrompt: String,
        remembered: PCodeCredentialItem? = nil,
        pageURL: URL? = nil
    ) -> FillPlan {
        var candidates: [PCodeCredentialItem]
        if let remembered {
            candidates = [remembered]
        } else {
            candidates = items
        }
        guard let frameURL else {
            if let pageURL {
                candidates = candidates.filter { PCodeCredentialMatcher.matchesAny($0.urls, pageURL: pageURL) }
            }
            func bareSharedHostLabel(for item: PCodeCredentialItem) -> String? {
                if let pageURL {
                    guard !PCodeCredentialMatcher.matchesAnyForSilentAutofill(item.urls, pageURL: pageURL) else {
                        return nil
                    }
                    return item.urls
                        .first { PCodeCredentialMatcher.matches(itemURL: $0, pageURL: pageURL) }
                        .flatMap(PCodeCredentialMatcher.normalizedItemHost) ?? "a shared host"
                }
                let hasTenantMatch = item.urls.contains { raw in
                    guard let host = PCodeCredentialMatcher.normalizedItemHost(raw) else { return false }
                    return !PCodeDomainSuffix.isRegistryPublicSuffix(host)
                        && !PCodeDomainSuffix.isSharedHostingSuffix(host)
                }
                guard !hasTenantMatch else { return nil }
                return item.urls
                    .compactMap(PCodeCredentialMatcher.normalizedItemHost)
                    .first(where: PCodeDomainSuffix.isSharedHostingSuffix)
            }
            switch candidates.count {
            case 0: return FillPlan()
            case 1:
                let item = candidates[0]
                if let sharedHost = bareSharedHostLabel(for: item) {
                    let prompt: String
                    if let pageHost = pageURL?.host?.lowercased(), !pageHost.isEmpty {
                        prompt = "Fill login saved for \(sharedHost) into \(pageHost)?"
                    } else {
                        prompt = confirmationPrompt
                    }
                    return FillPlan(
                        action: .choose,
                        choices: candidates,
                        confirmation: prompt,
                        notes: [item.id: "Shared host match: saved for \(sharedHost)"]
                    )
                }
                return FillPlan(action: .fill(item))
            default:
                var notes: [String: String] = [:]
                for item in candidates {
                    if let sharedHost = bareSharedHostLabel(for: item) {
                        notes[item.id] = "Shared host match: saved for \(sharedHost)"
                    }
                }
                return FillPlan(action: .choose, choices: candidates, notes: notes)
            }
        }
        // Only logins that match the frame at all (the providers already filter, but the
        // remembered item and a test's list don't have to).
        candidates = candidates.filter { PCodeCredentialMatcher.matchesAny($0.urls, pageURL: frameURL) }
        guard !candidates.isEmpty else { return FillPlan() }
        let exact = candidates.filter { PCodeCredentialMatcher.matchesAnyExactHost($0.urls, pageURL: frameURL) }
        let parentOnly = candidates.filter { !PCodeCredentialMatcher.matchesAnyExactHost($0.urls, pageURL: frameURL) }
        if !isCrossSite, parentOnly.isEmpty, exact.count == 1,
           PCodeCredentialMatcher.matchesAnyForSilentAutofill(exact[0].urls, pageURL: frameURL) {
            return FillPlan(action: .fill(exact[0]))
        }
        var notes: [String: String] = [:]
        for item in parentOnly {
            let saved = item.urls
                .first { PCodeCredentialMatcher.matches(itemURL: $0, pageURL: frameURL) }
                .flatMap(PCodeCredentialMatcher.normalizedItemHost) ?? "a parent domain"
            notes[item.id] = "Subdomain match: saved for \(saved)"
        }
        for item in exact where !PCodeCredentialMatcher.matchesAnyForSilentAutofill(item.urls, pageURL: frameURL) {
            let saved = item.urls
                .first { PCodeCredentialMatcher.matches(itemURL: $0, pageURL: frameURL) }
                .flatMap(PCodeCredentialMatcher.normalizedItemHost) ?? "a shared host"
            notes[item.id] = "Shared host match: saved for \(saved)"
        }
        let hasBareSharedHost = exact.contains {
            !PCodeCredentialMatcher.matchesAnyForSilentAutofill($0.urls, pageURL: frameURL)
        }
        let needsConfirmation = isCrossSite || !parentOnly.isEmpty || hasBareSharedHost
        return FillPlan(
            action: .choose,
            choices: exact + parentOnly,
            confirmation: needsConfirmation ? confirmationPrompt : nil,
            notes: notes
        )
    }

    /// Picks the frame to fill: the main document when it shows sign-in fields, otherwise the
    /// largest visible embedded frame that does (Auth0 / Okta / Stripe-hosted forms).
    /// `isCurrent` stops the frame search early once the user moved on.
    func findFillTarget(
        in tab: PCodeBrowserTab,
        isCurrent: @escaping @MainActor () -> Bool = { true }
    ) async -> (target: FillTarget?, shape: LoginFormShape?, error: String?) {
        // Match against the document actually loaded, never `webView.url`: a page can start a
        // navigation to another site and cancel it, leaving `webView.url` pointing elsewhere.
        let form = await tab.describeLoginForm()
        guard let pageURL = form.pageURL else {
            return (nil, nil, "Open a sign-in page first.")
        }
        // A sandboxed top document can't vouch for its origin, so nothing in it is filled.
        guard !form.opaqueOrigin else {
            return (nil, nil, "Fill isn't available on sandboxed pages.")
        }
        let topHost = pageURL.host?.lowercased() ?? ""
        if form.hasFillableFields {
            let target = FillTarget(tabID: tab.id, url: pageURL, origin: form.origin, targetID: form.targetID, frame: nil, topHost: topHost)
            return (target, form, nil)
        }
        guard let frame = await tab.bestEmbeddedLoginFrame(isCurrent: isCurrent) else {
            return (nil, nil, "No sign-in fields found on this page.")
        }
        let target = FillTarget(
            tabID: tab.id, url: frame.pageURL, origin: frame.origin, targetID: frame.shape.targetID, frame: frame,
            topHost: topHost, topURL: pageURL
        )
        return (target, frame.shape, nil)
    }

    private func lookUpCredentials(
        in tab: PCodeBrowserTab,
        provider: PCodeCredentialProviderKind,
        generation: Int,
        expectedCommittedURL: URL?
    ) async {
        guard generation == fillGeneration, credentialProviders.contains(provider) else { return }
        guard tab.committedURL == expectedCommittedURL else {
            fillStatus = "The page changed before filling. Click Fill again."
            return
        }
        let found = await findFillTarget(in: tab, isCurrent: { [weak self] in
            self?.fillGeneration == generation && tab.committedURL == expectedCommittedURL
        })
        guard generation == fillGeneration, tab.committedURL == expectedCommittedURL else { return }
        guard let target = found.target, let form = found.shape else {
            fillStatus = found.error
            return
        }
        tab.pageHasLoginForm = true
        pendingFill = target
        let label = target.label

        let service = PCodeCredentialService(embedded: target.frame != nil)
        let items: [PCodeCredentialItem]
        do {
            if let listItems {
                items = try await listItems(provider, target.url)
            } else {
                items = try await listItemsUnlockingIfNeeded(provider, pageURL: target.url, generation: generation, service: service)
            }
        } catch {
            guard generation == fillGeneration else { return }
            fillStatus = error.localizedDescription
            return
        }
        guard generation == fillGeneration else { return }
        // Remember only the choice, not the authorization. An OTP step must still see
        // this account in the selected provider's fresh, URL-filtered results.
        let previous = lastFilledItemByHost[Self.fillMemoryKey(host: target.host, profileID: tab.historyProfileID)]
        let remembered = form.otp && !form.password ? items.first { $0.id == previous?.id } : nil
        let plan = Self.planFill(items: items, target: target, remembered: remembered)
        switch plan.action {
        case .none:
            fillStatus = "No logins in \(provider.displayName) match \(label)."
        case .fill(let item):
            await fill(item, target: target, in: tab, generation: generation, service: service)
        case .choose:
            pickerService = service
            let deadline = ContinuousClock.now.advanced(by: .seconds(60))
            pickerDeadline = deadline
            pickerExpiry = Task { @MainActor [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled, self?.fillGeneration == generation else { return }
                self?.expireCredentialChoices()
            }
            credentialChoicesLabel = label
            credentialConfirmation = plan.confirmation
            credentialChoiceNotes = plan.notes
            credentialChoices = plan.choices
            fillStatus = "Choose a login for \(label)."
        }
    }

    private func listItemsUnlockingIfNeeded(
        _ provider: PCodeCredentialProviderKind,
        pageURL: URL,
        generation: Int,
        service: PCodeCredentialService
    ) async throws -> [PCodeCredentialItem] {
        do {
            return try await service.listItems(provider, pageURL: pageURL)
        } catch PCodeCredentialError.bitwardenLocked {
            guard generation == fillGeneration else { return [] }
            fillStatus = "Approve the unlock in Bitwarden Desktop."
            let biometricResult = await service.tryUnlockBitwardenWithBiometrics()
            guard generation == fillGeneration else { return [] }
            if let message = biometricResult.failureMessage {
                throw PCodeCredentialError.commandFailed(.bitwarden, message)
            }
            return try await service.listItems(provider, pageURL: pageURL)
        }
    }

    /// Fetches `item`'s secret and writes it into `target`. Internal for tests; only the Fill
    /// button (via `beginFill` / `chooseCredential`) calls it in the app. `confirmed` is true
    /// only when the user picked `item` in the picker: an embedded frame from another site, or
    /// a login saved only for a parent domain of the frame's host, needs it.
    func fill(
        _ item: PCodeCredentialItem,
        target: FillTarget,
        in tab: PCodeBrowserTab,
        generation: Int,
        confirmed: Bool = false,
        service: PCodeCredentialService? = nil
    ) async {
        guard generation == fillGeneration, credentialProviders.contains(item.provider) else { return }
        // The page may have redirected since the user clicked Fill; re-check against the
        // document that is loaded now (see findFillTarget for why not `webView.url`).
        let current: URL
        let includeTOTP: Bool
        var frame: PCodeBrowserTab.EmbeddedLoginFrame?
        if let picked = target.frame {
            // Same frame document, same WebKit security origin, still a visible login form,
            // and the item saved for *that* origin (the top page's origin never counts).
            let now = await tab.redescribe(picked)
            guard generation == fillGeneration else { return }
            guard let now, now.origin == target.origin, !target.targetID.isEmpty, now.shape.targetID == target.targetID,
                  PCodeLoginFrameSelector.qualifies(now.candidate),
                  PCodeCredentialMatcher.matchesAny(item.urls, pageURL: now.pageURL)
            else {
                fillStatus = "The page changed before filling. Click Fill again."
                return
            }
            let exactHost = PCodeCredentialMatcher.matchesAnyExactHost(item.urls, pageURL: now.pageURL)
            let allowSilent = PCodeCredentialMatcher.matchesAnyForSilentAutofill(item.urls, pageURL: now.pageURL)
            guard confirmed || (!target.isCrossSite && exactHost && allowSilent) else {
                fillStatus = "Filling \(target.label) needs your confirmation. Click Fill and choose a login."
                return
            }
            current = now.pageURL
            includeTOTP = now.shape.otp
            frame = now
        } else {
            let form = await tab.describeLoginForm()
            guard generation == fillGeneration else { return }
            guard let url = form.pageURL,
                  !form.opaqueOrigin,
                  form.origin == target.origin, url == target.url, !target.targetID.isEmpty, form.targetID == target.targetID,
                  PCodeCredentialMatcher.matchesAny(item.urls, pageURL: url)
            else {
                fillStatus = "The page changed before filling. Click Fill again."
                return
            }
            let allowSilent = PCodeCredentialMatcher.matchesAnyForSilentAutofill(item.urls, pageURL: url)
            guard confirmed || allowSilent else {
                fillStatus = "Filling \(target.label) needs your confirmation. Click Fill and choose a login."
                return
            }
            current = url
            includeTOTP = form.otp
        }
        fillStatus = "Filling login for \(target.label) from \(item.provider.displayName)…"
        let secret: PCodeCredentialSecret
        do {
            if let fetchSecret {
                secret = try await fetchSecret(item, current, includeTOTP)
            } else if let service {
                secret = try await service.fetchSecret(item, pageURL: current, includeTOTP: includeTOTP)
            } else {
                return
            }
        } catch {
            if generation == fillGeneration {
                fillStatus = error.localizedDescription
            }
            return
        }
        // The user switched tabs, closed this one, or resumed while the vault answered.
        guard generation == fillGeneration else { return }
        // The bridge refuses unless `location.origin` still equals the origin the user filled for
        // (and, in a frame, unless it is still the same document).
        let result: [String: Any]
        if let frame {
            result = await tab.injectCredentials(into: frame, secret: secret)
        } else {
            result = await tab.injectCredentials(origin: target.origin, secret: secret,
                                                 expectedURL: current.absoluteString, expectedTarget: target.targetID)
        }
        guard generation == fillGeneration else { return }
        guard (result["ok"] as? Bool) == true else {
            fillStatus = (result["error"] as? String) ?? "Could not fill this form."
            return
        }
        lastFilledItemByHost[Self.fillMemoryKey(host: current.host?.lowercased() ?? "", profileID: tab.historyProfileID)] = item
        let filled = (result["filled"] as? [String]) ?? []
        let what = filled.isEmpty ? "credentials" : filled.joined(separator: ", ")
        fillStatus = "Filled \(what) for \(target.label) from \(item.provider.displayName). Review before submitting."
    }

    /// Current fill generation, so tests can call `fill` directly.
    var currentFillGeneration: Int { fillGeneration }
}
