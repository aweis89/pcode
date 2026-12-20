import AppKit
import CryptoKit
import Foundation
import WebKit

extension PCodeBrowserTab {
    // MARK: - Agent Actions

    /// Runs one page-level agent action on this tab. Refuses immediately while any access-gate
    /// block is active, and flushes any pending post-auth bridge state reset first.
    func performAgentAction(_ action: String, params: [String: Any]) async -> [String: Any] {
        guard !settings.isBitwardenIsolated, !isClosed, !agentActionRevoked else { return Self.closedResult }
        if settings.requiresPageApproval(historyProfileID) { return PCodeBrowserAuthHandoff.blocked }
        guard !isAgentBlocked else { return agentBlockedResult(for: action) }
        await awaitPendingBridgeStateReset()
        guard !isClosed, !agentActionRevoked else { return Self.closedResult }
        guard !isAgentBlocked else { return agentBlockedResult(for: action) }
        // A restored background tab loads its saved page first (`navigate` replaces it instead).
        if deferredURL != nil, action != "navigate" {
            hydrate()
            await waitForPageToSettle()
            guard !isClosed, !agentActionRevoked else { return Self.closedResult }
            guard !isAgentBlocked else { return agentBlockedResult(for: action) }
        }
        markUsed()
        activeAgentActions += 1
        isAgentDriving = true
        refreshAgentControl()
        let markSerial = await beginAgentMark(action, params: params)
        activity.action(action)
        defer {
            activeAgentActions = max(0, activeAgentActions - 1)
            isAgentDriving = activeAgentActions > 0
            agentLastActionEnd = Date()
            recordAgentActivityEnd()
            refreshAgentControl()
            endAgentMark(markSerial)
        }
        guard !isClosed, !agentActionRevoked else { return Self.closedResult }
        guard !isAgentBlocked else { return agentBlockedResult(for: action) }
        if Self.credentialGatedActions.contains(action), await hasPendingCredential() {
            return Self.pendingCredentialResult
        }
        guard !isClosed, !agentActionRevoked else { return Self.closedResult }
        guard !isAgentBlocked else { return agentBlockedResult(for: action) }

        switch action {
        case "navigate":
            guard let raw = params["url"] as? String, let url = PCodeInspectorBrowserStore.normalizeURL(raw) else {
                return ["ok": false, "error": "Invalid URL."]
            }
            return await navigate(to: url)

        case "snapshot":
            return await takeDOMSnapshot(params)

        case "screenshot":
            // An optional `viewport` resizes first and stays applied (said so in the result),
            // so a later screenshot or snapshot sees the same layout.
            var viewportFields: [String: Any]?
            switch PCodeBrowserViewport.parseScreenshotParam(params["viewport"]) {
            case .unchanged: break
            case .invalid(let message): return ["ok": false, "error": message]
            case .set(let next):
                let resized = await setViewportAndSettle(next)
                guard !isClosed, !agentActionRevoked else { return Self.closedResult }
                guard !isAgentBlocked else { return agentBlockedResult(for: action) }
                viewportFields = resized
            }
            var shot = await takeScreenshot(annotate: params["annotate"] as? Bool == true)
            if let viewportFields, shot["ok"] as? Bool == true {
                for key in ["viewport", "width", "height", "mobile_user_agent", "applied"] {
                    if let value = viewportFields[key] { shot[key] = value }
                }
                var message = viewportFields["message"] as? String ?? ""
                if viewportFields["applied"] as? Bool == false {
                    message = "The screenshot was taken before the new size applied. " + message
                }
                if viewportFields["width"] != nil {
                    message += " The viewport stays set; use resize_viewport with preset reset to undo."
                }
                shot["message"] = message
            }
            return shot

        case "resize_viewport":
            let resized = await agentResizeViewport(params)
            guard !isClosed, !agentActionRevoked else { return Self.closedResult }
            guard !isAgentBlocked else { return agentBlockedResult(for: action) }
            return resized

        case "network", "timeline":
            return diagnostics(action, params: params)

        case "downloads", "upload":
            return await transferAction(action, params: params)

        case "select", "check", "scroll_to", "fill_form":
            return await routedInteract(action, params: params)

        case "press":
            guard let ref = params["ref"] as? String, !ref.isEmpty else {
                return ["ok": false, "error": "Missing element ref."]
            }
            let key = (params["key"] as? String) ?? ""
            return await agentPress(ref: ref, key: key)

        case "hover":
            guard let ref = params["ref"] as? String, !ref.isEmpty else {
                return ["ok": false, "error": "Missing element ref."]
            }
            return await agentHover(ref: ref)

        case "drag":
            guard let ref = params["ref"] as? String, !ref.isEmpty,
                  let target = params["target"] as? String, !target.isEmpty else {
                return ["ok": false, "error": "Missing drag ref or target."]
            }
            return await agentDrag(ref: ref, target: target)

        case "click_at":
            guard !(params["x"] is Bool), !(params["y"] is Bool),
                  let x = (params["x"] as? NSNumber)?.doubleValue,
                  let y = (params["y"] as? NSNumber)?.doubleValue,
                  x.isFinite, y.isFinite else {
                return ["ok": false, "error": "Expected viewport CSS pixel coordinates."]
            }
            return await agentClickAt(x: x, y: y)

        case "history":
            // Do not set pendingUserLoad: this navigation belongs to the agent trust scope.
            let navigation: WKNavigation?
            switch params["direction"] as? String {
            case "back": navigation = webView.goBack()
            case "forward": navigation = webView.goForward()
            case "reload": navigation = webView.reload()
            default: navigation = nil
            }
            guard navigation != nil else { return ["ok": false, "error": "No such history entry."] }
            clearNavigationError()
            return ["ok": true, "message": "History navigation requested."]

        case "click":
            guard let ref = params["ref"] as? String, !ref.isEmpty else {
                return ["ok": false, "error": "Missing element ref."]
            }
            return await agentClick(ref: ref)

        case "type":
            guard let ref = params["ref"] as? String, !ref.isEmpty else {
                return ["ok": false, "error": "Missing element ref."]
            }
            let text = (params["text"] as? String) ?? ""
            let submit = (params["submit"] as? Bool) ?? false
            return await agentType(ref: ref, text: text, submit: submit)

        case "scroll":
            let direction = (params["direction"] as? String) ?? "down"
            let amount = (params["amount"] as? Int) ?? 500
            return await evalBridge(
                "window.__pcodeBrowser ? window.__pcodeBrowser.scroll(direction, amount) : {ok: false, error: 'Browser bridge not ready.'}",
                arguments: ["direction": direction, "amount": amount]
            )

        case "console_logs":
            let clear = (params["clear"] as? Bool) ?? false
            let payload: [[String: Any]] = consoleEntries.map { entry in
                ["level": entry.level, "message": PCodeInspectorBrowserStore.sanitizeAgentText(entry.message)]
            }
            if clear {
                consoleEntries.removeAll()
            }
            return ["ok": true, "entries": payload]

        default:
            return ["ok": false, "error": "Unknown browser action: \(action)"]
        }
    }

