import AppKit
import Foundation
import Testing
import WebKit
@testable import Ghostty

@MainActor
struct PCodeBrowserIsolationTests {
    private func pageJS(_ tab: PCodeBrowserTab, _ script: String) async throws -> Any? {
        try await tab.webView.callAsyncJavaScript(script, contentWorld: .page)
    }

    private func waitForConsoleCount(_ tab: PCodeBrowserTab, atLeast count: Int) async throws {
        for _ in 0..<80 where tab.consoleEntries.count < count {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    // MARK: - 1. Access Gate

    @Test func overlappingBlocksRequireEveryOwnerToRelease() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(
            tab,
            "<label>Search <input id='q' value='hello'></label><button id='go'>Go</button>"
        )

        let baseline = await store.performRPCAction("snapshot", params: [:])
        #expect(baseline["ok"] as? Bool == true)

        let popover = tab.beginAgentBlock(.extensionPopover)
        let prompt = tab.beginAgentBlock(.permissionPrompt)
        #expect(tab.isAgentBlocked)
        #expect(tab.activeAgentBlockReasons == [.extensionPopover, .permissionPrompt])

        // While blocked, every read and mutation action is refused.
        for (action, params): (String, [String: Any]) in [
            ("snapshot", [:]),
            ("screenshot", [:]),
            ("console_logs", [:]),
            ("click", ["ref": "@e2"]),
            ("type", ["ref": "@e1", "text": "x"]),
            ("navigate", ["url": "http://localhost/next"]),
        ] {
            let res = await store.performRPCAction(action, params: params)
            #expect(res["ok"] as? Bool == false, "expected \(action) to be refused: \(res)")
            #expect(res["blocked"] as? Bool == true, "expected blocked=true for \(action): \(res)")
        }

        // Releasing one owner's token must not clear the other.
        tab.endAgentBlock(popover)
        #expect(tab.isAgentBlocked)
        #expect(tab.activeAgentBlockReasons == [.permissionPrompt])
        let stillBlocked = await store.performRPCAction("snapshot", params: [:])
        #expect(stillBlocked["ok"] as? Bool == false)

        // Releasing the last token restores access.
        tab.endAgentBlock(prompt)
        #expect(!tab.isAgentBlocked)
        let after = await store.performRPCAction("snapshot", params: [:])
        #expect(after["ok"] as? Bool == true)
        #expect("\(after)".contains("Go"))
    }

    @Test func resumeDoesNotClearOverlappingExtensionPopover() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<button>OK</button>")

        store.takeControl(tabID: tab.id)
        let popover = tab.beginAgentBlock(.extensionPopover)
        #expect(tab.activeAgentBlockReasons == [.humanControl, .extensionPopover])

        // Explicit Resume clears human control, but the extension popover stays active.
        store.resumeAgent(tabID: tab.id)
        #expect(!tab.isPausedByUser)
        #expect(tab.isAgentBlocked)
        #expect(tab.activeAgentBlockReasons == [.extensionPopover])
        let refused = await store.performRPCAction("snapshot", params: [:])
        #expect(refused["ok"] as? Bool == false)

        tab.endAgentBlock(popover)
        #expect(!tab.isAgentBlocked)
        let ok = await store.performRPCAction("snapshot", params: [:])
        #expect(ok["ok"] as? Bool == true)
    }

    @Test func authHandoffRefusesActionsRequiresExplicitResumeAndResetsStateOnResume() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(
            tab,
            "<label>Search <input id='q'></label><button id='btn'>Continue</button>"
        )

        // Populate pre-auth console, refs, and snapshot diff baseline.
        _ = try await pageJS(tab, "console.log('pre-auth-log');")
        try await waitForConsoleCount(tab, atLeast: 1)
        let firstSnap = await store.performRPCAction("snapshot", params: [:])
        #expect(firstSnap["ok"] as? Bool == true)
        let elements = (firstSnap["elements"] as? String) ?? ""
        let btnRef = try #require(
            elements.split(separator: "\n")
                .first { $0.contains("\"Continue\"") }
                .flatMap { $0.split(separator: " ").first }
                .map(String.init)
        )
        // Baseline exists: changes_only right now should be empty.
        let emptyDelta = await store.performRPCAction("snapshot", params: ["changes_only": true])
        #expect((emptyDelta["elements"] as? String ?? "").isEmpty)

        // Start an auth handoff; navigation auto-resume must stay disabled.
        let handoffTask = Task { @MainActor in
            await store.performRPCAction("request_human", params: [
                "tab_id": tab.id.uuidString,
                "reason": "Sign in",
                "kind": "login",
                "resume_on_navigation": true,
            ])
        }
        for _ in 0..<100 where !tab.isWaitingForHuman { await Task.yield() }
        try #require(tab.isWaitingForHuman)
        #expect(tab.isAuthBlocked)
        #expect(!tab.canOfferNavigationResume)
        tab.resumeOnNavigation = true
        #expect(!tab.resumeOnNavigation)

        // Overlapping popover released must NOT clear authentication.
        let popover = tab.beginAgentBlock(.extensionPopover)
        tab.endAgentBlock(popover)
        #expect(tab.isAuthBlocked)

        // Log during auth and verify all agent actions are refused while auth is active.
        _ = try await pageJS(tab, "console.log('during-auth-secret-777');")
        try await Task.sleep(nanoseconds: 50_000_000)

        for (action, params): (String, [String: Any]) in [
            ("snapshot", [:]),
            ("screenshot", [:]),
            ("console_logs", [:]),
            ("click", ["ref": btnRef]),
            ("type", ["ref": "@e1", "text": "hi"]),
            ("navigate", ["url": "http://localhost/after"]),
        ] {
            let res = await store.performRPCAction(action, params: params)
            #expect(res["ok"] as? Bool == false, "\(action) must be refused during auth")
            #expect(res["blocked"] as? Bool == true, "\(action) must report blocked=true")
        }

        // Explicit Resume finishes auth and clears console, refs, and snapshot baselines.
        store.resumeAgent(tabID: tab.id)
        let handoffResult = await handoffTask.value
        #expect(handoffResult["ok"] as? Bool == true)
        #expect(handoffResult["status"] as? String == "resumed")
        #expect(!tab.isAgentBlocked)

        // Buffered console entries (pre-auth and during-auth) are gone.
        let logs = await store.performRPCAction("console_logs", params: [:])
        #expect(logs["ok"] as? Bool == true)
        let entries = (logs["entries"] as? [[String: Any]]) ?? []
        #expect(entries.isEmpty, "expected cleared console after auth resume, got \(entries)")

        // Stale pre-auth ref is rejected.
        let staleClick = await store.performRPCAction("click", params: ["ref": btnRef])
        #expect(staleClick["ok"] as? Bool == false, "expected stale ref after auth resume: \(staleClick)")

        // Snapshot baseline was dropped, so changes_only returns full elements again.
        let postSnap = await store.performRPCAction("snapshot", params: ["changes_only": true])
        #expect(postSnap["ok"] as? Bool == true)
        #expect(((postSnap["elements"] as? String) ?? "").contains("\"Continue\""))
    }

    @Test func secondSessionRefusedWhileTabIsPausedOrBlocked() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(
            tab,
            "<label>Note <input id='n' value='hello'></label><button>Save</button>"
        )
        let secondSessionGrant = PCodeBrowserAssistantGrant(tabIDs: [tab.id])

        // 1. User pause blocks second session immediately.
        store.takeControl(tabID: tab.id)
        for (action, params): (String, [String: Any]) in [
            ("snapshot", ["tab_id": tab.id.uuidString]),
            ("screenshot", ["tab_id": tab.id.uuidString]),
            ("console_logs", ["tab_id": tab.id.uuidString]),
            ("click", ["tab_id": tab.id.uuidString, "ref": "@e1"]),
            ("navigate", ["tab_id": tab.id.uuidString, "url": "http://localhost/x"]),
        ] {
            let res = await store.performAssistantAction(action, params: params, grant: secondSessionGrant)
            #expect(res["ok"] as? Bool == false, "second session \(action) must fail while paused")
            #expect(res["blocked"] as? Bool == true)
        }
        store.resumeAgent(tabID: tab.id)

        // 2. Second session's handoff blocks pane session immediately.
        let assistantHandoff = Task { @MainActor in
            await store.performAssistantAction(
                "request_human",
                params: ["tab_id": tab.id.uuidString, "reason": "Approve", "kind": "manual"],
                grant: secondSessionGrant
            )
        }
        for _ in 0..<100 where !tab.isWaitingForHuman { await Task.yield() }
        try #require(tab.isWaitingForHuman)

        let paneRead = await store.performRPCAction("snapshot", params: ["tab_id": tab.id.uuidString])
        #expect(paneRead["ok"] as? Bool == false)
        #expect(paneRead["blocked"] as? Bool == true)
        let paneLogs = await store.performRPCAction("console_logs", params: ["tab_id": tab.id.uuidString])
        #expect(paneLogs["ok"] as? Bool == false)

        store.resumeAgent(tabID: tab.id)
        let handoffDone = await assistantHandoff.value
        #expect(handoffDone["ok"] as? Bool == true)
    }

    // MARK: - 2. Narrow Passive Tainting

    @Test func syntheticInputEventsTaintPlainTextTextareaContentEditableShadowAndFrame() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <label>Plain <input id="plain" type="text"></label>
        <label>Bio <textarea id="bio"></textarea></label>
        <div id="notes" contenteditable="true" aria-label="Notes"><span id="inner"></span></div>
        <div id="shadow-host"></div>
        <iframe id="same-frame" srcdoc="<label>FrameField <input id='frame-in' type='text'></label>"></iframe>
        <label>Search <input id="search" type="text"></label>
        <button id="noop" type="button">Noop</button>
        <script>
        document.querySelector('#shadow-host').attachShadow({ mode: 'open' }).innerHTML =
          '<label>ShadowField <input id="shadow-in" type="text"></label>';
        </script>
        """)

        // Dispatch synthetic input/change events (non-composed in shadow root, plus same-origin frame).
        _ = try await pageJS(tab, """
        const plain = document.querySelector('#plain');
        plain.value = 'dummy-plain-111';
        plain.dispatchEvent(new Event('input', { bubbles: true }));

        const bio = document.querySelector('#bio');
        bio.value = 'dummy-bio-222';
        bio.dispatchEvent(new Event('change', { bubbles: true }));

        const inner = document.querySelector('#inner');
        inner.textContent = 'dummy-ce-333';
        inner.dispatchEvent(new Event('input', { bubbles: true }));

        const shadowIn = document.querySelector('#shadow-host').shadowRoot.querySelector('#shadow-in');
        shadowIn.value = 'dummy-shadow-444';
        shadowIn.dispatchEvent(new Event('input', { bubbles: true, composed: false }));

        const frameIn = document.querySelector('#same-frame').contentDocument.querySelector('#frame-in');
        frameIn.value = 'dummy-frame-555';
        frameIn.dispatchEvent(new Event('input', { bubbles: true }));
        """)

        let secrets = ["dummy-plain-111", "dummy-bio-222", "dummy-ce-333", "dummy-shadow-444", "dummy-frame-555"]
        let snap = await store.performRPCAction("snapshot", params: [:])
        #expect(snap["ok"] as? Bool == true)
        let snapText = "\(snap)"
        for secret in secrets {
            #expect(!snapText.contains(secret), "snapshot leaked \(secret): \(snapText)")
        }
        #expect(snapText.contains("value=[REDACTED]"))

        let masked = try await tab.webView.callAsyncJavaScript(
            "return window.__pcodeBrowser.maskTargets().map(el => el.id).sort().join(',');",
            contentWorld: PCodeInspectorBrowserStore.agentWorld
        ) as? String
        #expect(masked == "bio,frame-in,notes,plain,shadow-in", "unexpected maskTargets: \(masked ?? "nil")")

        // Starting another agent action (clicking a button and typing into an unrelated field)
        // must never clear taint on any previously tainted element.
        let elements = (snap["elements"] as? String) ?? ""
        let searchRef = try #require(
            elements.split(separator: "\n").first { $0.contains("\"Search\"") }
                .flatMap { $0.split(separator: " ").first }.map(String.init)
        )
        let typed = await store.performRPCAction("type", params: ["ref": searchRef, "text": "public-query"])
        #expect(typed["ok"] as? Bool == true)

        let afterSnap = "\(await store.performRPCAction("snapshot", params: [:]))"
        #expect(afterSnap.contains("public-query"))
        for secret in secrets {
            #expect(!afterSnap.contains(secret), "taint cleared after agent action for \(secret)")
        }
    }

    @Test func autofillDuringUnrelatedAgentActionStillTaintsOtherFields() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <label>Search <input id="search" type="text"></label>
        <label>Account <input id="account" type="text"></label>
        <label>Memo <textarea id="memo"></textarea></label>
        <script>
        document.querySelector('#search').addEventListener('input', () => {
          const account = document.querySelector('#account');
          account.value = 'dummy-concurrent-user-777';
          account.dispatchEvent(new Event('input', { bubbles: true }));
          const memo = document.querySelector('#memo');
          memo.value = 'dummy-concurrent-memo-888';
          memo.dispatchEvent(new Event('change', { bubbles: true }));
        });
        </script>
        """)

        let first = await store.performRPCAction("snapshot", params: [:])
        let elements = (first["elements"] as? String) ?? ""
        let searchRef = try #require(
            elements.split(separator: "\n").first { $0.contains("\"Search\"") }
                .flatMap { $0.split(separator: " ").first }.map(String.init)
        )
        let typed = await store.performRPCAction("type", params: ["ref": searchRef, "text": "weather"])
        #expect(typed["ok"] as? Bool == true)

        let after = "\(await store.performRPCAction("snapshot", params: [:]))"
        #expect(after.contains("weather"), "agent's own field should remain readable: \(after)")
        #expect(!after.contains("dummy-concurrent-user-777"), "concurrent autofill leaked account")
        #expect(!after.contains("dummy-concurrent-memo-888"), "concurrent autofill leaked memo")

        let masked = try await tab.webView.callAsyncJavaScript(
            "return window.__pcodeBrowser.maskTargets().map(el => el.id).sort().join(',');",
            contentWorld: PCodeInspectorBrowserStore.agentWorld
        ) as? String
        #expect(masked == "account,memo", "expected only concurrently autofilled fields masked, got \(masked ?? "nil")")
    }

    @Test func splitOTPAcrossPlainTextInputsIsRedactedAndMasked() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <div id="boxes">
          <input id="d1" type="text" maxlength="1">
          <input id="d2" type="text" maxlength="1">
          <input id="d3" type="text" maxlength="1">
          <input id="d4" type="text" maxlength="1">
          <input id="d5" type="text" maxlength="1">
          <input id="d6" type="text" maxlength="1">
        </div>
        """)

        // Silent value writes with no events into plain maxlength=1 boxes.
        _ = try await pageJS(tab, """
        const vals = ['9', '4', '2', '7', '1', '8'];
        for (let i = 0; i < vals.length; i++) {
          document.querySelector('#d' + (i + 1)).value = vals[i];
        }
        """)

        let snap = await store.performRPCAction("snapshot", params: [:])
        let elements = (snap["elements"] as? String) ?? ""
        #expect(elements.components(separatedBy: "value=[REDACTED]").count - 1 == 6, "\(elements)")
        #expect(!elements.contains("value=\"9\"") && !elements.contains("value=\"8\""))

        let masked = try await tab.webView.callAsyncJavaScript(
            "return window.__pcodeBrowser.maskTargets().map(el => el.id).sort().join(',');",
            contentWorld: PCodeInspectorBrowserStore.agentWorld
        ) as? String
        #expect(masked == "d1,d2,d3,d4,d5,d6")
    }

    @Test func passwordShowHideTypeTogglePreservesTaintEvenBeforeFirstSnapshot() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        // Neutral id/name so only type="password" identifies it before toggling to type="text".
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <label>Field A <input id="field-a" name="a" type="password"></label>
        """)

        // Toggle type from password -> text and write silently BEFORE any snapshot runs.
        _ = try await pageJS(tab, """
        const el = document.querySelector('#field-a');
        el.value = 'dummy-toggle-secret-321';
        el.type = 'text';
        """)

        let snap = await store.performRPCAction("snapshot", params: [:])
        let snapText = "\(snap)"
        #expect(!snapText.contains("dummy-toggle-secret-321"), "password leaked after show/hide toggle: \(snapText)")
        #expect(snapText.contains("input:text") && snapText.contains("value=[REDACTED]"))

        let elements = (snap["elements"] as? String) ?? ""
        let ref = try #require(elements.split(separator: " ").first.map(String.init))
        let refusedType = await store.performRPCAction("type", params: ["ref": ref, "text": "overwrite"])
        #expect(refusedType["ok"] as? Bool == false)
    }

    @Test func silentValueWriteToPlainFieldRedactedWhenExtensionsActive() async throws {
        guard #available(macOS 15.4, *) else { return }
        let settings = PCodeBrowserProfileTrustTests.makeSettings()
        let profile = try #require(settings.addProfile(name: "IsolationTest"))
        defer { PCodeBrowserSettingsStore.removeProfileData(profile.id) }
        settings.setDefaultProfile(profile.id, forProject: "/proj")
        settings.extensionHost = PCodeBrowserExtensionHost(directory: nil, persistent: false)
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore(settings: settings)
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <label>Plain <input id="plain" type="text"></label>
        <label>Query <input id="q" type="text"></label>
        """)

        // Silent value write with zero events into a plain field.
        _ = try await pageJS(tab, "document.querySelector('#plain').value = 'dummy-silent-plain-999';")
        let snap = "\(await store.performRPCAction("snapshot", params: [:]))"
        #expect(!snap.contains("dummy-silent-plain-999"), "silent write leaked in private-values mode: \(snap)")
        #expect(snap.contains("value=[REDACTED]"))
    }

    // MARK: - 3. Screenshot Hardening

    @Test func screenshotRefusedDuringActiveBlock() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<input id='pw' type='password' value='dummy-pw'>")

        let popover = tab.beginAgentBlock(.extensionPopover)
        let res = await store.performRPCAction("screenshot", params: [:])
        #expect(res["ok"] as? Bool == false)
        #expect(res["blocked"] as? Bool == true)
        #expect(res["png_base64"] == nil)
        tab.endAgentBlock(popover)

        store.takeControl(tabID: tab.id)
        let direct = await tab.performAgentAction("screenshot", params: [:])
        #expect(direct["ok"] as? Bool == false)
        #expect(direct["png_base64"] == nil)
        store.resumeAgent(tabID: tab.id)
    }

    @Test func screenshotPaintsOpaqueSwiftRectsOverSensitiveFields() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <style>html,body{margin:0;padding:0;background:#ffffff;}</style>
        <input id="pw" type="password" value="dummy-secret-pw"
               style="position:fixed;left:40px;top:40px;width:200px;height:50px;background:#ff0000;border:0;margin:0;padding:0;">
        <div id="pub"
             style="position:fixed;left:40px;top:150px;width:200px;height:50px;background:#00ff00;"></div>
        """)

        let res = await store.performRPCAction("screenshot", params: [:])
        #expect(res["ok"] as? Bool == true, "\(res)")
        let b64 = try #require(res["png_base64"] as? String)
        let pngData = try #require(Data(base64Encoded: b64))
        let rep = try #require(NSBitmapImageRep(data: pngData))
        let scaleX = Double(rep.pixelsWide) / 800.0
        let scaleY = Double(rep.pixelsHigh) / 600.0

        // Center of sensitive #pw (CSS 140, 65): must be solid opaque black painted in Swift,
        // completely covering the red background (DOM blur alone would still show red).
        let pwColor = try #require(
            rep.colorAt(x: Int(140 * scaleX), y: Int(65 * scaleY))?.usingColorSpace(.sRGB)
        )
        #expect(pwColor.redComponent < 0.01 && pwColor.greenComponent < 0.01 && pwColor.blueComponent < 0.01 && pwColor.alphaComponent > 0.99,
                "expected opaque black over sensitive input, got \(pwColor)")

        // Center of public #pub (CSS 140, 175): remains bright green.
        let pubColor = try #require(
            rep.colorAt(x: Int(140 * scaleX), y: Int(175 * scaleY))?.usingColorSpace(.sRGB)
        )
        #expect(pubColor.greenComponent > 0.8 && pubColor.redComponent < 0.2,
                "expected public region unmasked green, got \(pubColor)")
    }

    @Test func screenshotDiscardedWhenStateOrMasksChangeMidCapture() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(
            tab,
            "<input id='pw' type='password' value='dummy-pw' style='width:200px;height:40px;'>"
        )

        // Case A: an access-gate block becomes active mid-capture -> image is discarded & DOM unmasked.
        var midToken: PCodeBrowserTab.AgentBlockToken?
        tab.screenshotCapturer = { [weak tab] view, config in
            let img = try await view.takeSnapshot(configuration: config)
            midToken = tab?.beginAgentBlock(.extensionPopover)
            return img
        }
        let blockedMid = await store.performRPCAction("screenshot", params: [:])
        #expect(blockedMid["ok"] as? Bool == false)
        #expect(blockedMid["discarded"] as? Bool == true)
        #expect(blockedMid["png_base64"] == nil)
        if let midToken { tab.endAgentBlock(midToken) }
        // Confirm DOM blur mask was restored even when discarded.
        let filterAfter = try await pageJS(tab, "return document.querySelector('#pw').style.filter;") as? String
        #expect(filterAfter == "")

        // Case B: a new sensitive input appears mid-capture (wasn't masked beforehand) -> discarded.
        tab.screenshotCapturer = { [weak tab] view, config in
            let img = try await view.takeSnapshot(configuration: config)
            if let tab {
                _ = try? await tab.webView.callAsyncJavaScript(
                    "const el = document.createElement('input'); el.type='password'; el.value='late-secret'; document.body.appendChild(el);",
                    contentWorld: .page
                )
            }
            return img
        }
        let lateField = await store.performRPCAction("screenshot", params: [:])
        #expect(lateField["ok"] as? Bool == false)
        #expect(lateField["discarded"] as? Bool == true)
        #expect(lateField["png_base64"] == nil)

        // Case C: access revoked mid-capture -> discarded.
        tab.screenshotCapturer = { [weak tab] view, config in
            let img = try await view.takeSnapshot(configuration: config)
            tab?.revokeAgentAccess()
            return img
        }
        let revokedMid = await store.performRPCAction("screenshot", params: [:])
        #expect(revokedMid["ok"] as? Bool == false)
        #expect(revokedMid["png_base64"] == nil)

        tab.screenshotCapturer = nil
    }

    // MARK: - 4. Output-Channel Audit

    @Test func outputChannelsRedactSensitiveURLsTitlesConsoleErrorsAndProbes() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        let sensitiveBase = "http://localhost/callback?code=oauth-secret-1&accessToken=tok-2&user_password=pw-3&otp=654321&page=2#id_token=frag-4"
        try await PCodeBrowserProfileTrustTests.loadAsUser(
            tab,
            "<title>Done https://auth.example.com/cb?token=title-tok&page=1</title><p>Ready</p>",
            base: sensitiveBase
        )
        tab.syncNavigationState()

        // Snapshot, screenshot, and tab description all strip sensitive params/fragments/userinfo.
        let snap = await store.performRPCAction("snapshot", params: [:])
        #expect(snap["ok"] as? Bool == true)
        #expect(snap["url"] as? String == "http://localhost/callback?page=2")
        let snapTitle = (snap["title"] as? String) ?? ""
        #expect(!snapTitle.contains("title-tok") && snapTitle.contains("page=1"), "title leaked token: \(snapTitle)")

        let shot = await store.performRPCAction("screenshot", params: [:])
        #expect(shot["ok"] as? Bool == true)
        #expect(shot["url"] as? String == "http://localhost/callback?page=2")
        #expect(!((shot["title"] as? String) ?? "").contains("title-tok"))

        let desc = store.describe(tab)
        #expect(desc["url"] as? String == "http://localhost/callback?page=2")
        #expect(!((desc["title"] as? String) ?? "").contains("title-tok"))

        // wait_for(url_contains:) cannot oracle-probe sensitive query params or fragments.
        let oracleMiss = await store.performRPCAction(
            "wait_for",
            params: ["url_contains": "oauth-secret-1", "timeout_ms": 150]
        )
        #expect(oracleMiss["ok"] as? Bool == false)
        let benignHit = await store.performRPCAction(
            "wait_for",
            params: ["url_contains": "page=2", "timeout_ms": 500]
        )
        #expect(benignHit["ok"] as? Bool == true)

        // Console output redacts sensitive query params in both hooked console.log and direct handler posts.
        _ = try await pageJS(tab, """
        console.log('redirect https://app.test/cb?password=p1&otp=123456&code=c1&apiKey=k1&page=3#frag');
        console.warn('query ?totp=999888&sort_key=name');
        window.webkit.messageHandlers.pcodeConsole.postMessage({
          level: 'log',
          message: 'raw https://x.test/cb?refresh_token=raw-bypass&ok=1'
        });
        """)
        try await waitForConsoleCount(tab, atLeast: 3)

        let logs = await store.performRPCAction("console_logs", params: [:])
        let entries = (logs["entries"] as? [[String: Any]]) ?? []
        let joined = entries.compactMap { $0["message"] as? String }.joined(separator: "\n")
        for leaked in ["p1", "123456", "c1", "k1", "#frag", "999888", "raw-bypass"] {
            #expect(!joined.contains(leaked), "console_logs leaked \(leaked): \(joined)")
        }
        #expect(joined.contains("page=3"))
        #expect(joined.contains("sort_key=name"))
        #expect(joined.contains("ok=1"))

        // Tool error sanitization scrubs URLs and tokens while preserving benign text.
        let scrubbedError = PCodeInspectorBrowserStore.sanitizeAgentText(
            "Failed loading https://user:pw@site.test/login?code=abc&client_secret=xyz&tab=1#tok with Bearer secretToken123"
        )
        #expect(!scrubbedError.contains("user:pw"))
        #expect(!scrubbedError.contains("abc"))
        #expect(!scrubbedError.contains("xyz"))
        #expect(!scrubbedError.contains("#tok"))
        #expect(!scrubbedError.contains("secretToken123"))
        #expect(scrubbedError.contains("tab=1"))
        #expect(scrubbedError.contains("[REDACTED_TOKEN]"))
    }

    @Test func consoleOutputCapturedDuringAuthHandoffNeverReturned() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, "<p>Sign in</p>")

        let handoffTask = Task { @MainActor in
            await store.performRPCAction("request_human", params: [
                "tab_id": tab.id.uuidString,
                "reason": "Authenticate",
                "kind": "login",
            ])
        }
        for _ in 0..<100 where !tab.isWaitingForHuman { await Task.yield() }
        try #require(tab.isAuthBlocked)

        // Emit console logs and direct handler messages while auth handoff is active.
        _ = try await pageJS(tab, """
        console.log('auth-handoff-otp-111');
        console.error('auth-handoff-err-222');
        window.webkit.messageHandlers.pcodeConsole.postMessage({
          level: 'warn',
          message: 'auth-handoff-raw-333'
        });
        """)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(tab.consoleEntries.isEmpty, "console entries captured during auth: \(tab.consoleEntries)")

        store.resumeAgent(tabID: tab.id)
        let handoff = await handoffTask.value
        #expect(handoff["ok"] as? Bool == true)

        let logsAfterResume = await store.performRPCAction("console_logs", params: [:])
        let afterEntries = (logsAfterResume["entries"] as? [[String: Any]]) ?? []
        #expect(afterEntries.isEmpty, "auth-period console leaked after resume: \(afterEntries)")

        // Post-resume console messages are captured normally again.
        _ = try await pageJS(tab, "console.log('post-auth-public-log');")
        try await waitForConsoleCount(tab, atLeast: 1)
        let freshLogs = await store.performRPCAction("console_logs", params: [:])
        let freshText = "\(freshLogs)"
        #expect(freshText.contains("post-auth-public-log"))
        #expect(!freshText.contains("auth-handoff"))
    }

    // MARK: - 5. Extension-UI Stripping (Best Effort)

    @Test func extensionOriginElementsExcludedFromSnapshotsRefsFindAndClickAt() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <style>html,body{margin:0;padding:0;}</style>
        <iframe id="ext-safari" title="Safari Vault"
                src="safari-web-extension://11111111-2222-3333-4444-555555555555/popup.html"
                style="position:fixed;left:20px;top:80px;width:120px;height:40px;border:0;"></iframe>
        <iframe id="ext-webkit" title="WebKit Vault"
                src="webkit-extension://abc/menu.html"
                style="position:fixed;left:160px;top:80px;width:120px;height:40px;border:0;"></iframe>
        <iframe id="ext-chrome" title="Chrome Vault"
                src="chrome-extension://abcdef/menu.html"
                style="position:fixed;left:300px;top:80px;width:120px;height:40px;border:0;"></iframe>
        <img id="ext-img" role="button" tabindex="0" aria-label="Vault Icon"
             src="safari-web-extension://11111111-2222-3333-4444-555555555555/icon.png"
             style="position:fixed;left:20px;top:20px;width:40px;height:40px;">
        <a id="ext-link" href="chrome-extension://abcdef/options.html"
           style="position:fixed;left:160px;top:20px;">Extension Settings</a>
        <div id="ext-bg" role="button" tabindex="0" aria-label="BG Vault"
             style="position:fixed;left:80px;top:20px;width:40px;height:40px;background-image:url('webkit-extension://abc/key.svg');"></div>
        <button id="real-btn" type="button"
                style="position:fixed;left:20px;top:200px;width:120px;height:40px;"
                onclick="this.dataset.clicked='1'">Continue</button>
        """)

        let snap = await store.performRPCAction("snapshot", params: [:])
        #expect(snap["ok"] as? Bool == true)
        let snapText = "\(snap)"
        #expect(snapText.contains("Continue"))
        for hidden in ["Safari Vault", "WebKit Vault", "Chrome Vault", "Vault Icon", "Extension Settings", "BG Vault"] {
            #expect(!snapText.contains(hidden), "extension element leaked into snapshot: \(hidden)")
        }

        let findVault = await store.performRPCAction("snapshot", params: ["query": "Vault"])
        #expect(((findVault["elements"] as? String) ?? "").isEmpty)
        let findExt = await store.performRPCAction("snapshot", params: ["query": "Extension"])
        #expect(((findExt["elements"] as? String) ?? "").isEmpty)

        // Screenshot arms click_at layout; clicking extension-origin targets must be refused.
        let shot = await store.performRPCAction("screenshot", params: [:])
        #expect(shot["ok"] as? Bool == true)

        let clickImg = await store.performRPCAction("click_at", params: ["x": 40, "y": 40])
        #expect(clickImg["ok"] as? Bool == false, "expected click_at on extension img refused: \(clickImg)")

        let clickBg = await store.performRPCAction("click_at", params: ["x": 100, "y": 40])
        #expect(clickBg["ok"] as? Bool == false, "expected click_at on extension bg refused: \(clickBg)")

        let clickFrame = await store.performRPCAction("click_at", params: ["x": 60, "y": 100])
        #expect(clickFrame["ok"] as? Bool == false, "expected click_at on extension iframe refused: \(clickFrame)")

        // Real page button remains clickable.
        let clickReal = await store.performRPCAction("click_at", params: ["x": 80, "y": 220])
        #expect(clickReal["ok"] as? Bool == true, "\(clickReal)")
        let clicked = try await pageJS(tab, "return document.querySelector('#real-btn').dataset.clicked;") as? String
        #expect(clicked == "1")
    }

    @Test func closedShadowHostsNextToLoginFieldsExcludedFromSnapshotsRefsFindAndClickAt() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <style>html,body{margin:0;padding:0;}</style>
        <form>
          <input id="pw" type="password"
                 style="position:fixed;left:20px;top:20px;width:200px;height:36px;">
          <x-vault-badge id="ext-custom" tabindex="0" aria-label="Fill from Vault"
                         style="position:fixed;left:228px;top:20px;width:32px;height:36px;"></x-vault-badge>
          <div id="ext-closed" role="button" tabindex="0" aria-label="Saved Credentials"
               style="position:fixed;left:20px;top:64px;width:200px;height:36px;"></div>
          <button id="signin" type="button"
                  style="position:fixed;left:20px;top:120px;width:120px;height:36px;"
                  onclick="this.dataset.ok='1'">Sign in</button>
        </form>
        <script>
        document.querySelector('#ext-custom').attachShadow({ mode: 'closed' }).innerHTML =
          '<button style="width:32px;height:36px">Key</button>';
        document.querySelector('#ext-closed').attachShadow({ mode: 'closed' }).innerHTML =
          '<div style="width:200px;height:36px">alice@example.com</div>';
        </script>
        """)

        let snap = await store.performRPCAction("snapshot", params: [:])
        #expect(snap["ok"] as? Bool == true)
        let elements = (snap["elements"] as? String) ?? ""
        #expect(elements.contains("Sign in"))
        #expect(elements.contains("input:password"))
        #expect(!elements.contains("Fill from Vault"), "custom closed shadow host leaked: \(elements)")
        #expect(!elements.contains("Saved Credentials"), "div closed shadow host leaked: \(elements)")

        let findVault = await store.performRPCAction("snapshot", params: ["query": "Vault"])
        #expect(((findVault["elements"] as? String) ?? "").isEmpty)
        let findSaved = await store.performRPCAction("snapshot", params: ["query": "Saved"])
        #expect(((findSaved["elements"] as? String) ?? "").isEmpty)

        // Extension shadow hosts near login fields are also masked in screenshots.
        let masked = try await tab.webView.callAsyncJavaScript(
            "return window.__pcodeBrowser.maskTargets().map(el => el.id).sort().join(',');",
            contentWorld: PCodeInspectorBrowserStore.agentWorld
        ) as? String
        #expect(masked == "ext-closed,ext-custom,pw", "unexpected maskTargets: \(masked ?? "nil")")

        let shot = await store.performRPCAction("screenshot", params: [:])
        #expect(shot["ok"] as? Bool == true)

        let clickCustom = await store.performRPCAction("click_at", params: ["x": 244, "y": 38])
        #expect(clickCustom["ok"] as? Bool == false, "expected click_at on closed custom host refused: \(clickCustom)")

        let clickClosed = await store.performRPCAction("click_at", params: ["x": 100, "y": 82])
        #expect(clickClosed["ok"] as? Bool == false, "expected click_at on closed div host refused: \(clickClosed)")

        // First-party Sign in button next to the password field stays actionable (use tab action
        // directly so the store's auth-wall pause on a password page doesn't wait for human input).
        let clickSignIn = await tab.performAgentAction("click_at", params: ["x": 80, "y": 138])
        #expect(clickSignIn["ok"] as? Bool == true, "\(clickSignIn)")
        let ok = try await pageJS(tab, "return document.querySelector('#signin').dataset.ok;") as? String
        #expect(ok == "1")
    }

    @Test func reviewHardeningTransientBlockScrollDriftSameElementRewriteAndFirstPartyUI() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <style>
          html,body{margin:0;padding:0;height:2000px;}
          .eye::before { content: "👁"; }
        </style>
        <form>
          <input id="pw" type="password" value="dummy-pw"
                 style="position:fixed;left:20px;top:20px;width:200px;height:36px;">
          <span id="eye" role="button" tabindex="0" aria-label="Show password" class="eye"
                style="position:fixed;left:230px;top:20px;width:24px;height:24px;"></span>
          <div id="remember" role="checkbox" tabindex="0" aria-label="Remember me"
               style="position:fixed;left:20px;top:70px;width:20px;height:20px;border:1px solid #000;"></div>
          <div id="spacer" style="position:fixed;left:20px;top:100px;width:200px;height:8px;"></div>
          <label>Search <input id="search" type="text" style="position:fixed;left:20px;top:140px;width:200px;height:30px;"></label>
        </form>
        <script>
        document.querySelector('#search').addEventListener('input', function onSearch(e) {
          if (e.target.dataset.rewritten) return;
          e.target.dataset.rewritten = '1';
          // Simulate a listener synchronously rewriting the SAME element with a synthetic event.
          e.target.value = 'dummy-same-element-rewrite-999';
          e.target.dispatchEvent(new Event('input', { bubbles: true }));
        });
        </script>
        """)

        // 1. First-party ::before icon button, role=checkbox, and plain spacer are NOT falsely stripped/masked.
        let snap = await store.performRPCAction("snapshot", params: [:])
        let elements = (snap["elements"] as? String) ?? ""
        #expect(elements.contains("Show password"), "first-party ::before icon button was falsely stripped: \(elements)")
        #expect(elements.contains("Remember me"), "first-party role=checkbox was falsely stripped: \(elements)")
        let masked = try await tab.webView.callAsyncJavaScript(
            "return window.__pcodeBrowser.maskTargets().map(el => el.id).sort().join(',');",
            contentWorld: PCodeInspectorBrowserStore.agentWorld
        ) as? String
        #expect(masked == "pw", "decorative/first-party elements were falsely masked: \(masked ?? "nil")")

        // 2. Synchronous same-element synthetic rewrite during agent type taints #search.
        let searchRef = try #require(
            elements.split(separator: "\n").first { $0.contains("\"Search\"") }
                .flatMap { $0.split(separator: " ").first }.map(String.init)
        )
        let typed = await store.performRPCAction("type", params: ["ref": searchRef, "text": "hello"])
        #expect(typed["ok"] as? Bool == true)
        let afterType = "\(await store.performRPCAction("snapshot", params: [:]))"
        #expect(!afterType.contains("dummy-same-element-rewrite-999"), "same-element synthetic rewrite leaked: \(afterType)")

        // 3. Transient block that begins AND ends mid-screenshot still discards the image (blockEpoch).
        tab.screenshotCapturer = { [weak tab] view, config in
            let img = try await view.takeSnapshot(configuration: config)
            if let token = tab?.beginAgentBlock(.extensionPopover) {
                tab?.endAgentBlock(token)
            }
            return img
        }
        let transient = await store.performRPCAction("screenshot", params: [:])
        #expect(transient["ok"] as? Bool == false)
        #expect(transient["discarded"] as? Bool == true)
        #expect(transient["png_base64"] == nil)

        // 4. Mid-capture scroll drift discards the screenshot.
        tab.screenshotCapturer = { [weak tab] view, config in
            let img = try await view.takeSnapshot(configuration: config)
            if let tab {
                _ = try? await tab.webView.callAsyncJavaScript("window.scrollTo(0, 120);", contentWorld: .page)
            }
            return img
        }
        let scrolled = await store.performRPCAction("screenshot", params: [:])
        #expect(scrolled["ok"] as? Bool == false)
        #expect(scrolled["discarded"] as? Bool == true)
        #expect(scrolled["png_base64"] == nil)
        tab.screenshotCapturer = nil

        // 5. Acronym query names, nested redirect URLs, and malformed embedded URLs are redacted.
        let scrubbedURL = PCodeInspectorBrowserStore.agentFacingURL(
            "https://app.test/cb?OTPToken=a1&MFACode=b2&code_verifier=c3&SAMLResponse=d4&next=https%3A%2F%2Fapp.test%2Fin%3Ftoken%3De5%26ok%3D1&page=2"
        )
        for leaked in ["a1", "b2", "c3", "d4", "e5"] {
            #expect(!scrubbedURL.contains(leaked), "agentFacingURL leaked \(leaked): \(scrubbedURL)")
        }
        #expect(scrubbedURL.contains("page=2"))

        let malformed = PCodeInspectorBrowserStore.sanitizeAgentText(
            "Error at https://user:pw@app.test/{bad}?token=s9&page=1#secretFrag"
        )
        for leaked in ["user:pw", "s9", "secretFrag"] {
            #expect(!malformed.contains(leaked), "malformed URL leaked \(leaked): \(malformed)")
        }
    }

    @Test func fillCancelAndFillWhilePausedMaintainCleanAuthLifecycle() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <form><input id="u" autocomplete="username"><input id="p" type="password"></form>
        <p>Sign in</p>
        """)

        // 1. Fill -> Cancel must release .authentication, run post-auth cleanup, and NOT brick the tab.
        tab.beginAuthControl(reason: "Filling credentials")
        #expect(tab.isAuthBlocked)
        #expect(tab.isPausedByUser)
        _ = try? await tab.webView.callAsyncJavaScript("console.log('during-fill-secret');", contentWorld: .page)
        try? await Task.sleep(nanoseconds: 50_000_000)

        store.cancelHumanHandoff(tabID: tab.id)
        await tab.awaitPendingBridgeStateReset()
        #expect(!tab.isAgentBlocked, "Fill -> Cancel left tab permanently blocked: \(tab.activeAgentBlockReasons)")
        #expect(!tab.isAuthBlocked)
        #expect(!tab.isPausedByUser)
        #expect(tab.consoleEntries.isEmpty, "Fill -> Cancel leaked console output from auth")

        // Agent actions and console capture must work again after Cancel.
        let snapAfterCancel = await store.performRPCAction("snapshot", params: [:])
        #expect(snapAfterCancel["ok"] as? Bool == true)
        _ = try? await tab.webView.callAsyncJavaScript("console.log('post-cancel-ok');", contentWorld: .page)
        try? await Task.sleep(nanoseconds: 80_000_000)
        #expect(tab.consoleEntries.contains(where: { $0.message.contains("post-cancel-ok") }))

        // 2. Clicking Fill while already paused (Take Control) still acquires .authentication.
        store.takeControl(tabID: tab.id)
        #expect(tab.isPausedByUser)
        #expect(!tab.isAuthBlocked)
        tab.beginAuthControl(reason: "Filling while paused", preserveHandoff: true)
        #expect(tab.isAuthBlocked)
        _ = try? await tab.webView.callAsyncJavaScript("console.log('paused-fill-secret');", contentWorld: .page)
        try? await Task.sleep(nanoseconds: 50_000_000)
        store.resumeAgent(tabID: tab.id)
        await tab.awaitPendingBridgeStateReset()
        #expect(!tab.isAgentBlocked)
        #expect(tab.consoleEntries.isEmpty, "Resume after Take Control + Fill must clear console")

        // 3. Clicking Fill inside a manual handoff acquires .authentication without losing the
        // handoff banner, and cancelling that handoff cleanly releases .authentication too.
        let handoffTask = Task {
            await store.performRPCAction("request_human", params: [
                "reason": "Complete checkout",
                "resume_on_navigation": true,
            ])
        }
        for _ in 0..<40 where !tab.isWaitingForHuman {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(tab.isWaitingForHuman)
        tab.beginAuthControl(reason: "Filling inside manual handoff", preserveHandoff: true)
        #expect(tab.isWaitingForHuman, "beginAuthControl(preserveHandoff: true) must preserve active handoff")
        #expect(tab.isAuthBlocked)
        #expect(!tab.canOfferNavigationResume, "Auth upgrade must disarm resumeOnNavigation")

        store.cancelHumanHandoff(tabID: tab.id)
        let handoffRes = await handoffTask.value
        await tab.awaitPendingBridgeStateReset()
        #expect(handoffRes["ok"] as? Bool == false || handoffRes["status"] as? String == "cancelled")
        #expect(!tab.isAgentBlocked, "Cancelling manual handoff after Fill leaked auth block: \(tab.activeAgentBlockReasons)")
    }

    @Test func modalBackdropCssIconAndExtensionQueryLinksNotFalselyStripped() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab
        tab.webView.setFrameSize(NSSize(width: 600, height: 400))
        try await PCodeBrowserProfileTrustTests.loadAsUser(tab, """
        <style>
          html,body{margin:0;padding:0;}
          #backdrop { position:fixed; inset:0; z-index:10; background:rgba(0,0,0,0.4); }
          #css-eye { position:fixed; left:230px; top:20px; width:24px; height:24px; z-index:20;
                     background-image: linear-gradient(red, blue); }
          #shimmer { position:fixed; left:20px; top:20px; width:200px; height:36px; z-index:15;
                     pointer-events:none; }
        </style>
        <div id="backdrop"></div>
        <form style="position:relative;z-index:20;">
          <input id="pw" type="password" value="pw123"
                 style="position:fixed;left:20px;top:20px;width:200px;height:36px;">
          <div id="shimmer"></div>
          <div id="css-eye" role="button" tabindex="0" aria-label="Toggle visibility"></div>
          <a id="docs" href="https://example.com/docs?q=chrome-extension:guide"
             style="position:fixed;left:20px;top:80px;">Extension docs</a>
        </form>
        """)

        let snap = await store.performRPCAction("snapshot", params: [:])
        let elements = (snap["elements"] as? String) ?? ""
        #expect(elements.contains("Toggle visibility"), "first-party CSS background-image button stripped: \(elements)")
        #expect(elements.contains("Extension docs"), "ordinary link with chrome-extension: in query stripped: \(elements)")

        let masked = try await tab.webView.callAsyncJavaScript(
            "return window.__pcodeBrowser.maskTargets().map(el => el.id).sort().join(',');",
            contentWorld: PCodeInspectorBrowserStore.agentWorld
        ) as? String
        #expect(masked == "pw", "backdrop/shimmer/css-eye/docs falsely masked: \(masked ?? "nil")")
    }

    @Test func numericJsonSecretsAndMalformedNestedUrlsAreRedacted() {
        let scrubbed = PCodeInspectorBrowserStore.sanitizeAgentText(
            #"{"otp": 123456, "passcode": 987654, "token": "abc", "count": 42}"#
        )
        for leaked in ["123456", "987654", "abc"] {
            #expect(!scrubbed.contains(leaked), "numeric JSON secret leaked \(leaked): \(scrubbed)")
        }
        #expect(scrubbed.contains("\"count\": 42"))

        // Malformed nested URL in query string must not survive verbatim with userinfo/token.
        let nestedMalformed = PCodeInspectorBrowserStore.agentFacingURL(
            "https://app.test/cb?next=https%3A%2F%2Falice%3Apw%40evil.test%2F%7Bbad%7D%3Ftoken%3Dsec99%26ok%3D1&page=1"
        )
        for leaked in ["alice", "pw", "sec99"] {
            #expect(!nestedMalformed.contains(leaked), "malformed nested URL leaked \(leaked): \(nestedMalformed)")
        }
        #expect(nestedMalformed.contains("page=1"))

        // Deeply nested URL (depth > 2) still drops userinfo and query.
        let deep = PCodeBrowserHistory.key(
            for: URL(string: "https://bob:hunter2@app.test/cb?token=tok1&page=1#frag")!,
            depth: 3
        ) ?? ""
        for leaked in ["bob", "hunter2", "tok1", "frag"] {
            #expect(!deep.contains(leaked), "depth>2 URL leaked \(leaked): \(deep)")
        }
    }

    @Test func navigateRefusesWhenBlockedMidFlight() async throws {
        let (store, _, _) = PCodeBrowserProfileTrustTests.makeStore()
        defer { store.teardown() }
        let tab = store.activeTab

        // Start a navigation while unblocked, then immediately activate an extensionPopover block.
        let navTask = Task {
            await tab.navigate(to: URL(string: "about:blank")!)
        }
        let token = tab.beginAgentBlock(.extensionPopover)
        let res = await navTask.value
        tab.endAgentBlock(token)

        #expect(res["ok"] as? Bool == false)
        #expect(res["blocked"] as? Bool == true)
    }
}