    // MARK: - Agent Overlay

    /// Recomputes `agentControl`, and schedules the drop of a lingering "driving" border.
    func refreshAgentControl() {
        agentControlTimer?.cancel()
        agentControlTimer = nil
        guard !isClosed else {
            agentControl = .none
            return
        }
        let locallyPaused = isLocallyPausedOrWaiting
        if locallyPaused {
            // The user holds the page; after they resume, the border returns with the next action.
            agentLastActionEnd = nil
        }
        let now = Date()
        let next = PCodeBrowserAgentOverlay.controlState(
            paused: locallyPaused,
            acting: activeAgentActions > 0,
            lastActionEnd: agentLastActionEnd,
            now: now
        )
        if agentControl != next { agentControl = next }
        guard next == .driving, activeAgentActions == 0,
              let remaining = PCodeBrowserAgentOverlay.lingerRemaining(lastActionEnd: agentLastActionEnd, now: now)
        else { return }
        agentControlTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000) + 1_000_000)
            guard !Task.isCancelled else { return }
            self?.refreshAgentControl()
        }
    }

    /// The user took the page back (their own navigation): drop a lingering border at once.
    func endAgentControlLinger() {
        guard activeAgentActions == 0, agentLastActionEnd != nil else { return }
        agentLastActionEnd = nil
        refreshAgentControl()
    }

    /// Publishes the overlay mark for an action that's starting, and returns its serial (nil when
    /// the action shows none: reads like snapshot, or an element the page can't place).
    private func beginAgentMark(_ action: String, params: [String: Any]) async -> Int? {
        let kind: PCodeBrowserAgentMark.Kind
        var caption: String
        var rect: CGRect?
        switch action {
        case "navigate":
            guard let raw = params["url"] as? String, let url = PCodeInspectorBrowserStore.normalizeURL(raw) else {
                return nil
            }
            kind = .navigate
            caption = PCodeBrowserAgentOverlay.navigateCaption(url: url)
        case "scroll":
            kind = .scroll
            caption = PCodeBrowserAgentOverlay.scrollCaption(direction: (params["direction"] as? String) ?? "down")
        case "click", "type":
            guard let ref = params["ref"] as? String, !ref.isEmpty else { return nil }
            kind = action == "click" ? .click : .type
            // Brings the element into view and measures it, before the action itself runs. Short
            // deadline: the overlay must never hold up the action it shows. It reports no element
            // for a type the bridge will refuse (a sensitive or non-text field).
            let peek = await evalBridge(
                "window.__pcodeBrowser && window.__pcodeBrowser.peek ? window.__pcodeBrowser.peek(ref, kind) : {ok: false}",
                arguments: ["ref": ref, "kind": action],
                in: nil,
                timeoutSeconds: 0.5
            )
            guard (peek["ok"] as? Bool) == true, !isClosed else { return nil }
            caption = PCodeBrowserAgentOverlay.elementCaption(
                kind: kind,
                label: (peek["label"] as? String) ?? "",
                tag: (peek["tag"] as? String) ?? "",
                role: (peek["role"] as? String) ?? "",
                submit: (params["submit"] as? Bool) ?? false
            )
            // Pinch magnification scales and pans the page under the view, which the CSS rect
            // doesn't account for: show the caption without a misplaced ring.
            if let view = _webView, view.magnification == 1 {
                rect = PCodeBrowserAgentOverlay.viewRect(
                    cssX: Self.number(peek["x"]),
                    cssY: Self.number(peek["y"]),
                    width: Self.number(peek["width"]),
                    height: Self.number(peek["height"]),
                    zoom: Double(view.pageZoom),
                    viewSize: view.bounds.size
                )
            }
        default:
            return nil
        }
        agentMarkTimer?.cancel()
        agentMarkSerial += 1
        agentMark = PCodeBrowserAgentMark(serial: agentMarkSerial, kind: kind, caption: caption, rect: rect)
        return agentMarkSerial
    }

    /// Lets the action's mark fade a beat after the action returns (if no newer one replaced it).
    private func endAgentMark(_ serial: Int?) {
        guard let serial, agentMark?.serial == serial else { return }
        agentMarkTimer?.cancel()
        agentMarkTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(PCodeBrowserAgentOverlay.markHold * 1_000_000_000))
            guard !Task.isCancelled, let self, self.agentMark?.serial == serial else { return }
            self.agentMark = nil
        }
    }

    /// Longest screenshot side, in output pixels, before captures are scaled down.
    nonisolated static let maxScreenshotSide: CGFloat = 2000

    /// The `snapshotWidth` (in points) that keeps a capture of `size` points within
    /// `maxScreenshotSide` pixels once rendered at `scale` (the window's backing scale), or
    /// nil when it already fits.
    nonisolated static func snapshotWidth(for size: CGSize, scale: CGFloat) -> CGFloat? {
        let scale = scale.isFinite && scale > 0 ? scale : 2
        let longest = max(size.width, size.height) * scale
        guard longest > maxScreenshotSide, size.width > 0 else { return nil }
        return (size.width * maxScreenshotSide / longest).rounded(.down)
    }

    private static func number(_ value: Any?) -> Double {
        (value as? NSNumber)?.doubleValue ?? .nan
    }

    func navigate(to url: URL) async -> [String: Any] {
        markUsed()
        clearAddressFocusRequest()
        clearNavigationError()
        // A restored tab's saved page is replaced, not loaded first; kept if this load fails.
        let replacedURL = deferredURL
        deferredURL = nil
        cancelExtensionWait()
        let view = webView
        resolveNavigation(.failure(BrowserError.superseded))

        let outcome: Result<Void, Error> = await withCheckedContinuation { cont in
            self.navigationContinuation = cont
            let nav = view.load(URLRequest(url: url))
            self.activeNavigation = nav
            self.navigationTimeoutTask?.cancel()
            self.navigationTimeoutTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: UInt64(Self.navigationTimeoutSeconds * 1_000_000_000))
                } catch {
                    return
                }
                // A trusted-sites prompt (say, for a redirect) waits for the user, not the clock.
                while let self, self.activeNavigation === nav, self.pendingNavigationChecks > 0 {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                guard let self, self.activeNavigation === nav else { return }
                self.resolveNavigation(.failure(BrowserError.timeout))
            }
        }

        syncNavigationState()
        if case .failure = outcome, let replacedURL, committedURL == nil, !isClosed {
            clearNavigationError()
            currentURLString = replacedURL.absoluteString
            addressBarText = replacedURL.absoluteString
            deferredURL = replacedURL
        }
        if isAgentBlocked {
            return agentBlockedResult(for: "navigate")
        }
        switch outcome {
        case .success:
            let checkEpoch = agentBlockEpoch
            let authCheck = await evalBridge(
                "window.__pcodeBrowser ? window.__pcodeBrowser.hasPasswordField() : {ok: true, has_password_field: false}",
                arguments: [:]
            )
            if isAgentBlocked || agentBlockEpoch != checkEpoch {
                return isAgentBlocked
                    ? agentBlockedResult(for: "navigate")
                    : ["ok": false, "blocked": true, "error": "Refused `navigate`: Tab was blocked for agent access during navigation."]
            }
            return [
                "ok": true,
                "url": PCodeInspectorBrowserStore.agentFacingURL(currentURLString),
                "title": PCodeInspectorBrowserStore.sanitizeAgentText(pageTitle),
                "has_password_field": (authCheck["has_password_field"] as? Bool) ?? false,
            ]
        case .failure(let error):
            return ["ok": false, "error": PCodeInspectorBrowserStore.sanitizeAgentText(error.localizedDescription)]
        }
    }

    private func takeDOMSnapshot(_ params: [String: Any]) async -> [String: Any] {
        guard !isAgentBlocked else { return agentBlockedResult(for: "snapshot") }
        let blockEpochBefore = agentBlockEpoch
        var result = await snapshotAcrossFrames(params)
        if isAgentBlocked || agentBlockEpoch != blockEpochBefore {
            return isAgentBlocked
                ? agentBlockedResult(for: "snapshot")
                : ["ok": false, "blocked": true, "error": "Refused `snapshot`: Tab was blocked for agent access during snapshot."]
        }
        // Never send form or link destinations through the RPC. Workflow replay uses
        // only a digest to detect same-label replacements on the same page.
        if let targets = result.removeValue(forKey: "destinations") as? [String: String] {
            result["target_ids"] = targets.mapValues { Data(SHA256.hash(data: Data($0.utf8))).base64EncodedString() }
        }
        let rawURL = (result["url"] as? String) ?? currentURLString
        result["url"] = PCodeInspectorBrowserStore.agentFacingURL(rawURL)
        let rawTitle = (result["title"] as? String) ?? pageTitle
        result["title"] = PCodeInspectorBrowserStore.sanitizeAgentText(rawTitle)
        if let err = result["error"] as? String {
            result["error"] = PCodeInspectorBrowserStore.sanitizeAgentText(err)
        }
        return result
    }

    /// A PNG of `rect` (web-view points) with sensitive fields masked exactly as for the
    /// agent's screenshots; nil when masking or capture fails (never an unmasked image).
    func maskedSnapshotPNG(of rect: CGRect) async -> Data? {
        guard !isClosed, rect.width >= 1, rect.height >= 1 else { return nil }
        let result = await takeScreenshot(annotate: false, rect: rect)
        guard result["ok"] as? Bool == true, let encoded = result["png_base64"] as? String else { return nil }
        return Data(base64Encoded: encoded)
    }

    private struct ScreenshotValidationSnapshot {
        let accessVersion: UUID
        let blockEpoch: UInt64
        let documentSerial: Int
        let committedURL: URL?
        let webViewURL: URL?
        let boundsSize: CGSize
        let pageZoom: CGFloat
        let magnification: CGFloat
        let windowID: ObjectIdentifier?
    }

    private func captureValidationSnapshot(for view: WKWebView) -> ScreenshotValidationSnapshot {
        ScreenshotValidationSnapshot(
            accessVersion: agentAccessVersion,
            blockEpoch: agentBlockEpoch,
            documentSerial: documentSerial,
            committedURL: committedURL,
            webViewURL: view.url,
            boundsSize: view.bounds.size,
            pageZoom: view.pageZoom,
            magnification: view.magnification,
            windowID: view.window.map(ObjectIdentifier.init)
        )
    }

    private func isScreenshotStillValid(_ start: ScreenshotValidationSnapshot, for view: WKWebView) -> Bool {
        guard !isClosed, !agentActionRevoked, !isAgentBlocked,
              validateAgentAccess?() ?? true,
              _webView === view,
              agentAccessVersion == start.accessVersion,
              agentBlockEpoch == start.blockEpoch,
              documentSerial == start.documentSerial,
              committedURL == start.committedURL,
              view.url == start.webViewURL,
              view.bounds.size == start.boundsSize,
              view.pageZoom == start.pageZoom,
              view.magnification == start.magnification,
              view.window.map(ObjectIdentifier.init) == start.windowID
        else { return false }
        return true
    }

    /// Parses viewport CSS rects returned by `setSensitiveMask(true)`. Returns nil if malformed
    /// so callers fail closed.
    nonisolated static func parseMaskRects(_ raw: Any?) -> [CGRect]? {
        guard let list = raw as? [[String: Any]] else { return nil }
        var rects: [CGRect] = []
        rects.reserveCapacity(list.count)
        for item in list {
            guard let x = (item["x"] as? NSNumber)?.doubleValue,
                  let y = (item["y"] as? NSNumber)?.doubleValue,
                  let w = (item["width"] as? NSNumber)?.doubleValue,
                  let h = (item["height"] as? NSNumber)?.doubleValue,
                  x.isFinite, y.isFinite, w.isFinite, h.isFinite, w > 0, h > 0
            else { return nil }
            rects.append(CGRect(x: x, y: y, width: w, height: h))
        }
        return rects
    }

    /// Paints opaque black rects over every mask-target CSS rect in Swift on the captured image
    /// and encodes it as PNG. Fails closed (returns nil) if image/context creation or mapping fails.
    nonisolated static func encodeRedactedScreenshotPNG(
        _ image: NSImage,
        cssRects: [CGRect],
        viewportSize: CGSize
    ) -> Data? {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let pixelW = cgImage.width
        let pixelH = cgImage.height
        guard pixelW > 0, pixelH > 0 else { return nil }
        if cssRects.isEmpty {
            return NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
        }
        guard viewportSize.width > 0, viewportSize.height > 0,
              viewportSize.width.isFinite, viewportSize.height.isFinite
        else { return nil }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let imageRect = CGRect(x: 0, y: 0, width: CGFloat(pixelW), height: CGFloat(pixelH))
        ctx.draw(cgImage, in: imageRect)

        let scaleX = CGFloat(pixelW) / viewportSize.width
        let scaleY = CGFloat(pixelH) / viewportSize.height
        // Small padding covers subpixel antialiasing / focus rings around masked controls.
        let padX = max(2, ceil(scaleX))
        let padY = max(2, ceil(scaleY))
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for rect in cssRects {
            let pxX = rect.origin.x * scaleX
            let pxW = rect.size.width * scaleX
            let pxTop = rect.origin.y * scaleY
            let pxH = rect.size.height * scaleY
            // Flip from top-left CSS viewport origin to CoreGraphics bottom-left origin.
            let cgY = CGFloat(pixelH) - (pxTop + pxH)
            let padded = CGRect(x: pxX - padX, y: cgY - padY, width: pxW + padX * 2, height: pxH + padY * 2)
                .intersection(imageRect)
            if !padded.isNull && padded.width > 0 && padded.height > 0 {
                ctx.fill(padded)
            }
        }

        guard let redacted = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: redacted).representation(using: .png, properties: [:])
    }

    private func takeScreenshot(annotate: Bool, rect: CGRect? = nil) async -> [String: Any] {
        guard !isClosed, !agentActionRevoked else { return Self.closedResult }
        guard !isAgentBlocked else { return agentBlockedResult(for: "screenshot") }
        guard validateAgentAccess?() ?? true else {
            return ["ok": false, "error": "Tab unavailable for agent control."]
        }
        let view = webView
        // A windowless background tab borrows a stage so layout and `takeSnapshot` work reliably.
        if view.window == nil {
            return await withNativeStage { _ in await takeScreenshotBody(annotate: annotate, rect: rect) }
        }
        return await takeScreenshotBody(annotate: annotate, rect: rect)
    }

    private func takeScreenshotBody(annotate: Bool, rect: CGRect?) async -> [String: Any] {
        let view = webView
        // If the Browser tab was just opened by this RPC call, give SwiftUI a brief moment to lay out.
        for _ in 0..<6 where view.bounds.width <= 0 || view.bounds.height <= 0 {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard !isClosed, !agentActionRevoked else { return Self.closedResult }
        guard !isAgentBlocked else { return agentBlockedResult(for: "screenshot") }
        guard validateAgentAccess?() ?? true else {
            return ["ok": false, "error": "Tab unavailable for agent control."]
        }
        guard view.bounds.width > 0, view.bounds.height > 0 else {
            return ["ok": false, "error": "Browser view is not laid out yet."]
        }

        let startState = captureValidationSnapshot(for: view)

        // Install labels before recording layout: adding them after masking invalidates the hit map.
        if annotate {
            let labels = await evalBridge("window.__pcodeBrowser.interact('annotate', {enabled:true})", arguments: [:])
            guard labels["ok"] as? Bool == true else { return labels }
        }
        // Fail closed: never capture an unmasked screenshot if the masking bridge cannot run.
        let maskResult = await evalBridge(
            "window.__pcodeBrowser ? window.__pcodeBrowser.setSensitiveMask(true) : {ok: false, error: 'Browser bridge not ready.'}",
            arguments: [:]
        )
        guard (maskResult["ok"] as? Bool) == true,
              let maskRects = Self.parseMaskRects(maskResult["rects"]),
              ((maskResult["unresolved_target_count"] as? NSNumber)?.intValue ?? 1) == 0
        else {
            if (maskResult["ok"] as? Bool) == true {
                _ = await evalBridge(
                    "window.__pcodeBrowser ? window.__pcodeBrowser.setSensitiveMask(false) : {ok: true}",
                    arguments: [:]
                )
            }
            if annotate {
                _ = await evalBridge("window.__pcodeBrowser.interact('annotate', {enabled:false})", arguments: [:])
            }
            return [
                "ok": false,
                "error": (maskResult["error"] as? String) ?? "Could not mask sensitive fields before screenshot.",
            ]
        }

        let viewportW = (maskResult["viewport_width"] as? NSNumber)?.doubleValue ?? 0
        let viewportH = (maskResult["viewport_height"] as? NSNumber)?.doubleValue ?? 0
        let viewportSize = CGSize(width: viewportW, height: viewportH)
        // Fail closed if mask rects exist but cannot be mapped reliably onto the snapshot.
        if !maskRects.isEmpty && (startState.magnification != 1 || viewportSize.width <= 0 || viewportSize.height <= 0) {
            _ = await evalBridge(
                "window.__pcodeBrowser ? window.__pcodeBrowser.setSensitiveMask(false) : {ok: true}",
                arguments: [:]
            )
            if annotate {
                _ = await evalBridge("window.__pcodeBrowser.interact('annotate', {enabled:false})", arguments: [:])
            }
            return ["ok": false, "error": "Could not map sensitive field masks onto screenshot."]
        }

        screenshotMaskDepth += 1

        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = true
        if let rect {
            config.rect = rect
        } else if let width = Self.snapshotWidth(
            for: startState.boundsSize, scale: view.window?.backingScaleFactor ?? 2
        ) {
            // A large emulated viewport would make a PNG no model accepts. Masks still map:
            // they scale from CSS size to whatever pixel size the image has.
            config.snapshotWidth = NSNumber(value: Double(width))
        }

        var capturedImage: NSImage?
        var captureError: String?
        if isScreenshotStillValid(startState, for: view) {
            do {
                if let capturer = screenshotCapturer {
                    capturedImage = try await capturer(view, config)
                } else {
                    capturedImage = try await view.takeSnapshot(configuration: config)
                }
            } catch {
                captureError = "Screenshot failed: \(error.localizedDescription)"
            }
        }

        if annotate {
            _ = await evalBridge("window.__pcodeBrowser.interact('annotate', {enabled:false})", arguments: [:])
        }
        var unmaskResult: [String: Any] = ["ok": true, "new_unmasked_targets": 0, "layout_or_masks_changed": false]
        screenshotMaskDepth = max(0, screenshotMaskDepth - 1)
        if screenshotMaskDepth == 0 {
            unmaskResult = await evalBridge(
                "window.__pcodeBrowser ? window.__pcodeBrowser.setSensitiveMask(false) : {ok: true}",
                arguments: [:]
            )
        }

        if let captureError {
            return ["ok": false, "error": PCodeInspectorBrowserStore.sanitizeAgentText(captureError)]
        }

        let newUnmasked = (unmaskResult["new_unmasked_targets"] as? NSNumber)?.intValue ?? 1
        let layoutOrMasksChanged = (unmaskResult["layout_or_masks_changed"] as? Bool) ?? true
        // Post-capture revalidation: discard the captured image if the tab, document, access
        // gate, block epoch, scroll/layout, or sensitive mask set changed while capture was in flight.
        guard isScreenshotStillValid(startState, for: view),
              newUnmasked == 0,
              !layoutOrMasksChanged,
              let image = capturedImage
        else {
            return [
                "ok": false,
                "discarded": true,
                "error": "Screenshot discarded because tab state or access changed during capture.",
            ]
        }

        let redactionRects: [CGRect]
        let redactionViewport: CGSize
        if let rect {
            let cssScaleX = viewportSize.width / startState.boundsSize.width
            let cssScaleY = viewportSize.height / startState.boundsSize.height
            let cropCSS = CGRect(
                x: rect.origin.x * cssScaleX,
                y: rect.origin.y * cssScaleY,
                width: rect.size.width * cssScaleX,
                height: rect.size.height * cssScaleY
            )
            redactionRects = maskRects.compactMap { mask in
                let overlap = mask.intersection(cropCSS)
                guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { return nil }
                return overlap.offsetBy(dx: -cropCSS.origin.x, dy: -cropCSS.origin.y)
            }
            redactionViewport = cropCSS.size
        } else {
            redactionRects = maskRects
            redactionViewport = viewportSize
        }

        guard let png = Self.encodeRedactedScreenshotPNG(
            image,
            cssRects: redactionRects,
            viewportSize: redactionViewport
        ) else {
            return ["ok": false, "error": "Could not encode redacted screenshot PNG."]
        }

        return [
            "ok": true,
            "url": PCodeInspectorBrowserStore.agentFacingURL(currentURLString),
            "title": PCodeInspectorBrowserStore.sanitizeAgentText(pageTitle),
            "png_base64": png.base64EncodedString(),
        ]
    }
}
